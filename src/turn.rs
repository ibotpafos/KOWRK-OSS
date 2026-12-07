use base64::{Engine, engine::general_purpose::STANDARD};
use hmac::{Hmac, Mac};
use serde::Serialize;
use sha1::Sha1;
use std::{env, fs, io, time::SystemTime};

const CREDENTIAL_TTL_SECONDS: u64 = 6 * 60 * 60;

pub struct Turn {
    urls: Vec<String>,
    secret: String,
}

#[derive(Serialize)]
pub struct IceServer {
    urls: Vec<String>,
    username: String,
    credential: String,
}

impl Turn {
    pub fn from_env() -> io::Result<Option<Self>> {
        let urls = env::var("TURN_URLS").unwrap_or_default();
        let secret_file = env::var_os("TURN_SECRET_FILE");
        if urls.is_empty() && secret_file.is_none() {
            return Ok(None);
        }
        let invalid = |message| io::Error::new(io::ErrorKind::InvalidInput, message);
        let urls: Vec<String> = urls.split(',').map(|url| url.trim().to_owned()).collect();
        if !urls.iter().all(|url| {
            (url.starts_with("turn:") || url.starts_with("turns:"))
                && !url.contains(char::is_whitespace)
        }) {
            return Err(invalid("TURN_URLS must contain comma-separated TURN URLs"));
        }
        let secret = fs::read_to_string(
            secret_file.ok_or_else(|| invalid("TURN_SECRET_FILE is required"))?,
        )?;
        let secret = secret.trim();
        if secret.len() < 32 {
            return Err(invalid("TURN secret must have at least 32 bytes"));
        }
        Ok(Some(Self {
            urls,
            secret: secret.to_owned(),
        }))
    }

    pub fn credentials(&self, pair: u64, peer: u64) -> IceServer {
        let expires = SystemTime::UNIX_EPOCH
            .elapsed()
            .unwrap_or_default()
            .as_secs()
            + CREDENTIAL_TTL_SECONDS;
        let username = format!("{expires}:{pair}_{peer}");
        // Coturn's shared-secret authentication uses HMAC-SHA1 over the full username.
        let mut mac = Hmac::<Sha1>::new_from_slice(self.secret.as_bytes())
            .expect("HMAC accepts any key length");
        mac.update(username.as_bytes());
        let credential = STANDARD.encode(mac.finalize().into_bytes());
        IceServer {
            urls: self.urls.clone(),
            username,
            credential,
        }
    }
}
