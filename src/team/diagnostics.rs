use axum::{
    Json,
    extract::State,
    http::{StatusCode, header},
    response::IntoResponse,
};
use rusqlite::params;
use serde::{Deserialize, Serialize};

use super::{ApiError, ApiResult, Auth, Team, db, now, require_owner};

const RETENTION: i64 = 14 * 24 * 3600;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum Kind {
    AppStarted,
    AudioDeviceChanged,
    CallStarted,
    CallConnected,
    CallReconnecting,
    CallReconnected,
    CallDisconnected,
    CallEnded,
    WorkspaceDisconnected,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Event {
    kind: Kind,
    time: i64,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Report {
    version: [u16; 3],
    build: u32,
    macos: [u16; 3],
    events: Vec<Event>,
}

#[derive(Serialize)]
struct InboxItem {
    id: i64,
    received_at: i64,
    report: Report,
}

pub(super) async fn submit(
    State(team): State<Team>,
    auth: Auth,
    Json(report): Json<Report>,
) -> ApiResult<impl IntoResponse> {
    let received = now();
    if report.events.len() > 64
        || report
            .events
            .iter()
            .any(|event| !(1..=received + 86400).contains(&event.time))
    {
        return Err(ApiError::bad("Некорректный диагностический отчёт"));
    }
    let payload = serde_json::to_string(&report).map_err(ApiError::internal)?;
    let id = team
        .db
        .run(move |conn| {
            let tx = conn.transaction()?;
            let reporter = db::user_for_token(&tx, &auth.hash)?.id;
            if tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM diagnostic_reports WHERE reporter=?1 AND received_at>?2)",
                params![reporter, received - 60],
                |row| row.get::<_, bool>(0),
            )? {
                return Err(ApiError(StatusCode::TOO_MANY_REQUESTS, "Повторите отправку через минуту"));
            }
            tx.execute(
                "INSERT INTO diagnostic_reports(reporter, received_at, payload) VALUES (?1, ?2, ?3)",
                params![reporter, received, payload],
            )?;
            let id = tx.last_insert_rowid();
            tx.execute(
                "DELETE FROM diagnostic_reports WHERE id IN
                 (SELECT id FROM diagnostic_reports ORDER BY id DESC LIMIT -1 OFFSET 100)",
                [],
            )?;
            tx.commit()?;
            Ok(id)
        })
        .await?;
    Ok((StatusCode::CREATED, Json(serde_json::json!({ "id": id }))))
}

pub(super) async fn inbox(State(team): State<Team>, auth: Auth) -> ApiResult<impl IntoResponse> {
    require_owner(&team, &auth).await?;
    let reports = team
        .db
        .run(|conn| {
            let mut query = conn.prepare(
                "SELECT id, received_at, payload FROM diagnostic_reports
                 WHERE received_at>=?1 ORDER BY id DESC LIMIT 20",
            )?;
            let rows = query.query_map([now() - RETENTION], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get::<_, String>(2)?))
            })?;
            rows.map(|row| {
                let (id, received_at, payload) = row?;
                Ok(InboxItem {
                    id,
                    received_at,
                    report: serde_json::from_str(&payload).map_err(ApiError::internal)?,
                })
            })
            .collect::<ApiResult<Vec<_>>>()
        })
        .await?;
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(reports)))
}

pub(super) async fn prune(team: &Team) -> ApiResult<()> {
    team.db
        .run(|conn| {
            conn.execute(
                "DELETE FROM diagnostic_reports WHERE received_at<?1",
                [now() - RETENTION],
            )?;
            Ok(())
        })
        .await
}
