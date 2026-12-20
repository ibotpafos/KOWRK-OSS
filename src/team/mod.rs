mod checklists;
mod db;
mod diagnostics;
mod direct_calls;
mod files;
mod handoff;
mod livekit;
mod mobile;

use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex as SyncMutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use axum::{
    Json, Router,
    extract::{
        DefaultBodyLimit, FromRequestParts, Path, Query, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::{StatusCode, header, request::Parts},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::{Mutex, Notify, Semaphore, broadcast, watch};
use uuid::Uuid;

use self::{
    db::{Db, Members},
    livekit::LiveKit,
};
type ApiResult<T> = Result<T, ApiError>;

#[derive(Debug)]
pub struct ApiError(StatusCode, &'static str);

impl ApiError {
    fn bad(message: &'static str) -> Self {
        Self(StatusCode::BAD_REQUEST, message)
    }
    fn unauthorized() -> Self {
        Self(StatusCode::UNAUTHORIZED, "Войдите через gdmuz.com")
    }
    fn forbidden() -> Self {
        Self(StatusCode::FORBIDDEN, "Доступ только по приглашению")
    }
    fn missing() -> Self {
        Self(StatusCode::NOT_FOUND, "Не найдено")
    }
    fn unavailable() -> Self {
        Self(
            StatusCode::SERVICE_UNAVAILABLE,
            "Сервис временно недоступен",
        )
    }
    fn internal(error: impl std::fmt::Display) -> Self {
        eprintln!("KOWRK workspace storage error: {error}");
        Self(StatusCode::INTERNAL_SERVER_ERROR, "Ошибка рабочей площадки")
    }
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.1)
    }
}
impl std::error::Error for ApiError {}
impl From<rusqlite::Error> for ApiError {
    fn from(error: rusqlite::Error) -> Self {
        Self::internal(error)
    }
}
impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(serde_json::json!({"message":self.1}))).into_response()
    }
}

#[derive(Clone)]
struct Team {
    db: Db,
    files: PathBuf,
    identity: Option<Identity>,
    web_origin: String,
    auth_slots: Arc<Semaphore>,
    uploads: Arc<SyncMutex<HashMap<String, usize>>>,
    upload_space: Arc<SyncMutex<u64>>,
    http: reqwest::Client,
    events: broadcast::Sender<Notice>,
    drained: watch::Receiver<bool>,
    livekit: Option<LiveKit>,
    owner: Option<String>,
    calls: Arc<Mutex<()>>,
    call_refresh: Arc<Notify>,
    online: Arc<SyncMutex<HashMap<String, usize>>>,
}

#[derive(Clone)]
struct Identity {
    endpoint: reqwest::Url,
    secret: Arc<str>,
}

#[derive(Clone, Serialize, Deserialize)]
struct User {
    id: String,
    name: String,
}

#[derive(Clone, Serialize)]
struct Member {
    email: String,
    name: String,
    enabled: bool,
}

#[derive(Deserialize)]
struct MemberRequest {
    verb: String,
    email: String,
}

#[derive(Serialize)]
struct DirectoryUser {
    #[serde(flatten)]
    user: User,
    online: bool,
    last_seen: Option<i64>,
}

#[derive(Serialize)]
struct Conversation {
    id: String,
    title: String,
    kind: &'static str,
    call_active: bool,
    peer_read: i64,
    peer_id: Option<String>,
    unread: i64,
    updated_at: i64,
}

#[derive(Clone, Copy, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum FileKind {
    File,
    Voice,
}
impl FileKind {
    fn parse(value: &str) -> Self {
        if value == "voice" {
            Self::Voice
        } else {
            Self::File
        }
    }
    fn as_str(self) -> &'static str {
        if self == Self::Voice { "voice" } else { "file" }
    }
}

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum MessageKind {
    Text,
    File,
    Voice,
}
impl MessageKind {
    fn parse(value: &str) -> Self {
        match value {
            "voice" => Self::Voice,
            "file" => Self::File,
            _ => Self::Text,
        }
    }
    fn as_str(self) -> &'static str {
        match self {
            Self::Text => "text",
            Self::File => "file",
            Self::Voice => "voice",
        }
    }
}

#[derive(Clone, Serialize)]
struct Attachment {
    id: String,
    name: String,
    size: i64,
    kind: FileKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    waveform: Option<VoiceWaveform>,
}

#[derive(Clone, Deserialize, Serialize)]
struct VoiceWaveform {
    duration_ms: u32,
    samples: Vec<u8>,
}

#[derive(Clone, Serialize)]
struct StoredMessage {
    conversation_id: String,
    seq: i64,
    client_id: String,
    sender: User,
    kind: MessageKind,
    text: Option<String>,
    attachment: Option<Attachment>,
    #[serde(skip_serializing_if = "Option::is_none")]
    checklist: Option<checklists::Checklist>,
    created_at: i64,
}

#[derive(Deserialize)]
struct Post {
    conversation_id: String,
    client_id: String,
    kind: MessageKind,
    text: Option<String>,
    attachment_id: Option<String>,
    #[serde(skip)]
    checklist: Option<checklists::Checklist>,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum Command {
    Send(Post),
}

#[derive(Clone, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum Event {
    Message {
        message: StoredMessage,
    },
    Checklist {
        message: StoredMessage,
    },
    Read {
        conversation_id: String,
        reader_id: String,
        seq: i64,
    },
    Presence {
        user_id: String,
        online: bool,
        last_seen: i64,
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
        status: &'static str,
        #[serde(skip_serializing_if = "is_false")]
        encrypted: bool,
    },
    Error {
        client_id: Option<String>,
        message: &'static str,
    },
}

#[derive(Clone)]
struct Notice {
    event: Event,
    members: Members,
    initiator: Option<String>,
}

fn is_false(value: &bool) -> bool {
    !value
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

fn email(value: &str) -> ApiResult<String> {
    let mail = value.trim().to_ascii_lowercase();
    if mail.len() <= 254
        && !mail.chars().any(char::is_whitespace)
        && mail
            .split_once('@')
            .is_some_and(|(a, b)| !a.is_empty() && !b.is_empty() && !b.contains('@'))
    {
        Ok(mail)
    } else {
        Err(ApiError::bad("Неверный email"))
    }
}

fn secret(name: &str) -> anyhow::Result<Option<String>> {
    match std::env::var_os(format!("{name}_FILE")) {
        Some(file) => Ok(Some(std::fs::read_to_string(file)?.trim_end().to_owned())),
        None => Ok(std::env::var(name).ok()),
    }
}

fn data_dir() -> Option<PathBuf> {
    std::env::var_os("KOWRK_DATA_DIR").map(Into::into)
}

impl Team {
    fn from_env(dir: PathBuf, drained: watch::Receiver<bool>) -> anyhow::Result<Self> {
        let (events, _) = broadcast::channel(256);
        let identity = secret("KOWRK_IDENTITY_SECRET")?
            .map(|secret| -> anyhow::Result<_> {
                anyhow::ensure!(
                    secret.len() >= 32,
                    "KOWRK_IDENTITY_SECRET needs at least 32 bytes"
                );
                let url = reqwest::Url::parse(
                    &std::env::var("KOWRK_GD_URL").unwrap_or_else(|_| "https://gdmuz.com".into()),
                )?;
                let local = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"));
                anyhow::ensure!(
                    url.scheme() == "https" || local && url.scheme() == "http",
                    "KOWRK_GD_URL requires HTTPS"
                );
                anyhow::ensure!(
                    url.host().is_some() && url.username().is_empty() && url.password().is_none(),
                    "Invalid KOWRK_GD_URL"
                );
                Ok(Identity {
                    endpoint: url.join("/api/integrations/kowrk/exchange")?,
                    secret: secret.into(),
                })
            })
            .transpose()?;
        Ok(Self {
            db: Db::open(&dir)?,
            files: dir.join("attachments"),
            identity,
            web_origin: mobile::origin()?,
            auth_slots: Arc::new(Semaphore::new(16)),
            uploads: Arc::new(SyncMutex::new(HashMap::new())),
            upload_space: Default::default(),
            http: reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .timeout(Duration::from_secs(7))
                .build()?,
            events,
            drained,
            livekit: LiveKit::from_env()?,
            owner: std::env::var("KOWRK_OWNER_EMAIL")
                .ok()
                .map(|mail| mail.trim().to_lowercase()),
            calls: Arc::new(Mutex::new(())),
            call_refresh: Default::default(),
            online: Default::default(),
        })
    }

    fn broadcast(&self, event: Event, members: Members, initiator: Option<String>) {
        let _ = self.events.send(Notice {
            event,
            members,
            initiator,
        });
    }

    fn socket_presence(&self, user_id: &str, joined: bool, last_seen: i64) {
        let mut online = self.online.lock().unwrap();
        let count = online.entry(user_id.to_owned()).or_default();
        if joined {
            *count += 1;
            if *count != 1 {
                return;
            }
        } else {
            *count = count.saturating_sub(1);
            if *count != 0 {
                return;
            }
            online.remove(user_id);
        }
        self.broadcast(
            Event::Presence {
                user_id: user_id.into(),
                online: joined,
                last_seen,
            },
            None,
            None,
        );
    }

    async fn note_seen(&self, user_id: &str, last_seen: i64) -> i64 {
        let sub = user_id.to_owned();
        self.db
            .run(move |conn| {
                Ok(conn.query_row(
                    "INSERT INTO member_presence(sub,last_seen) VALUES (?1,?2)
                 ON CONFLICT(sub) DO UPDATE SET last_seen=MAX(last_seen,excluded.last_seen)
                 RETURNING last_seen",
                    params![sub, last_seen],
                    |row| row.get(0),
                )?)
            })
            .await
            .unwrap_or(last_seen)
    }
}

pub fn routes(drained: watch::Receiver<bool>) -> anyhow::Result<Router> {
    let Some(dir) = data_dir() else {
        return Ok(Router::new());
    };
    let team = Team::from_env(dir, drained)?;
    let file_store = team.clone();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(3600));
        loop {
            tick.tick().await;
            let _ = files::prune(&file_store).await;
            let _ = diagnostics::prune(&file_store).await;
        }
    });
    if team.livekit.is_some() {
        let expiry = team.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_secs(2));
            loop {
                tick.tick().await;
                if !*expiry.drained.borrow() {
                    let _ = direct_calls::expire(&expiry).await;
                }
            }
        });
        let active = team.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_secs(4));
            let mut lone_since = HashMap::new();
            let mut idle = false;
            loop {
                tokio::select! {
                    _ = tick.tick() => {}
                    _ = active.call_refresh.notified(), if idle => {
                        idle = false;
                        // The room becomes eligible for the first check after its join grace.
                        tick.reset_after(Duration::from_secs(5));
                        continue;
                    }
                }
                if *active.drained.borrow() {
                    continue;
                }
                let rooms = load_refresh_rooms(&active, None).await.unwrap_or_default();
                idle = !matches!(
                    refresh_rooms(&active, rooms, Some(&mut lone_since)).await,
                    Ok(true)
                );
                if idle {
                    tick.reset_after(Duration::from_secs(30));
                }
            }
        });
        let retirement = team.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_secs(4));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                tick.tick().await;
                if !*retirement.drained.borrow() {
                    let _ = refresh_retired_rooms(&retirement).await;
                }
            }
        });
    }
    Ok(Router::new()
        .route("/mobile", get(mobile::page))
        .route("/mobile.js", get(mobile::script))
        .route("/mobile/login", get(mobile::login))
        .route("/mobile/auth", get(mobile::callback))
        .route("/v1/session/current", get(mobile::current))
        .route("/v1/session/exchange", post(exchange))
        .route("/v1/session", delete(logout))
        .route("/v1/users", get(users))
        .route("/v1/members", get(members).post(member))
        .route(
            "/v1/diagnostics",
            get(diagnostics::inbox)
                .post(diagnostics::submit)
                .layer(DefaultBodyLimit::max(8192)),
        )
        .route("/v1/search", get(search))
        .route("/v1/conversations", get(conversations))
        .route("/v1/conversations/direct", post(open_direct))
        .route("/v1/conversations/{id}/messages", get(history))
        .route(
            "/v1/conversations/{id}/checklists",
            post(checklists::create).layer(DefaultBodyLimit::max(16 * 1024)),
        )
        .route(
            "/v1/conversations/{id}/checklists/{seq}",
            get(checklists::state)
                .post(checklists::toggle)
                .layer(DefaultBodyLimit::max(1024)),
        )
        .route("/v1/conversations/{id}/read", post(mark_read))
        .route("/v1/conversations/{id}/call", post(call))
        .route("/v1/conversations/{id}/handoff", post(handoff::start))
        .route("/v1/call-handoff", post(handoff::redeem))
        .route("/v1/call-handoff/return", post(handoff::return_to_mac))
        .route("/call-handoff", get(handoff::page))
        .route("/call-handoff/return/{id}", get(handoff::return_page))
        .route("/call-handoff.js", get(handoff::script))
        .route("/call-handoff-worker.js", get(handoff::worker))
        .route("/v1/conversations/{id}/ring", post(direct_calls::action))
        .route(
            "/v1/conversations/{id}/attachments",
            post(files::upload).layer(DefaultBodyLimit::max(files::MAX_FILE as usize + 64 * 1024)),
        )
        .route("/v1/attachments/{id}", get(files::download))
        .route("/v1/events", get(events))
        .with_state(team))
}

pub async fn member_command(verb: &str, mail: &str) -> anyhow::Result<()> {
    let dir = data_dir().ok_or_else(|| anyhow::anyhow!("KOWRK_DATA_DIR is not set"))?;
    let (verb, mail) = (verb.to_owned(), mail.to_owned());
    let db = Db::open(&dir)?;
    let retired = db
        .run(move |conn| db::member_command(conn, &verb, &mail))
        .await?;
    retire_rooms(LiveKit::from_env()?.as_ref(), retired).await
}

async fn apply_member(team: &Team, verb: &str, mail: &str) -> ApiResult<()> {
    let retired = team
        .db
        .run({
            let (verb, mail) = (verb.to_owned(), mail.to_owned());
            move |conn| db::member_command(conn, &verb, &mail)
        })
        .await?;
    retire_rooms(team.livekit.as_ref(), retired)
        .await
        .map_err(|_| {
            ApiError(
                StatusCode::SERVICE_UNAVAILABLE,
                "Доступ закрыт. Ожидает завершения комнат LiveKit",
            )
        })
}

async fn retire_rooms(livekit: Option<&LiveKit>, retired: Vec<String>) -> anyhow::Result<()> {
    let Some(livekit) = livekit else {
        return Ok(());
    };
    let mut failures = 0;
    for room in retired {
        if livekit.delete(&room).await.is_err() {
            failures += 1;
        }
    }
    anyhow::ensure!(
        failures == 0,
        "Доступ закрыт. Ожидает завершения комнат LiveKit: {failures}; сервер повторит запрос"
    );
    Ok(())
}

#[derive(Clone)]
struct Auth {
    user: User,
    hash: [u8; 32],
    web: bool,
}

impl FromRequestParts<Team> for Auth {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, team: &Team) -> ApiResult<Self> {
        let web = !parts.headers.contains_key(header::AUTHORIZATION);
        let token = if web {
            mobile::session_token(parts, &team.web_origin)?
        } else {
            parts
                .headers
                .get(header::AUTHORIZATION)
                .and_then(|h| h.to_str().ok())
                .and_then(|h| h.strip_prefix("Bearer "))
                .ok_or_else(ApiError::unauthorized)?
        };
        if !proof(token, 43, 43) {
            return Err(ApiError::unauthorized());
        }
        let hash = Sha256::digest(token.as_bytes()).into();
        let user = lookup(&team.db, hash).await?;
        Ok(Self { user, hash, web })
    }
}

async fn lookup(db: &Db, hash: [u8; 32]) -> ApiResult<User> {
    db.read(move |conn| db::user_for_token(conn, &hash)).await
}

fn proof(s: &str, min: usize, max: usize) -> bool {
    (min..=max).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
}

fn pkce_verifier(value: &str) -> bool {
    (43..=128).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._~".contains(&b))
}
#[derive(Deserialize, Serialize)]
struct Exchange {
    code: String,
    verifier: String,
    port: u16,
    #[serde(default, skip_serializing)]
    remember: bool,
}
#[derive(Deserialize)]
struct Claims {
    sub: String,
    name: Option<String>,
    email: String,
}
#[derive(Serialize)]
struct Session {
    token: String,
    user: User,
}

async fn exchange(
    State(team): State<Team>,
    Json(body): Json<Exchange>,
) -> ApiResult<impl IntoResponse> {
    if !proof(&body.code, 43, 43) || !pkce_verifier(&body.verifier) || body.port < 1024 {
        return Err(ApiError::bad("Неверная попытка входа"));
    }
    let lifetime = if body.remember {
        db::SessionLifetime::UntilRevoked
    } else {
        db::SessionLifetime::Temporary
    };
    let session = broker_exchange(&team, body, lifetime).await?;
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(session)))
}

async fn broker_exchange(
    team: &Team,
    body: impl Serialize,
    lifetime: db::SessionLifetime,
) -> ApiResult<Session> {
    let id = team.identity.as_ref().ok_or_else(ApiError::unavailable)?;
    let _permit = team
        .auth_slots
        .try_acquire()
        .map_err(|_| ApiError(StatusCode::TOO_MANY_REQUESTS, "Повторите вход чуть позже"))?;
    let response = team
        .http
        .post(id.endpoint.clone())
        .bearer_auth(&id.secret)
        .json(&body)
        .send()
        .await
        .map_err(|_| ApiError::unavailable())?;
    if !response.status().is_success() {
        return Err(match response.status().as_u16() {
            400..=499 => ApiError::unauthorized(),
            _ => ApiError::unavailable(),
        });
    }
    let Claims {
        sub,
        name,
        email: mail,
    } = response.json().await.map_err(|_| ApiError::unavailable())?;
    let mail = email(&mail)?;
    if sub.is_empty() || sub.len() > 128 || name.as_ref().is_some_and(|name| name.len() > 512) {
        return Err(ApiError::unavailable());
    }
    let name = name
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| mail.clone());
    let user = User { id: sub, name };
    let token = random_proof();
    let hash = Sha256::digest(token.as_bytes());
    let subject = user.clone();
    team.db
        .run(move |conn| {
            db::attach_session(conn, &subject.id, &subject.name, &mail, &hash, lifetime)
        })
        .await?;
    Ok(Session { token, user })
}

fn random_proof() -> String {
    URL_SAFE_NO_PAD.encode([*Uuid::new_v4().as_bytes(), *Uuid::new_v4().as_bytes()].concat())
}

async fn logout(State(team): State<Team>, auth: Auth) -> ApiResult<Response> {
    team.db
        .run(move |conn| {
            conn.execute(
                "DELETE FROM sessions WHERE token=?1",
                [auth.hash.as_slice()],
            )?;
            Ok(())
        })
        .await?;
    let mut response = StatusCode::NO_CONTENT.into_response();
    if auth.web {
        response
            .headers_mut()
            .insert(header::SET_COOKIE, mobile::CLEAR_SESSION.parse().unwrap());
    }
    Ok(response)
}

async fn users(State(team): State<Team>, _: Auth) -> ApiResult<Json<Vec<DirectoryUser>>> {
    let mut people = team
        .db
        .read(move |conn| {
            Ok(conn.prepare_cached(
        "SELECT m.sub,m.name,p.last_seen FROM members m LEFT JOIN member_presence p ON p.sub=m.sub
         WHERE m.enabled=1 AND m.sub IS NOT NULL ORDER BY m.name,m.sub"
    )?.query_map([], |r| Ok(DirectoryUser {
        user: User { id: r.get(0)?, name: r.get(1)? },
        last_seen: r.get(2)?,
        online: false,
    }))?.collect::<rusqlite::Result<Vec<_>>>()?)
        })
        .await?;
    let online = team.online.lock().unwrap();
    for person in &mut people {
        person.online = online.contains_key(&person.user.id);
    }
    Ok(Json(people))
}

async fn require_owner(team: &Team, auth: &Auth) -> ApiResult<()> {
    let owner = team.owner.as_deref().ok_or_else(ApiError::forbidden)?;
    let sub = auth.user.id.clone();
    let mail = team.db.run(move |conn| db::email_for(conn, &sub)).await?;
    if mail.as_deref() != Some(owner) {
        return Err(ApiError::forbidden());
    }
    Ok(())
}

async fn members(State(team): State<Team>, auth: Auth) -> ApiResult<Json<Vec<Member>>> {
    require_owner(&team, &auth).await?;
    team.db.run(|conn| db::members(conn)).await.map(Json)
}

async fn member(
    State(team): State<Team>,
    auth: Auth,
    Json(body): Json<MemberRequest>,
) -> ApiResult<StatusCode> {
    require_owner(&team, &auth).await?;
    apply_member(&team, &body.verb, &body.email).await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn conversations(State(team): State<Team>, auth: Auth) -> ApiResult<Json<Vec<Conversation>>> {
    team.db
        .read(move |conn| db::listing(conn, &auth.user.id))
        .await
        .map(Json)
}

#[derive(Deserialize)]
struct Direct {
    user_id: String,
}

async fn open_direct(
    State(team): State<Team>,
    auth: Auth,
    Json(body): Json<Direct>,
) -> ApiResult<Json<Conversation>> {
    team.db
        .run(move |conn| db::direct(conn, &auth.user.id, &body.user_id))
        .await
        .map(Json)
}

#[derive(Deserialize)]
struct Page {
    before: Option<i64>,
    after: Option<i64>,
}

#[derive(Deserialize)]
struct Search {
    q: String,
    #[serde(default)]
    scope: SearchScope,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "snake_case")]
enum SearchScope {
    #[default]
    All,
    Direct,
}

async fn search(
    State(team): State<Team>,
    auth: Auth,
    Query(body): Query<Search>,
) -> ApiResult<Json<Vec<StoredMessage>>> {
    team.db
        .search(
            auth.user.id,
            body.q,
            matches!(body.scope, SearchScope::Direct),
        )
        .await
        .map(Json)
}

async fn history(
    State(team): State<Team>,
    auth: Auth,
    Path(id): Path<String>,
    Query(page): Query<Page>,
) -> ApiResult<Json<Vec<StoredMessage>>> {
    team.db
        .read(move |conn| db::history(conn, &auth.user.id, &id, page.before, page.after))
        .await
        .map(Json)
}

#[derive(Deserialize)]
struct ReadCursor {
    seq: i64,
}

async fn mark_read(
    State(team): State<Team>,
    auth: Auth,
    Path(id): Path<String>,
    Json(body): Json<ReadCursor>,
) -> ApiResult<Json<i64>> {
    let hash = auth.hash;
    let (reader_id, members, changed) = team
        .db
        .run({
            let id = id.clone();
            move |conn| {
                let reader = db::user_for_token(conn, &hash)?.id;
                let (members, changed) = db::mark_read(conn, &id, &reader, body.seq)?;
                Ok((reader, members, changed))
            }
        })
        .await?;
    if changed {
        team.broadcast(
            Event::Read {
                conversation_id: id,
                reader_id,
                seq: body.seq,
            },
            members,
            None,
        );
    }
    Ok(Json(body.seq))
}

async fn events(State(team): State<Team>, auth: Auth, ws: WebSocketUpgrade) -> Response {
    if *team.drained.borrow() {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    }
    let rx = team.events.subscribe();
    ws.max_message_size(32 * 1024)
        .max_frame_size(32 * 1024)
        .on_upgrade(move |socket| socket_loop(socket, team, auth, rx))
}

async fn send_event(socket: &mut WebSocket, event: Event) -> bool {
    let Ok(text) = serde_json::to_string(&event) else {
        return false;
    };
    tokio::time::timeout(
        Duration::from_secs(3),
        socket.send(Message::Text(text.into())),
    )
    .await
    .is_ok_and(|result| result.is_ok())
}

async fn socket_loop(
    mut socket: WebSocket,
    team: Team,
    auth: Auth,
    mut rx: broadcast::Receiver<Notice>,
) {
    let mut drained = team.drained.clone();
    let joined = team.note_seen(&auth.user.id, now()).await;
    team.socket_presence(&auth.user.id, true, joined);
    if let Some(event) = direct_calls::incoming(&team, &auth.user.id).await
        && (lookup(&team.db, auth.hash).await.is_err() || !send_event(&mut socket, event).await)
    {
        team.socket_presence(&auth.user.id, false, joined);
        return;
    }
    let mut last_pong = Instant::now();
    let mut last_seen = Instant::now();
    let mut keepalive = tokio::time::interval(Duration::from_secs(4));
    let mut ping = 0;
    let mut sent = 0;
    let mut window = Instant::now();
    loop {
        tokio::select! {
            _ = async { drop(drained.wait_for(|paused| *paused).await) } => {
                let _ = tokio::time::timeout(Duration::from_secs(1), socket.send(Message::Close(None))).await;
                break;
            }
            _ = keepalive.tick() => {
                if lookup(&team.db,auth.hash).await.is_err() { break; }
                ping += 1;
                if ping % 5 == 0
                    && (last_pong.elapsed() >= Duration::from_secs(40)
                        || !tokio::time::timeout(Duration::from_secs(3), socket.send(Message::Ping(Default::default())))
                            .await.is_ok_and(|result| result.is_ok()))
                {
                    break;
                }
            }
            message = socket.recv() => {
                match message {
                    Some(Ok(Message::Text(_))) if auth.web => break,
                    Some(Ok(Message::Text(text))) => {
                        if window.elapsed() >= Duration::from_secs(10) {
                            window = Instant::now();
                            sent = 0;
                        }
                        sent += 1;
                        if sent > 30 {
                            let event = Event::Error {
                                client_id: None,
                                message: "Слишком много сообщений",
                            };
                            if !send_event(&mut socket, event).await { break; }
                            break;
                        }
                        let event = match serde_json::from_str::<Command>(&text) {
                            Ok(Command::Send(body)) if Uuid::parse_str(&body.client_id).is_ok() => {
                                let client_id = Some(body.client_id.clone());
                                let hash = auth.hash;
                                match team.db.run(move |conn| {
                                    let user = db::user_for_token(conn, &hash)?;
                                    db::add_message(conn, &user, body)
                                }).await {
                                    Ok((message, members, true)) => {
                                        team.broadcast(Event::Message {message},members,None);
                                        continue;
                                    }
                                    Ok((message,_,false)) => Event::Message {message},
                                    Err(err) => Event::Error {client_id,message:err.1},
                                }
                            }
                            _ => Event::Error {client_id:None,message:"Неверное сообщение"},
                        };
                        if !send_event(&mut socket,event).await { break; }
                    }
                    Some(Ok(Message::Pong(_))) => {
                        last_pong = Instant::now();
                        if last_seen.elapsed() >= Duration::from_secs(60) {
                            last_seen = Instant::now();
                            team.note_seen(&auth.user.id, now()).await;
                        }
                    }
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                    _ => {}
                }
            }
            notice = rx.recv() => {
                let Ok(Notice {mut event,members,initiator}) = notice else { break; };
                if members.is_some_and(|(a,b)| a != auth.user.id && b != auth.user.id) { continue; }
                if auth.web && !matches!(&event, Event::DirectCall { .. }) { continue; }
                if matches!(&event, Event::Presence {user_id, ..} if *user_id == auth.user.id) { continue; }
                if let Event::Call {incoming,..} = &mut event {
                    *incoming &= initiator.as_deref() != Some(auth.user.id.as_str());
                }
                if lookup(&team.db, auth.hash).await.is_err() { break; }
                if !send_event(&mut socket,event).await { break; }
            }
        }
    }
    let left = now().saturating_sub(last_pong.elapsed().as_secs() as i64);
    let last_seen = if last_pong.elapsed() >= Duration::from_secs(40) {
        left
    } else {
        now()
    };
    let last_seen = team.note_seen(&auth.user.id, last_seen).await;
    team.socket_presence(&auth.user.id, false, last_seen);
}

#[derive(Deserialize)]
struct CallRequest {
    start: bool,
}

async fn call(
    State(team): State<Team>,
    auth: Auth,
    Path(id): Path<String>,
    Json(body): Json<CallRequest>,
) -> ApiResult<Json<livekit::Join>> {
    room_ticket(&team, auth, id, body.start, None)
        .await
        .map(Json)
}

async fn room_ticket(
    team: &Team,
    auth: Auth,
    id: String,
    start: bool,
    direct_room: Option<&str>,
) -> ApiResult<livekit::Join> {
    let livekit = team.livekit.as_ref().ok_or_else(ApiError::unavailable)?;
    let q = id.clone();
    let sub = auth.user.id.clone();
    let (peers, previous) = team
        .db
        .run(move |conn| db::call_target(conn, &q, &sub))
        .await?;
    let encrypted = direct_room.is_some_and(livekit::encrypted_room);
    if !encrypted && previous.as_deref().is_some_and(livekit::encrypted_room) {
        return Err(ApiError(
            StatusCode::CONFLICT,
            "Примите защищённый звонок в обновлённом Коврике",
        ));
    }
    // Keep one overlapping seat while the receiving device verifies media.
    let max = if peers.is_some() { 3 } else { 6 };
    if let Some(room) = &previous
        && direct_room.is_none_or(|wanted| wanted == room)
        && let Some(ticket) = livekit
            .join(room, &auth.user.id, &auth.user.name, max, false)
            .await
            .map_err(|_| ApiError::unavailable())?
    {
        verify_room(&team.db, auth.hash, id, room.clone()).await?;
        return Ok(ticket);
    }
    if !start {
        return Err(ApiError(
            StatusCode::NOT_FOUND,
            "Сейчас в этом чате нет активного звонка",
        ));
    }

    let room = direct_room
        .map(str::to_owned)
        .unwrap_or_else(|| format!("kowrk-{}", Uuid::new_v4().simple()));
    let (q, name, hash) = (id.clone(), room.clone(), auth.hash);
    team.db
        .run(move |conn| {
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let user = db::user_for_token(&tx, &hash)?;
            db::call_target(&tx, &q, &user.id)?;
            if tx.execute(
            "UPDATE conversations SET call_room=?1,call_started=?2 WHERE id=?3 AND call_room IS ?4",
            params![name, now(), q, previous],
        )? != 1 {
            return Err(ApiError::missing());
        }
            tx.commit()?;
            Ok(())
        })
        .await?;
    let ticket = livekit
        .join(&room, &auth.user.id, &auth.user.name, max, true)
        .await
        .map_err(|_| ApiError::unavailable())?
        .ok_or_else(ApiError::missing)?;
    verify_room(&team.db, auth.hash, id.clone(), room).await?;
    let incoming = peers.is_some() && direct_room.is_none();
    team.broadcast(
        Event::Call {
            conversation_id: id,
            active: true,
            incoming,
        },
        peers,
        Some(auth.user.id),
    );
    Ok(ticket)
}

async fn verify_room(db: &Db, hash: [u8; 32], id: String, room: String) -> ApiResult<()> {
    db.run(move |conn| {
        let user = db::user_for_token(conn, &hash)?;
        let (_, current) = db::call_target(conn, &id, &user.id)?;
        if current.as_deref() != Some(&room) {
            return Err(ApiError::missing());
        }
        Ok(())
    })
    .await
}

async fn load_refresh_rooms(team: &Team, peers: Members) -> ApiResult<Vec<db::RefreshRoom>> {
    team.db
        .run(move |conn| db::rooms_for_refresh(conn, now() - 5, peers.as_ref()))
        .await
}

async fn refresh_rooms(
    team: &Team,
    rooms: Vec<db::RefreshRoom>,
    mut lone_since: Option<&mut HashMap<String, Instant>>,
) -> ApiResult<bool> {
    let Some(livekit) = &team.livekit else {
        return Ok(false);
    };
    if rooms.is_empty() {
        if let Some(lone_since) = lone_since {
            lone_since.clear();
        }
        return Ok(false);
    }
    let names: Vec<_> = rooms.iter().map(|room| room.name.as_str()).collect();
    let active = if lone_since.is_none() {
        tokio::time::timeout(Duration::from_secs(2), livekit.room_populations(&names))
            .await
            .ok()
            .and_then(Result::ok)
    } else {
        livekit.room_populations(&names).await.ok()
    };
    let Some(active) = active else {
        if let Some(lone_since) = lone_since {
            lone_since.clear();
        }
        return Ok(true);
    };
    if let Some(lone_since) = lone_since.as_deref_mut() {
        lone_since.retain(|name, _| active.get(name) == Some(&Some(1)));
    }
    for room in rooms {
        match active.get(&room.name) {
            None => end_refreshed_room(team, room, false).await?,
            Some(Some(1)) if room.accepted_direct_call => {
                if let Some(lone_since) = lone_since.as_deref_mut()
                    && lone_since
                        .entry(room.name.clone())
                        .or_insert_with(Instant::now)
                        .elapsed()
                        >= Duration::from_secs(30)
                {
                    let _ = end_lonely_room(team, livekit, room, lone_since).await;
                }
            }
            _ => {}
        }
    }
    Ok(true)
}

async fn end_lonely_room(
    team: &Team,
    livekit: &LiveKit,
    room: db::RefreshRoom,
    lone_since: &mut HashMap<String, Instant>,
) -> ApiResult<()> {
    let Some(_lock) = direct_calls::try_lock_call(team, &room.conversation).await else {
        return Ok(());
    };
    let name = room.name.clone();
    // Recheck after acquiring the call lock in case the peer returned or the call ended.
    let active = livekit
        .room_populations(&[&name])
        .await
        .map_err(ApiError::internal)?;
    if active.get(&name) == Some(&Some(1)) && !*team.drained.borrow() {
        livekit.delete(&name).await.map_err(ApiError::internal)?;
        end_refreshed_room(team, room, false).await?;
    }
    lone_since.remove(&name);
    Ok(())
}

async fn refresh_retired_rooms(team: &Team) -> ApiResult<()> {
    let Some(livekit) = &team.livekit else {
        return Ok(());
    };
    let rooms = team.db.run(|conn| db::retired_call_rooms(conn)).await?;
    let mut pending = tokio::task::JoinSet::new();
    for room in rooms {
        if pending.len() == 4 {
            pending.join_next().await;
        }
        if *team.drained.borrow() {
            break;
        }
        let (team, livekit) = (team.clone(), livekit.clone());
        pending.spawn(async move {
            if livekit.delete(&room.name).await.is_ok() {
                let _ = end_refreshed_room(&team, room, true).await;
            }
        });
    }
    while pending.join_next().await.is_some() {}
    Ok(())
}

async fn end_refreshed_room(team: &Team, room: db::RefreshRoom, retired: bool) -> ApiResult<()> {
    let _serial = team.calls.lock().await;
    if direct_calls::room_ended(team, &room.conversation, &room.name, retired).await? {
        team.broadcast(
            Event::Call {
                conversation_id: room.conversation,
                active: false,
                incoming: false,
            },
            room.peers,
            None,
        );
    }
    Ok(())
}
