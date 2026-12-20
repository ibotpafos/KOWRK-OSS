use std::{path::Path, sync::Arc};

use rusqlite::{Connection, OptionalExtension, Row, params};
use tokio::sync::Mutex;
use uuid::Uuid;

use super::{
    ApiError, ApiResult, Attachment, Conversation, FileKind, Member, MessageKind, Post,
    StoredMessage, User, VoiceWaveform, email, now,
};

#[derive(Clone)]
pub struct Db {
    writer: Arc<Mutex<Connection>>,
    reader: Arc<Mutex<Connection>>,
    search_reader: Arc<Mutex<Connection>>,
}

impl Db {
    pub fn open(dir: &Path) -> anyhow::Result<Self> {
        std::fs::create_dir_all(dir.join("attachments"))?;
        let path = dir.join("team.sqlite3");
        let conn = Connection::open(&path)?;
        conn.busy_timeout(std::time::Duration::from_secs(4))?;
        conn.execute_batch(
            "PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;",
        )?;
        conn.execute_batch(include_str!("schema.sql"))?;
        let open_reader = || -> rusqlite::Result<Connection> {
            let db =
                Connection::open_with_flags(&path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            db.busy_timeout(std::time::Duration::from_secs(4))?;
            Ok(db)
        };
        let search_reader = open_reader()?;
        // Unicode-aware case folding for search; SQLite lower() only folds ASCII.
        search_reader.create_scalar_function(
            "text_matches",
            2,
            rusqlite::functions::FunctionFlags::SQLITE_UTF8
                | rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC,
            |ctx| {
                let text = ctx.get_raw(0).as_str().unwrap_or_default().to_lowercase();
                let needle = ctx.get_raw(1).as_str().unwrap_or_default();
                Ok(!needle.is_empty() && text.contains(needle))
            },
        )?;
        Ok(Self {
            writer: Arc::new(Mutex::new(conn)),
            reader: Arc::new(Mutex::new(open_reader()?)),
            search_reader: Arc::new(Mutex::new(search_reader)),
        })
    }

    pub async fn run<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut Connection) -> ApiResult<T> + Send + 'static,
    ) -> ApiResult<T> {
        // Wait asynchronously so queued requests never occupy Tokio's blocking workers.
        let mut db = self.writer.clone().lock_owned().await;
        tokio::task::spawn_blocking(move || f(&mut db))
            .await
            .map_err(ApiError::internal)?
    }

    pub async fn read<T: Send + 'static>(
        &self,
        f: impl FnOnce(&Connection) -> ApiResult<T> + Send + 'static,
    ) -> ApiResult<T> {
        let db = self.reader.clone().lock_owned().await;
        tokio::task::spawn_blocking(move || f(&db))
            .await
            .map_err(ApiError::internal)?
    }

    pub async fn search(
        &self,
        sub: String,
        query: String,
        direct_only: bool,
    ) -> ApiResult<Vec<StoredMessage>> {
        let reader = self.search_reader.clone().lock_owned().await;
        tokio::task::spawn_blocking(move || search(&reader, &sub, &query, direct_only))
            .await
            .map_err(ApiError::internal)?
    }
}

pub type Members = Option<(String, String)>;

pub fn recipients(conn: &Connection, id: &str, sub: &str) -> ApiResult<Members> {
    let row: Option<(Option<String>, Option<String>)> = conn
        .prepare_cached(
            "SELECT a,b FROM conversations WHERE id=?1 AND (id='team' OR a=?2 OR b=?2)",
        )?
        .query_row(params![id, sub], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?;
    let (a, b) = row.ok_or(ApiError::missing())?;
    Ok(a.zip(b))
}

pub enum SessionLifetime {
    Temporary,
    UntilRevoked,
}

pub fn call_target(conn: &Connection, id: &str, sub: &str) -> ApiResult<(Members, Option<String>)> {
    let mut query = conn.prepare_cached(
        "SELECT c.a,c.b,c.call_room FROM conversations c
         WHERE c.id=?1 AND (c.id='team' OR c.a=?2 OR c.b=?2)
           AND (c.a IS NULL OR c.b IS NULL OR (
               SELECT COUNT(*) FROM members WHERE enabled=1 AND sub IN(c.a,c.b)
           )=2)",
    )?;
    query
        .query_row(params![id, sub], |row| {
            let a: Option<String> = row.get(0)?;
            let b: Option<String> = row.get(1)?;
            Ok((a.zip(b), row.get(2)?))
        })
        .optional()?
        .ok_or_else(ApiError::missing)
}

pub fn attach_session(
    conn: &mut Connection,
    sub: &str,
    name: &str,
    mail: &str,
    hash: &[u8],
    lifetime: SessionLifetime,
) -> ApiResult<()> {
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let linked: Option<String> = tx
        .query_row(
            "SELECT email FROM members WHERE sub=?1 AND enabled=1",
            [sub],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(linked_email) = linked {
        tx.execute(
            "UPDATE members SET name=?1 WHERE email=?2",
            params![name, linked_email],
        )?;
    } else if tx.execute(
        "UPDATE OR IGNORE members SET sub=?1,name=?2 WHERE email=?3 AND enabled=1 AND sub IS NULL",
        params![sub, name, mail],
    )? == 0
    {
        return Err(ApiError::forbidden());
    }
    let issued_at = now();
    let expires = match lifetime {
        SessionLifetime::Temporary => issued_at + 7 * 86400,
        SessionLifetime::UntilRevoked => i64::MAX,
    };
    tx.execute("DELETE FROM sessions WHERE expires <= ?1", [issued_at])?;
    tx.execute(
        "INSERT INTO sessions VALUES(?1,?2,?3)",
        params![hash, sub, expires],
    )?;
    tx.commit()?;
    Ok(())
}

pub fn user_for_token(conn: &Connection, hash: &[u8]) -> ApiResult<User> {
    conn.prepare_cached(
        "SELECT m.sub,m.name FROM sessions s JOIN members m ON m.sub=s.sub
         WHERE s.token=?1 AND m.enabled=1 AND s.expires>?2",
    )?
    .query_row(params![hash, now()], |r| {
        Ok(User {
            id: r.get(0)?,
            name: r.get(1)?,
        })
    })
    .optional()?
    .ok_or(ApiError::unauthorized())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::StatusCode;

    #[tokio::test]
    async fn session_lookup_reads_committed_state_while_writer_is_busy() {
        let dir = std::env::temp_dir().join(format!("kowrk-db-{}", Uuid::new_v4()));
        let db = Db::open(&dir).unwrap();
        let (started, ready) = tokio::sync::oneshot::channel();
        let (release, wait) = tokio::sync::oneshot::channel();
        let write = tokio::spawn({
            let db = db.clone();
            async move {
                db.run(move |conn| {
                    member_command(conn, "invite", "member@example.test")?;
                    attach_session(
                        conn,
                        "member",
                        "Member",
                        "member@example.test",
                        &[1; 32],
                        SessionLifetime::UntilRevoked,
                    )?;
                    let tx = conn.transaction()?;
                    tx.execute("DELETE FROM sessions", [])?;
                    started.send(()).unwrap();
                    wait.blocking_recv().unwrap();
                    tx.commit()?;
                    Ok(())
                })
                .await
            }
        });
        ready.await.unwrap();
        let lookup = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            super::super::lookup(&db, [1; 32]),
        )
        .await;
        release.send(()).unwrap();
        write.await.unwrap().unwrap();
        assert!(super::super::lookup(&db, [1; 32]).await.is_err());
        drop(db);
        std::fs::remove_dir_all(dir).unwrap();
        assert_eq!(lookup.unwrap().unwrap().id, "member");
    }

    #[tokio::test]
    async fn search_does_not_hold_the_writer() {
        let dir = std::env::temp_dir().join(format!("kowrk-db-{}", uuid::Uuid::new_v4()));
        let db = Db::open(&dir).unwrap();
        let reader = db.search_reader.lock().await;
        let search = tokio::spawn({
            let db = db.clone();
            async move { db.search("member".into(), "fixture".into(), false).await }
        });
        let write = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            db.run(|conn| {
                conn.execute_batch("CREATE TABLE fixture(id INTEGER PRIMARY KEY)")?;
                Ok(())
            }),
        )
        .await;
        assert!(!search.is_finished());
        drop(reader);
        assert!(search.await.unwrap().unwrap().is_empty());
        drop(db);
        std::fs::remove_dir_all(dir).unwrap();
        write.unwrap().unwrap();
    }

    #[test]
    fn remembered_session_survives_expiry_cleanup_and_respects_access_revocation() {
        let mut conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(include_str!("schema.sql")).unwrap();
        let mail = "member@example.test";
        member_command(&mut conn, "invite", mail).unwrap();
        let persistent = [1_u8; 32];
        let temporary = [2_u8; 32];
        let next = [3_u8; 32];
        attach_session(
            &mut conn,
            "member",
            "Member",
            mail,
            &persistent,
            SessionLifetime::UntilRevoked,
        )
        .unwrap();
        attach_session(
            &mut conn,
            "member",
            "Member",
            mail,
            &temporary,
            SessionLifetime::Temporary,
        )
        .unwrap();
        let expires_at = |hash: &[u8]| {
            conn.query_row(
                "SELECT expires FROM sessions WHERE token=?1",
                [hash],
                |row| row.get::<_, i64>(0),
            )
            .unwrap()
        };
        assert_eq!(expires_at(&persistent), i64::MAX);
        assert!((now() + 6 * 86400..=now() + 7 * 86400).contains(&expires_at(&temporary)));

        conn.execute(
            "UPDATE sessions SET expires=?1 WHERE token=?2",
            params![now(), temporary.as_slice()],
        )
        .unwrap();
        attach_session(
            &mut conn,
            "member",
            "Member",
            mail,
            &next,
            SessionLifetime::Temporary,
        )
        .unwrap();
        assert!(user_for_token(&conn, &temporary).is_err());
        assert_eq!(user_for_token(&conn, &persistent).unwrap().id, "member");
        member_command(&mut conn, "revoke", mail).unwrap();
        assert!(matches!(
            user_for_token(&conn, &persistent),
            Err(ApiError(StatusCode::UNAUTHORIZED, _))
        ));
    }
}

pub fn email_for(conn: &Connection, sub: &str) -> ApiResult<Option<String>> {
    Ok(conn
        .query_row(
            "SELECT email FROM members WHERE sub=?1 AND enabled=1",
            [sub],
            |r| r.get(0),
        )
        .optional()?)
}

pub fn members(conn: &Connection) -> ApiResult<Vec<Member>> {
    let mut query =
        conn.prepare("SELECT email, COALESCE(name, email), enabled FROM members ORDER BY email")?;
    Ok(query
        .query_map([], |r| {
            Ok(Member {
                email: r.get(0)?,
                name: r.get(1)?,
                enabled: r.get::<_, i64>(2)? != 0,
            })
        })?
        .collect::<rusqlite::Result<_>>()?)
}

pub fn member_command(conn: &mut Connection, verb: &str, mail: &str) -> ApiResult<Vec<String>> {
    let mail = email(mail)?;
    if verb == "invite" {
        conn.execute(
            "INSERT INTO members(email) VALUES(?1) ON CONFLICT(email) DO UPDATE SET enabled=1",
            [mail],
        )?;
        return Ok(Vec::new());
    }
    if verb != "revoke" {
        return Err(ApiError::bad(
            "Используйте members invite или members revoke",
        ));
    }
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    tx.execute("UPDATE members SET enabled=0 WHERE email=?1", [&mail])?;
    let sub: Option<String> = tx
        .query_row(
            "SELECT sub FROM members WHERE email=?1 AND sub IS NOT NULL",
            [&mail],
            |r| r.get(0),
        )
        .optional()?;
    let mut rooms = Vec::new();
    if let Some(sub) = sub {
        tx.execute("DELETE FROM sessions WHERE sub=?1", [&sub])?;
        let affected = "id='team' OR a=?1 OR b=?1";
        // A self-hosted SFU can refresh join tokens. Retire room names when access changes.
        rooms = tx
            .prepare(&format!(
                "SELECT call_room FROM conversations WHERE call_room IS NOT NULL AND ({affected})"
            ))?
            .query_map([&sub], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        tx.execute(&format!(
            "INSERT OR IGNORE INTO retired_rooms SELECT call_room,id FROM conversations WHERE call_room IS NOT NULL AND ({affected})"
        ), [&sub])?;
        tx.execute(
            &format!("UPDATE conversations SET call_started=0,call_room=NULL WHERE {affected}"),
            [&sub],
        )?;
    }
    tx.commit()?;
    Ok(rooms)
}

pub(super) struct RefreshRoom {
    pub conversation: String,
    pub peers: Members,
    pub name: String,
    pub accepted_direct_call: bool,
}

fn refresh_room(row: &Row<'_>) -> rusqlite::Result<RefreshRoom> {
    let a: Option<String> = row.get(1)?;
    let b: Option<String> = row.get(2)?;
    Ok(RefreshRoom {
        conversation: row.get(0)?,
        peers: a.zip(b),
        name: row.get(3)?,
        accepted_direct_call: row.get(4)?,
    })
}

pub(super) fn retired_call_rooms(conn: &Connection) -> ApiResult<Vec<RefreshRoom>> {
    let mut query = conn.prepare_cached(
        "SELECT c.id,c.a,c.b,r.room,0 FROM retired_rooms r
         JOIN conversations c ON c.id=r.conversation",
    )?;
    Ok(query
        .query_map([], refresh_room)?
        .collect::<rusqlite::Result<_>>()?)
}

pub(super) fn rooms_for_refresh(
    conn: &Connection,
    cutoff: i64,
    peers: Option<&(String, String)>,
) -> ApiResult<Vec<RefreshRoom>> {
    const ACTIVE: &str = "SELECT c.id,c.a,c.b,c.call_room,
         EXISTS(SELECT 1 FROM direct_call_state s WHERE s.conversation=c.id AND s.room=c.call_room AND s.accepted=1)
         FROM conversations c
         WHERE c.call_room IS NOT NULL AND c.call_started <= ?1";
    let (sql, args) = if let Some((a, b)) = peers {
        (
            format!(
                "{ACTIVE} AND c.call_room IN (
                    SELECT s.room FROM direct_call_state s JOIN conversations p ON p.id=s.conversation
                    WHERE s.accepted=1 AND (p.a IN (?2,?3) OR p.b IN (?2,?3))
                )"
            ),
            vec![&cutoff as &dyn rusqlite::ToSql, a, b],
        )
    } else {
        (ACTIVE.to_owned(), vec![&cutoff as &dyn rusqlite::ToSql])
    };
    let mut query = conn.prepare_cached(&sql)?;
    Ok(query
        .query_map(args.as_slice(), refresh_room)?
        .collect::<rusqlite::Result<_>>()?)
}

pub fn listing(conn: &Connection, sub: &str) -> ApiResult<Vec<Conversation>> {
    let mut query = conn.prepare_cached(
        "SELECT c.id,COALESCE(m.name,'Общий чат'), c.call_started, COALESCE(r.seq,0), m.sub,
             (SELECT COUNT(*) FROM messages x
              WHERE x.conversation=c.id AND x.seq>COALESCE(mine.seq,0) AND x.sender<>?1),
             COALESCE((SELECT x.created_at FROM messages x
                       WHERE x.conversation=c.id ORDER BY x.seq DESC LIMIT 1),0) AS updated
         FROM conversations c LEFT JOIN members m ON m.sub=CASE WHEN c.a=?1 THEN c.b ELSE c.a END
         LEFT JOIN conversation_reads r ON r.conversation=c.id AND r.reader=m.sub
         LEFT JOIN conversation_reads mine ON mine.conversation=c.id AND mine.reader=?1
         WHERE c.id='team' OR c.a=?1 OR c.b=?1
         ORDER BY updated DESC, c.id != 'team', 2, c.id",
    )?;
    Ok(query
        .query_map([sub], |r| {
            let id: String = r.get(0)?;
            Ok(Conversation {
                kind: if id == "team" { "team" } else { "direct" },
                id,
                title: r.get(1)?,
                call_active: r.get::<_, i64>(2)? > 0,
                peer_read: r.get(3)?,
                peer_id: r.get(4)?,
                unread: r.get(5)?,
                updated_at: r.get(6)?,
            })
        })?
        .collect::<rusqlite::Result<_>>()?)
}

pub fn direct(conn: &Connection, us: &str, them: &str) -> ApiResult<Conversation> {
    if us == them {
        return Err(ApiError::bad("Выберите другого участника"));
    }
    let name: String = conn
        .query_row(
            "SELECT name FROM members WHERE sub=?1 AND enabled=1",
            [them],
            |r| r.get(0),
        )
        .optional()?
        .ok_or(ApiError::missing())?;
    let (a, b) = if us < them { (us, them) } else { (them, us) };
    conn.execute(
        "INSERT OR IGNORE INTO conversations(id,a,b) VALUES(?1,?2,?3)",
        params![Uuid::new_v4().simple().to_string(), a, b],
    )?;
    conn.query_row(
        "SELECT c.id,c.call_started,COALESCE(r.seq,0),
             (SELECT COUNT(*) FROM messages x
              WHERE x.conversation=c.id AND x.seq>COALESCE(mine.seq,0) AND x.sender<>?1),
             COALESCE((SELECT x.created_at FROM messages x
                       WHERE x.conversation=c.id ORDER BY x.seq DESC LIMIT 1),0)
         FROM conversations c
         LEFT JOIN conversation_reads r ON r.conversation=c.id AND r.reader=?4
         LEFT JOIN conversation_reads mine ON mine.conversation=c.id AND mine.reader=?1
         WHERE c.a=?2 AND c.b=?3",
        params![us, a, b, them],
        |r| {
            Ok(Conversation {
                id: r.get(0)?,
                call_active: r.get::<_, i64>(1)? > 0,
                title: name,
                kind: "direct",
                peer_read: r.get(2)?,
                peer_id: Some(them.into()),
                unread: r.get(3)?,
                updated_at: r.get(4)?,
            })
        },
    )
    .map_err(Into::into)
}

pub fn mark_read(
    conn: &Connection,
    id: &str,
    reader: &str,
    seq: i64,
) -> ApiResult<(Members, bool)> {
    let members = recipients(conn, id, reader)?;
    if members.is_none() {
        return Err(ApiError::bad("Статус прочтения доступен в личных чатах"));
    }
    let exists: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM messages WHERE conversation=?1 AND seq=?2 AND sender!=?3)",
        params![id, seq, reader],
        |row| row.get(0),
    )?;
    if !exists {
        return Err(ApiError::bad("Неверное сообщение для отметки о прочтении"));
    }
    let changed = conn.execute(
        "INSERT INTO conversation_reads(conversation,reader,seq) VALUES (?1,?2,?3)
         ON CONFLICT(conversation,reader) DO UPDATE SET seq=excluded.seq
         WHERE excluded.seq > conversation_reads.seq",
        params![id, reader, seq],
    )? != 0;
    Ok((members, changed))
}

const SELECT_MESSAGE: &str =
    "SELECT m.conversation,m.seq,m.client_id,m.sender,u.name,m.kind,m.text,
         a.id,a.name,a.size,a.kind,m.created_at,w.duration_ms,w.samples,cl.data
     FROM messages m JOIN members u ON m.sender=u.sub
     LEFT JOIN attachments a ON m.attachment=a.id
     LEFT JOIN attachment_waveforms w ON w.attachment=a.id
     LEFT JOIN message_checklists cl ON cl.conversation=m.conversation AND cl.seq=m.seq";

fn message_row(r: &Row<'_>) -> rusqlite::Result<StoredMessage> {
    let attachment = match r.get::<_, Option<String>>(7)? {
        Some(id) => Some(Attachment {
            id,
            name: r.get(8)?,
            size: r.get(9)?,
            kind: FileKind::parse(&r.get::<_, String>(10)?),
            waveform: match r.get::<_, Option<u32>>(12)? {
                Some(duration_ms) => Some(VoiceWaveform {
                    duration_ms,
                    samples: r.get(13)?,
                }),
                None => None,
            },
        }),
        None => None,
    };
    Ok(StoredMessage {
        conversation_id: r.get(0)?,
        seq: r.get(1)?,
        client_id: r.get(2)?,
        sender: User {
            id: r.get(3)?,
            name: r.get(4)?,
        },
        kind: MessageKind::parse(&r.get::<_, String>(5)?),
        text: r.get(6)?,
        attachment,
        checklist: r
            .get::<_, Option<String>>(14)?
            .map(|data| {
                serde_json::from_str(&data).map_err(|error| {
                    rusqlite::Error::FromSqlConversionFailure(
                        14,
                        rusqlite::types::Type::Text,
                        Box::new(error),
                    )
                })
            })
            .transpose()?,
        created_at: r.get(11)?,
    })
}

pub(super) fn checklist_message(conn: &Connection, id: &str, seq: i64) -> ApiResult<StoredMessage> {
    let query =
        format!("{SELECT_MESSAGE} WHERE m.conversation=?1 AND m.seq=?2 AND cl.data IS NOT NULL");
    conn.query_row(&query, params![id, seq], message_row)
        .optional()?
        .ok_or_else(ApiError::missing)
}

pub fn history(
    conn: &Connection,
    sub: &str,
    id: &str,
    before: Option<i64>,
    after: Option<i64>,
) -> ApiResult<Vec<StoredMessage>> {
    recipients(conn, id, sub)?;
    let (condition, cursor) = match (before, after) {
        (None, Some(after)) if after >= 0 => ("m.seq > ?2 ORDER BY m.seq ASC", after),
        (before, None) if before.is_none_or(|v| v >= 1) => {
            ("m.seq < ?2 ORDER BY m.seq DESC", before.unwrap_or(i64::MAX))
        }
        _ => return Err(ApiError::bad("Неверный диапазон истории")),
    };
    let query = format!("{SELECT_MESSAGE} WHERE m.conversation=?1 AND {condition} LIMIT 50");
    let mut out = conn
        .prepare_cached(&query)?
        .query_map(params![id, cursor], message_row)?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    if after.is_none() {
        out.reverse();
    }
    Ok(out)
}

fn search(
    conn: &Connection,
    sub: &str,
    query: &str,
    direct_only: bool,
) -> ApiResult<Vec<StoredMessage>> {
    let query = query.trim();
    if query.chars().count() < 2 || query.len() > 200 {
        return Ok(vec![]);
    }
    // At most 50 hits per chat can make the final page. Only probe long histories.
    // If the probe misses, scan forward instead of seeking backwards for every row.
    // IN deduplicates overlapping hits before loading attachments and checklists.
    let sql = format!(
        "{SELECT_MESSAGE} WHERE m.rowid IN (
             SELECT hit.rowid FROM conversations c CROSS JOIN messages hit
             WHERE ((?3=0 AND c.id='team') OR c.a=?2 OR c.b=?2)
               AND hit.rowid IN (
                   WITH recent AS MATERIALIZED (
                       SELECT id FROM (
                           SELECT rowid AS id, text FROM messages
                           WHERE c.last_seq>4096 AND conversation=c.id AND text IS NOT NULL
                           ORDER BY created_at DESC, seq DESC LIMIT 4096
                       ) WHERE text_matches(text, ?1) LIMIT 50
                   )
                   SELECT id FROM recent
                   UNION ALL
                   SELECT id FROM (
                       SELECT m.rowid AS id FROM (SELECT COUNT(*) AS n FROM recent)
                       CROSS JOIN messages m
                       WHERE n<50 AND m.conversation=c.id AND m.seq>0 AND text_matches(m.text, ?1)
                       ORDER BY m.created_at DESC, m.seq DESC LIMIT 50
                   )
               )
             ORDER BY hit.created_at DESC, hit.seq DESC, hit.rowid LIMIT 50
         )
         ORDER BY m.created_at DESC, m.seq DESC, m.rowid"
    );
    Ok(conn
        .prepare_cached(&sql)?
        .query_map(params![query.to_lowercase(), sub, direct_only], message_row)?
        .collect::<rusqlite::Result<Vec<_>>>()?)
}

pub fn add_message(
    conn: &mut Connection,
    user: &User,
    body: Post,
) -> ApiResult<(StoredMessage, Members, bool)> {
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let who = recipients(&tx, &body.conversation_id, &user.id)?;
    let lookup =
        format!("{SELECT_MESSAGE} WHERE m.conversation=?1 AND m.sender=?2 AND m.client_id=?3");
    let keys = params![body.conversation_id, user.id, body.client_id];
    if let Some(existing) = tx.query_row(&lookup, keys, message_row).optional()? {
        return Ok((existing, who, false));
    }
    let attachment_id = body.attachment_id.as_deref();
    match (body.kind, &body.text, attachment_id) {
        (MessageKind::Text, Some(text), None)
            if !text.trim().is_empty() && text.len() <= 16 * 1024 => {}
        (MessageKind::File | MessageKind::Voice, None, Some(id)) => {
            if tx.query_row(
                "SELECT 1 FROM attachments WHERE id=?1 AND conversation=?2 AND owner=?3 AND kind=?4
                 AND NOT EXISTS(SELECT 1 FROM messages WHERE attachment=?1)",
                params![id,body.conversation_id,user.id,body.kind.as_str()], |_| Ok(()),
            ).optional()?.is_none() { return Err(ApiError::bad("Вложение удалено")); }
        }
        _ => return Err(ApiError::bad("Проверьте текст или вложение сообщения")),
    }
    let seq: i64 = tx.query_row(
        "UPDATE conversations SET last_seq=last_seq+1 WHERE id=?1 RETURNING last_seq",
        [&body.conversation_id],
        |r| r.get(0),
    )?;
    tx.execute(
        "INSERT INTO messages VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
        params![
            body.conversation_id,
            seq,
            body.client_id,
            user.id,
            body.kind.as_str(),
            body.text,
            attachment_id,
            now()
        ],
    )?;
    if let Some(checklist) = body.checklist {
        let data = serde_json::to_string(&checklist).map_err(ApiError::internal)?;
        tx.execute(
            "INSERT INTO message_checklists(conversation,seq,data) VALUES(?1,?2,?3)",
            params![body.conversation_id, seq, data],
        )?;
    }
    let out = tx.query_row(&lookup, keys, message_row)?;
    tx.commit()?;
    Ok((out, who, true))
}
