use super::{ApiError, ApiResult, Auth, Team, User, livekit, now, verify_room};
use axum::{
    Json,
    extract::{Path, State},
    http::{StatusCode, header},
    response::{Html, IntoResponse},
};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

const RETURN_LIFETIME: i64 = 8 * 3600;
const LIFETIME: i64 = 120;
const NO_STORE: [(header::HeaderName, &str); 1] = [(header::CACHE_CONTROL, "no-store")];

#[derive(Serialize, Deserialize)]
struct Transfer {
    auth_hash: [u8; 32],
    user: User,
    conversation: String,
    room: String,
    identity: String,
    #[serde(default)]
    call_id: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct Return {
    phone_identity: String,
    conversation: String,
    room: String,
    #[serde(default)]
    call_id: Option<String>,
}

fn store(
    conn: &mut rusqlite::Connection,
    kind: &str,
    id: &str,
    account: &str,
    conversation: &str,
    expires: i64,
    payload: &[u8],
) -> ApiResult<()> {
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    tx.execute("DELETE FROM call_transfers WHERE expires<=?1 OR (kind=?2 AND account=?3 AND conversation=?4)",
        params![now(),kind,account,conversation])?;
    if tx.query_row(
        "SELECT count(*) FROM call_transfers WHERE kind=?1",
        [kind],
        |r| r.get::<_, i64>(0),
    )? >= 512
    {
        return Err(ApiError::unavailable());
    }
    tx.execute(
        "INSERT INTO call_transfers VALUES(?1,?2,?3,?4,?5,?6)",
        params![id, kind, account, conversation, expires, payload],
    )?;
    tx.commit()?;
    Ok(())
}

fn update_required() -> ApiError {
    ApiError(
        StatusCode::CONFLICT,
        "Откройте перенос в обновлённом Коврике и Safari",
    )
}

fn take_phone(
    conn: &mut rusqlite::Connection,
    id: &str,
    at: i64,
    encrypted: bool,
) -> ApiResult<Transfer> {
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let blob = tx
        .query_row(
            "SELECT payload FROM call_transfers WHERE id=?1 AND kind='phone' AND expires>?2",
            params![id, at],
            |r| r.get::<_, Vec<u8>>(0),
        )
        .optional()?
        .ok_or(ApiError(
            StatusCode::NOT_FOUND,
            "QR-код истёк или уже использован. Откройте новый на Mac.",
        ))?;
    let transfer: Transfer = serde_json::from_slice(&blob).map_err(ApiError::internal)?;
    if transfer.call_id.is_some() != encrypted
        || livekit::encrypted_room(&transfer.room) != encrypted
    {
        return Err(update_required());
    }
    tx.execute(
        "DELETE FROM call_transfers WHERE id=?1 AND kind='phone'",
        [id],
    )?;
    tx.commit()?;
    Ok(transfer)
}

#[derive(Deserialize)]
pub(super) struct Start {
    room: String,
    #[serde(default)]
    encrypted: bool,
}

#[derive(Serialize)]
struct Link {
    code: String,
    identity: String,
    expires_in: u64,
}

pub(super) async fn start(
    State(team): State<Team>,
    auth: Auth,
    Path(conversation): Path<String>,
    Json(body): Json<Start>,
) -> ApiResult<impl IntoResponse> {
    let livekit = team.livekit.as_ref().ok_or_else(ApiError::unavailable)?;
    verify_room(&team.db, auth.hash, conversation.clone(), body.room.clone()).await?;
    if livekit::encrypted_room(&body.room) != body.encrypted {
        return Err(update_required());
    }
    if !livekit
        .active(&body.room)
        .await
        .map_err(|_| ApiError::unavailable())?
    {
        return Err(ApiError::missing());
    }
    let code = Uuid::new_v4().to_string();
    let identity = format!("iphone-{}", Uuid::new_v4());
    let transfer = Transfer {
        auth_hash: auth.hash,
        user: auth.user,
        conversation,
        room: body.room,
        identity: identity.clone(),
        call_id: None,
    };
    let key = code.clone();
    team.db
        .run(move |conn| {
            let mut transfer = transfer;
            if body.encrypted {
                transfer.call_id = Some(conn.query_row(
                    "SELECT call_id FROM direct_call_state WHERE conversation=?1 AND room=?2 AND accepted=1",
                    params![transfer.conversation, transfer.room], |r| r.get(0),
                ).optional()?.ok_or_else(ApiError::missing)?);
            }
            let payload = serde_json::to_vec(&transfer).map_err(ApiError::internal)?;
            store(
                conn,
                "phone",
                &key,
                &transfer.user.id,
                &transfer.conversation,
                now() + LIFETIME,
                &payload,
            )
        })
        .await?;
    Ok((
        NO_STORE,
        Json(Link {
            code,
            identity,
            expires_in: LIFETIME as u64,
        }),
    ))
}

#[derive(Deserialize)]
pub(super) struct Redeem {
    code: String,
    #[serde(default)]
    encrypted: bool,
}

#[derive(Deserialize)]
pub(super) struct ReturnRequest {
    code: String,
    #[serde(default)]
    encrypted_handoff: bool,
}

#[derive(Serialize)]
pub(super) struct Ticket {
    #[serde(flatten)]
    join: livekit::Join,
    source_identity: String,
    return_code: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    call_id: Option<String>,
}

pub(super) async fn redeem(
    State(team): State<Team>,
    Json(body): Json<Redeem>,
) -> ApiResult<impl IntoResponse> {
    let code = Uuid::parse_str(&body.code)
        .map_err(|_| ApiError::missing())?
        .to_string();
    let transfer = team
        .db
        .run(move |conn| take_phone(conn, &code, now(), body.encrypted))
        .await?;
    let kit = team.livekit.as_ref().ok_or_else(ApiError::unavailable)?;
    verify_room(
        &team.db,
        transfer.auth_hash,
        transfer.conversation.clone(),
        transfer.room.clone(),
    )
    .await?;
    if !kit
        .active(&transfer.room)
        .await
        .map_err(|_| ApiError::unavailable())?
    {
        return Err(ApiError::missing());
    }
    verify_room(
        &team.db,
        transfer.auth_hash,
        transfer.conversation.clone(),
        transfer.room.clone(),
    )
    .await?;
    let ticket = phone_ticket(
        &team,
        transfer.user,
        transfer.conversation,
        transfer.room,
        transfer.identity,
        transfer.call_id,
    )
    .await?;
    Ok((NO_STORE, Json(ticket)))
}

pub(super) async fn phone_ticket(
    team: &Team,
    user: User,
    conversation: String,
    room: String,
    identity: String,
    call_id: Option<String>,
) -> ApiResult<Ticket> {
    let join = team
        .livekit
        .as_ref()
        .ok_or_else(ApiError::unavailable)?
        .join_phone(&room, &identity, &user.name)
        .map_err(|_| ApiError::unavailable())?;
    let return_code = Uuid::new_v4().to_string();
    let key = return_code.clone();
    let source_identity = user.id.clone();
    let returned_id = call_id.clone();
    team.db
        .run(move |conn| {
            let entry = Return {
                phone_identity: identity,
                conversation,
                room,
                call_id,
            };
            let payload = serde_json::to_vec(&entry).map_err(ApiError::internal)?;
            store(
                conn,
                "return",
                &key,
                &user.id,
                &entry.conversation,
                now() + RETURN_LIFETIME,
                &payload,
            )
        })
        .await?;
    Ok(Ticket {
        join,
        source_identity,
        return_code,
        call_id: returned_id,
    })
}

#[derive(Serialize)]
struct MacTicket {
    #[serde(flatten)]
    join: livekit::Join,
    conversation_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    call_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    handoff_identity: Option<String>,
}

pub(super) async fn return_to_mac(
    State(team): State<Team>,
    auth: Auth,
    Json(body): Json<ReturnRequest>,
) -> ApiResult<impl IntoResponse> {
    let id = Uuid::parse_str(&body.code).map_err(|_| ApiError::missing())?;
    // The ID in Safari's Handoff URL is not a bearer credential.
    let key = id.to_string();
    let account = auth.user.id.clone();
    let entry: Return = team.db.run(move |conn| {
        let blob = conn.query_row(
            "SELECT payload FROM call_transfers WHERE id=?1 AND kind='return' AND account=?2 AND expires>?3",
            params![key,account,now()], |r| r.get::<_,Vec<u8>>(0),
        ).optional()?.ok_or_else(ApiError::missing)?;
        serde_json::from_slice(&blob).map_err(ApiError::internal)
    }).await?;
    let encrypted = livekit::encrypted_room(&entry.room);
    if encrypted && (!body.encrypted_handoff || entry.call_id.is_none()) {
        return Err(update_required());
    }
    let kit = team.livekit.as_ref().ok_or_else(ApiError::unavailable)?;
    verify_room(
        &team.db,
        auth.hash,
        entry.conversation.clone(),
        entry.room.clone(),
    )
    .await?;
    if !kit
        .participant_active(&entry.room, &entry.phone_identity)
        .await
        .map_err(|_| ApiError::unavailable())?
    {
        return Err(ApiError::missing());
    }
    verify_room(
        &team.db,
        auth.hash,
        entry.conversation.clone(),
        entry.room.clone(),
    )
    .await?;
    // Joining with the same identity would kick the original Mac before Safari verifies media.
    if encrypted
        && kit
            .participant_active(&entry.room, &auth.user.id)
            .await
            .map_err(|_| ApiError::unavailable())?
    {
        return Err(ApiError(
            StatusCode::CONFLICT,
            "Дождитесь завершения переноса на iPhone",
        ));
    }
    let join = kit
        .join_returning_mac(
            &entry.room,
            &auth.user.id,
            &auth.user.name,
            &format!("kowrk-return:{id}"),
        )
        .map_err(|_| ApiError::unavailable())?;
    Ok((
        NO_STORE,
        Json(MacTicket {
            join,
            conversation_id: entry.conversation,
            call_id: entry.call_id,
            handoff_identity: encrypted.then_some(entry.phone_identity),
        }),
    ))
}

pub(super) async fn return_page(Path(id): Path<String>) -> ApiResult<impl IntoResponse> {
    let id = Uuid::parse_str(&id).map_err(|_| ApiError::missing())?;
    Ok((
        [
            (header::CACHE_CONTROL, "no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
            (
                header::CONTENT_SECURITY_POLICY,
                "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'",
            ),
        ],
        Html(include_str!("../../web/handoff-return.html").replace("{{id}}", &id.to_string())),
    ))
}

pub(super) async fn page() -> impl IntoResponse {
    (
        [
            (header::CACHE_CONTROL, "no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
            (
                header::CONTENT_SECURITY_POLICY,
                "default-src 'none'; script-src 'self' https://cdn.jsdelivr.net; worker-src 'self'; connect-src 'self' wss: https: ws://127.0.0.1:* http://127.0.0.1:*; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'",
            ),
            (
                header::HeaderName::from_static("permissions-policy"),
                "microphone=(self), camera=()",
            ),
        ],
        Html(include_str!("../../web/handoff.html")),
    )
}

pub(super) async fn script() -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "text/javascript; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        include_str!("../../web/handoff.js"),
    )
}

pub(super) async fn worker() -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "text/javascript; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        include_str!("../../web/vendor/livekit-handoff-worker.js"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn durable_phone_ticket_is_single_use_and_expires() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        conn.execute_batch(include_str!("schema.sql")).unwrap();
        let entry = Transfer {
            auth_hash: [0; 32],
            user: User {
                id: "user".into(),
                name: "User".into(),
            },
            conversation: "team".into(),
            room: "room".into(),
            identity: "phone".into(),
            call_id: None,
        };
        let deadline = now() + LIFETIME;
        store(
            &mut conn,
            "phone",
            "first",
            "user",
            "team",
            deadline,
            &serde_json::to_vec(&entry).unwrap(),
        )
        .unwrap();
        assert!(take_phone(&mut conn, "first", deadline, false).is_err());
        assert!(take_phone(&mut conn, "first", deadline - 1, false).is_ok());
        assert!(take_phone(&mut conn, "first", deadline - 1, false).is_err());
    }
}
