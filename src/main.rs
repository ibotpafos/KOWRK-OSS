mod team;
mod turn;

use axum::{
    Router,
    extract::{
        MatchedPath, Path, Request, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, StatusCode, Uri, header},
    middleware::{self, Next},
    response::{Html, IntoResponse, Response},
    routing::{any, get},
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::{
    net::TcpListener,
    signal::unix::{SignalKind, signal as unix_signal},
    sync::{mpsc, watch},
    time::timeout,
};
use turn::{IceServer, Turn};

const SIGNAL_LIMIT: usize = 64 * 1024;
const MAX_ROOMS: usize = 512;
const PAGE: &str = include_str!("../web/index.html");

type Peer = (u64, mpsc::Sender<ServerMessage>);

#[derive(Default)]
struct Rooms {
    next_id: AtomicU64,
    members: Mutex<HashMap<String, Vec<Peer>>>,
    turn: Option<Turn>,
}

impl Rooms {
    fn paired(&self, pair: u64, peer: u64, offer: bool) -> ServerMessage {
        ServerMessage::Paired {
            pair,
            offer,
            turn: self.turn.as_ref().map(|turn| turn.credentials(pair, peer)),
        }
    }
}

#[derive(Deserialize)]
struct Signal {
    pair: u64,
    data: Value,
}

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum ServerMessage {
    Waiting,
    Paired {
        pair: u64,
        offer: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        turn: Option<IceServer>,
    },
    Signal {
        pair: u64,
        data: Value,
    },
    Left,
    Full,
}

struct Membership {
    rooms: Arc<Rooms>,
    room: String,
    id: u64,
}

impl Membership {
    fn relay(&self, signal: Signal) -> Result<(), ()> {
        let rooms = self.rooms.members.lock().unwrap();
        if let [first, second] = rooms[&self.room].as_slice()
            && second.0 == signal.pair
        {
            let other = if first.0 == self.id { second } else { first };
            other
                .1
                .try_send(ServerMessage::Signal {
                    pair: signal.pair,
                    data: signal.data,
                })
                .map_err(|_| ())?;
        }
        Ok(())
    }
}

impl Drop for Membership {
    fn drop(&mut self) {
        let mut rooms = self.rooms.members.lock().unwrap();
        let peers = rooms.get_mut(&self.room).unwrap();
        peers.retain(|peer| peer.0 != self.id);
        if let Some((_, remaining)) = peers.first() {
            let _ = remaining.try_send(ServerMessage::Left);
        } else {
            rooms.remove(&self.room);
        }
    }
}

fn valid_room(room: &str) -> bool {
    room.len() == 32
        && room
            .bytes()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}

async fn room_page(Path(room): Path<String>) -> Result<Html<&'static str>, StatusCode> {
    valid_room(&room)
        .then_some(Html(PAGE))
        .ok_or(StatusCode::NOT_FOUND)
}

async fn workspace_call_page(Path(id): Path<String>) -> Result<Html<String>, StatusCode> {
    if id != "team" && !valid_room(&id) {
        return Err(StatusCode::NOT_FOUND);
    }
    Ok(Html(
        include_str!("../web/join.html").replace("{{conversation}}", &id),
    ))
}

fn same_origin(headers: &HeaderMap, uri: &Uri) -> bool {
    let Some(origin) = headers.get(header::ORIGIN) else {
        return true;
    };
    let authority = uri
        .authority()
        .map(|value| value.as_str())
        .or_else(|| headers.get(header::HOST)?.to_str().ok());
    let origin = origin
        .to_str()
        .ok()
        .and_then(|value| value.parse::<Uri>().ok());
    matches!(
        (origin, authority),
        (Some(origin), Some(host))
            if matches!(origin.scheme_str(), Some("http" | "https"))
                && origin.authority().is_some_and(|value| value.as_str().eq_ignore_ascii_case(host))
    )
}

async fn upgrade(
    State(rooms): State<Arc<Rooms>>,
    Path(room): Path<String>,
    headers: HeaderMap,
    uri: Uri,
    ws: WebSocketUpgrade,
) -> Response {
    if !valid_room(&room) {
        return StatusCode::NOT_FOUND.into_response();
    }
    if !same_origin(&headers, &uri) {
        return StatusCode::FORBIDDEN.into_response();
    }
    ws.max_message_size(SIGNAL_LIMIT)
        .max_frame_size(SIGNAL_LIMIT)
        .on_upgrade(move |socket| signal(socket, rooms, room))
}

async fn send(socket: &mut WebSocket, message: ServerMessage) -> Result<(), ()> {
    let text = serde_json::to_string(&message).map_err(|_| ())?;
    timeout(
        Duration::from_secs(5),
        socket.send(Message::Text(text.into())),
    )
    .await
    .map_err(|_| ())?
    .map_err(|_| ())
}

async fn signal(mut socket: WebSocket, rooms: Arc<Rooms>, room: String) {
    let (outbox, mut incoming) = mpsc::channel(64);
    let id = rooms.next_id.fetch_add(1, Ordering::Relaxed);
    let initial = {
        let mut members = rooms.members.lock().unwrap();
        if members.len() >= MAX_ROOMS && !members.contains_key(&room) {
            None
        } else {
            let peers = members.entry(room.clone()).or_default();
            match peers.as_slice() {
                [] => {
                    peers.push((id, outbox));
                    Some(ServerMessage::Waiting)
                }
                [(first_id, first)]
                    if first.try_send(rooms.paired(id, *first_id, true)).is_ok() =>
                {
                    peers.push((id, outbox));
                    Some(rooms.paired(id, id, false))
                }
                _ => Some(ServerMessage::Full),
            }
        }
    };
    let Some(initial) = initial else {
        let _ = send(&mut socket, ServerMessage::Full).await;
        return;
    };
    if matches!(initial, ServerMessage::Full) {
        let _ = send(&mut socket, initial).await;
        return;
    }
    let member = Membership { rooms, room, id };
    if send(&mut socket, initial).await.is_err() {
        return;
    }
    loop {
        tokio::select! {
            message = socket.recv() => match message {
                Some(Ok(Message::Text(text))) => {
                    if let Ok(signal) = serde_json::from_str(&text)
                        && member.relay(signal).is_err()
                    {
                        break;
                    }
                }
                Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                _ => {}
            },
            Some(message) = incoming.recv() => {
                if send(&mut socket, message).await.is_err() {
                    break;
                }
            },
            // A lone peer that never signals must not hold a room slot forever.
            _ = tokio::time::sleep(Duration::from_secs(300)) => {
                let waiting = member
                    .rooms
                    .members
                    .lock()
                    .unwrap()
                    .get(&member.room)
                    .is_none_or(|peers| peers.len() < 2);
                if waiting {
                    break;
                }
            }
        }
    }
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if let [cmd, verb, email] = args.as_slice()
        && cmd == "members"
    {
        return team::member_command(verb, email).await;
    }
    if let [cmd] = args.as_slice()
        && cmd == "health"
    {
        return health().await;
    }
    anyhow::ensure!(
        args.is_empty(),
        "Usage: kowrk [members invite|revoke EMAIL | health]"
    );
    let standby = if let Ok(file) = std::env::var("KOWRK_ACTIVE_SLOT_FILE") {
        let slot = std::env::var("KOWRK_SLOT")?;
        match std::fs::read_to_string(file) {
            Ok(active) => active.trim() != slot,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => true,
            Err(error) => return Err(error.into()),
        }
    } else {
        std::env::var("KOWRK_STANDBY").is_ok_and(|value| value == "1")
    };
    let (drain, drained) = watch::channel(standby);
    let mut pause = unix_signal(SignalKind::user_defined1())?;
    let mut resume = unix_signal(SignalKind::user_defined2())?;
    let mut terminate = unix_signal(SignalKind::terminate())?;
    let control = drain.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = pause.recv() => { control.send_replace(true); }
                _ = resume.recv() => { control.send_replace(false); }
            }
        }
    });
    let app = Router::new()
        .route("/", get(|| async { Html(PAGE) }))
        .route("/healthz", get(|| async { (StatusCode::OK, "ok") }))
        .route("/r/{room}", get(room_page))
        .route("/join/{id}", get(workspace_call_page))
        .route(
            "/call.js",
            get(|| async {
                (
                    [
                        (header::CONTENT_TYPE, "text/javascript; charset=utf-8"),
                        (header::CACHE_CONTROL, "no-store"),
                    ],
                    include_str!("../web/call.js"),
                )
            }),
        )
        .route("/ws/{room}", any(upgrade))
        .with_state(Arc::new(Rooms {
            turn: Turn::from_env()?,
            ..Rooms::default()
        }))
        .merge(team::routes(drained)?)
        .layer(middleware::from_fn(log_requests));
    let address = std::env::var("LISTEN_ADDR").unwrap_or_else(|_| "0.0.0.0:8080".into());
    let listener = TcpListener::bind(address).await?;
    eprintln!("KOWRK listening on {}", listener.local_addr()?);
    axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            tokio::select! { _ = terminate.recv() => {}, _ = tokio::signal::ctrl_c() => {} }
            drain.send_replace(true);
        })
        .await?;
    Ok(())
}

// Route templates keep the bearer-like browser room links out of logs.
async fn log_requests(request: Request, next: Next) -> Response {
    let started = std::time::Instant::now();
    let method = request.method().clone();
    let route = request.extensions().get::<MatchedPath>().cloned();
    let response = next.run(request).await;
    eprintln!(
        "{} {} {} {:?}",
        method,
        route.as_ref().map_or("<unmatched>", MatchedPath::as_str),
        response.status(),
        started.elapsed()
    );
    response
}

async fn health() -> anyhow::Result<()> {
    let url = std::env::var("KOWRK_HEALTH_URL")
        .unwrap_or_else(|_| "http://127.0.0.1:8080/healthz".to_owned());
    reqwest::Client::builder()
        .timeout(Duration::from_secs(2))
        .build()?
        .get(&url)
        .send()
        .await?
        .error_for_status()?;
    Ok(())
}
