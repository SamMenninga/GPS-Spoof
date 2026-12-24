//! Reads provisioning profiles: a property list wrapped in a CMS signature.

use std::time::{SystemTime, UNIX_EPOCH};

use plist::{Dictionary, Value};
use serde_json::json;

use crate::error::{Error, Result};

#[derive(Debug, Clone)]
pub struct Profile {
    pub uuid: String,
    pub team_id: String,
    pub team_name: String,
    /// Bundle identifier the profile is for, without the team prefix.
    pub app_id: String,
    pub app_id_name: String,
    /// Seconds since 1970.
    pub expires: u64,
    /// DER of every certificate the profile accepts.
    pub certificates: Vec<Vec<u8>>,
}

impl Profile {
    pub fn read(path: &str) -> Result<Self> {
        let bytes = std::fs::read(path).map_err(|_| {
            Error::new(
                "unsigned",
                "This copy has no provisioning profile, so there is nothing to refresh.",
            )
        })?;
        Self::parse(&bytes)
    }

    pub fn parse(bytes: &[u8]) -> Result<Self> {
        let damaged = || Error::new("profile", "The provisioning profile could not be read.");
        let start = find(bytes, b"<?xml").ok_or_else(damaged)?;
        let end = find(&bytes[start..], b"</plist>").ok_or_else(damaged)? + start + 8;
        let dict: Dictionary = plist::from_bytes(&bytes[start..end]).map_err(|_| damaged())?;

        let string = |key: &str| dict.get(key).and_then(Value::as_string).map(str::to_owned);
        let entitled = dict
            .get("Entitlements")
            .and_then(Value::as_dictionary)
            .and_then(|e| e.get("application-identifier"))
            .and_then(Value::as_string)
            .ok_or_else(damaged)?;
        let (_, app_id) = entitled.split_once('.').ok_or_else(damaged)?;
        let team_id = dict
            .get("TeamIdentifier")
            .and_then(Value::as_array)
            .and_then(|teams| teams.first())
            .and_then(Value::as_string)
            .ok_or_else(damaged)?;
        let expires = dict
            .get("ExpirationDate")
            .and_then(Value::as_date)
            .ok_or_else(damaged)?;

        Ok(Self {
            uuid: string("UUID").ok_or_else(damaged)?,
            team_id: team_id.to_owned(),
            team_name: string("TeamName").unwrap_or_default(),
            app_id: app_id.to_owned(),
            app_id_name: string("AppIDName").unwrap_or_default(),
            expires: seconds(expires.into()),
            certificates: dict
                .get("DeveloperCertificates")
                .and_then(Value::as_array)
                .map(|list| {
                    list.iter()
                        .filter_map(|c| c.as_data().map(<[u8]>::to_vec))
                        .collect()
                })
                .unwrap_or_default(),
        })
    }

    pub fn summary(&self) -> serde_json::Value {
        json!({
            "uuid": self.uuid,
            "teamId": self.team_id,
            "teamName": self.team_name,
            "appId": self.app_id,
            "expires": self.expires,
        })
    }

    pub fn is_for(&self, other: &Profile) -> bool {
        self.team_id == other.team_id && self.app_id == other.app_id
    }

    /// Whether iOS will accept `executable` under this profile. The signature
    /// embeds the signing certificate as is, so a byte search finds it.
    pub fn covers(&self, executable: &[u8]) -> bool {
        self.certificates
            .iter()
            .any(|c| !c.is_empty() && find(executable, c).is_some())
    }
}

pub fn seconds(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or_default()
}

/// Skips to each occurrence of the first byte pair, which keeps the search
/// over a binary of tens of megabytes fast enough without another dependency.
fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let last = haystack.len().checked_sub(needle.len())?;
    let first = *needle.first()?;
    let mut at = 0;
    while at <= last {
        at += haystack[at..=last].iter().position(|b| *b == first)?;
        if &haystack[at..at + needle.len()] == needle {
            return Some(at);
        }
        at += 1;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Vec<u8> {
        let body = br#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>AppIDName</key><string>Elsewhere</string>
<key>DeveloperCertificates</key><array><data>MIIBAAEC</data></array>
<key>Entitlements</key><dict>
<key>application-identifier</key><string>TEAM123456.app.elsewhere.ios.TEAM123456</string></dict>
<key>ExpirationDate</key><date>2026-12-31T00:00:00Z</date>
<key>TeamIdentifier</key><array><string>TEAM123456</string></array>
<key>TeamName</key><string>Someone</string>
<key>UUID</key><string>abc</string>
</dict></plist>"#;
        [
            b"\x30\x82\x01\x02junk".as_slice(),
            body,
            b"\x00\x01signature",
        ]
        .concat()
    }

    #[test]
    fn reads_a_signed_profile() {
        let profile = Profile::parse(&sample()).unwrap();
        assert_eq!(profile.app_id, "app.elsewhere.ios.TEAM123456");
        assert_eq!(profile.team_id, "TEAM123456");
        assert_eq!(profile.expires, 1_798_675_200);
        assert_eq!(profile.certificates.len(), 1);
    }

    #[test]
    fn rejects_damaged_profiles() {
        assert!(Profile::parse(b"").is_err());
        assert!(Profile::parse(b"<?xml no end").is_err());
        let truncated = &sample()[..400];
        assert!(Profile::parse(truncated).is_err());
    }

    #[test]
    fn matches_the_signing_certificate() {
        let profile = Profile::parse(&sample()).unwrap();
        let mut binary = vec![0x30; 5000];
        assert!(!profile.covers(&binary));
        binary.extend_from_slice(&profile.certificates[0]);
        assert!(profile.covers(&binary));
        assert!(!profile.covers(b""));
    }

    #[test]
    fn finds_only_whole_matches() {
        assert_eq!(find(b"aab", b"ab"), Some(1));
        assert_eq!(find(b"aa", b"ab"), None);
        assert_eq!(find(b"a", b"ab"), None);
        assert_eq!(find(b"abc", b""), None);
    }
}
