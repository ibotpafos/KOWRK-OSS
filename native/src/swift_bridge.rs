//! The Rust worker runs for the lifetime of the desktop app.
use std::{
    collections::HashMap,
    ffi::c_void,
    future,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::{
    sync::mpsc,
    task::{AbortHandle, JoinHandle, JoinSet},
};

use crate::{
    auth::{self, Session, SessionFile},
    client::{
        self, Attachment, CallTicket, ChatMessage, Client, ConnectionEvent, Conversation, Kind,
        Member, SendMessage, User, VoiceWaveform, WireEvent,
    },
    outbox::{Entry, Outbox},
    private_storage,
};

type Callback = extern "C" fn(*mut c_void, *const u8, usize);

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Command {
    Login {
        request_id: String,
    },
    CancelLogin,
    SignOut,
    Lists,
    Members,
    DiagnosticsSubmit {
        report: Value,
    },
    DiagnosticsList,
    Member {
        verb: String,
        email: String,
    },
    Direct {
        user_id: String,
    },
    Call {
        conversation_id: String,
        request_id: String,
        start: bool,
    },
    CallHandoff {
        conversation_id: String,
        request_id: String,
        room: String,
        #[serde(default)]
        encrypted: bool,
    },
    CallReturn {
        handoff_code: String,
        request_id: String,
    },
    DirectCall {
        conversation_id: String,
        call_id: String,
        request_id: String,
        action: String,
    },
    History {
        conversation_id: String,
        request_id: String,
        before: Option<i64>,
        after: Option<i64>,
    },
    Search {
        query: String,
    },
    Read {
        conversation_id: String,
        seq: i64,
    },
    Send {
        conversation_id: String,
        text: String,
    },
    Checklist {
        conversation_id: String,
        request_id: String,
        checklist: ChecklistAction,
    },
    Upload {
        conversation_id: String,
        path: PathBuf,
        kind: Kind,
        waveform: Option<VoiceWaveform>,
    },
    Download {
        request_id: String,
        attachment: Attachment,
        path: PathBuf,
    },
    Retry {
        client_id: String,
    },
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum ChecklistAction {
    Create {
        client_id: String,
        title: String,
        items: Vec<String>,
    },
    Read {
        seq: i64,
    },
    Toggle {
        seq: i64,
        item: usize,
        done: bool,
    },
}

impl ChecklistAction {
    fn target(&self) -> (&'static str, Option<i64>) {
        match self {
            Self::Create { .. } => ("create", None),
            Self::Read { seq } => ("read", Some(*seq)),
            Self::Toggle { seq, .. } => ("toggle", Some(*seq)),
        }
    }
}

struct Handle {
    commands: mpsc::UnboundedSender<Command>,
    worker: thread::JoinHandle<()>,
}

#[unsafe(no_mangle)]
extern "C" fn kowrk_start(callback: Option<Callback>, context: *mut c_void) -> *mut c_void {
    let Some(callback) = callback else {
        return std::ptr::null_mut();
    };
    let context = context as usize;
    let (commands, rx) = mpsc::unbounded_channel();
    let worker = thread::Builder::new()
        .name("kowrk-core".into())
        .spawn(move || {
            let emit = move |event: Value| {
                if let Ok(data) = serde_json::to_vec(&event) {
                    callback(context as *mut c_void, data.as_ptr(), data.len());
                }
            };
            match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(runtime) => runtime.block_on(run(
                    rx,
                    emit,
                    private_storage::app_storage_directory("Sessions").ok(),
                )),
                Err(error) => emit(json!({"type":"fatal","message":error.to_string()})),
            }
        });
    worker.map_or(std::ptr::null_mut(), |worker| {
        Box::into_raw(Box::new(Handle { commands, worker })).cast()
    })
}

// Swift serializes access to the handle. Bytes must point to a readable buffer for this call.
#[unsafe(no_mangle)]
unsafe extern "C" fn kowrk_command(handle: *mut c_void, bytes: *const u8, len: usize) -> bool {
    if handle.is_null() || bytes.is_null() || len > 128 * 1024 {
        return false;
    }
    let handle = unsafe { &*handle.cast::<Handle>() };
    let data = unsafe { std::slice::from_raw_parts(bytes, len) };
    serde_json::from_slice(data).is_ok_and(|command| handle.commands.send(command).is_ok())
}

// Called once, outside the callback. The callback/context are quiescent on return.
#[unsafe(no_mangle)]
unsafe extern "C" fn kowrk_stop(handle: *mut c_void) {
    if !handle.is_null() {
        let Handle { commands, worker } = *unsafe { Box::from_raw(handle.cast::<Handle>()) };
        drop(commands);
        let _ = worker.join();
    }
}

#[derive(Deserialize)]
struct ReturnTicket {
    conversation_id: String,
    call_id: Option<String>,
    handoff_identity: Option<String>,
    #[serde(flatten)]
    ticket: CallTicket,
}

enum Job {
    Login(u64, Result<Session>),
    Restore(String, Result<User>),
    SignOut(Result<()>),
    Lists(Result<(Vec<User>, Vec<Conversation>)>),
    Members(Result<Vec<Member>>),
    DiagnosticSubmit(Result<Value>),
    DiagnosticInbox(Result<Vec<Value>>),
    Member(Result<()>),
    Direct(Result<Conversation>),
    Read(String, i64, Result<i64>),
    Call(String, Result<CallTicket>),
    DirectCall(String, Result<Option<CallTicket>>),
    CallHandoff(String, Result<(String, String, u64)>),
    CallReturn(String, Result<ReturnTicket>),
    Upload(String, Option<PathBuf>, Result<Attachment>),
    VoiceRetry(String, Result<Attachment>),
    Download(String, Result<PathBuf>),
    History {
        id: String,
        request_id: String,
        before: Option<i64>,
        after: Option<i64>,
        result: Result<Vec<ChatMessage>>,
    },
    Search {
        query: String,
        result: Result<Vec<ChatMessage>>,
    },
    Checklist {
        id: String,
        request_id: String,
        kind: &'static str,
        seq: Option<i64>,
        result: Result<ChatMessage>,
    },
}

struct Live {
    task: JoinHandle<()>,
    inbox: mpsc::UnboundedReceiver<ConnectionEvent>,
    outbox: mpsc::UnboundedSender<SendMessage>,
    connected: bool,
}

impl Drop for Live {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct Pending {
    entry: Entry,
    attempted: bool,
    rejected: bool,
    reuploading: bool,
}

impl Pending {
    fn new(entry: Entry) -> Self {
        Self {
            entry,
            attempted: false,
            rejected: false,
            reuploading: false,
        }
    }
}

struct Core<F> {
    client: Client,
    session: Option<Session>,
    session_file: Option<SessionFile>,
    outbox: Option<Outbox>,
    live: Option<Live>,
    login: Option<AbortHandle>,
    login_attempt: u64,
    signing_out: bool,
    jobs: JoinSet<Job>,
    pending: Vec<Pending>,
    uploads: HashMap<String, (Arc<AtomicU64>, u64)>,
    emit: F,
}

async fn run(
    mut commands: mpsc::UnboundedReceiver<Command>,
    emit: impl Fn(Value),
    session_directory: Option<std::path::PathBuf>,
) {
    let client = match Client::new() {
        Ok(client) => client,
        Err(error) => {
            emit(json!({"type":"fatal","message":error.to_string()}));
            return;
        }
    };
    let session_file = session_directory.map(|path| SessionFile::new(path, client.origin()));
    let restored = session_file.as_ref().map_or(Ok(None), SessionFile::load);
    let mut core = Core {
        session: None,
        session_file,
        outbox: None,
        pending: Vec::new(),
        client,
        live: None,
        login: None,
        login_attempt: 0,
        signing_out: false,
        jobs: JoinSet::new(),
        uploads: HashMap::new(),
        emit,
    };
    if let Ok(Some(token)) = restored {
        let client = core.client.clone();
        core.login = Some(core.jobs.spawn(async move {
            let result = auth::restore_user(&client, &token).await;
            Job::Restore(token, result)
        }));
    } else {
        core.publish_session();
        if restored.is_err() {
            (core.emit)(
                json!({"type":"error","message":"Не удалось прочитать локальную сессию. Войдите через gdmuz.com."}),
            );
        }
    }
    let mut progress = tokio::time::interval(Duration::from_millis(120));
    progress.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            cmd = commands.recv() => match cmd {
                Some(cmd) => core.command(cmd),
                None => break,
            },
            event = async {
                match &mut core.live {
                    Some(live) => live.inbox.recv().await,
                    None => future::pending().await,
                }
            } => match event {
                Some(event) => core.connection_event(event),
                None => core.live = None,
            },
            job = core.jobs.join_next(), if !core.jobs.is_empty() => {
                if let Some(Ok(job)) = job {
                    core.job(job);
                }
            },
            _ = progress.tick(), if !core.uploads.is_empty() => core.publish_progress(),
        }
    }
}

impl<F: Fn(Value)> Core<F> {
    fn publish_session(&mut self) {
        self.outbox = None;
        self.pending.clear();
        let legacy_outbox = self.session.is_some() && auth::has_legacy_outbox(&self.client);
        (self.emit)(
            json!({"type":"session","user":self.session.as_ref().map(|s| &s.user),
                   "legacy_outbox":legacy_outbox}),
        );
        if self.session.is_some() {
            let _ = self.open_outbox();
        }
        if let Some(session) = &self.session {
            let (outbox, rx) = mpsc::unbounded_channel();
            let (tx, inbox) = mpsc::unbounded_channel();
            let task = tokio::spawn(self.client.clone().events(session.token.clone(), rx, tx));
            self.live = Some(Live {
                task,
                inbox,
                outbox,
                connected: false,
            });
            self.command(Command::Lists);
        }
    }

    fn open_outbox(&mut self) -> Result<()> {
        if self.outbox.is_none() {
            let session = self.session.as_ref().context("Войдите в аккаунт")?;
            let scope = auth::outbox_key(self.client.origin(), &session.user.id);
            let (outbox, messages) = Outbox::open(&Outbox::directory()?, &scope, || {
                auth::load_keychain_outbox(&scope)
            })
            .context("Не удалось открыть локальную очередь сообщений")?;
            for entry in &messages {
                self.publish_pending("restored_pending", entry);
            }
            self.pending = messages.into_iter().map(Pending::new).collect();
            self.outbox = Some(outbox);
        }
        Ok(())
    }

    fn clear_session(&mut self) {
        self.session = None;
        self.live = None;
        self.jobs = JoinSet::new();
        self.login = None;
        self.signing_out = false;
        self.uploads.clear();
        self.publish_session();
    }

    fn forget_session(&self) -> Result<()> {
        if let (Some(file), Some(session)) = (&self.session_file, &self.session) {
            file.forget(&session.token)?;
        }
        Ok(())
    }

    fn persist_outbox(&self) -> Result<()> {
        self.save_outbox(
            &self
                .pending
                .iter()
                .map(|p| p.entry.clone())
                .collect::<Vec<_>>(),
        )
    }

    fn save_outbox(&self, messages: &[Entry]) -> Result<()> {
        self.outbox
            .as_ref()
            .context("Очередь сообщений недоступна")?
            .save(messages)
            .context("Не удалось сохранить локальную очередь сообщений")
    }

    fn command(&mut self, cmd: Command) {
        match cmd {
            Command::Login { request_id } if self.session.is_none() && self.login.is_none() => {
                let login = match auth::Login::prepare() {
                    Ok(login) => login,
                    Err(error) => {
                        (self.emit)(json!({"type":"login_error","message":error.to_string()}));
                        return;
                    }
                };
                let client = self.client.clone();
                let remember = self.session_file.is_some();
                self.login_attempt = self.login_attempt.wrapping_add(1);
                let attempt = self.login_attempt;
                (self.emit)(
                    json!({"type":"login_url","request_id":request_id,"login_url":login.url.as_str()}),
                );
                self.login = Some(self.jobs.spawn(async move {
                    Job::Login(attempt, login.finish(client, remember).await)
                }));
                return;
            }
            Command::CancelLogin => {
                if let Some(login) = self.login.take() {
                    login.abort();
                    if self.login_attempt == 0 {
                        self.publish_session();
                    }
                }
                return;
            }
            Command::SignOut => {
                if let Some(session) = &self.session
                    && !self.signing_out
                {
                    if !self.uploads.is_empty() {
                        (self.emit)(
                            json!({"type":"sign_out_error","message":"Дождитесь загрузки вложений и повторите выход."}),
                        );
                        return;
                    }
                    let (client, token) = (self.client.clone(), session.token.clone());
                    self.signing_out = true;
                    self.jobs
                        .spawn(async move { Job::SignOut(client.sign_out(&token).await) });
                }
                return;
            }
            _ => {}
        }
        let Some(session) = &self.session else { return };
        let (client, token) = (self.client.clone(), session.token.clone());
        match cmd {
            Command::CallReturn {
                handoff_code,
                request_id,
            } => {
                self.jobs.spawn(async move {
                    let result = async {
                        let code = uuid::Uuid::parse_str(&handoff_code)?;
                        let mut result: ReturnTicket = client
                            .post(
                                "/v1/call-handoff/return",
                                &token,
                                json!({"code":code.to_string(), "encrypted_handoff":true}),
                            )
                            .await?;
                        ensure!(
                            valid_conversation(&result.conversation_id),
                            "Неверный идентификатор диалога"
                        );
                        if let Some(id) = result.call_id.as_mut() {
                            *id = uuid::Uuid::parse_str(id)?.to_string();
                        }
                        Ok(result)
                    }
                    .await;
                    Job::CallReturn(request_id, result)
                });
            }
            Command::CallHandoff {
                conversation_id,
                request_id,
                room,
                encrypted,
            } => {
                self.jobs.spawn(async move {
                    #[derive(Deserialize)]
                    struct Link {
                        code: String,
                        identity: String,
                        expires_in: u64,
                    }
                    let result = async {
                        ensure!(
                            valid_conversation(&conversation_id),
                            "Неверный идентификатор диалога"
                        );
                        let link: Link = client
                            .post(
                                &format!("/v1/conversations/{conversation_id}/handoff"),
                                &token,
                                json!({ "room": room, "encrypted": encrypted }),
                            )
                            .await?;
                        let mut url = url::Url::parse(client.origin())?.join("/call-handoff")?;
                        let code = uuid::Uuid::parse_str(&link.code)?;
                        let fragment = if encrypted {
                            format!("e2ee/{code}")
                        } else {
                            code.to_string()
                        };
                        url.set_fragment(Some(&fragment));
                        Ok((url.into(), link.identity, link.expires_in))
                    }
                    .await;
                    Job::CallHandoff(request_id, result)
                });
            }
            Command::DirectCall {
                conversation_id,
                call_id,
                request_id,
                action,
            } => {
                self.jobs.spawn(async move {
                    let result = async {
                        ensure!(
                            valid_conversation(&conversation_id) && conversation_id != "team",
                            "Неверный идентификатор диалога"
                        );
                        let path = format!("/v1/conversations/{conversation_id}/ring");
                        if action == "end" {
                            return client
                                .end_direct_call(&path, &token, &call_id)
                                .await
                                .map(|()| None);
                        }
                        client
                            .post(&path, &token, json!({"call_id": call_id, "action": action}))
                            .await
                    }
                    .await;
                    Job::DirectCall(request_id, result)
                });
            }
            Command::Call {
                conversation_id: id,
                request_id,
                start,
            } => {
                self.jobs.spawn(async move {
                    let result = async {
                        ensure!(valid_conversation(&id), "Неверный идентификатор диалога");
                        client
                            .post(
                                &format!("/v1/conversations/{id}/call"),
                                &token,
                                json!({"start":start}),
                            )
                            .await
                    }
                    .await;
                    Job::Call(request_id, result)
                });
            }
            Command::Lists => {
                self.jobs.spawn(async move {
                    Job::Lists(tokio::try_join!(
                        client.get("/v1/users", &token),
                        client.get("/v1/conversations", &token)
                    ))
                });
            }
            Command::Members => {
                self.jobs
                    .spawn(async move { Job::Members(client.members(&token).await) });
            }
            Command::DiagnosticsSubmit { report } => {
                self.jobs.spawn(async move {
                    Job::DiagnosticSubmit(client.post("/v1/diagnostics", &token, report).await)
                });
            }
            Command::DiagnosticsList => {
                self.jobs.spawn(async move {
                    Job::DiagnosticInbox(client.get("/v1/diagnostics", &token).await)
                });
            }
            Command::Member { verb, email } => {
                self.jobs.spawn(async move {
                    let result = async {
                        ensure!(
                            !email.trim().is_empty()
                                && matches!(verb.as_str(), "invite" | "revoke"),
                            "Неверный запрос"
                        );
                        client.member(&token, &verb, &email).await
                    }
                    .await;
                    Job::Member(result)
                });
            }
            Command::Direct { user_id } => {
                self.jobs.spawn(async move {
                    Job::Direct(
                        client
                            .post(
                                "/v1/conversations/direct",
                                &token,
                                json!({"user_id":user_id}),
                            )
                            .await,
                    )
                });
            }
            Command::History {
                conversation_id: id,
                request_id,
                before,
                after,
            } => {
                self.jobs.spawn(async move {
                    let result = async {
                        ensure!(valid_conversation(&id), "Неверный идентификатор диалога");
                        let query = if let Some(seq) = before {
                            format!("?before={seq}")
                        } else if let Some(seq) = after {
                            format!("?after={seq}")
                        } else {
                            String::new()
                        };
                        client
                            .get(&format!("/v1/conversations/{id}/messages{query}"), &token)
                            .await
                    }
                    .await;
                    Job::History {
                        id,
                        request_id,
                        before,
                        after,
                        result,
                    }
                });
            }
            Command::Search { query } => {
                self.jobs.spawn(async move {
                    let result = async {
                        ensure!(query.trim().chars().count() >= 2, "Слишком короткий запрос");
                        client.search(&token, &query).await
                    }
                    .await;
                    Job::Search { query, result }
                });
            }
            Command::Read {
                conversation_id: id,
                seq,
            } => {
                self.jobs.spawn(async move {
                    let result = async {
                        ensure!(valid_conversation(&id), "Неверный идентификатор диалога");
                        client
                            .post(
                                &format!("/v1/conversations/{id}/read"),
                                &token,
                                json!({"seq":seq}),
                            )
                            .await
                    }
                    .await;
                    Job::Read(id, seq, result)
                });
            }
            Command::Send {
                conversation_id,
                text,
            } => {
                let queued = (|| {
                    ensure!(
                        valid_conversation(&conversation_id),
                        "Неверный идентификатор диалога"
                    );
                    ensure!(
                        self.pending.len() + self.uploads.len() < 128,
                        "Очередь отправки заполнена"
                    );
                    SendMessage::text(conversation_id.clone(), &text)
                })();
                match queued {
                    Ok(message) => self.enqueue(message, None, None),
                    Err(error) => (self.emit)(
                        json!({"type":"send_error","conversation_id":conversation_id,"message":error.to_string()}),
                    ),
                }
            }
            Command::Checklist {
                conversation_id: id,
                request_id,
                checklist,
            } => {
                self.jobs.spawn(async move {
                    let (kind, seq) = checklist.target();
                    let result = async {
                        ensure!(valid_conversation(&id), "Неверный идентификатор диалога");
                        ensure!(seq.is_none_or(|value| value > 0), "Список задач не найден");
                        let route = format!("/v1/conversations/{id}/checklists");
                        match checklist {
                            ChecklistAction::Create { client_id, title, items } => {
                                client.post(&route, &token, json!({ "client_id": client_id, "title": title, "items": items })).await
                            }
                            ChecklistAction::Read { seq } => client.get(&format!("{route}/{seq}"), &token).await,
                            ChecklistAction::Toggle { seq, item, done } => {
                                client.post(&format!("{route}/{seq}"), &token, json!({ "item":item, "done":done })).await
                            }
                        }
                    }.await;
                    Job::Checklist { id, request_id, kind, seq, result }
                });
            }
            Command::Upload {
                conversation_id,
                path,
                kind,
                waveform,
            } => {
                if self.signing_out {
                    (self.emit)(
                        json!({"type":"upload_error","conversation_id":conversation_id,
                        "message":"Дождитесь завершения выхода из аккаунта"}),
                    );
                    return;
                }
                if !valid_conversation(&conversation_id)
                    || !matches!(kind, Kind::File | Kind::Voice)
                    || self.pending.len() + self.uploads.len() >= 128
                    || self.uploads.contains_key(&conversation_id)
                {
                    (self.emit)(
                        json!({"type":"upload_error","conversation_id":conversation_id,
                        "message":"Не удалось добавить вложение в очередь"}),
                    );
                    return;
                }
                let progress = Arc::new(AtomicU64::new(0));
                self.uploads
                    .insert(conversation_id.clone(), (progress.clone(), 0));
                self.jobs.spawn(async move {
                    let result = client
                        .upload(
                            &conversation_id,
                            &token,
                            &path,
                            kind,
                            progress,
                            waveform.as_ref(),
                        )
                        .await;
                    Job::Upload(
                        conversation_id,
                        (kind == Kind::Voice).then_some(path),
                        result,
                    )
                });
            }
            Command::Download {
                request_id,
                attachment,
                path,
            } => {
                self.jobs.spawn(async move {
                    let result = async {
                        ensure!(
                            uuid::Uuid::parse_str(&attachment.id).is_ok()
                                && matches!(attachment.kind, Kind::File | Kind::Voice),
                            "Неверное вложение"
                        );
                        client
                            .download(&attachment, &token, path, Arc::default())
                            .await
                    }
                    .await;
                    Job::Download(request_id, result)
                });
            }
            Command::Retry { client_id } => {
                if let Some(p) = self.pending.iter_mut().find(|p| {
                    p.entry.message.client_id == client_id && p.rejected && !p.reuploading
                }) {
                    if p.entry.message.kind == Kind::Voice
                        && let Some(path) = self
                            .outbox
                            .as_ref()
                            .and_then(|outbox| outbox.voice_path(&client_id))
                    {
                        p.reuploading = true;
                        let conversation = p.entry.message.conversation_id.clone();
                        let waveform = p
                            .entry
                            .attachment
                            .as_ref()
                            .and_then(|item| item.waveform.clone());
                        self.jobs.spawn(async move {
                            let result = client
                                .upload(
                                    &conversation,
                                    &token,
                                    &path,
                                    Kind::Voice,
                                    Arc::default(),
                                    waveform.as_ref(),
                                )
                                .await;
                            Job::VoiceRetry(client_id, result)
                        });
                        return;
                    }
                    p.rejected = false;
                    p.attempted = false;
                }
                self.flush();
            }
            _ => {}
        }
    }

    fn enqueue(
        &mut self,
        message: SendMessage,
        attachment: Option<&Attachment>,
        voice: Option<PathBuf>,
    ) {
        let client_id = message.client_id.clone();
        let opened = self.open_outbox();
        self.enqueue_with(message, attachment, |core, messages| {
            opened?;
            let outbox = core
                .outbox
                .as_ref()
                .context("Очередь сообщений недоступна")?;
            if let Some(path) = &voice {
                outbox
                    .stage_voice(&client_id, path)
                    .context("Не удалось сохранить копию голосового сообщения")?;
            }
            let result = core.save_outbox(messages);
            if result.is_err() && voice.is_some() {
                outbox.remove_voice(&client_id);
            }
            result
        });
    }

    fn enqueue_with(
        &mut self,
        message: SendMessage,
        attachment: Option<&Attachment>,
        save: impl FnOnce(&Self, &[Entry]) -> Result<()>,
    ) {
        let entry = Entry {
            message,
            attachment: attachment.cloned(),
        };
        let mut saved: Vec<_> = self.pending.iter().map(|p| p.entry.clone()).collect();
        saved.push(entry.clone());
        if let Err(error) = save(self, &saved) {
            let kind = if attachment.is_some() {
                "upload_error"
            } else {
                "send_error"
            };
            (self.emit)(
                json!({"type":kind,"conversation_id":entry.message.conversation_id,
                              "message":format!("Сообщение не отправлено: {error}. Черновик сохранён.")}),
            );
            return;
        }
        self.publish_pending("queued", &entry);
        self.pending.push(Pending::new(entry));
        self.flush();
    }

    fn publish_pending(&self, event: &'static str, entry: &Entry) {
        let message = &entry.message;
        let attachment = entry.attachment.as_ref();
        (self.emit)(
            json!({"type":event,"conversation_id":message.conversation_id,
            "client_id":message.client_id,"text":message.text,"kind":message.kind,
            "name":attachment.map(|a| &a.name), "waveform":attachment.and_then(|a| a.waveform.as_ref())}),
        );
    }

    fn publish_progress(&mut self) {
        for (id, (progress, previous)) in &mut self.uploads {
            let bytes = progress.load(Ordering::Relaxed);
            if bytes != *previous {
                *previous = bytes;
                (self.emit)(json!({"type":"upload_progress","conversation_id":id,"bytes":bytes}));
            }
        }
    }

    fn job(&mut self, job: Job) {
        match job {
            Job::SignOut(result) => {
                self.signing_out = false;
                let result = result
                    .context("Не удалось завершить выход на сервере")
                    .and_then(|_| {
                        self.forget_session()
                            .context("Не удалось удалить локальную сессию")
                    });
                match result {
                    Ok(()) => self.clear_session(),
                    Err(error) => {
                        (self.emit)(json!({"type":"sign_out_error","message":format!("{error:#}")}))
                    }
                }
            }
            Job::Login(attempt, result)
                if attempt == self.login_attempt && self.login.take().is_some() =>
            {
                match result {
                    Ok(session) => {
                        let saved = self
                            .session_file
                            .as_ref()
                            .is_some_and(|file| file.save(&session.token).is_ok());
                        self.session = Some(session);
                        self.publish_session();
                        if !saved {
                            (self.emit)(
                                json!({"type":"error","message":"Не удалось сохранить вход на этом Mac. При следующем запуске потребуется войти снова."}),
                            );
                        }
                    }
                    Err(error) => {
                        (self.emit)(json!({"type":"login_error","message":error.to_string()}))
                    }
                }
            }
            Job::Login(..) => {}
            Job::Restore(token, result)
                if self.login_attempt == 0 && self.login.take().is_some() =>
            {
                match result {
                    Ok(user) => {
                        self.session = Some(Session { token, user });
                        self.publish_session();
                    }
                    Err(_) => {
                        if let Some(file) = &self.session_file {
                            let _ = file.forget(&token);
                        }
                        self.session_expired();
                    }
                }
            }
            Job::Restore(..) => {}
            Job::Lists(Ok((users, conversations))) => {
                (self.emit)(json!({"type":"lists","users":users,"conversations":conversations}))
            }
            Job::Direct(Ok(conversation)) => {
                (self.emit)(json!({"type":"direct","conversation":conversation}))
            }
            Job::Members(Ok(members)) => (self.emit)(json!({"type":"members","members":members})),
            Job::Member(Ok(())) => (self.emit)(json!({"type":"member"})),
            Job::DiagnosticSubmit(Ok(receipt)) => (self.emit)(json!({
                "type":"diagnostics","report_id":receipt.get("id")
            })),
            Job::DiagnosticInbox(Ok(reports)) => (self.emit)(json!({
                "type":"diagnostics","reports":reports
            })),
            Job::DiagnosticSubmit(Err(error)) | Job::DiagnosticInbox(Err(error)) => {
                if !self.expired(&error) {
                    let message = if error
                        .downcast_ref::<client::HttpError>()
                        .is_some_and(|e| e.0 == reqwest::StatusCode::NOT_FOUND)
                    {
                        "Сервер пока не поддерживает отчёты об ошибках.".to_owned()
                    } else {
                        error.to_string()
                    };
                    (self.emit)(json!({"type":"diagnostics","message":message}));
                }
            }
            Job::Members(Err(error))
                if error
                    .downcast_ref::<client::HttpError>()
                    .is_some_and(|e| e.0 == reqwest::StatusCode::FORBIDDEN) =>
            {
                (self.emit)(json!({"type":"members","forbidden":true}));
            }
            Job::Members(Err(error)) => {
                if !self.expired(&error) {
                    (self.emit)(json!({"type":"members","message":error.to_string()}));
                }
            }
            Job::Member(Err(error)) => {
                if !self.expired(&error) {
                    (self.emit)(json!({"type":"error","message":error.to_string()}));
                }
            }
            Job::Read(id, seq, Err(error)) if !self.expired(&error) => {
                (self.emit)(json!({"type":"read_error","conversation_id":id,"seq":seq}));
            }
            Job::Read(..) => {}
            Job::Checklist {
                id,
                request_id,
                kind,
                seq,
                result,
            } => match result {
                Ok(message) => (self.emit)(json!({
                    "type":"checklist_result","conversation_id":id,"request_id":request_id,
                    "kind":kind,"seq":seq,"messages":[message]
                })),
                Err(error) if !self.expired(&error) => (self.emit)(json!({
                    "type":"checklist_result","conversation_id":id,"request_id":request_id,
                    "kind":kind,"seq":seq,"message":error.to_string()
                })),
                Err(_) => {}
            },
            Job::DirectCall(request_id, Ok(Some(ticket))) => {
                self.job(Job::Call(request_id, Ok(ticket)))
            }
            Job::DirectCall(request_id, result) => {
                let error = result.err();
                if error.as_ref().is_none_or(|error| !self.expired(error)) {
                    (self.emit)(
                        json!({"type":"direct_call_response","request_id":request_id,
                        "message":error.map(|error| error.to_string())}),
                    );
                }
            }
            Job::CallReturn(request_id, result) => match result {
                Ok(result) => (self.emit)(json!({"type":"call_return","request_id":request_id,
                    "conversation_id":result.conversation_id,"call_url":result.ticket.url,
                    "call_token":result.ticket.token,"encrypted":result.ticket.encrypted,
                    "call_id":result.call_id,"handoff_identity":result.handoff_identity})),
                Err(error) if !self.expired(&error) => (self.emit)(json!({"type":"call_return",
                    "request_id":request_id,"message":error.to_string()})),
                Err(_) => {}
            },
            Job::CallHandoff(request_id, result) => match result {
                Ok((url, identity, expires)) => {
                    (self.emit)(json!({"type":"call_handoff","request_id":request_id,
                    "call_url":url,"handoff_identity":identity,"handoff_expires_in":expires}))
                }
                Err(error) if !self.expired(&error) => (self.emit)(json!({"type":"call_handoff",
                    "request_id":request_id,"message":error.to_string()})),
                Err(_) => {}
            },
            Job::Call(request_id, result) => match result {
                Ok(ticket) => (self.emit)(json!({"type":"call_ticket","request_id":request_id,
                    "call_url":ticket.url,"call_token":ticket.token,"encrypted":ticket.encrypted})),
                Err(error) if !self.expired(&error) => (self.emit)(json!({"type":"call_ticket",
                    "request_id":request_id,"message":error.to_string()})),
                Err(_) => {}
            },
            Job::Upload(id, voice, result) => {
                self.uploads.remove(&id);
                match result {
                    Ok(file) => self.enqueue(
                        SendMessage::new(id, file.kind, None, Some(file.id.clone())),
                        Some(&file),
                        voice,
                    ),
                    Err(error) if !self.expired(&error) => {
                        (self.emit)(
                            json!({"type":"upload_error","conversation_id":id,"message":error.to_string()}),
                        );
                    }
                    Err(_) => {}
                }
            }
            Job::VoiceRetry(id, result) => {
                let Some(index) = self
                    .pending
                    .iter()
                    .position(|p| p.entry.message.client_id == id)
                else {
                    return;
                };
                self.pending[index].reuploading = false;
                let result = result.and_then(|attachment| {
                    let mut saved: Vec<_> = self.pending.iter().map(|p| p.entry.clone()).collect();
                    saved[index].message.attachment_id = Some(attachment.id.clone());
                    saved[index].attachment = Some(attachment);
                    self.save_outbox(&saved)?;
                    let p = &mut self.pending[index];
                    p.entry = saved.swap_remove(index);
                    p.attempted = false;
                    p.rejected = false;
                    Ok(())
                });
                match result {
                    Ok(()) => self.flush(),
                    Err(error) if !self.expired(&error) => {
                        (self.emit)(json!({"type":"wire","event":{
                            "type":"error","client_id":id,"message":error.to_string()
                        }}))
                    }
                    Err(_) => {}
                }
            }
            Job::Download(request, result) => match result {
                Ok(_) => (self.emit)(json!({"type":"downloaded","request_id":request})),
                Err(error) if !self.expired(&error) => (self.emit)(
                    json!({"type":"downloaded","request_id":request,"message":error.to_string()}),
                ),
                Err(_) => {}
            },
            Job::History {
                id,
                request_id,
                before,
                after,
                result: Ok(messages),
            } => (self.emit)(
                json!({"type":"history","conversation_id":id,"request_id":request_id,"before":before,"after":after,"messages":messages}),
            ),
            Job::History {
                id,
                request_id,
                result: Err(error),
                ..
            } => {
                if !self.expired(&error) {
                    (self.emit)(
                        json!({"type":"history_error","conversation_id":id,"request_id":request_id,"message":error.to_string()}),
                    );
                }
            }
            Job::Lists(Err(error)) | Job::Direct(Err(error)) => {
                if !self.expired(&error) {
                    (self.emit)(json!({"type":"error","message":error.to_string()}));
                }
            }
            Job::Search {
                query,
                result: Ok(messages),
            } => (self.emit)(json!({"type":"search","query":query,"messages":messages})),
            Job::Search {
                query,
                result: Err(error),
            } => {
                if !self.expired(&error) {
                    (self.emit)(json!({"type":"search","query":query,"message":error.to_string()}));
                }
            }
        }
    }

    fn expired(&mut self, error: &anyhow::Error) -> bool {
        if client::unauthorized(error) {
            self.session_expired();
            true
        } else {
            false
        }
    }

    fn session_expired(&mut self) {
        let _ = self.forget_session();
        self.clear_session();
        (self.emit)(json!({"type":"error","message":"Сессия истекла. Войдите через gdmuz.com."}));
    }

    fn connection_event(&mut self, event: ConnectionEvent) {
        match event {
            ConnectionEvent::Connected => {
                if let Some(live) = &mut self.live {
                    live.connected = true;
                }
                for p in &mut self.pending {
                    p.attempted = false;
                }
                (self.emit)(json!({"type":"connection","connected":true}));
                self.flush();
            }
            ConnectionEvent::Disconnected => {
                if let Some(live) = &mut self.live {
                    live.connected = false;
                }
                (self.emit)(json!({"type":"connection","connected":false}));
            }
            ConnectionEvent::Unauthorized => self.session_expired(),
            ConnectionEvent::Server(event) => {
                match &event {
                    WireEvent::Message { message }
                        if self
                            .session
                            .as_ref()
                            .is_some_and(|s| s.user.id == message.sender.id) =>
                    {
                        let before = self.pending.len();
                        self.pending
                            .retain(|p| p.entry.message.client_id != message.client_id);
                        if self.pending.len() != before {
                            match self.persist_outbox() {
                                Ok(()) => {
                                    if let Some(outbox) = &self.outbox {
                                        outbox.remove_voice(&message.client_id);
                                    }
                                }
                                Err(error) => (self.emit)(
                                    json!({"type":"error","message":format!("Сообщение доставлено, но не удалось обновить очередь: {error}")}),
                                ),
                            }
                        }
                    }
                    WireEvent::Error {
                        client_id: Some(id),
                        ..
                    } => {
                        if let Some(p) = self
                            .pending
                            .iter_mut()
                            .find(|p| p.entry.message.client_id == *id)
                        {
                            p.rejected = true;
                        }
                    }
                    _ => {}
                }
                (self.emit)(json!({"type":"wire","event":event}));
            }
        }
    }

    fn flush(&mut self) {
        let Some(live) = self.live.as_ref().filter(|live| live.connected) else {
            return;
        };
        for p in &mut self.pending {
            if !p.rejected && !p.attempted && live.outbox.send(p.entry.message.clone()).is_ok() {
                p.attempted = true;
            }
        }
    }
}

fn valid_conversation(id: &str) -> bool {
    id == "team" || uuid::Uuid::parse_str(id).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_core<F: Fn(Value)>(emit: F) -> Core<F> {
        Core {
            client: Client::new().unwrap(),
            session: None,
            session_file: None,
            outbox: None,
            live: None,
            login: None,
            login_attempt: 0,
            signing_out: false,
            jobs: JoinSet::new(),
            pending: Vec::new(),
            uploads: HashMap::new(),
            emit,
        }
    }

    #[tokio::test]
    async fn end_call_retries_after_the_connection_drops() {
        use tokio::{
            io::{AsyncReadExt, AsyncWriteExt},
            net::TcpListener,
        };

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let events = std::cell::RefCell::new(Vec::new());
        let mut core = test_core(|event| events.borrow_mut().push(event));
        core.client = Client::for_test(base.parse().unwrap());
        core.session = Some(
            serde_json::from_value(json!({
                "token": "test-token", "user": { "id": "test-user", "name": "Test" }
            }))
            .unwrap(),
        );
        let conversation_id = uuid::Uuid::new_v4().simple().to_string();
        let call_id = uuid::Uuid::new_v4().to_string();
        core.command(Command::DirectCall {
            conversation_id: conversation_id.clone(),
            call_id: call_id.clone(),
            request_id: "end-test".into(),
            action: "end".into(),
        });
        let server = async {
            let body = json!({"action": "end", "call_id": call_id}).to_string();
            for attempt in 0..2 {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                while !request.ends_with(body.as_bytes()) {
                    let mut chunk = [0; 1024];
                    let read = socket.read(&mut chunk).await.unwrap();
                    assert_ne!(read, 0);
                    request.extend_from_slice(&chunk[..read]);
                }
                assert!(request.starts_with(
                    format!("POST /v1/conversations/{conversation_id}/ring ").as_bytes()
                ));
                if attempt == 1 {
                    socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4\r\n\r\nnull").await.unwrap();
                }
            }
        };
        let result = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(server, core.jobs.join_next()).1
        })
        .await
        .expect("The hangup must reach the server again after a lost connection");
        core.job(result.unwrap().unwrap());
        assert_eq!(events.borrow()[0]["request_id"], "end-test");
        assert!(events.borrow()[0]["message"].is_null());
    }

    #[test]
    fn queue_is_saved_before_the_composer_is_acknowledged() {
        let events = std::cell::RefCell::new(Vec::new());
        let mut core = test_core(|event| events.borrow_mut().push(event));
        let message = SendMessage::text("team".into(), "draft").unwrap();
        let id = message.client_id.clone();
        core.enqueue_with(message, None, |_, saved| {
            assert!(
                events.borrow().is_empty(),
                "no queued event before durable storage"
            );
            assert_eq!(saved.len(), 1);
            assert_eq!(saved[0].message.client_id, id);
            Ok(())
        });
        assert_eq!(core.pending.len(), 1);
        assert_eq!(events.borrow()[0]["type"], "queued");
    }

    #[test]
    fn failed_queue_save_preserves_existing_queue_and_text_or_file_draft() {
        for attachment in [
            None,
            Some(Attachment {
                id: "uploaded-file".into(),
                name: "draft.txt".into(),
                size: 3,
                kind: Kind::File,
                waveform: None,
            }),
        ] {
            let events = std::cell::RefCell::new(Vec::new());
            let mut core = test_core(|event| events.borrow_mut().push(event));
            let existing = SendMessage::text("team".into(), "older pending message").unwrap();
            let existing_id = existing.client_id.clone();
            core.pending.push(Pending::new(existing.into()));
            let message = match &attachment {
                Some(file) => {
                    SendMessage::new("team".into(), file.kind, None, Some(file.id.clone()))
                }
                None => SendMessage::text("team".into(), "keep this draft").unwrap(),
            };
            core.enqueue_with(message, attachment.as_ref(), |_, _| {
                anyhow::bail!("Local storage unavailable")
            });
            assert_eq!(core.pending.len(), 1);
            assert_eq!(core.pending[0].entry.message.client_id, existing_id);
            let events = events.borrow();
            assert_eq!(events.len(), 1);
            assert_eq!(
                events[0]["type"],
                if attachment.is_some() {
                    "upload_error"
                } else {
                    "send_error"
                }
            );
            assert!(
                events[0]["message"]
                    .as_str()
                    .unwrap()
                    .contains("Черновик сохранён")
            );
        }
    }

    #[test]
    fn unreadable_queue_never_accepts_a_new_message_or_overwrites_storage() {
        let events = std::cell::RefCell::new(Vec::new());
        let mut core = test_core(|event| events.borrow_mut().push(event));
        core.enqueue(
            SendMessage::text("team".into(), "keep draft").unwrap(),
            None,
            None,
        );
        assert!(core.pending.is_empty());
        assert_eq!(events.borrow()[0]["type"], "send_error");
    }

    #[test]
    fn pending_sign_out_does_not_start_a_new_upload() {
        let events = std::cell::RefCell::new(Vec::new());
        let mut core = test_core(|event| events.borrow_mut().push(event));
        core.session = Some(Session {
            token: "fixture".into(),
            user: User {
                id: "fixture".into(),
                name: "Fixture".into(),
                online: None,
                last_seen: None,
            },
        });
        core.signing_out = true;
        core.command(Command::Upload {
            conversation_id: "team".into(),
            path: "recording.m4a".into(),
            kind: Kind::Voice,
            waveform: None,
        });
        assert!(core.uploads.is_empty());
        assert!(core.jobs.is_empty());
        assert_eq!(events.borrow()[0]["type"], "upload_error");
    }

    #[test]
    fn bridge_does_not_allow_persisting_or_restoring_a_session() {
        for obsolete in ["save_session", "restore_session"] {
            assert!(
                serde_json::from_value::<Command>(json!({"type":obsolete})).is_err(),
                "{obsolete}"
            );
        }
    }

    #[tokio::test]
    async fn fresh_core_starts_signed_out() {
        let (send, receive) = mpsc::unbounded_channel();
        drop(send);
        let events = std::cell::RefCell::new(Vec::new());
        run(receive, |event| events.borrow_mut().push(event), None).await;
        assert_eq!(
            *events.borrow(),
            vec![json!({"type":"session","user":null,"legacy_outbox":false})]
        );
    }

    #[test]
    fn outbox_round_trip_keeps_the_client_id() {
        let message = SendMessage::text("team".into(), "Привет").unwrap();
        let data = serde_json::to_vec(&message).unwrap();
        let restored: SendMessage = serde_json::from_slice(&data).unwrap();
        assert_eq!(restored.client_id, message.client_id);
        assert_eq!(restored.conversation_id, "team");
        assert_eq!(restored.text.as_deref(), Some("Привет"));
        assert_eq!(serde_json::to_value(&restored).unwrap()["type"], "send");
    }

    #[test]
    fn swift_history_command_preserves_the_pagination_cursor() {
        let cmd: Command = serde_json::from_value(json!({
            "type":"history","conversation_id":"team","request_id":"current-page","after":42
        }))
        .unwrap();
        assert!(matches!(cmd, Command::History {
            conversation_id, request_id, before: None, after: Some(42)
        } if conversation_id == "team" && request_id == "current-page"));
    }

    #[test]
    fn accepts_only_team_and_direct_conversation_ids_in_api_paths() {
        assert!(valid_conversation("team"));
        assert!(valid_conversation(
            &uuid::Uuid::new_v4().simple().to_string()
        ));
        assert!(!valid_conversation("../users"));
        assert!(!valid_conversation("team?limit=1"));
    }

    #[test]
    fn swift_can_accept_a_call_without_starting_a_new_room() {
        let command: Command = serde_json::from_value(json!({
            "type":"call","conversation_id":"team","request_id":"request","start":false
        }))
        .unwrap();
        assert!(matches!(command, Command::Call {
            conversation_id, request_id, start: false
        } if conversation_id == "team" && request_id == "request"));
    }
}
