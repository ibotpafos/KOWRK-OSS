use std::{
    ffi::CString,
    io,
    os::unix::ffi::OsStrExt,
    path::{Path as FsPath, PathBuf},
    sync::{Arc, Mutex},
    time::SystemTime,
};

use axum::{
    Json,
    body::Body,
    extract::{Multipart, Path, State},
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
};
use rusqlite::{OptionalExtension, params};
use tokio::{
    fs,
    io::{AsyncReadExt, AsyncWriteExt},
};
use tokio_util::io::ReaderStream;
use uuid::Uuid;

use super::{ApiError, ApiResult, Attachment, Auth, FileKind, Team, VoiceWaveform, db, now};

pub const MAX_FILE: u64 = 50 * 1024 * 1024;
const MAX_VOICE: u64 = 8 * 1024 * 1024;
const DISK_RESERVE: u64 = 256 * 1024 * 1024;

struct UploadSpace {
    in_flight: Arc<Mutex<u64>>,
    bytes: u64,
}

impl Drop for UploadSpace {
    fn drop(&mut self) {
        *self.in_flight.lock().unwrap() -= self.bytes;
    }
}

fn free_bytes(path: &FsPath) -> io::Result<u64> {
    let path = CString::new(path.as_os_str().as_bytes())?;
    let mut stat = std::mem::MaybeUninit::<libc::statvfs>::uninit();
    // statvfs initializes the structure only on success.
    if unsafe { libc::statvfs(path.as_ptr(), stat.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let stat = unsafe { stat.assume_init() };
    Ok(u64::try_from(u128::from(stat.f_bavail) * u128::from(stat.f_frsize)).unwrap_or(u64::MAX))
}

fn has_upload_space(available: u64, in_flight: u64, bytes: u64) -> bool {
    available >= DISK_RESERVE.saturating_add(in_flight).saturating_add(bytes)
}

struct StagedFile(Option<PathBuf>);
impl StagedFile {
    fn renamed(&mut self, path: PathBuf) {
        self.0 = Some(path);
    }
    fn commit(self) {
        let mut file = self;
        file.0 = None;
    }
}
impl Drop for StagedFile {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            let _ = std::fs::remove_file(path);
        }
    }
}

struct UploadSlot<'a> {
    team: &'a Team,
    user: String,
}
impl Drop for UploadSlot<'_> {
    fn drop(&mut self) {
        let mut uploads = self.team.uploads.lock().unwrap();
        let empty = if let Some(running) = uploads.get_mut(&self.user) {
            *running -= 1;
            *running == 0
        } else {
            false
        };
        if empty {
            uploads.remove(&self.user);
        }
    }
}

pub async fn upload(
    State(team): State<Team>,
    auth: Auth,
    Path(conversation): Path<String>,
    headers: HeaderMap,
    mut multipart: Multipart,
) -> ApiResult<Json<Attachment>> {
    let who = auth.user.id.clone();
    let id = conversation.clone();
    team.db
        .run(move |conn| db::recipients(conn, &id, &who))
        .await?;
    {
        let mut uploads = team.uploads.lock().unwrap();
        let running = uploads.entry(auth.user.id.clone()).or_default();
        if *running >= 2 {
            return Err(ApiError(
                StatusCode::TOO_MANY_REQUESTS,
                "Слишком много загрузок",
            ));
        }
        *running += 1;
    }
    let _slot = UploadSlot {
        team: &team,
        user: auth.user.id.clone(),
    };

    let field = multipart
        .next_field()
        .await
        .map_err(multipart_error)?
        .ok_or_else(|| ApiError::bad("Укажите тип вложения"))?;
    if field.name() != Some("kind") {
        return Err(ApiError::bad("Укажите тип вложения"));
    }
    let kind = match field.text().await.map_err(multipart_error)?.as_str() {
        "file" => FileKind::File,
        "voice" => FileKind::Voice,
        _ => return Err(ApiError::bad("Неизвестный тип вложения")),
    };
    let waveform = if let Some(value) = headers.get("x-kowrk-voice-waveform") {
        let invalid = || ApiError::bad("Неверная звуковая волна");
        if kind != FileKind::Voice || value.len() > 384 {
            return Err(invalid());
        }
        let waveform: VoiceWaveform =
            serde_json::from_slice(value.as_bytes()).map_err(|_| invalid())?;
        if !(1..=300_000).contains(&waveform.duration_ms)
            || !(1..=64).contains(&waveform.samples.len())
        {
            return Err(invalid());
        }
        Some(waveform)
    } else {
        None
    };
    let mut field = multipart
        .next_field()
        .await
        .map_err(multipart_error)?
        .ok_or_else(|| ApiError::bad("Выберите файл"))?;
    if field.name() != Some("file") {
        return Err(ApiError::bad("Выберите файл"));
    }
    let name = field
        .file_name()
        .map(|s| s.rsplit(['/', '\\']).next().unwrap_or(""))
        .unwrap_or("");
    if name.len() > 240
        || name.is_empty()
        || matches!(name, "." | "..")
        || name.chars().any(char::is_control)
    {
        return Err(ApiError::bad("Неверное имя файла"));
    }
    let name = name.to_owned();
    let limit = if kind == FileKind::Voice {
        MAX_VOICE
    } else {
        MAX_FILE
    };
    let in_flight = team.upload_space.clone();
    let directory = team.files.clone();
    let _space = tokio::task::spawn_blocking(move || {
        let mut reserved = in_flight.lock().unwrap();
        let available = free_bytes(&directory).map_err(ApiError::internal)?;
        if !has_upload_space(available, *reserved, limit) {
            eprintln!(
                "KOWRK attachment storage low: {available} bytes free, {} reserved for uploads",
                *reserved
            );
            return Err(ApiError(
                StatusCode::INSUFFICIENT_STORAGE,
                "На сервере мало места для вложений",
            ));
        }
        *reserved += limit;
        drop(reserved);
        Ok(UploadSpace {
            in_flight,
            bytes: limit,
        })
    })
    .await
    .map_err(ApiError::internal)??;
    let id = Uuid::new_v4().simple().to_string();
    let temporary = team.files.join(format!(".{id}.part"));
    let final_path = team.files.join(&id);
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temporary)
        .await
        .map_err(ApiError::internal)?;
    let mut stage = StagedFile(Some(temporary.clone()));
    let mut size = 0;
    while let Some(chunk) = field.chunk().await.map_err(multipart_error)? {
        size += chunk.len() as u64;
        if size > limit {
            return Err(too_large());
        }
        file.write_all(&chunk).await.map_err(ApiError::internal)?;
    }
    drop(field);
    if multipart
        .next_field()
        .await
        .map_err(multipart_error)?
        .is_some()
    {
        return Err(ApiError::bad("Одно вложение за запрос"));
    }
    if kind == FileKind::Voice {
        let mut header = [0; 12];
        let mut voice = fs::File::open(&temporary)
            .await
            .map_err(ApiError::internal)?;
        if voice.read_exact(&mut header).await.is_err() || &header[4..8] != b"ftyp" {
            return Err(ApiError::bad("Голосовая заметка должна быть в формате M4A"));
        }
    }
    file.sync_data().await.map_err(ApiError::internal)?;
    drop(file);
    let attachment = Attachment {
        id,
        name,
        size: size as i64,
        kind,
        waveform,
    };
    let record = attachment.clone();
    team.db
        .run(move |conn| {
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let user = db::user_for_token(&tx, &auth.hash)?;
            db::recipients(&tx, &conversation, &user.id)?;
            std::fs::rename(&temporary, &final_path).map_err(ApiError::internal)?;
            stage.renamed(final_path);
            tx.execute(
                "INSERT INTO attachments VALUES(?1,?2,?3,?4,?5,?6,?7)",
                params![
                    record.id,
                    conversation,
                    user.id,
                    record.name,
                    record.size,
                    record.kind.as_str(),
                    now()
                ],
            )?;
            if let Some(waveform) = record.waveform {
                tx.execute(
                    "INSERT INTO attachment_waveforms(attachment,duration_ms,samples) VALUES(?1,?2,?3)",
                    params![record.id, waveform.duration_ms, waveform.samples],
                )?;
            }
            tx.commit()?;
            stage.commit();
            Ok(())
        })
        .await?;
    Ok(Json(attachment))
}

pub async fn download(
    State(team): State<Team>,
    auth: Auth,
    Path(id): Path<String>,
) -> ApiResult<Response> {
    if id.len() != 32 || Uuid::parse_str(&id).is_err() {
        return Err(ApiError::missing());
    }
    let key = id.clone();
    let (name, size) = team
        .db
        .run(move |conn| {
            conn.query_row(
                "SELECT a.name,a.size FROM attachments a JOIN messages m ON m.attachment=a.id
             JOIN conversations c ON c.id=m.conversation
             WHERE a.id=?1 AND (c.id='team' OR c.a=?2 OR c.b=?2)",
                params![key, auth.user.id],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)),
            )
            .optional()?
            .ok_or_else(ApiError::missing)
        })
        .await?;
    let file = fs::File::open(team.files.join(id))
        .await
        .map_err(ApiError::internal)?;
    let escaped: String = name.bytes().map(|b| format!("%{b:02X}")).collect();
    let headers = [
        (header::CONTENT_TYPE, "application/octet-stream".to_owned()),
        (header::CONTENT_LENGTH, size.to_string()),
        (
            header::CONTENT_DISPOSITION,
            format!("attachment; filename*=UTF-8''{escaped}"),
        ),
        (header::CACHE_CONTROL, "private, no-store".to_owned()),
        (header::X_CONTENT_TYPE_OPTIONS, "nosniff".to_owned()),
    ];
    Ok((headers, Body::from_stream(ReaderStream::new(file))).into_response())
}

fn too_large() -> ApiError {
    ApiError(
        StatusCode::PAYLOAD_TOO_LARGE,
        "Вложение превышает допустимый размер",
    )
}

fn multipart_error(error: axum::extract::multipart::MultipartError) -> ApiError {
    if error.status() == StatusCode::PAYLOAD_TOO_LARGE {
        too_large()
    } else {
        ApiError::bad("Не удалось прочитать вложение")
    }
}

pub async fn prune(team: &Team) -> ApiResult<()> {
    let at = SystemTime::now();
    let directory = team.files.clone();
    let scan = directory.clone();
    let candidates = tokio::task::spawn_blocking(move || old_upload_files(&scan, at))
        .await
        .map_err(ApiError::internal)??;
    team.db
        .run(move |conn| prune_directory(conn, &directory, at, candidates))
        .await
}

fn prune_directory(
    conn: &mut rusqlite::Connection,
    directory: &FsPath,
    at: SystemTime,
    candidates: Vec<(String, bool)>,
) -> ApiResult<()> {
    let cutoff = at
        .duration_since(SystemTime::UNIX_EPOCH)
        .map_err(ApiError::internal)?
        .as_secs() as i64
        - 30 * 86400;
    let expired = {
        let mut query = conn.prepare(
            "SELECT id FROM attachments WHERE created_at < ?1
             AND NOT EXISTS(SELECT 1 FROM messages WHERE attachment=attachments.id)",
        )?;
        query
            .query_map([cutoff], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
    };
    for id in expired {
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let still_unused: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM attachments a WHERE id=?1 AND created_at<?2
             AND NOT EXISTS(SELECT 1 FROM messages m WHERE m.attachment=a.id))",
            params![id, cutoff],
            |r| r.get(0),
        )?;
        if still_unused {
            remove_if_present(&directory.join(&id))?;
            tx.execute("DELETE FROM attachments WHERE id=?1", [&id])?;
        }
        tx.commit()?;
    }

    let recorded = |conn: &rusqlite::Connection, name: &str| {
        conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM attachments WHERE id=?1)",
            [name],
            |r| r.get::<_, bool>(0),
        )
    };
    for (name, partial) in candidates {
        if !partial && recorded(conn, &name)? {
            continue;
        }
        // Holding the write lock excludes an upload's rename-and-insert transaction.
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if partial || !recorded(&tx, &name)? {
            remove_if_present(&directory.join(name))?;
        }
        tx.commit()?;
    }
    Ok(())
}

fn old_upload_files(directory: &FsPath, at: SystemTime) -> ApiResult<Vec<(String, bool)>> {
    let mut candidates = Vec::new();
    for entry in std::fs::read_dir(directory).map_err(ApiError::internal)? {
        let entry = entry.map_err(ApiError::internal)?;
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let partial = name.starts_with('.') && name.ends_with(".part");
        let final_file = name.len() == 32
            && Uuid::parse_str(&name).is_ok_and(|id| id.simple().to_string() == name);
        if !partial && !final_file {
            continue;
        }
        let metadata = match entry.metadata() {
            Ok(metadata) if metadata.is_file() => metadata,
            Ok(_) => continue,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(ApiError::internal(error)),
        };
        if at
            .duration_since(metadata.modified().map_err(ApiError::internal)?)
            .is_ok_and(|age| age.as_secs() > 86400)
        {
            candidates.push((name, partial));
        }
    }
    Ok(candidates)
}

fn remove_if_present(path: &FsPath) -> ApiResult<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(ApiError::internal(error)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cleanup_reconciles_old_orphans_without_removing_recorded_or_recent_files() {
        let directory = std::env::temp_dir().join(format!("kowrk-prune-{}", Uuid::new_v4()));
        std::fs::create_dir(&directory).unwrap();
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        conn.execute_batch(include_str!("schema.sql")).unwrap();
        let at = SystemTime::now();
        let old = at - std::time::Duration::from_secs(2 * 86400);
        let orphan = Uuid::new_v4().simple().to_string();
        let recent = Uuid::new_v4().simple().to_string();
        let recorded = Uuid::new_v4().simple().to_string();
        let expired = Uuid::new_v4().simple().to_string();
        for name in [
            &orphan,
            &recent,
            &recorded,
            &expired,
            ".old.part",
            ".recent.part",
            "unrelated.txt",
        ] {
            let file = std::fs::File::create(directory.join(name)).unwrap();
            if name != &recent && name != ".recent.part" {
                file.set_times(std::fs::FileTimes::new().set_modified(old))
                    .unwrap();
            }
        }
        // Recorded files referenced by history survive, regardless of age.
        conn.execute(
            "INSERT INTO members(email,sub,name) VALUES('owner@example.test','owner','Owner')",
            [],
        )
        .unwrap();
        for (id, created) in [(&recorded, 1_i64), (&expired, 1)] {
            conn.execute(
                "INSERT INTO attachments VALUES(?1,'team','owner','File',0,'file',?2)",
                params![id, created],
            )
            .unwrap();
        }
        conn.execute(
            "INSERT INTO messages VALUES('team',1,'message','owner','file',NULL,?1,1)",
            [&recorded],
        )
        .unwrap();
        // An unlink failure must retain the database row so the next pass can retry.
        std::fs::remove_file(directory.join(&expired)).unwrap();
        std::fs::create_dir(directory.join(&expired)).unwrap();
        assert!(
            prune_directory(
                &mut conn,
                &directory,
                at,
                old_upload_files(&directory, at).unwrap()
            )
            .is_err()
        );
        assert_eq!(
            conn.query_row(
                "SELECT count(*) FROM attachments WHERE id=?1",
                [&expired],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            1
        );
        std::fs::remove_dir(directory.join(&expired)).unwrap();
        std::fs::File::create(directory.join(&expired)).unwrap();
        prune_directory(
            &mut conn,
            &directory,
            at,
            old_upload_files(&directory, at).unwrap(),
        )
        .unwrap();
        for name in [&recorded, &recent, ".recent.part", "unrelated.txt"] {
            assert!(directory.join(name).is_file(), "must preserve {name}");
        }
        for name in [&orphan, &expired, ".old.part"] {
            assert!(!directory.join(name).exists(), "must remove {name}");
        }
        assert_eq!(
            conn.query_row("SELECT count(*) FROM attachments", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn uploads_leave_space_for_database_and_other_in_flight_uploads() {
        let available = DISK_RESERVE + MAX_FILE;
        assert!(has_upload_space(available, 0, MAX_FILE));
        assert!(!has_upload_space(available - 1, 0, MAX_FILE));
        assert!(!has_upload_space(available, MAX_VOICE, MAX_FILE));
        assert!(free_bytes(FsPath::new(".")).is_ok());
    }
}
