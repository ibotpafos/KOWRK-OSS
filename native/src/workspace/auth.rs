use std::{
    fs::{self, OpenOptions},
    io::ErrorKind,
    net::Ipv4Addr,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::PathBuf,
    sync::Mutex,
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use security_framework::os::macos::keychain::SecKeychain;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};
use url::Url;

use super::{
    client::{self, Client, SendMessage, User},
    private_storage,
};

const OUTBOX_SERVICE: &str = "ru.generaldigits.kowrk.workspace.outbox";
static KEYCHAIN_ACCESS: Mutex<()> = Mutex::new(());

fn outbox_keychain<T>(operation: impl FnOnce() -> Result<T>) -> Result<T> {
    let _access = KEYCHAIN_ACCESS
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let _no_prompt = SecKeychain::disable_user_interaction()?;
    operation()
}

#[derive(Deserialize)]
pub struct Session {
    pub token: String,
    pub user: User,
}

pub(crate) struct SessionFile {
    directory: PathBuf,
    path: PathBuf,
}

impl SessionFile {
    pub(crate) fn new(directory: PathBuf, origin: &str) -> Self {
        let name = format!("{:x}.json", Sha256::digest(origin.as_bytes()));
        Self {
            path: directory.join(name),
            directory,
        }
    }

    fn with_lock<T>(&self, operation: impl FnOnce() -> Result<T>) -> Result<T> {
        private_storage::prepare_directory(&self.directory)?;
        let lock = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(self.path.with_extension("lock"))?;
        lock.lock()?;
        match fs::remove_file(self.path.with_extension("tmp")) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        operation()
    }

    fn read(&self) -> Result<Option<String>> {
        let metadata = match fs::symlink_metadata(&self.path) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error.into()),
        };
        ensure!(
            metadata.is_file()
                && metadata.permissions().mode() & 0o077 == 0
                && metadata.len() <= 256
        );
        let token: String = serde_json::from_slice(&fs::read(&self.path)?)?;
        ensure!(token.len() == 43 && URL_SAFE_NO_PAD.decode(&token).is_ok());
        Ok(Some(token))
    }

    pub(crate) fn load(&self) -> Result<Option<String>> {
        self.with_lock(|| self.read())
    }

    pub(crate) fn save(&self, token: &str) -> Result<()> {
        self.with_lock(|| {
            private_storage::write_atomically(&self.path, &serde_json::to_vec(token)?)
        })
    }

    pub(crate) fn forget(&self, token: &str) -> Result<()> {
        self.with_lock(|| {
            // A different running copy may have signed in again.
            if self.read()?.as_deref() == Some(token) {
                fs::remove_file(&self.path)?;
            }
            Ok(())
        })
    }
}

pub(crate) async fn restore_user(client: &Client, token: &str) -> Result<User> {
    let mut delay = Duration::from_secs(1);
    loop {
        match client.get("/v1/session/current", token).await {
            Ok(user) => return Ok(user),
            Err(error) if client::unauthorized(&error) => return Err(error),
            Err(_) => {
                tokio::time::sleep(delay).await;
                delay = (delay * 2).min(Duration::from_secs(8));
            }
        }
    }
}

pub(crate) fn outbox_key(origin: &str, user_id: &str) -> String {
    format!("{origin}#{user_id}")
}

pub fn has_legacy_outbox(client: &Client) -> bool {
    outbox_keychain(|| {
        let (data, _) =
            SecKeychain::default()?.find_generic_password(OUTBOX_SERVICE, client.origin())?;
        Ok(nonempty_outbox(&data))
    })
    .unwrap_or(false)
}

fn nonempty_outbox(data: &[u8]) -> bool {
    serde_json::from_slice::<Vec<SendMessage>>(data).is_ok_and(|queue| !queue.is_empty())
}

// Never replay the old server-only key: it has no verifiable owner.
pub(crate) fn load_keychain_outbox(scope: &str) -> Option<Vec<SendMessage>> {
    outbox_keychain(|| {
        let (data, _) = SecKeychain::default()?.find_generic_password(OUTBOX_SERVICE, scope)?;
        decode_outbox(&data)
    })
    .ok()
}

fn decode_outbox(data: &[u8]) -> Result<Vec<SendMessage>> {
    serde_json::from_slice(data).context("Не удалось прочитать очередь сообщений")
}

const BROWSER_COMPLETION: &[u8] = b"HTTP/1.1 303 See Other\r\nLocation: kowrk-auth://complete\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

pub struct Login {
    pub url: Url,
    listener: TcpListener,
    state: String,
    verifier: String,
}

impl Login {
    pub fn prepare() -> Result<Self> {
        let socket = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        socket.set_nonblocking(true)?;
        let port = socket.local_addr()?.port();
        let listener = TcpListener::from_std(socket)?;
        let state = random_proof();
        let verifier = random_proof();
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
        let mut url = super::client::service_url("KOWRK_GD_URL", "https://gdmuz.com")?
            .join("/api/integrations/kowrk/authorize")?;
        url.query_pairs_mut()
            .append_pair("port", &port.to_string())
            .append_pair("state", &state)
            .append_pair("code_challenge", &challenge);
        Ok(Self {
            url,
            listener,
            state,
            verifier,
        })
    }

    pub async fn finish(self, client: Client, remember: bool) -> Result<Session> {
        let port = self.listener.local_addr()?.port();
        let (code, mut browser) = tokio::time::timeout(
            Duration::from_secs(300),
            await_code(self.listener, &self.state),
        )
        .await
        .context("Время входа истекло")??;
        // The redirect only dismisses AuthenticationServices; it never authenticates the app.
        let session = client.exchange(&code, &self.verifier, port, remember).await;
        let _ = browser.write_all(BROWSER_COMPLETION).await;
        let _ = browser.shutdown().await;
        session
    }
}

fn random_proof() -> String {
    URL_SAFE_NO_PAD.encode(
        [
            *uuid::Uuid::new_v4().as_bytes(),
            *uuid::Uuid::new_v4().as_bytes(),
        ]
        .concat(),
    )
}

async fn await_code(listener: TcpListener, state: &str) -> Result<(String, TcpStream)> {
    loop {
        let (mut socket, _) = listener.accept().await?;
        if let Ok(Ok(code)) =
            tokio::time::timeout(Duration::from_secs(2), read_code(&mut socket, state)).await
        {
            return Ok((code, socket));
        }
        let _ = socket
            .write_all(
                b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
            .await;
    }
}

async fn read_code(socket: &mut TcpStream, state: &str) -> Result<String> {
    let mut data = Vec::new();
    let mut chunk = [0; 1024];
    while data.len() < 8192 {
        let n = socket.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        data.extend_from_slice(&chunk[..n]);
        if data.windows(4).any(|v| v == b"\r\n\r\n") {
            break;
        }
    }
    let request = std::str::from_utf8(&data)?;
    let path = request
        .lines()
        .next()
        .and_then(|line| line.strip_prefix("GET "))
        .and_then(|line| line.split_once(" HTTP/").map(|p| p.0))
        .context("Неверный запрос входа")?;
    code_from_callback(path, state)
}

fn code_from_callback(path: &str, state: &str) -> Result<String> {
    ensure!(path.starts_with("/callback?"), "Неверный адрес входа");
    let url = Url::parse(&format!("http://127.0.0.1{path}"))?;
    ensure!(
        url.path() == "/callback" && url.fragment().is_none(),
        "Неверный адрес входа"
    );
    let mut code = None;
    let mut matched = false;
    for (key, value) in url.query_pairs() {
        match key.as_ref() {
            "state" if !matched && value == state => matched = true,
            "code"
                if code.is_none()
                    && value.len() == 43
                    && value
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b)) =>
            {
                code = Some(value.into_owned())
            }
            _ => bail!("Ответ не относится к текущей попытке входа"),
        }
    }
    ensure!(matched, "Ответ не относится к текущей попытке входа");
    code.context("gdmuz.com не вернул код входа")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_session_is_private_scoped_and_removed_only_for_the_matching_token() -> Result<()> {
        let directory =
            std::env::temp_dir().join(format!("kowrk-session-{}", uuid::Uuid::new_v4()));
        let file = SessionFile::new(directory.clone(), "https://example.test/");
        let result = (|| {
            let first = random_proof();
            let latest = random_proof();
            file.save(&first)?;
            assert_eq!(
                fs::metadata(&directory)?.permissions().mode() & 0o777,
                0o700
            );
            assert_eq!(
                fs::metadata(&file.path)?.permissions().mode() & 0o777,
                0o600
            );
            let reopened = SessionFile::new(directory.clone(), "https://example.test/");
            assert_eq!(reopened.load()?.as_deref(), Some(first.as_str()));
            let another_server = SessionFile::new(directory.clone(), "https://another.test/");
            assert!(another_server.load()?.is_none());
            reopened.save(&latest)?;
            file.forget(&first)?;
            assert_eq!(file.load()?.as_deref(), Some(latest.as_str()));
            file.forget(&latest)?;
            assert!(file.load()?.is_none());
            file.save(&first)?;
            fs::set_permissions(&file.path, fs::Permissions::from_mode(0o644))?;
            assert!(file.load().is_err());
            Ok(())
        })();
        fs::remove_dir_all(directory)?;
        result
    }

    #[test]
    fn outbox_key_is_scoped_to_account_and_server() {
        let alice = outbox_key("https://example.test/", "alice");
        assert_ne!(alice, outbox_key("https://example.test/", "bob"));
        assert_ne!(alice, outbox_key("https://other.test/", "alice"));
        assert_ne!(alice, "https://example.test/");
    }

    #[test]
    fn legacy_outbox_detection_without_replay() {
        assert!(!nonempty_outbox(b"[]"));
        assert!(!nonempty_outbox(b""));
        let message = SendMessage::text("team".into(), "test").unwrap();
        assert!(nonempty_outbox(&serde_json::to_vec(&[message]).unwrap()));
    }

    #[test]
    fn corrupt_outbox_is_not_treated_as_an_empty_queue() {
        assert!(decode_outbox(b"not-json").is_err());
        assert!(decode_outbox(br#"[{"client_id":"incomplete"}]"#).is_err());
        assert!(decode_outbox(b"[]").unwrap().is_empty());
    }

    #[test]
    fn outbox_keychain_disables_dialogs() {
        outbox_keychain(|| {
            assert!(!SecKeychain::user_interaction_allowed()?);
            Ok(())
        })
        .unwrap();
    }

    #[test]
    fn completed_browser_session_uses_credential_free_app_redirect() {
        let response = std::str::from_utf8(BROWSER_COMPLETION).unwrap();
        assert!(response.starts_with("HTTP/1.1 303 See Other\r\n"));
        assert!(response.contains("\r\nLocation: kowrk-auth://complete\r\n"));
        assert!(response.contains("\r\nCache-Control: no-store\r\n"));
        assert!(response.ends_with("\r\n\r\n"));
    }

    #[test]
    fn callback_requires_a_single_matching_state_and_code() {
        let code = "A".repeat(43);
        assert_eq!(
            code_from_callback(&format!("/callback?code={code}&state=s"), "s").unwrap(),
            code
        );
        for tail in [
            "state=t",
            "state=s&state=s",
            "state=s#fragment",
            "state=s&code=duplicate",
        ] {
            assert!(code_from_callback(&format!("/callback?code={code}&{tail}"), "s").is_err());
        }
    }
}
