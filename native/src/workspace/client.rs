use std::{
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use futures_util::{SinkExt, StreamExt};
use reqwest::{Response, StatusCode};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use tokio::{fs, io::AsyncWriteExt, sync::mpsc, time::Instant};
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{Message, client::IntoClientRequest, protocol::WebSocketConfig},
};
use tokio_util::io::ReaderStream;
use url::Url;

use super::auth::Session;

#[derive(Clone)]
pub struct Client {
    http: reqwest::Client,
    base: Url,
}
#[derive(Clone, Deserialize, Serialize)]
pub struct User {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub online: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_seen: Option<i64>,
}
#[derive(Clone, Deserialize, Serialize)]
pub struct Conversation {
    pub id: String,
    pub title: String,
    pub kind: String,
    pub call_active: bool,
    #[serde(default)]
    pub peer_read: i64,
    pub peer_id: Option<String>,
    #[serde(default)]
    pub unread: i64,
    #[serde(default)]
    pub updated_at: i64,
}
impl Conversation {
    pub fn is_team(&self) -> bool {
        self.kind == "team"
    }
}
#[derive(Clone, Deserialize, Serialize)]
pub struct Attachment {
    pub id: String,
    pub name: String,
    pub size: u64,
    pub kind: Kind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waveform: Option<VoiceWaveform>,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct VoiceWaveform {
    pub duration_ms: u32,
    pub samples: Vec<u8>,
}
#[derive(Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Text,
    File,
    Voice,
}
impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Self::Text => "text",
            Self::File => "file",
            Self::Voice => "voice",
        }
    }
}
#[derive(Clone, Deserialize, Serialize)]
pub struct ChatMessage {
    pub conversation_id: String,
    pub seq: i64,
    pub client_id: String,
    pub sender: User,
    pub kind: Kind,
    pub text: Option<String>,
    pub attachment: Option<Attachment>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checklist: Option<serde_json::Value>,
    pub created_at: i64,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct SendMessage {
    #[serde(rename = "type", skip_deserializing, default = "send_tag")]
    kind_tag: &'static str,
    pub conversation_id: String,
    pub client_id: String,
    pub kind: Kind,
    pub text: Option<String>,
    pub attachment_id: Option<String>,
}

fn send_tag() -> &'static str {
    "send"
}
impl SendMessage {
    pub fn text(conversation: String, text: &str) -> Result<Self> {
        ensure!(
            !text.trim().is_empty() && text.len() <= 16 * 1024,
            "Сообщение должно содержать от 1 до 16 КиБ текста"
        );
        let message = Self::new(conversation, Kind::Text, Some(text.to_owned()), None);
        ensure!(
            serde_json::to_vec(&message)?.len() <= 32 * 1024,
            "Сообщение содержит слишком много управляющих символов"
        );
        Ok(message)
    }
    pub fn new(
        conversation_id: String,
        kind: Kind,
        text: Option<String>,
        attachment_id: Option<String>,
    ) -> Self {
        Self {
            kind_tag: "send",
            conversation_id,
            client_id: uuid::Uuid::new_v4().to_string(),
            kind,
            text,
            attachment_id,
        }
    }
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Member {
    pub email: String,
    pub name: String,
    pub enabled: bool,
}

#[derive(Clone, Deserialize)]
pub struct CallTicket {
    pub url: String,
    pub token: String,
    #[serde(default)]
    pub encrypted: bool,
}
#[derive(Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum WireEvent {
    Presence {
        user_id: String,
        online: bool,
        last_seen: i64,
    },
    Read {
        conversation_id: String,
        reader_id: String,
        seq: i64,
    },
    Message {
        message: Box<ChatMessage>,
    },
    Checklist {
        message: Box<ChatMessage>,
    },
    Call {
        conversation_id: String,
        active: bool,
        incoming: bool,
    },
    #[serde(rename = "direct_call")]
    DirectCall {
        conversation_id: String,
        call_id: String,
        caller_id: String,
        caller_name: String,
        status: String,
        #[serde(default)]
        encrypted: bool,
    },
    Error {
        client_id: Option<String>,
        message: String,
    },
}
pub enum ConnectionEvent {
    Connected,
    Disconnected,
    Unauthorized,
    Server(WireEvent),
}

#[derive(Debug)]
pub struct HttpError(pub StatusCode, String);
impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.1)
    }
}
impl std::error::Error for HttpError {}

pub fn unauthorized(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<HttpError>()
        .is_some_and(|e| e.0 == StatusCode::UNAUTHORIZED)
}

pub fn service_url(name: &str, default: &str) -> Result<Url> {
    let url = Url::parse(&std::env::var(name).unwrap_or_else(|_| default.to_owned()))?;
    let loopback = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    ensure!(
        url.host().is_some()
            && (url.scheme() == "https" || loopback && url.scheme() == "http")
            && url.username().is_empty()
            && url.password().is_none(),
        "{name} требует HTTPS"
    );
    Ok(url)
}

impl Client {
    #[cfg(test)]
    pub(crate) fn for_test(base: Url) -> Self {
        Self {
            http: reqwest::Client::new(),
            base,
        }
    }

    pub fn new() -> Result<Self> {
        Ok(Self {
            http: reqwest::Client::builder()
                .connect_timeout(Duration::from_secs(5))
                .redirect(reqwest::redirect::Policy::none())
                .build()?,
            base: service_url("KOWRK_API_URL", "https://meet.gdmuz.com")?,
        })
    }
    pub fn origin(&self) -> &str {
        self.base.as_str()
    }
    fn endpoint(&self, path: &str) -> Result<Url> {
        self.base.join(path).map_err(Into::into)
    }

    pub async fn exchange(
        &self,
        code: &str,
        verifier: &str,
        port: u16,
        remember: bool,
    ) -> Result<Session> {
        decode(
            self.http
                .post(self.endpoint("/v1/session/exchange")?)
                .timeout(Duration::from_secs(12))
                .json(&serde_json::json!({ "code":code,"verifier":verifier,"port":port,"remember":remember }))
                .send()
                .await?,
        )
        .await
    }
    pub async fn sign_out(&self, token: &str) -> Result<()> {
        let response = self
            .http
            .delete(self.endpoint("/v1/session")?)
            .bearer_auth(token)
            .timeout(Duration::from_secs(8))
            .send()
            .await?;
        if response.status() != StatusCode::UNAUTHORIZED {
            checked(response).await?;
        }
        Ok(())
    }
    pub async fn get<T: DeserializeOwned>(&self, path: &str, token: &str) -> Result<T> {
        self.get_url(self.endpoint(path)?, token).await
    }

    async fn get_url<T: DeserializeOwned>(&self, url: Url, token: &str) -> Result<T> {
        decode(
            self.http
                .get(url)
                .bearer_auth(token)
                .timeout(Duration::from_secs(10))
                .send()
                .await?,
        )
        .await
    }
    pub async fn search(&self, token: &str, query: &str) -> Result<Vec<ChatMessage>> {
        let mut url = self.endpoint("/v1/search")?;
        url.query_pairs_mut()
            .append_pair("q", query)
            .append_pair("scope", "direct");
        self.get_url(url, token).await
    }
    pub async fn members(&self, token: &str) -> Result<Vec<Member>> {
        self.get("/v1/members", token).await
    }
    pub async fn member(&self, token: &str, verb: &str, email: &str) -> Result<()> {
        checked(
            self.post_response(
                "/v1/members",
                token,
                serde_json::json!({ "verb": verb, "email": email }),
            )
            .await?,
        )
        .await?;
        Ok(())
    }
    pub async fn post<T: DeserializeOwned>(
        &self,
        path: &str,
        token: &str,
        body: serde_json::Value,
    ) -> Result<T> {
        decode(self.post_response(path, token, body).await?).await
    }

    async fn post_response(
        &self,
        path: &str,
        token: &str,
        body: serde_json::Value,
    ) -> Result<Response> {
        Ok(self
            .http
            .post(self.endpoint(path)?)
            .bearer_auth(token)
            .json(&body)
            .timeout(Duration::from_secs(12))
            .send()
            .await?)
    }

    pub(crate) async fn end_direct_call(
        &self,
        path: &str,
        token: &str,
        call_id: &str,
    ) -> Result<()> {
        let body = serde_json::json!({"call_id": call_id, "action": "end"});
        tokio::time::timeout(Duration::from_secs(30), async {
            let mut delay = Duration::from_secs(1);
            loop {
                match self.post::<Option<()>>(path, token, body.clone()).await {
                    Ok(_) => return Ok(()),
                    Err(error) => {
                        if let Some(http) = error.downcast_ref::<HttpError>() {
                            if http.0 == StatusCode::NOT_FOUND {
                                return Ok(());
                            }
                            if !http.0.is_server_error()
                                && !matches!(
                                    http.0,
                                    StatusCode::REQUEST_TIMEOUT | StatusCode::TOO_MANY_REQUESTS
                                )
                            {
                                return Err(error);
                            }
                        } else if error.downcast_ref::<reqwest::Error>().is_none() {
                            return Err(error);
                        }
                    }
                }
                tokio::time::sleep(delay).await;
                delay = (delay * 2).min(Duration::from_secs(4));
            }
        })
        .await
        .context("Не удалось подтвердить завершение звонка")?
    }

    pub async fn upload(
        &self,
        conversation: &str,
        token: &str,
        path: &Path,
        kind: Kind,
        progress: Arc<AtomicU64>,
        waveform: Option<&VoiceWaveform>,
    ) -> Result<Attachment> {
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .context("Неверное имя файла")?;
        let file = fs::File::open(path).await?;
        let metadata = file.metadata().await?;
        let size = metadata.len();
        ensure!(
            metadata.is_file() && size <= 50 * 1024 * 1024,
            "Выберите файл размером до 50 МиБ"
        );
        let stream = ReaderStream::new(file).inspect(move |piece| {
            if let Ok(chunk) = piece {
                progress.fetch_add(chunk.len() as u64, Ordering::Relaxed);
            }
        });
        let part =
            reqwest::multipart::Part::stream_with_length(reqwest::Body::wrap_stream(stream), size)
                .file_name(name.to_owned());
        let data = reqwest::multipart::Form::new()
            .text("kind", kind.name())
            .part("file", part);
        let mut request = self
            .http
            .post(self.endpoint(&format!("/v1/conversations/{conversation}/attachments"))?)
            .timeout(Duration::from_secs(240))
            .bearer_auth(token)
            .multipart(data);
        if let Some(waveform) = waveform {
            request = request.header("x-kowrk-voice-waveform", serde_json::to_string(waveform)?);
        }
        decode(request.send().await?).await
    }

    pub async fn download(
        &self,
        attachment: &Attachment,
        token: &str,
        path: PathBuf,
        progress: Arc<AtomicU64>,
    ) -> Result<PathBuf> {
        let mut response = checked(
            self.http
                .get(self.endpoint(&format!("/v1/attachments/{}", attachment.id))?)
                .timeout(Duration::from_secs(240))
                .bearer_auth(token)
                .send()
                .await?,
        )
        .await?;
        let parent = path.parent().context("Место сохранения недоступно")?;
        let mut staged = Temporary(Some(
            parent.join(format!(".kowrk-{}.part", uuid::Uuid::new_v4())),
        ));
        let temp = staged.0.as_ref().unwrap();
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(temp)
            .await?;
        let mut bytes = 0;
        while let Some(chunk) = response.chunk().await? {
            bytes += chunk.len() as u64;
            ensure!(bytes <= attachment.size, "Неверный размер вложения");
            file.write_all(&chunk).await?;
            progress.store(bytes, Ordering::Relaxed);
        }
        ensure!(bytes == attachment.size, "Не удалось загрузить весь файл");
        file.sync_all().await?;
        drop(file);
        fs::rename(temp, &path).await?;
        staged.0 = None;
        Ok(path)
    }

    pub async fn events(
        self,
        token: String,
        mut outbound: mpsc::UnboundedReceiver<SendMessage>,
        inbound: mpsc::UnboundedSender<ConnectionEvent>,
    ) {
        let send_event = |event| inbound.send(event).is_ok();
        const FIRST_RETRY: Duration = Duration::from_millis(300);
        let mut delay = FIRST_RETRY;
        loop {
            let attempt = async {
                let mut endpoint = self.endpoint("/v1/events")?;
                let scheme = if endpoint.scheme() == "https" {
                    "wss"
                } else {
                    "ws"
                };
                endpoint
                    .set_scheme(scheme)
                    .map_err(|_| anyhow::anyhow!("Неверный адрес WebSocket"))?;
                let mut request = endpoint.as_str().into_client_request()?;
                let mut bearer: tokio_tungstenite::tungstenite::http::HeaderValue =
                    format!("Bearer {token}").parse()?;
                bearer.set_sensitive(true);
                request.headers_mut().insert("Authorization", bearer);
                let config = WebSocketConfig::default()
                    .max_message_size(Some(128 * 1024))
                    .max_frame_size(Some(128 * 1024));
                let ws = tokio::time::timeout(
                    Duration::from_secs(8),
                    connect_async_with_config(request, Some(config), true),
                )
                .await??
                .0;
                Ok::<_, anyhow::Error>(ws)
            }
            .await;
            if let Ok(mut socket) = attempt {
                // Core replays unacknowledged messages after Connected.
                while outbound.try_recv().is_ok() {}
                if !send_event(ConnectionEvent::Connected) {
                    return;
                }
                let connected_at = Instant::now();
                let mut next_send = connected_at;
                let mut receive_by = connected_at + Duration::from_secs(60);
                loop {
                    tokio::select! {
                        _ = tokio::time::sleep_until(receive_by) => break,
                        packet = socket.next() => {
                            receive_by = Instant::now() + Duration::from_secs(60);
                            match packet {
                                Some(Ok(Message::Text(value))) => {
                                    if let Ok(event) = serde_json::from_str(&value)
                                        && !send_event(ConnectionEvent::Server(event)) { return; }
                                }
                                Some(Ok(Message::Ping(_))) if socket.flush().await.is_err() => break,
                                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                                _ => {}
                            }
                        },
                        cmd = async {
                            tokio::time::sleep_until(next_send).await;
                            outbound.recv().await
                        } => {
                            let Some(cmd) = cmd else { return; };
                            let Ok(json) = serde_json::to_string(&cmd) else { continue; };
                            if !tokio::time::timeout(Duration::from_secs(8), socket.send(Message::Text(json.into())))
                                .await.is_ok_and(|sent| sent.is_ok()) { break; }
                            // The server accepts at most 30 messages per 10 seconds.
                            next_send = Instant::now() + Duration::from_millis(350);
                        }
                    }
                }
                // Retry a dropped healthy connection immediately. Short-lived
                // connections and failed handshakes keep the backoff.
                delay = if connected_at.elapsed() >= FIRST_RETRY {
                    Duration::ZERO
                } else {
                    FIRST_RETRY
                };
            } else if let Err(error) = attempt
                && error
                    .downcast_ref::<tokio_tungstenite::tungstenite::Error>()
                    .is_some_and(|err| {
                        matches!(err,tokio_tungstenite::tungstenite::Error::Http(response)
                        if response.status().as_u16() == 401)
                    })
            {
                send_event(ConnectionEvent::Unauthorized);
                return;
            }
            if !send_event(ConnectionEvent::Disconnected) {
                return;
            }
            if !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            delay = (delay * 2).clamp(FIRST_RETRY, Duration::from_secs(8));
        }
    }
}

struct Temporary(Option<PathBuf>);
impl Drop for Temporary {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            let _ = std::fs::remove_file(path);
        }
    }
}

async fn checked(response: Response) -> Result<Response> {
    let status = response.status();
    if status.is_success() {
        return Ok(response);
    }
    let message = response
        .json::<serde_json::Value>()
        .await
        .ok()
        .and_then(|v| v["message"].as_str().map(str::to_owned))
        .filter(|v| v.len() <= 300)
        .unwrap_or_else(|| format!("Сервер вернул {status}"));
    Err(HttpError(status, message).into())
}
async fn decode<T: DeserializeOwned>(response: Response) -> Result<T> {
    Ok(checked(response).await?.json().await?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        net::TcpListener,
        time::{sleep, timeout},
    };
    use tokio_tungstenite::accept_async;

    #[tokio::test]
    async fn queued_messages_stay_under_the_server_limit() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let client = Client {
            http: reqwest::Client::new(),
            base: Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap(),
        };
        let (outbound, commands) = mpsc::unbounded_channel();
        let (inbound, mut events) = mpsc::unbounded_channel();
        let task = tokio::spawn(client.events("test".into(), commands, inbound));
        let mut socket = accept_async(listener.accept().await.unwrap().0)
            .await
            .unwrap();
        assert!(matches!(
            events.recv().await,
            Some(ConnectionEvent::Connected)
        ));
        for i in 0..35 {
            outbound
                .send(SendMessage::text("team".into(), &i.to_string()).unwrap())
                .unwrap();
        }
        let mut first = None;
        for i in 0..35 {
            let packet = timeout(Duration::from_secs(2), socket.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            let command: SendMessage = serde_json::from_str(packet.to_text().unwrap()).unwrap();
            assert_eq!(command.text, Some(i.to_string()));
            let start = *first.get_or_insert_with(Instant::now);
            if i == 30 {
                assert!(start.elapsed() >= Duration::from_secs(10));
            }
        }
        task.abort();
    }

    #[tokio::test]
    async fn established_socket_reconnects_without_initial_backoff() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let base = Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
        let client = Client {
            http: reqwest::Client::new(),
            base,
        };
        let (outbound, commands) = mpsc::unbounded_channel();
        let (inbound, mut events) = mpsc::unbounded_channel();
        let task = tokio::spawn(client.events("test".into(), commands, inbound));

        let (stream, _) = timeout(Duration::from_secs(2), listener.accept())
            .await
            .unwrap()
            .unwrap();
        let mut socket = accept_async(stream).await.unwrap();
        assert!(matches!(
            events.recv().await,
            Some(ConnectionEvent::Connected)
        ));
        sleep(Duration::from_millis(350)).await;
        let start = Instant::now();
        socket.close(None).await.unwrap();
        assert!(matches!(
            events.recv().await,
            Some(ConnectionEvent::Disconnected)
        ));
        outbound
            .send(SendMessage::text("team".into(), "stale").unwrap())
            .unwrap();
        let (stream, _) = timeout(Duration::from_millis(250), listener.accept())
            .await
            .unwrap()
            .unwrap();
        let mut next = accept_async(stream).await.unwrap();
        assert!(matches!(
            events.recv().await,
            Some(ConnectionEvent::Connected)
        ));
        outbound
            .send(SendMessage::text("team".into(), "replayed").unwrap())
            .unwrap();
        let packet = timeout(Duration::from_secs(2), next.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let command: SendMessage = serde_json::from_str(packet.to_text().unwrap()).unwrap();
        assert_eq!(command.text.as_deref(), Some("replayed"));
        eprintln!("WebSocket recovered in {:.2?}", start.elapsed());
        task.abort();
    }
}
