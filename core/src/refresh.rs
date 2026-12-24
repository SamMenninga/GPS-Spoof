//! Renews the app's own provisioning profile, which is all a refresh is: the
//! signature stays valid for as long as the certificate does (one year), only
//! the profile of a free account runs out after seven days.

use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};

use idevice::IdeviceError;
use isideload::{
    anisette::remote_v3::{ANISETTE_STATE_KEY, RemoteV3AnisetteProvider},
    auth::apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
    dev::{
        app_ids::AppIdsApi,
        developer_session::DeveloperSession,
        device_type::dev_url,
        teams::{DeveloperTeam, TeamsApi},
    },
    util::{fs_storage::FsStorage, storage::SideloadingStorage},
};
use plist::Dictionary;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::oneshot;

use crate::{
    device,
    error::{Error, Result},
    profile::{Profile, seconds},
};

/// Below this the portal is asked for a new profile instead of the current one.
const FRESH: u64 = 6 * 24 * 60 * 60;

/// Apple refuses about half of all new identities, so this many almost always suffice.
const IDENTITY_TRIES: u32 = 6;
const IDENTITY_PAUSE: Duration = Duration::from_secs(2);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    apple_id: String,
    password: String,
    anisette_url: String,
    /// Keeps the identity Apple knows this app by, so it asks for a code only once.
    state_directory: PathBuf,
    profile_path: String,
    executable_path: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Answer {
    action: String,
    code: Option<String>,
    number_id: Option<u32>,
}

static WAITING: Mutex<Option<oneshot::Sender<TwoFactorCallbackResponse>>> = Mutex::new(None);

pub fn answer(json: &str) -> Result<Value> {
    let answer: Answer =
        serde_json::from_str(json).map_err(|_| Error::new("argument", "Invalid answer."))?;
    let response = match (answer.action.as_str(), answer.code, answer.number_id) {
        ("submit", Some(code), _) => TwoFactorCallbackResponse::SubmitCode(code),
        ("sms", _, Some(id)) => TwoFactorCallbackResponse::SendSms(id),
        ("devices", ..) => TwoFactorCallbackResponse::SendToDevices,
        ("resend", ..) => TwoFactorCallbackResponse::ResendCode,
        ("cancel", ..) => TwoFactorCallbackResponse::Abort,
        _ => return Err(Error::new("argument", "Invalid answer.")),
    };
    let sender = WAITING.lock().unwrap_or_else(|e| e.into_inner()).take();
    sender
        .and_then(|s| s.send(response).ok())
        .map(|()| json!({}))
        .ok_or_else(|| Error::new("argument", "No code is being asked for."))
}

/// The newest profile on the phone that keeps this copy running. The one inside
/// the app bundle never changes, so it is only right until the first refresh.
pub async fn installed(profile_path: &str, executable_path: &str) -> Result<Value> {
    let bundled = Profile::read(profile_path)?;
    let executable = read_executable(executable_path)?;
    let newest = device::installed_profiles()
        .await?
        .iter()
        .filter_map(|bytes| Profile::parse(bytes).ok())
        .filter(|p| p.is_for(&bundled) && p.covers(&executable))
        .max_by_key(|p| p.expires);
    Ok(newest.unwrap_or(bundled).summary())
}

fn read_executable(path: &str) -> Result<Vec<u8>> {
    std::fs::read(path)
        .map_err(|e| Error::new("internal", format!("Could not read the app itself: {e}")))
}

pub async fn refresh(
    request: Request,
    emit: impl Fn(Value) + Send + Sync + Clone + 'static,
) -> Result<Value> {
    let stage = |text: &str| emit(json!({ "type": "stage", "text": text }));
    let current = Profile::read(&request.profile_path)?;
    // Fail before signing in if the result could not be installed anyway.
    if !device::is_open().await {
        return Err(Error::new("disconnected", "Not connected to this iPhone."));
    }

    stage("Signing in to Apple");
    let mut session = sign_in(&request, emit.clone()).await?;

    stage("Finding this app in your account");
    let teams = session.list_teams().await.map_err(Error::portal)?;
    let team = teams
        .into_iter()
        .find(|t| t.team_id == current.team_id)
        .ok_or_else(|| {
            Error::new(
                "account",
                "This copy was signed with a different Apple Account. Sign in with that one.",
            )
        })?;
    let apps = session
        .list_app_ids(&team, None)
        .await
        .map_err(Error::portal)?
        .app_ids;
    let app = match apps.into_iter().find(|a| a.identifier == current.app_id) {
        Some(app) => app,
        // Free accounts lose unused app IDs after a week. The same one can be added back.
        None => session
            .add_app_id(&team, &current.app_id_name, &current.app_id, None)
            .await
            .map_err(Error::portal)?,
    };

    stage("Requesting a new profile");
    let executable = read_executable(&request.executable_path)?;
    let now = seconds(SystemTime::now());
    let mut issued = session
        .download_team_provisioning_profile(&team, &app, None)
        .await
        .map_err(Error::portal)?;
    let mut bytes: Vec<u8> = issued.encoded_profile.into();
    let mut profile = usable(&bytes, &current, &executable)?;
    if profile.expires < now + FRESH {
        // Apple hands out the same profile until it is deleted from the account.
        // The copy installed on the phone keeps working if anything fails here.
        delete_profile(&mut session, &team, &issued.provisioning_profile_id).await?;
        issued = session
            .download_team_provisioning_profile(&team, &app, None)
            .await
            .map_err(Error::portal)?;
        bytes = issued.encoded_profile.into();
        profile = usable(&bytes, &current, &executable)?;
    }

    stage("Installing the profile");
    device::install_profile(bytes).await?;
    let found = device::installed_profiles()
        .await?
        .iter()
        .filter_map(|b| Profile::parse(b).ok())
        .any(|p| p.uuid == profile.uuid);
    if !found {
        return Err(Error::new(
            "device",
            "The iPhone did not keep the new profile. Try again.",
        ));
    }
    Ok(profile.summary())
}

fn usable(bytes: &[u8], current: &Profile, executable: &[u8]) -> Result<Profile> {
    let profile = Profile::parse(bytes)?;
    if !profile.is_for(current) {
        return Err(Error::new(
            "profile",
            "Apple returned a profile for another app.",
        ));
    }
    if !profile.covers(executable) {
        return Err(Error::new(
            "certificate",
            "The certificate this copy was signed with has expired or been replaced. \
             Install the IPA from your computer once more.",
        ));
    }
    Ok(profile)
}

async fn delete_profile(
    session: &mut DeveloperSession,
    team: &DeveloperTeam,
    profile_id: &str,
) -> Result<()> {
    let mut body = Dictionary::new();
    body.insert("teamId".into(), team.team_id.clone().into());
    body.insert("provisioningProfileId".into(), profile_id.into());
    session
        .send_dev_request_no_response(&dev_url("deleteProvisioningProfile", None), body)
        .await
        .map_err(Error::portal)?;
    Ok(())
}

async fn sign_in(
    request: &Request,
    emit: impl Fn(Value) + Send + Sync + Clone + 'static,
) -> Result<DeveloperSession> {
    std::fs::create_dir_all(&request.state_directory)
        .map_err(|e| Error::new("internal", format!("Could not create a folder: {e}")))?;
    let storage = || FsStorage::new(request.state_directory.clone());

    let emit = Arc::new(emit);
    let stage = emit.clone();
    let ask = move |params: TwoFactorCallbackParams| {
        let emit = emit.clone();
        async move {
            let (sender, receiver) = oneshot::channel();
            *WAITING.lock().unwrap_or_else(|e| e.into_inner()) = Some(sender);
            emit(json!({ "type": "twoFactor", "params": params }));
            Ok(receiver.await.unwrap_or(TwoFactorCallbackResponse::Abort))
        }
    };
    let mut attempt = 1;
    let mut account = loop {
        let provider = RemoteV3AnisetteProvider::new(
            &request.anisette_url,
            Box::new(storage()),
            "0".to_string(),
        )
        .map_err(Error::portal)?;
        let error = match AppleAccount::builder(request.apple_id.trim())
            .anisette_provider(provider)
            .login(&request.password, ask.clone())
            .await
        {
            Ok(account) => break account,
            Err(e) => Error::new("signin", Error::portal(e).message),
        };
        if !identity_refused(&error.message) {
            return Err(error);
        }
        // The answer for one identity never changes, so do not keep it for the next refresh.
        storage()
            .delete(ANISETTE_STATE_KEY)
            .map_err(Error::portal)?;
        if attempt == IDENTITY_TRIES {
            return Err(Error::new(
                "signin",
                "Apple refused this app's sign-in identity several times (-29004). \
                 Your password is not the problem. Wait a few minutes and try again.",
            ));
        }
        attempt += 1;
        let text = format!("Signing in to Apple, try {attempt} of {IDENTITY_TRIES}");
        stage(json!({ "type": "stage", "text": text }));
        tokio::time::sleep(IDENTITY_PAUSE).await;
    };
    DeveloperSession::from_account(&mut account)
        .await
        .map_err(|e| Error::new("signin", Error::portal(e).message))
}

/// Only the first request counts: it comes before the password and any code are checked,
/// so trying again cannot lock the account.
fn identity_refused(message: &str) -> bool {
    message.contains("initial login request") && message.contains("-29004")
}

// Keeps the two libraries on one idevice version: a mismatch fails to compile here.
const _: fn(IdeviceError) -> isideload::SideloadError = isideload::SideloadError::IdeviceError;

#[cfg(test)]
mod tests {
    use super::identity_refused;
    use crate::error::Error;
    use isideload::SideloadError;
    use rootcause::prelude::*;

    fn message(code: i64, step: &'static str) -> String {
        let report = report!(SideloadError::AuthWithMessage(code, "Refused.".into()))
            .context(step)
            .context("Failed to log in to Apple ID");
        Error::portal(report.into()).message
    }

    #[test]
    fn replaces_only_a_refused_identity() {
        let first = "GrandSlam error during initial login request";
        assert!(identity_refused(&message(-29004, first)));
        assert!(!identity_refused(&message(-20101, first)));
        let proof = "GrandSlam error during proof login request";
        assert!(!identity_refused(&message(-29004, proof)));
    }
}
