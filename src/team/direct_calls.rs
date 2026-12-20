use super::{
    ApiError, ApiResult, Auth, Event, Team, db, handoff, livekit, load_refresh_rooms, now,
    refresh_rooms, room_ticket,
};
use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::{
    fs::{File, OpenOptions, TryLockError},
    time::Duration,
};
use uuid::Uuid;

const RING_TIMEOUT: i64 = 35;

struct Ring {
    id: String,
    room: String,
    caller: super::User,
    peers: (String, String),
    accepted: bool,
}

const SELECT: &str = "SELECT s.call_id,s.room,s.caller,s.caller_name,c.a,c.b,s.accepted,c.id
    FROM direct_call_state s JOIN conversations c ON c.id=s.conversation";

impl Ring {
    fn from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: row.get(0)?,
            room: row.get(1)?,
            caller: super::User {
                id: row.get(2)?,
                name: row.get(3)?,
            },
            peers: (row.get(4)?, row.get(5)?),
            accepted: row.get(6)?,
        })
    }

    fn event(&self, conversation: &str, status: &'static str) -> Event {
        Event::DirectCall {
            conversation_id: conversation.to_owned(),
            call_id: self.id.clone(),
            caller_id: self.caller.id.clone(),
            caller_name: self.caller.name.clone(),
            status,
            encrypted: livekit::encrypted_room(&self.room),
        }
    }

    fn notify(&self, team: &Team, conversation: &str, status: &'static str) {
        team.broadcast(
            self.event(conversation, status),
            Some(self.peers.clone()),
            None,
        );
    }
}

async fn open_call_lock(team: &Team, conversation: &str) -> ApiResult<File> {
    let id = Uuid::parse_str(conversation).map_err(|_| ApiError::missing())?;
    let dir = team.files.with_file_name("call-locks");
    tokio::task::spawn_blocking(move || -> std::io::Result<File> {
        std::fs::create_dir_all(&dir)?;
        OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(false)
            .open(dir.join(id.simple().to_string()))
    })
    .await
    .map_err(ApiError::internal)?
    .map_err(ApiError::internal)
}

// Keep the cross-process lock through media RPCs without occupying a blocking
// worker while another API generation holds it.
async fn lock_call(team: &Team, conversation: &str) -> ApiResult<File> {
    let file = open_call_lock(team, conversation).await?;
    let mut delay = Duration::from_millis(5);
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(TryLockError::WouldBlock) => {
                tokio::time::sleep(delay).await;
                delay = (delay * 2).min(Duration::from_millis(50));
            }
            Err(TryLockError::Error(error)) => return Err(ApiError::internal(error)),
        }
    }
}

pub(super) async fn try_lock_call(team: &Team, conversation: &str) -> Option<File> {
    let file = open_call_lock(team, conversation).await.ok()?;
    file.try_lock().ok()?;
    Some(file)
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Action {
    Ring,
    RingEncrypted,
    Accept,
    AcceptEncrypted,
    Ticket,
    TicketEncrypted,
    Decline,
    End,
}

#[derive(Deserialize)]
pub(super) struct Request {
    call_id: String,
    action: Action,
}

#[derive(Serialize)]
#[serde(untagged)]
pub(super) enum CallTicket {
    Desktop(livekit::Join),
    Phone(handoff::Ticket),
}

async fn ticket(
    team: &Team,
    auth: Auth,
    id: String,
    start: bool,
    call: &Ring,
) -> ApiResult<CallTicket> {
    let desktop = room_ticket(team, auth.clone(), id.clone(), start, Some(&call.room)).await?;
    if !auth.web {
        return Ok(CallTicket::Desktop(desktop));
    }
    let phone = handoff::phone_ticket(
        team,
        auth.user,
        id,
        call.room.clone(),
        format!("iphone-{}", Uuid::new_v4()),
        Some(call.id.clone()),
    )
    .await?;
    Ok(CallTicket::Phone(phone))
}

pub(super) async fn action(
    State(team): State<Team>,
    auth: Auth,
    Path(id): Path<String>,
    Json(request): Json<Request>,
) -> ApiResult<Json<Option<CallTicket>>> {
    let call_id = Uuid::parse_str(&request.call_id)
        .map_err(|_| ApiError::bad("Неверный ID звонка"))?
        .to_string();
    let kit = team.livekit.as_ref().ok_or_else(ApiError::unavailable)?;
    let q = id.clone();
    let sub = auth.user.id.clone();
    let peers = team
        .db
        .run(move |conn| db::call_target(conn, &q, &sub))
        .await?
        .0
        .ok_or_else(ApiError::missing)?;
    let _lock = lock_call(&team, &id).await?;
    if matches!(request.action, Action::Ring | Action::RingEncrypted) {
        reconcile_orphans(&team).await?;
        let rooms = load_refresh_rooms(&team, Some(peers.clone())).await?;
        if !rooms.is_empty() {
            let scoped = team.clone();
            let _ = tokio::spawn(async move { refresh_rooms(&scoped, rooms, None).await }).await;
        }

        let prefix = if matches!(request.action, Action::RingEncrypted) {
            livekit::ENCRYPTED_ROOM_PREFIX
        } else {
            "kowrk-"
        };
        let room = format!("{prefix}{}", Uuid::new_v4().simple());
        let caller = auth.user;
        let (q, p, state) = (
            id.clone(),
            peers.clone(),
            (call_id.clone(), room.clone(), caller.clone()),
        );
        team.db.run(move |conn| {
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let user = db::user_for_token(&tx, &auth.hash)?;
            db::call_target(&tx, &q, &user.id)?;
            let at = now();
            let busy: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM direct_call_state s JOIN conversations c ON c.id=s.conversation
                 WHERE (s.accepted=1 OR s.deadline>?3) AND (c.a IN (?1,?2) OR c.b IN (?1,?2)))",
                params![p.0,p.1,at], |row| row.get(0))?;
            if busy { return Err(ApiError(StatusCode::CONFLICT, "Собеседник уже участвует в звонке")); }
            tx.execute("INSERT INTO direct_call_state(conversation,call_id,room,caller,caller_name,deadline)
                VALUES (?1,?2,?3,?4,?5,?6)
                ON CONFLICT(conversation) DO UPDATE SET call_id=excluded.call_id, room=excluded.room,
                caller=excluded.caller,caller_name=excluded.caller_name,deadline=excluded.deadline,accepted=0",
                params![q,state.0,state.1,state.2.id,state.2.name,at+RING_TIMEOUT])?;
            tx.commit()?;
            Ok(())
        }).await?;
        Ring {
            id: call_id,
            room,
            caller,
            peers,
            accepted: false,
        }
        .notify(&team, &id, "ringing");
        return Ok(Json(None));
    }

    let (q, wanted) = (id.clone(), call_id.clone());
    let call = team.db.run(move |conn| {
        conn.query_row(&format!("{SELECT} WHERE s.conversation=?1 AND s.call_id=?2 AND (s.accepted=1 OR s.deadline>?3)"),
            params![q,wanted,now()], Ring::from_row).optional()?.ok_or_else(ApiError::missing)
    }).await?;
    let encrypted = livekit::encrypted_room(&call.room);
    match request.action {
        Action::Accept | Action::Ticket if encrypted => {
            return Err(ApiError(
                StatusCode::CONFLICT,
                "Для защищённого звонка нужен обновлённый Коврик и общий код",
            ));
        }
        Action::AcceptEncrypted | Action::TicketEncrypted if !encrypted => {
            return Err(ApiError(
                StatusCode::CONFLICT,
                "Звонок не поддерживает сквозное шифрование",
            ));
        }
        _ => {}
    }
    let is_caller = auth.user.id == call.caller.id;
    match request.action {
        Action::Accept | Action::AcceptEncrypted if !is_caller && !call.accepted => {
            let ticket = ticket(&team, auth, id.clone(), true, &call).await?;
            let (q, active) = (id.clone(), call.id.clone());
            team.db.run(move |conn| {
                if conn.execute("UPDATE direct_call_state SET accepted=1 WHERE conversation=?1 AND call_id=?2", params![q,active])? != 1 {
                    return Err(ApiError::missing());
                }
                Ok(())
            }).await?;
            team.call_refresh.notify_one();
            call.notify(&team, &id, "accepted");
            Ok(Json(Some(ticket)))
        }
        Action::Ticket | Action::TicketEncrypted if call.accepted => {
            ticket(&team, auth, id, false, &call)
                .await
                .map(|ticket| Json(Some(ticket)))
        }
        Action::Ticket | Action::TicketEncrypted if is_caller => Ok(Json(None)),
        Action::End | Action::Decline
            if matches!(request.action, Action::End) || !is_caller && !call.accepted =>
        {
            let (q, active, room, accepted) = (
                id.clone(),
                call.id.clone(),
                call.room.clone(),
                call.accepted,
            );
            team.db.run(move |conn| {
                let tx = conn.transaction()?;
                if accepted && tx.execute(
                    "UPDATE conversations SET call_room=NULL,call_started=0 WHERE id=?1 AND call_room=?2",
                    params![q,room])? > 0 {
                    tx.execute("INSERT OR IGNORE INTO retired_rooms(room,conversation) VALUES(?1,?2)", params![room,q])?;
                }
                tx.execute("DELETE FROM direct_call_state WHERE conversation=?1 AND call_id=?2", params![q,active])?;
                tx.commit()?;
                Ok(())
            }).await?;
            call.notify(
                &team,
                &id,
                if matches!(request.action, Action::Decline) {
                    "declined"
                } else {
                    "ended"
                },
            );
            if call.accepted && kit.delete(&call.room).await.is_ok() {
                let _ = team
                    .db
                    .run(move |conn| {
                        conn.execute("DELETE FROM retired_rooms WHERE room=?1", [call.room])?;
                        Ok(())
                    })
                    .await;
            }
            Ok(Json(None))
        }
        _ => Err(ApiError::missing()),
    }
}

pub(super) async fn incoming(team: &Team, user: &str) -> Option<Event> {
    let user = user.to_owned();
    team.db.run(move |conn| {
        let mut stmt = conn.prepare(&format!(
            "{SELECT} WHERE s.accepted=0 AND s.deadline>?1 AND s.caller<>?2 AND (c.a=?2 OR c.b=?2) LIMIT 1"
        ))?;
        let mut rows = stmt.query(params![now(),user])?;
        let Some(row) = rows.next()? else { return Ok(None) };
        Ok(Some(Ring::from_row(row)?.event(&row.get::<_, String>(7)?, "ringing")))
    }).await.ok().flatten()
}

pub(super) async fn expire(team: &Team) -> ApiResult<()> {
    reconcile_orphans(team).await?;
    let expired = team
        .db
        .run(move |conn| {
            let mut q = conn.prepare(
                "SELECT conversation FROM direct_call_state WHERE accepted=0 AND deadline<=?1",
            )?;
            Ok(q.query_map([now()], |row| row.get(0))?
                .collect::<rusqlite::Result<Vec<String>>>()?)
        })
        .await?;
    for id in expired {
        // The next expiry tick can retry a call still being accepted.
        if let Some(_lock) = try_lock_call(team, &id).await {
            finish_expired(team, &id).await;
        }
    }
    Ok(())
}

fn clear_room(
    conn: &mut rusqlite::Connection,
    conversation: &str,
    room: &str,
    retired: bool,
) -> ApiResult<(Option<Ring>, bool)> {
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let call = tx
        .query_row(
            &format!("{SELECT} WHERE s.conversation=?1 AND s.accepted=1 AND s.room=?2"),
            params![conversation, room],
            Ring::from_row,
        )
        .optional()?;
    if retired {
        tx.execute("DELETE FROM retired_rooms WHERE room=?1", [room])?;
    } else {
        tx.execute(
            "UPDATE conversations SET call_started=0,call_room=NULL WHERE id=?1 AND call_room=?2",
            params![conversation, room],
        )?;
    }
    if let Some(call) = &call {
        tx.execute(
            "DELETE FROM direct_call_state WHERE conversation=?1 AND call_id=?2",
            params![conversation, call.id],
        )?;
    }
    let inactive = tx.query_row(
        "SELECT call_room IS NULL FROM conversations WHERE id=?1",
        [conversation],
        |r| r.get(0),
    )?;
    tx.commit()?;
    Ok((call, inactive))
}

pub(super) async fn room_ended(
    team: &Team,
    conversation: &str,
    room: &str,
    retired: bool,
) -> ApiResult<bool> {
    let (q, name) = (conversation.to_owned(), room.to_owned());
    let (call, inactive) = team
        .db
        .run(move |conn| clear_room(conn, &q, &name, retired))
        .await?;
    if let Some(call) = call {
        call.notify(team, conversation, "ended");
    }
    Ok(inactive)
}

fn orphan_calls(conn: &mut rusqlite::Connection) -> ApiResult<Vec<(String, Ring)>> {
    const ORPHANED: &str = "s.accepted=1 AND c.call_room IS NOT s.room
        AND NOT EXISTS(SELECT 1 FROM retired_rooms r WHERE r.room=s.room)";
    let found: bool = conn
        .prepare_cached(&format!("SELECT EXISTS({SELECT} WHERE {ORPHANED})"))?
        .query_row([], |row| row.get(0))?;
    if !found {
        return Ok(Vec::new());
    }

    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let calls = {
        let mut query = tx.prepare(&format!("{SELECT} WHERE {ORPHANED}"))?;
        query
            .query_map([], |r| Ok((r.get::<_, String>(7)?, Ring::from_row(r)?)))?
            .collect::<rusqlite::Result<Vec<_>>>()?
    };
    for (conversation, call) in &calls {
        tx.execute(
            "DELETE FROM direct_call_state WHERE conversation=?1 AND call_id=?2",
            params![conversation, call.id],
        )?;
    }
    tx.commit()?;
    Ok(calls)
}

async fn reconcile_orphans(team: &Team) -> ApiResult<()> {
    let ended = team.db.run(orphan_calls).await?;
    for (conversation, call) in ended {
        call.notify(team, &conversation, "ended");
    }
    Ok(())
}

async fn finish_expired(team: &Team, conversation: &str) {
    let q = conversation.to_owned();
    let result = team
        .db
        .run(move |conn| {
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let condition = "s.conversation=?1 AND s.accepted=0 AND s.deadline<=?2";
            let call = tx
                .query_row(
                    &format!("{SELECT} WHERE {condition}"),
                    params![q, now()],
                    Ring::from_row,
                )
                .optional()?;
            if let Some(call) = &call {
                tx.execute(
                    "DELETE FROM direct_call_state WHERE conversation=?1 AND call_id=?2",
                    params![q, call.id],
                )?;
            }
            tx.commit()?;
            Ok(call)
        })
        .await;
    if let Ok(Some(call)) = result {
        call.notify(team, conversation, "missed");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[test]
    fn busy_call_keeps_other_calls_and_database_responsive() {
        let directory = std::env::temp_dir().join(format!("kowrk-lock-{}", Uuid::new_v4()));
        let elapsed = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .max_blocking_threads(2)
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let team = Team::from_env(directory.clone(), tokio::sync::watch::channel(false).1)
                    .unwrap();
                let busy = Uuid::new_v4().simple().to_string();
                let held = lock_call(&team, &busy).await.unwrap();
                let waiters: Vec<_> = (0..16)
                    .map(|_| {
                        let (team, busy) = (team.clone(), busy.clone());
                        tokio::spawn(async move { drop(lock_call(&team, &busy).await.unwrap()) })
                    })
                    .collect();
                tokio::time::sleep(Duration::from_millis(50)).await;
                assert!(waiters.iter().all(|waiter| !waiter.is_finished()));

                let (elapsed, ()) = tokio::join!(
                    async {
                        let start = Instant::now();
                        team.db
                            .run(|conn| {
                                assert_eq!(
                                    conn.query_row("SELECT 1", [], |row| row.get::<_, i64>(0))?,
                                    1
                                );
                                Ok(())
                            })
                            .await
                            .unwrap();
                        let _other = lock_call(&team, &Uuid::new_v4().simple().to_string())
                            .await
                            .unwrap();
                        start.elapsed()
                    },
                    async {
                        tokio::time::sleep(Duration::from_millis(400)).await;
                        drop(held);
                        for waiter in waiters {
                            waiter.await.unwrap();
                        }
                    }
                );
                elapsed
            });
        std::fs::remove_dir_all(directory).unwrap();
        println!("Independent call and SQLite read under 16 lock waiters: {elapsed:?}");
        assert!(elapsed < Duration::from_millis(400));
    }

    fn database() -> rusqlite::Connection {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        conn.execute_batch(include_str!("schema.sql")).unwrap();
        conn
    }

    fn call(conn: &rusqlite::Connection, id: &str, visible_room: Option<&str>, accepted: bool) {
        for suffix in ["a", "b"] {
            conn.execute(
                "INSERT INTO members(email,sub,name) VALUES(?1,?1,'Fixture')",
                [format!("{id}-{suffix}")],
            )
            .unwrap();
        }
        conn.execute(
            "INSERT INTO conversations(id,a,b,call_room,call_started) VALUES(?1,?2,?3,?4,1)",
            params![id, format!("{id}-a"), format!("{id}-b"), visible_room],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO direct_call_state VALUES(?1,?1,?2,'caller','Caller',?3,?4)",
            params![id, format!("room-{id}"), accepted, now() + 60],
        )
        .unwrap();
    }

    #[test]
    fn call_target_requires_enabled_participants_and_keeps_chat_access_rules() {
        let conn = database();
        call(&conn, "direct", Some("room-direct"), true);
        let peers = Some(("direct-a".to_owned(), "direct-b".to_owned()));
        for participant in ["direct-a", "direct-b"] {
            assert_eq!(
                db::call_target(&conn, "direct", participant).unwrap(),
                (peers.clone(), Some("room-direct".to_owned()))
            );
        }
        assert!(matches!(
            db::call_target(&conn, "direct", "outsider"),
            Err(ApiError(StatusCode::NOT_FOUND, _))
        ));
        assert_eq!(
            db::call_target(&conn, "team", "direct-a").unwrap(),
            (None, None)
        );
        conn.execute("UPDATE members SET enabled=0 WHERE sub='direct-b'", [])
            .unwrap();
        assert!(matches!(
            db::call_target(&conn, "direct", "direct-a"),
            Err(ApiError(StatusCode::NOT_FOUND, _))
        ));
        assert_eq!(db::recipients(&conn, "direct", "direct-a").unwrap(), peers);

        conn.execute("UPDATE conversations SET b=a WHERE id='direct'", [])
            .unwrap();
        assert!(matches!(
            db::call_target(&conn, "direct", "direct-a"),
            Err(ApiError(StatusCode::NOT_FOUND, _))
        ));
    }

    #[test]
    fn room_cleanup_is_atomic_and_does_not_clear_a_new_room() {
        let mut conn = database();
        call(&conn, "same", Some("room-same"), true);
        conn.execute_batch(
            "CREATE TRIGGER fail_cleanup BEFORE DELETE ON direct_call_state BEGIN
            SELECT RAISE(ABORT,'fixture interruption'); END",
        )
        .unwrap();
        assert!(clear_room(&mut conn, "same", "room-same", false).is_err());
        assert_eq!(
            conn.query_row(
                "SELECT call_room FROM conversations WHERE id='same'",
                [],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
            "room-same"
        );
        conn.execute_batch("DROP TRIGGER fail_cleanup").unwrap();
        let (ended, inactive) = clear_room(&mut conn, "same", "room-same", false).unwrap();
        assert!(ended.is_some() && inactive);
        assert_eq!(
            conn.query_row("SELECT count(*) FROM direct_call_state", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );

        call(&conn, "newer", Some("new-room"), true);
        let (ended, inactive) = clear_room(&mut conn, "newer", "old-room", false).unwrap();
        assert!(ended.is_none() && !inactive);
        assert_eq!(
            conn.query_row(
                "SELECT call_room FROM conversations WHERE id='newer'",
                [],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
            "new-room"
        );
    }

    #[test]
    fn orphan_reconciliation_preserves_live_pending_and_retiring_calls() {
        let mut conn = database();
        call(&conn, "orphan", None, true);
        call(&conn, "live", Some("room-live"), true);
        call(&conn, "pending", None, false);
        call(&conn, "retiring", None, true);
        conn.execute(
            "INSERT INTO retired_rooms VALUES('room-retiring','retiring')",
            [],
        )
        .unwrap();
        let ended = orphan_calls(&mut conn).unwrap();
        assert_eq!(ended.len(), 1);
        assert_eq!(ended[0].0, "orphan");
        assert!(orphan_calls(&mut conn).unwrap().is_empty());
        assert_eq!(
            conn.query_row("SELECT count(*) FROM direct_call_state", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            3
        );
        let (ended, inactive) = clear_room(&mut conn, "retiring", "room-retiring", true).unwrap();
        assert!(ended.is_some() && inactive);
        assert_eq!(
            conn.query_row("SELECT count(*) FROM retired_rooms", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }

    #[test]
    fn empty_orphan_scan_can_run_while_another_process_writes() {
        let directory = std::env::temp_dir().join(format!("kowrk-orphans-{}", Uuid::new_v4()));
        std::fs::create_dir(&directory).unwrap();
        let path = directory.join("team.sqlite3");
        let writer = rusqlite::Connection::open(&path).unwrap();
        writer.execute_batch("PRAGMA journal_mode=WAL;").unwrap();
        writer.execute_batch(include_str!("schema.sql")).unwrap();
        let mut reader = rusqlite::Connection::open(&path).unwrap();
        reader.busy_timeout(Duration::ZERO).unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        let scanned = orphan_calls(&mut reader);
        drop(reader);
        drop(writer);
        std::fs::remove_dir_all(directory).unwrap();
        assert!(scanned.unwrap().is_empty());
    }
}
