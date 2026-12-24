//! Tunnel to this phone's developer services, and everything that runs over it.

use std::{
    net::{IpAddr, SocketAddr},
    path::Path,
    sync::Mutex as StdMutex,
    time::Duration,
};

use idevice::{
    IdeviceError, ReadWrite, RsdService,
    cryptexd::{Cryptex1Assets, CryptexInstallRequest, CryptexdClient, installed_ddi},
    dvt::{location_simulation::LocationSimulationClient, remote_server::RemoteServerClient},
    lockdown::LockdownClient,
    misagent::MisagentClient,
    mobile_image_mounter::ImageMounter,
    remote_pairing::{
        RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native,
    },
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use serde_json::{Value, json};
use tokio::{
    net::TcpStream,
    sync::{Mutex, mpsc, oneshot},
    time::{MissedTickBehavior, interval, timeout},
};

use crate::error::{Error, Result};

pub const HOST_NAME: &str = "Elsewhere";

const CONNECT_TIMEOUT: Duration = Duration::from_secs(4);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(30);
const CALL_TIMEOUT: Duration = Duration::from_secs(15);
const SIGN_TIMEOUT: Duration = Duration::from_secs(30);
const MOUNT_TIMEOUT: Duration = Duration::from_secs(120);
/// iOS drops a simulated location that is not repeated from time to time.
const RESEND_INTERVAL: Duration = Duration::from_secs(4);

struct Session {
    adapter: AdapterHandle,
    handshake: RsdHandshake,
    rsd_port: u16,
    location: Option<mpsc::Sender<Command>>,
}

enum Command {
    Set(f64, f64, oneshot::Sender<Result<()>>),
    Clear(oneshot::Sender<Result<()>>),
}

#[derive(Default)]
struct LocationState {
    coordinate: Option<(f64, f64)>,
    error: Option<String>,
}

static SESSION: Mutex<Option<Session>> = Mutex::const_new(None);
static LOCATION: StdMutex<LocationState> = StdMutex::new(LocationState {
    coordinate: None,
    error: None,
});

fn location_state() -> std::sync::MutexGuard<'static, LocationState> {
    LOCATION.lock().unwrap_or_else(|e| e.into_inner())
}

fn not_connected() -> Error {
    Error::new("disconnected", "Not connected to this iPhone.")
}

/// Bounds a device call, which would otherwise hang when the tunnel dies.
async fn limited<T>(
    step: &str,
    limit: Duration,
    call: impl Future<Output = std::result::Result<T, IdeviceError>>,
) -> Result<T> {
    match timeout(limit, call).await {
        Ok(result) => result.map_err(|e| Error::device(step, e)),
        Err(_) => Err(Error::new("timeout", format!("{step}: no answer in time."))),
    }
}

pub async fn open(pairing_path: &str, address: &str, ports: &[u16]) -> Result<Value> {
    let ip: IpAddr = address
        .parse()
        .map_err(|_| Error::new("argument", "The device address is not a valid IP address."))?;
    let bytes = std::fs::read(pairing_path)
        .map_err(|_| Error::new("pairing", "No pairing file has been added yet."))?;
    let mut pairing = RpPairingFile::from_bytes(&bytes).map_err(|_| {
        Error::new(
            "pairing",
            "This is not a remote pairing file. Create a new one and add it again.",
        )
    })?;

    let mut slot = SESSION.lock().await;
    *slot = None;

    let (stream, target) = dial(ip, ports).await?;
    let (mut adapter, mut handshake, rsd_port) =
        match timeout(HANDSHAKE_TIMEOUT, tunnel(stream, target, &mut pairing)).await {
            Ok(result) => result?,
            Err(_) => {
                return Err(Error::new(
                    "pairing",
                    "The iPhone did not accept the pairing in time. Unlock it and try again.",
                ));
            }
        };

    // Pairing again replaces the keys, so keep whatever the phone now trusts.
    let updated = pairing.to_bytes();
    if updated != bytes {
        let _ = std::fs::write(pairing_path, updated);
    }

    let cryptex = uses_cryptex(&property(&handshake, "OSVersion"));
    let mounted = image_mounted(&mut adapter, &mut handshake, cryptex).await?;
    let info = json!({
        "osVersion": property(&handshake, "OSVersion"),
        "productType": property(&handshake, "ProductType"),
        "imageKind": if cryptex { "cryptex" } else { "personalized" },
        "imageMounted": mounted,
    });
    *slot = Some(Session {
        adapter,
        handshake,
        rsd_port,
        location: None,
    });
    Ok(info)
}

async fn dial(ip: IpAddr, ports: &[u16]) -> Result<(TcpStream, SocketAddr)> {
    let mut last = String::from("no port to try");
    for port in ports {
        let target = SocketAddr::new(ip, *port);
        match timeout(CONNECT_TIMEOUT, TcpStream::connect(target)).await {
            Ok(Ok(stream)) => return Ok((stream, target)),
            Ok(Err(e)) => last = e.to_string(),
            Err(_) => last = "timed out".into(),
        }
    }
    Err(Error::new(
        "vpn",
        format!(
            "Could not reach this iPhone at {ip} ({last}). Turn on the loopback VPN and Wi-Fi."
        ),
    ))
}

async fn tunnel(
    stream: TcpStream,
    target: SocketAddr,
    pairing: &mut RpPairingFile,
) -> Result<(AdapterHandle, RsdHandshake, u16)> {
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), HOST_NAME);
    client
        .connect(pairing, async || "000000".to_string())
        .await
        .map_err(|e| Error::new("pairing", Error::device("Pairing was rejected", e).message))?;

    let failed = |e: IdeviceError| Error::device("Could not open the tunnel", e);
    let port = client.create_tcp_listener().await.map_err(failed)?;
    let raw = TcpStream::connect(SocketAddr::new(target.ip(), port))
        .await
        .map_err(|e| failed(e.into()))?;
    let tunnel = connect_tls_psk_tunnel_native(raw, client.encryption_key())
        .await
        .map_err(failed)?;

    let info = tunnel.info.clone();
    let parse = |ip: &str| ip.parse::<IpAddr>().map_err(|e| failed(e.into()));
    let (host, device) = (parse(&info.client_address)?, parse(&info.server_address)?);
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), host, device);
    adapter.set_mss((info.mtu as usize).min(8192) - 60);
    let mut adapter = adapter.to_async_handle();

    let rsd = adapter
        .connect(info.server_rsd_port)
        .await
        .map_err(|e| failed(IdeviceError::InternalError(e.to_string())))?;
    let handshake = RsdHandshake::new(rsd).await.map_err(failed)?;
    Ok((adapter, handshake, info.server_rsd_port))
}

pub async fn close() -> Result<Value> {
    let session = SESSION.lock().await.take();
    if let Some(Session {
        location: Some(worker),
        ..
    }) = session
    {
        let (reply, done) = oneshot::channel();
        if worker.send(Command::Clear(reply)).await.is_ok() {
            let _ = timeout(CALL_TIMEOUT, done).await;
        }
    }
    *location_state() = LocationState::default();
    Ok(json!({}))
}

fn property(handshake: &RsdHandshake, key: &str) -> String {
    handshake
        .properties
        .get(key)
        .and_then(|v| v.as_string())
        .unwrap_or_default()
        .to_owned()
}

/// iOS 26.4 replaced the mounted developer image with an installed cryptex.
fn uses_cryptex(version: &str) -> bool {
    let mut parts = version.split('.').map(|p| p.parse::<u32>().unwrap_or(0));
    let release = (parts.next().unwrap_or(0), parts.next().unwrap_or(0));
    release >= (26, 4)
}

async fn image_mounted(
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
    cryptex: bool,
) -> Result<bool> {
    if cryptex
        && let Ok(Ok(Some(_))) = timeout(CALL_TIMEOUT, installed_ddi(adapter, handshake)).await
    {
        return Ok(true);
    }
    let mut mounter = limited(
        "Could not check the developer image",
        CALL_TIMEOUT,
        ImageMounter::connect_rsd(adapter, handshake),
    )
    .await?;
    // The mounter answers with an error, not an empty list, when nothing is mounted.
    Ok(matches!(
        timeout(CALL_TIMEOUT, mounter.copy_devices()).await,
        Ok(Ok(images)) if !images.is_empty()
    ))
}

pub async fn mount_image(directory: &str) -> Result<Value> {
    let mut slot = SESSION.lock().await;
    let session = slot.as_mut().ok_or_else(not_connected)?;
    let (adapter, handshake) = (&mut session.adapter, &mut session.handshake);
    let cryptex = uses_cryptex(&property(handshake, "OSVersion"));
    if image_mounted(adapter, handshake, cryptex).await? {
        return Ok(json!({}));
    }

    let read = |name: &str| {
        std::fs::read(Path::new(directory).join(name))
            .map_err(|e| Error::new("image", format!("Could not read {name}: {e}")))
    };
    let image = read("Image.dmg")?;
    let trust_cache = read("Image.dmg.trustcache")?;
    let manifest = read("BuildManifest.plist")?;
    let step = "Could not load the developer image";

    if cryptex {
        let manifest: plist::Dictionary = plist::from_bytes(&manifest)
            .map_err(|_| Error::new("image", "The developer image manifest is damaged."))?;
        let identity = idevice::tss::select_cryptex_build_identity(&manifest)
            .map_err(|e| Error::device(step, e))?
            .clone();
        let assets = Cryptex1Assets::from_parts(
            image,
            trust_cache,
            read("Image.dmg.cryptex_info")?,
            read("Image.dmg.root_hash")?,
            identity,
        );
        install_cryptex(adapter, handshake, assets).await?;
    } else {
        let mut lockdown = limited(
            step,
            CALL_TIMEOUT,
            LockdownClient::connect_rsd(adapter, handshake),
        )
        .await?;
        let chip = limited(
            step,
            CALL_TIMEOUT,
            lockdown.get_value(Some("UniqueChipID"), None),
        )
        .await?
        .as_unsigned_integer()
        .ok_or_else(|| Error::new("image", "The iPhone did not report its chip ID."))?;
        let mut mounter = limited(
            step,
            CALL_TIMEOUT,
            ImageMounter::connect_rsd(adapter, handshake),
        )
        .await?;
        limited(
            step,
            MOUNT_TIMEOUT,
            mounter.mount_personalized_rsd(
                adapter,
                handshake,
                image,
                trust_cache,
                &manifest,
                None,
                chip,
            ),
        )
        .await?;
    }
    Ok(json!({}))
}

/// The same steps as the library's `install_ddi`, but each one has its own limit and name,
/// so a failure says where it stopped.
async fn install_cryptex(
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
    assets: Cryptex1Assets,
) -> Result<()> {
    type Client = CryptexdClient<Box<dyn ReadWrite>>;

    let step = "Could not read this iPhone's chip details";
    let client = limited(step, CALL_TIMEOUT, Client::connect_rsd(adapter, handshake)).await?;
    let chip = limited(
        step,
        CALL_TIMEOUT,
        client.read_personalization_identifiers(),
    )
    .await?;

    let step = "Could not start loading the developer image";
    let domain = assets.nonce_domain().map_err(|e| Error::device(step, e))?;
    let client = limited(step, CALL_TIMEOUT, Client::connect_rsd(adapter, handshake)).await?;
    let nonce = limited(step, CALL_TIMEOUT, client.cryptex_nonce(domain)).await?;

    let step = "Apple did not sign the developer image";
    let mut request = idevice::tss::TSSRequest::new();
    request
        .add_cryptex1_tags(&assets.build_identity, &chip, &nonce)
        .map_err(|e| Error::device(step, e))?;
    let response = limited(step, SIGN_TIMEOUT, request.send()).await?;
    let ticket = response
        .as_dictionary()
        .and_then(|r| r.get("Cryptex1,Ticket").or_else(|| r.get("ApImg4Ticket")))
        .and_then(|t| t.as_data())
        .ok_or_else(|| Error::new("image", format!("{step}: the answer has no ticket.")))?
        .to_vec();

    let step = "Could not send the developer image";
    let properties = assets
        .cryptex1_properties()
        .map_err(|e| Error::device(step, e))?;
    let client = limited(step, CALL_TIMEOUT, Client::connect_rsd(adapter, handshake)).await?;
    let install = client.install(CryptexInstallRequest::new(
        assets.image,
        assets.trustcache,
        ticket,
        assets.info,
        assets.volumehash,
        properties,
    ));
    limited(step, MOUNT_TIMEOUT, install).await?;

    let step = "Could not check the developer image";
    match limited(step, CALL_TIMEOUT, installed_ddi(adapter, handshake)).await? {
        Some(_) => Ok(()),
        None => Err(Error::new(
            "image",
            "The iPhone accepted the developer image but did not load it.",
        )),
    }
}

pub async fn set_location(latitude: f64, longitude: f64) -> Result<Value> {
    if !(-90.0..=90.0).contains(&latitude) || !(-180.0..=180.0).contains(&longitude) {
        return Err(Error::new("argument", "That is not a valid coordinate."));
    }
    let mut slot = SESSION.lock().await;
    let session = slot.as_mut().ok_or_else(not_connected)?;

    let worker = match session.location.as_ref().filter(|w| !w.is_closed()) {
        Some(worker) => worker.clone(),
        None => {
            ensure_developer_services(session).await?;
            let server: RemoteServerClient<Box<dyn ReadWrite>> = limited(
                "Could not start location simulation",
                CALL_TIMEOUT,
                RemoteServerClient::connect_rsd(&mut session.adapter, &mut session.handshake),
            )
            .await?;
            let (sender, receiver) = mpsc::channel(4);
            tokio::spawn(location_worker(server, receiver));
            session.location = Some(sender.clone());
            sender
        }
    };
    drop(slot);

    let (reply, answer) = oneshot::channel();
    worker
        .send(Command::Set(latitude, longitude, reply))
        .await
        .map_err(|_| not_connected())?;
    answer.await.map_err(|_| not_connected())??;
    Ok(json!({}))
}

/// The service list is a snapshot, so read it again if it predates the developer image.
async fn ensure_developer_services(session: &mut Session) -> Result<()> {
    let name = RemoteServerClient::<Box<dyn ReadWrite>>::rsd_service_name();
    if session.handshake.services.contains_key(name.as_ref()) {
        return Ok(());
    }
    let step = "Could not list the developer services";
    let stream = timeout(CALL_TIMEOUT, session.adapter.connect(session.rsd_port))
        .await
        .map_err(|_| Error::new("timeout", format!("{step}: no answer in time.")))?
        .map_err(|e| Error::new("device", format!("{step}: {e}")))?;
    session.handshake = limited(step, CALL_TIMEOUT, RsdHandshake::new(stream)).await?;
    if session.handshake.services.contains_key(name.as_ref()) {
        return Ok(());
    }
    Err(Error::new(
        "image",
        "The developer image is not loaded, or Developer Mode is off.",
    ))
}

pub async fn clear_location() -> Result<Value> {
    let worker = {
        let mut slot = SESSION.lock().await;
        slot.as_mut().and_then(|s| s.location.take())
    };
    *location_state() = LocationState::default();
    if let Some(worker) = worker {
        let (reply, answer) = oneshot::channel();
        // A stopped worker has already dropped its connection, which clears the location too.
        if worker.send(Command::Clear(reply)).await.is_ok()
            && let Ok(result) = answer.await
        {
            result?;
        }
    }
    Ok(json!({}))
}

pub fn location_status() -> Value {
    let state = location_state();
    json!({
        "active": state.coordinate.is_some() && state.error.is_none(),
        "latitude": state.coordinate.map(|c| c.0),
        "longitude": state.coordinate.map(|c| c.1),
        "error": state.error,
    })
}

/// Owns the simulation connection. The location is real again once this returns.
async fn location_worker(
    mut server: RemoteServerClient<Box<dyn ReadWrite>>,
    mut commands: mpsc::Receiver<Command>,
) {
    let step = "Could not set the location";
    let mut client = match limited(
        step,
        CALL_TIMEOUT,
        LocationSimulationClient::new(&mut server),
    )
    .await
    {
        Ok(client) => client,
        Err(e) => {
            match commands.recv().await {
                Some(Command::Set(_, _, reply)) => drop(reply.send(Err(e))),
                Some(Command::Clear(reply)) => drop(reply.send(Ok(()))),
                None => {}
            }
            return;
        }
    };

    let mut current: Option<(f64, f64)> = None;
    let mut ticker = interval(RESEND_INTERVAL);
    ticker.set_missed_tick_behavior(MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            command = commands.recv() => match command {
                Some(Command::Set(latitude, longitude, reply)) => {
                    let result = limited(step, CALL_TIMEOUT, client.set(latitude, longitude)).await;
                    let failed = result.is_err();
                    if !failed {
                        current = Some((latitude, longitude));
                        *location_state() = LocationState { coordinate: current, error: None };
                    }
                    let _ = reply.send(result);
                    if failed {
                        return;
                    }
                }
                Some(Command::Clear(reply)) => {
                    let result = limited("Could not restore the location", CALL_TIMEOUT, client.clear()).await;
                    let _ = reply.send(result);
                    return;
                }
                None => {
                    let _ = timeout(CALL_TIMEOUT, client.clear()).await;
                    return;
                }
            },
            _ = ticker.tick(), if current.is_some() => {
                let (latitude, longitude) = current.unwrap_or_default();
                if let Err(e) = limited(step, CALL_TIMEOUT, client.set(latitude, longitude)).await {
                    // A user who already pressed stop has cleared the coordinate.
                    let mut state = location_state();
                    if state.coordinate.is_some() {
                        state.error = Some(e.message);
                    }
                    return;
                }
            }
        }
    }
}

async fn misagent(session: &mut Session) -> Result<MisagentClient> {
    limited(
        "Could not reach the profile service",
        CALL_TIMEOUT,
        MisagentClient::connect_rsd(&mut session.adapter, &mut session.handshake),
    )
    .await
}

pub async fn installed_profiles() -> Result<Vec<Vec<u8>>> {
    let mut slot = SESSION.lock().await;
    let session = slot.as_mut().ok_or_else(not_connected)?;
    let mut client = misagent(session).await?;
    limited(
        "Could not read the installed profiles",
        CALL_TIMEOUT,
        client.copy_all(),
    )
    .await
}

pub async fn install_profile(profile: Vec<u8>) -> Result<()> {
    let mut slot = SESSION.lock().await;
    let session = slot.as_mut().ok_or_else(not_connected)?;
    let mut client = misagent(session).await?;
    limited(
        "Could not install the new profile",
        CALL_TIMEOUT,
        client.install(profile),
    )
    .await
}

pub async fn is_open() -> bool {
    SESSION.lock().await.is_some()
}

#[cfg(test)]
mod tests {
    use super::uses_cryptex;

    #[test]
    fn picks_the_image_kind_by_release() {
        for (version, expected) in [
            ("17.4", false),
            ("18.7.2", false),
            ("26.3.1", false),
            ("26.4", true),
            ("26.10", true),
            ("27.0", true),
            ("27", true),
            ("", false),
        ] {
            assert_eq!(uses_cryptex(version), expected, "{version}");
        }
    }
}
