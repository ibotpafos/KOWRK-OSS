use super::{ApiError, ApiResult, Auth, Event, MessageKind, Post, StoredMessage, Team, db};
use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
};
use rusqlite::{TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct Item {
    text: String,
    done: bool,
}

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct Checklist {
    revision: i64,
    title: String,
    items: Vec<Item>,
}

impl Checklist {
    pub(super) fn as_text(&self) -> String {
        let mut text = self.title.clone();
        for item in &self.items {
            text.push_str(if item.done { "\n☑ " } else { "\n☐ " });
            text.push_str(&item.text);
        }
        text
    }
}

#[derive(Deserialize)]
pub(super) struct Create {
    client_id: String,
    #[serde(default)]
    title: String,
    items: Vec<String>,
}

impl Create {
    fn validate(self) -> ApiResult<(String, Checklist)> {
        let id = Uuid::parse_str(&self.client_id)
            .map_err(|_| ApiError::bad("Неверный ID списка задач"))?;
        let title = self.title.trim();
        if title.len() > 120 || title.chars().any(char::is_control) {
            return Err(ApiError::bad(
                "Слишком длинное или неверное название списка",
            ));
        }
        if !(1..=20).contains(&self.items.len()) {
            return Err(ApiError::bad("Добавьте от 1 до 20 задач"));
        }
        let items = self
            .items
            .iter()
            .map(|text| {
                let text = text.trim();
                if text.is_empty() || text.len() > 240 || text.chars().any(char::is_control) {
                    return Err(ApiError::bad("Проверьте длину и текст каждой задачи"));
                }
                Ok(Item {
                    text: text.to_owned(),
                    done: false,
                })
            })
            .collect::<ApiResult<Vec<_>>>()?;
        Ok((
            id.to_string(),
            Checklist {
                title: if title.is_empty() {
                    "Список задач"
                } else {
                    title
                }
                .to_owned(),
                items,
                revision: 0,
            },
        ))
    }
}

pub(super) async fn create(
    State(team): State<Team>,
    auth: Auth,
    Path(conversation_id): Path<String>,
    Json(body): Json<Create>,
) -> ApiResult<Json<StoredMessage>> {
    let (client_id, checklist) = body.validate()?;
    let (message, members, created) = team
        .db
        .run(move |conn| {
            let user = db::user_for_token(conn, &auth.hash)?;
            db::add_message(
                conn,
                &user,
                Post {
                    conversation_id,
                    client_id,
                    kind: MessageKind::Text,
                    text: Some(checklist.as_text()),
                    attachment_id: None,
                    checklist: Some(checklist),
                },
            )
        })
        .await?;
    if message.checklist.is_none() {
        return Err(ApiError(
            StatusCode::CONFLICT,
            "Этот ID уже занят сообщением",
        ));
    }
    if created {
        team.broadcast(
            Event::Message {
                message: message.clone(),
            },
            members,
            None,
        );
    }
    Ok(Json(message))
}

pub(super) async fn state(
    State(team): State<Team>,
    auth: Auth,
    Path((id, seq)): Path<(String, i64)>,
) -> ApiResult<Json<StoredMessage>> {
    team.db
        .run(move |conn| {
            db::recipients(conn, &id, &auth.user.id)?;
            db::checklist_message(conn, &id, seq)
        })
        .await
        .map(Json)
}

#[derive(Deserialize)]
pub(super) struct Toggle {
    item: usize,
    done: bool,
}

pub(super) async fn toggle(
    State(team): State<Team>,
    auth: Auth,
    Path((id, seq)): Path<(String, i64)>,
    Json(body): Json<Toggle>,
) -> ApiResult<Json<StoredMessage>> {
    let (message, members, changed) = team
        .db
        .run(move |conn| {
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let user = db::user_for_token(&tx, &auth.hash)?;
            let members = db::recipients(&tx, &id, &user.id)?;
            let mut message = db::checklist_message(&tx, &id, seq)?;
            let checklist = message.checklist.as_mut().ok_or_else(ApiError::missing)?;
            let item = checklist
                .items
                .get_mut(body.item)
                .ok_or_else(|| ApiError::bad("Нет такой задачи"))?;
            if item.done == body.done {
                return Ok((message, members, false));
            }
            item.done = body.done;
            checklist.revision += 1;
            let data = serde_json::to_string(checklist).map_err(ApiError::internal)?;
            let text = checklist.as_text();
            tx.execute(
                "UPDATE message_checklists SET data=?3 WHERE conversation=?1 AND seq=?2",
                params![id, seq, data],
            )?;
            tx.execute(
                "UPDATE messages SET text=?3 WHERE conversation=?1 AND seq=?2",
                params![id, seq, text],
            )?;
            tx.commit()?;
            message.text = Some(text);
            Ok((message, members, true))
        })
        .await?;
    if changed {
        team.broadcast(
            Event::Checklist {
                message: message.clone(),
            },
            members,
            None,
        );
    }
    Ok(Json(message))
}
