use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use hmac::{Hmac, Mac};
use reqwest::{Client, Url};
use serde::Serialize;
use serde_json::{Value, json};
use sha2::Sha256;
use std::{
    collections::HashMap,
    env, fs,
    time::{Duration, SystemTime},
};

#[derive(Clone)]
pub struct LiveKit {
    url: String,
    api_url: String,
    key: String,
    secret: String,
    client: Client,
}

#[derive(Serialize)]
pub struct Join {
    pub url: String,
    pub token: String,
    #[serde(skip_serializing_if = "super::is_false")]
    pub encrypted: bool,
}

enum Participant<'a> {
    Standard,
    Phone,
    ReturningMac(&'a str),
}

pub(super) const ENCRYPTED_ROOM_PREFIX: &str = "kowrk-e2ee-";

pub(super) fn encrypted_room(name: &str) -> bool {
    name.starts_with(ENCRYPTED_ROOM_PREFIX)
}

impl LiveKit {
    pub fn from_env() -> Result<Option<Self>> {
        let configured = [
            "LIVEKIT_URL",
            "LIVEKIT_API_URL",
            "LIVEKIT_API_KEY",
            "LIVEKIT_API_SECRET",
            "LIVEKIT_API_SECRET_FILE",
        ]
        .iter()
        .any(|key| env::var_os(key).is_some());
        if !configured {
            return Ok(None);
        }
        let url = env::var("LIVEKIT_URL").context("LIVEKIT_URL is required")?;
        let mut public = Url::parse(&url).context("invalid LIVEKIT_URL")?;
        let scheme = match (public.scheme(), public.host_str()) {
            ("wss", _) => "https",
            ("ws", Some("127.0.0.1" | "localhost" | "[::1]")) => "http",
            _ => bail!("LIVEKIT_URL requires wss:// outside loopback"),
        };
        Self::check_url(&public)?;
        public
            .set_scheme(scheme)
            .map_err(|_| anyhow::anyhow!("invalid LIVEKIT_URL"))?;
        let api_url = match env::var("LIVEKIT_API_URL") {
            Ok(value) => value,
            Err(env::VarError::NotPresent) => public.to_string(),
            Err(error) => return Err(error.into()),
        };
        let api = Url::parse(&api_url).context("invalid LIVEKIT_API_URL")?;
        ensure!(
            matches!(api.scheme(), "http" | "https"),
            "LIVEKIT_API_URL must use http(s)://"
        );
        Self::check_url(&api)?;
        let key = env::var("LIVEKIT_API_KEY").context("LIVEKIT_API_KEY is required")?;
        ensure!(!key.trim().is_empty(), "LIVEKIT_API_KEY must not be empty");
        let secret = match (
            env::var_os("LIVEKIT_API_SECRET"),
            env::var_os("LIVEKIT_API_SECRET_FILE"),
        ) {
            (Some(_), Some(_)) => {
                bail!("set LIVEKIT_API_SECRET or LIVEKIT_API_SECRET_FILE, not both")
            }
            (Some(value), None) => value
                .into_string()
                .map_err(|_| anyhow::anyhow!("LIVEKIT_API_SECRET must be UTF-8"))?,
            (None, Some(path)) => {
                fs::read_to_string(path).context("read LIVEKIT_API_SECRET_FILE")?
            }
            (None, None) => bail!("LIVEKIT_API_SECRET or LIVEKIT_API_SECRET_FILE is required"),
        };
        let secret = secret.trim().to_owned();
        ensure!(
            secret.len() >= 32,
            "LiveKit API secret must be at least 32 bytes"
        );
        Ok(Some(Self {
            url: url.trim_end_matches('/').to_owned(),
            api_url: api_url.trim_end_matches('/').to_owned(),
            key,
            secret,
            client: Client::builder()
                .timeout(Duration::from_secs(10))
                .redirect(reqwest::redirect::Policy::none())
                .build()?,
        }))
    }

    fn check_url(url: &Url) -> Result<()> {
        ensure!(
            url.host_str().is_some()
                && url.username().is_empty()
                && url.password().is_none()
                && url.path() == "/"
                && url.query().is_none()
                && url.fragment().is_none(),
            "LiveKit URL must be an origin without credentials, path, query or fragment"
        );
        Ok(())
    }

    pub async fn join(
        &self,
        room: &str,
        identity: &str,
        name: &str,
        max: u32,
        create: bool,
    ) -> Result<Option<Join>> {
        ensure!(
            !room.trim().is_empty() && !identity.trim().is_empty() && !name.trim().is_empty(),
            "room, identity and name must not be empty"
        );
        if create {
            ensure!(max > 0, "max participants must be positive");
            // The caller allocated a fresh room name. Skip the ListRooms round trip.
            self.rpc(
                "CreateRoom",
                json!({"name": room, "emptyTimeout": 30,
                "departureTimeout": 30, "maxParticipants": max}),
                json!({"roomCreate": true}),
            )
            .await?;
        } else if !self.active(room).await? {
            return Ok(None);
        }
        self.participant_ticket(room, identity, name, Participant::Standard)
            .map(Some)
    }

    pub fn join_phone(&self, room: &str, identity: &str, name: &str) -> Result<Join> {
        self.participant_ticket(room, identity, name, Participant::Phone)
    }

    pub fn join_returning_mac(
        &self,
        room: &str,
        identity: &str,
        name: &str,
        metadata: &str,
    ) -> Result<Join> {
        self.participant_ticket(room, identity, name, Participant::ReturningMac(metadata))
    }

    fn participant_ticket(
        &self,
        room: &str,
        identity: &str,
        name: &str,
        participant: Participant<'_>,
    ) -> Result<Join> {
        let mut grant = json!({"roomJoin": true, "room": room, "canPublish": true,
            "canSubscribe": true, "canPublishData": false});
        let metadata = match participant {
            Participant::Standard => None,
            Participant::Phone => {
                grant["canPublishSources"] = json!(["microphone"]);
                None
            }
            Participant::ReturningMac(metadata) => {
                grant["canUpdateOwnMetadata"] = json!(false);
                Some(metadata)
            }
        };
        Ok(Join {
            url: self.url.clone(),
            encrypted: encrypted_room(room),
            token: self.token(Some((identity, name, metadata)), grant)?,
        })
    }

    pub async fn participant_active(&self, room: &str, identity: &str) -> Result<bool> {
        let participant = self
            .rpc(
                "GetParticipant",
                json!({"room": room, "identity": identity}),
                json!({"roomAdmin": true, "room": room}),
            )
            .await?;
        Ok(participant["identity"].as_str() == Some(identity)
            && (participant["state"] == "ACTIVE" || participant["state"] == 2))
    }

    pub async fn active(&self, room: &str) -> Result<bool> {
        Ok(self.room_populations(&[room]).await?.contains_key(room))
    }

    pub async fn room_populations(&self, names: &[&str]) -> Result<HashMap<String, Option<u64>>> {
        if names.is_empty() {
            return Ok(HashMap::new());
        }
        ensure!(
            names.iter().all(|name| !name.trim().is_empty()),
            "room must not be empty"
        );
        let response = self
            .rpc(
                "ListRooms",
                json!({"names": names}),
                json!({"roomList": true}),
            )
            .await?;
        // Protobuf JSON may omit an empty repeated field.
        let Some(rooms) = response.get("rooms") else {
            return Ok(HashMap::new());
        };
        let rooms = rooms.as_array().context("invalid ListRooms response")?;
        rooms
            .iter()
            .map(|entry| {
                let name = entry["name"]
                    .as_str()
                    .filter(|name| !name.trim().is_empty())
                    .context("invalid room name in ListRooms response")?;
                let participants = entry
                    .get("numParticipants")
                    .or_else(|| entry.get("num_participants"))
                    .and_then(Value::as_u64);
                Ok((name.to_owned(), participants))
            })
            .collect()
    }

    pub async fn delete(&self, room: &str) -> Result<()> {
        ensure!(!room.trim().is_empty(), "room must not be empty");
        self.rpc(
            "DeleteRoom",
            json!({"room": room}),
            json!({"roomCreate": true}),
        )
        .await?;
        Ok(())
    }

    fn token(
        &self,
        participant: Option<(&str, &str, Option<&str>)>,
        grant: Value,
    ) -> Result<String> {
        let now = SystemTime::UNIX_EPOCH.elapsed()?.as_secs();
        let mut claims = json!({"iss": self.key, "nbf": now, "exp": now + 90, "video": grant});
        if let Some((identity, name, metadata)) = participant {
            claims["sub"] = json!(identity);
            claims["name"] = json!(name);
            if let Some(metadata) = metadata {
                claims["metadata"] = json!(metadata);
            }
        }
        let header = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
        let payload = URL_SAFE_NO_PAD.encode(serde_json::to_vec(&claims)?);
        let data = format!("{header}.{payload}");
        let mut mac = Hmac::<Sha256>::new_from_slice(self.secret.as_bytes())?;
        mac.update(data.as_bytes());
        Ok(format!(
            "{data}.{}",
            URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes())
        ))
    }

    async fn rpc(&self, method: &str, body: Value, grant: Value) -> Result<Value> {
        let response = self
            .client
            .post(format!(
                "{}/twirp/livekit.RoomService/{method}",
                self.api_url
            ))
            .bearer_auth(self.token(None, grant)?)
            .json(&body)
            .send()
            .await
            .with_context(|| format!("LiveKit {method} request failed"))?;
        let status = response.status();
        let payload: Value = response
            .json()
            .await
            .with_context(|| format!("LiveKit {method}: invalid JSON ({status})"))?;
        // Absence is expected for a retired room or a participant that already left.
        if matches!(method, "DeleteRoom" | "GetParticipant")
            && status == reqwest::StatusCode::NOT_FOUND
            && payload["code"] == "not_found"
        {
            return Ok(json!({}));
        }
        ensure!(
            status.is_success(),
            "LiveKit {method} failed ({status}, code {})",
            payload
                .get("code")
                .and_then(Value::as_str)
                .unwrap_or("unknown")
        );
        ensure!(
            payload.is_object(),
            "LiveKit {method}: expected a JSON object"
        );
        Ok(payload)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};

    fn mock(
        responses: Vec<(&'static str, Value, u16, Value)>,
    ) -> (LiveKit, std::thread::JoinHandle<()>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let kit = LiveKit {
            url: "wss://call.example.com".into(),
            api_url: format!("http://{}", listener.local_addr().unwrap()),
            key: "testkey".into(),
            secret: "01234567890123456789012345678901".into(),
            client: Client::new(),
        };
        let server = std::thread::spawn(move || {
            for (method, expected, status, response) in responses {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(3)))
                    .unwrap();
                let mut data = Vec::new();
                let header_end = loop {
                    let mut byte = [0];
                    stream.read_exact(&mut byte).unwrap();
                    data.push(byte[0]);
                    if data.ends_with(b"\r\n\r\n") {
                        break data.len();
                    }
                };
                let headers = String::from_utf8(data.clone()).unwrap().to_lowercase();
                assert!(headers.starts_with(&format!(
                    "post /twirp/livekit.roomservice/{} ",
                    method.to_lowercase()
                )));
                assert!(headers.contains("authorization: bearer "));
                let len: usize = headers
                    .lines()
                    .find_map(|line| line.strip_prefix("content-length: "))
                    .unwrap()
                    .parse()
                    .unwrap();
                data.resize(header_end + len, 0);
                stream.read_exact(&mut data[header_end..]).unwrap();
                assert_eq!(
                    serde_json::from_slice::<Value>(&data[header_end..]).unwrap(),
                    expected
                );
                let body = response.to_string();
                write!(stream, "HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
            }
        });
        (kit, server)
    }

    #[tokio::test]
    async fn new_room_uses_one_rpc_and_join_checks_existence() {
        let (kit, server) = mock(vec![
            ("ListRooms", json!({"names": ["r"]}), 200, json!({})),
            (
                "CreateRoom",
                json!({"name": "r", "emptyTimeout": 30, "departureTimeout": 30,
                "maxParticipants": 4}),
                200,
                json!({"name": "r"}),
            ),
            (
                "ListRooms",
                json!({"names": ["r"]}),
                200,
                json!({"rooms": [{"name": "r"}]}),
            ),
            ("DeleteRoom", json!({"room": "r"}), 200, json!({})),
            (
                "DeleteRoom",
                json!({"room": "r"}),
                404,
                json!({"code": "not_found"}),
            ),
        ]);
        assert!(
            kit.join("r", "p", "Alice", 4, false)
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            kit.join("r", "p", "Alice", 4, true)
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            kit.join("r", "p", "Alice", 4, false)
                .await
                .unwrap()
                .is_some()
        );
        kit.delete("r").await.unwrap();
        kit.delete("r").await.unwrap();
        server.join().unwrap();
    }

    #[tokio::test]
    async fn room_status_is_batched_and_skips_empty_requests() {
        let (kit, server) = mock(vec![
            (
                "ListRooms",
                json!({"names": ["active", "ended"]}),
                200,
                json!({"rooms": [{"name": "active", "numParticipants": 1}]}),
            ),
            ("ListRooms", json!({"names": ["ended"]}), 200, json!({})),
            (
                "ListRooms",
                json!({"names": ["active", "ended"]}),
                200,
                json!({"rooms": [{"name": "active"}, {}]}),
            ),
        ]);
        assert!(kit.room_populations(&[]).await.unwrap().is_empty());
        assert!(kit.room_populations(&["active", " "]).await.is_err());
        let active = kit.room_populations(&["active", "ended"]).await.unwrap();
        assert_eq!(active.len(), 1);
        assert_eq!(active.get("active"), Some(&Some(1)));
        assert!(kit.room_populations(&["ended"]).await.unwrap().is_empty());
        assert!(kit.room_populations(&["active", "ended"]).await.is_err());
        server.join().unwrap();
    }

    #[tokio::test]
    async fn rpc_failures_are_not_reported_as_inactive_rooms() {
        let (kit, server) = mock(vec![
            (
                "ListRooms",
                json!({"names": ["r"]}),
                401,
                json!({"code": "unauthenticated"}),
            ),
            (
                "ListRooms",
                json!({"names": ["r"]}),
                200,
                json!({"rooms": "broken"}),
            ),
            (
                "ListRooms",
                json!({"names": ["r"]}),
                200,
                json!({"rooms": [{"name": "other"}]}),
            ),
        ]);
        assert!(kit.active("r").await.is_err());
        assert!(kit.active("r").await.is_err());
        assert!(!kit.active("r").await.unwrap());
        server.join().unwrap();
    }

    #[test]
    fn join_tokens_are_short_lived_and_room_scoped() {
        let kit = LiveKit {
            url: "wss://call.example.com".into(),
            api_url: "http://localhost:7880".into(),
            key: "testkey".into(),
            secret: "01234567890123456789012345678901".into(),
            client: reqwest::Client::new(),
        };
        let token = kit
            .token(
                Some(("peer-1", "Alice", None)),
                serde_json::json!({
                    "roomJoin": true, "room": "room-1"
                }),
            )
            .unwrap();
        let parts: Vec<_> = token.split('.').collect();
        assert_eq!(parts.len(), 3);
        let claims: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[1]).unwrap()).unwrap();
        assert_eq!(claims["iss"], "testkey");
        assert_eq!(claims["sub"], "peer-1");
        assert_eq!(claims["name"], "Alice");
        assert_eq!(claims["video"]["room"], "room-1");
        assert_eq!(claims["video"]["roomJoin"], true);
        assert!(claims["video"].get("roomAdmin").is_none());
        assert_eq!(
            claims["exp"].as_u64().unwrap() - claims["nbf"].as_u64().unwrap(),
            90
        );
        let mut mac = Hmac::<Sha256>::new_from_slice(kit.secret.as_bytes()).unwrap();
        mac.update(format!("{}.{}", parts[0], parts[1]).as_bytes());
        mac.verify_slice(&URL_SAFE_NO_PAD.decode(parts[2]).unwrap())
            .unwrap();
    }
}
