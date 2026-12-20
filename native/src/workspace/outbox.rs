use std::{
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Read},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use super::{
    client::{Attachment, SendMessage},
    private_storage,
};

#[derive(Clone, Deserialize, Serialize)]
pub(crate) struct Entry {
    #[serde(flatten)]
    pub(crate) message: SendMessage,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) attachment: Option<Attachment>,
}

impl From<SendMessage> for Entry {
    fn from(message: SendMessage) -> Self {
        Self {
            message,
            attachment: None,
        }
    }
}

pub(crate) struct Outbox {
    path: PathBuf,
    _lock: File,
}

impl Outbox {
    pub(crate) fn directory() -> Result<PathBuf> {
        private_storage::app_storage_directory("Outbox")
    }

    pub(crate) fn open(
        directory: &Path,
        scope: &str,
        migrate: impl FnOnce() -> Option<Vec<SendMessage>>,
    ) -> Result<(Self, Vec<Entry>)> {
        private_storage::prepare_directory(directory)?;
        let name = format!("{:x}", Sha256::digest(scope.as_bytes()));
        let lock = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(directory.join(format!("{name}.lock")))?;
        lock.try_lock()
            .context("Очередь уже открыта в другой копии Коврика")?;
        let outbox = Self {
            path: directory.join(format!("{name}.json")),
            _lock: lock,
        };
        match fs::remove_file(outbox.path.with_extension("tmp")) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        let messages = match fs::read(&outbox.path) {
            Ok(data) => {
                serde_json::from_slice(&data).context("Не удалось прочитать очередь сообщений")?
            }
            Err(error) if error.kind() == ErrorKind::NotFound => {
                let messages: Vec<_> = migrate()
                    .unwrap_or_default()
                    .into_iter()
                    .map(Entry::from)
                    .collect();
                outbox.save(&messages)?;
                messages
            }
            Err(error) => return Err(error.into()),
        };
        outbox.remove_orphaned_voice(&messages);
        Ok((outbox, messages))
    }

    pub(crate) fn save(&self, messages: &[Entry]) -> Result<()> {
        private_storage::write_atomically(&self.path, &serde_json::to_vec(messages)?)
    }

    pub(crate) fn stage_voice(&self, client_id: &str, source: &Path) -> Result<()> {
        let destination = self
            .voice_file(client_id)
            .context("Неверный ID голосового сообщения")?;
        const LIMIT: u64 = 8 * 1024 * 1024;
        let mut bytes = Vec::new();
        File::open(source)?
            .take(LIMIT + 1)
            .read_to_end(&mut bytes)?;
        ensure!(
            bytes.len() as u64 <= LIMIT,
            "Голосовое сообщение слишком велико"
        );
        private_storage::write_atomically(&destination, &bytes)
    }

    fn voice_file(&self, client_id: &str) -> Option<PathBuf> {
        let id = uuid::Uuid::parse_str(client_id).ok()?;
        Some(self.path.with_extension(format!("{id}.m4a")))
    }

    pub(crate) fn voice_path(&self, client_id: &str) -> Option<PathBuf> {
        self.voice_file(client_id).filter(|path| path.is_file())
    }

    pub(crate) fn remove_voice(&self, client_id: &str) {
        if let Some(path) = self.voice_file(client_id) {
            let _ = fs::remove_file(path);
        }
    }

    fn remove_orphaned_voice(&self, messages: &[Entry]) {
        let (Some(directory), Some(stem)) = (self.path.parent(), self.path.file_stem()) else {
            return;
        };
        let prefix = format!("{}.", stem.to_string_lossy());
        let Ok(entries) = fs::read_dir(directory) else {
            return;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some((id, extension)) = name
                .to_str()
                .and_then(|name| name.strip_prefix(&prefix))
                .and_then(|name| name.split_once('.'))
            else {
                continue;
            };
            if uuid::Uuid::parse_str(id).is_ok()
                && matches!(extension, "m4a" | "tmp")
                && (extension == "tmp"
                    || !messages.iter().any(|entry| entry.message.client_id == id))
            {
                let _ = fs::remove_file(entry.path());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn voice_remains_private_and_available_until_the_message_is_acknowledged() -> Result<()> {
        let directory = std::env::temp_dir().join(format!("kowrk-voice-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&directory)?;
        let result = (|| {
            let source = directory.join("original.m4a");
            fs::write(&source, b"recording")?;
            let scope = "https://example.test/#alice";
            let (outbox, _) = Outbox::open(&directory.join("queue"), scope, || None)?;
            let message = SendMessage::new(
                "team".into(),
                super::super::client::Kind::Voice,
                None,
                Some("old-upload".into()),
            );
            let id = message.client_id.clone();
            outbox.stage_voice(&id, &source)?;
            outbox.save(&[Entry {
                message,
                attachment: None,
            }])?;
            fs::remove_file(source)?;
            drop(outbox);

            let (outbox, restored) = Outbox::open(&directory.join("queue"), scope, || None)?;
            assert_eq!(restored[0].message.client_id, id);
            let copy = outbox.voice_path(&id).context("missing recording")?;
            assert_eq!(fs::read(&copy)?, b"recording");
            assert_eq!(fs::metadata(copy)?.permissions().mode() & 0o777, 0o600);
            outbox.save(&[])?;
            outbox.remove_voice(&id);
            assert!(outbox.voice_path(&id).is_none());
            Ok(())
        })();
        fs::remove_dir_all(&directory)?;
        result
    }

    #[test]
    fn outbox_survives_restart_when_keychain_is_unreadable() -> Result<()> {
        let directory = std::env::temp_dir().join(format!("kowrk-outbox-{}", uuid::Uuid::new_v4()));
        let result = (|| {
            let alice = "https://example.test/#alice";
            let bob = "https://example.test/#bob";
            let (outbox, messages) = Outbox::open(&directory, alice, || None)?;
            assert!(messages.is_empty());
            let message = SendMessage::text("team".into(), "draft")?;
            outbox.save(&[message.clone().into()])?;
            assert_eq!(
                fs::metadata(&outbox.path)?.permissions().mode() & 0o777,
                0o600
            );
            assert!(Outbox::open(&directory, alice, || panic!("duplicate writer")).is_err());
            let legacy = SendMessage::text("team".into(), "old queue")?;
            let (bob_outbox, messages) =
                Outbox::open(&directory, bob, || Some(vec![legacy.clone()]))?;
            assert_eq!(messages.len(), 1);
            assert_eq!(messages[0].message.client_id, legacy.client_id);
            assert!(String::from_utf8(fs::read(&bob_outbox.path)?)?.contains(&legacy.client_id));
            drop(outbox);

            let (outbox, messages) =
                Outbox::open(&directory, alice, || panic!("migration must run once"))?;
            assert_eq!(messages.len(), 1);
            assert_eq!(messages[0].message.client_id, message.client_id);
            assert_eq!(messages[0].message.text.as_deref(), Some("draft"));
            outbox.save(&[])?;
            drop(outbox);
            let (outbox, messages) = Outbox::open(&directory, alice, || {
                panic!("ack must not change migration state")
            })?;
            assert!(messages.is_empty());
            let path = outbox.path.clone();
            drop(outbox);
            fs::write(&path, "invalid queue")?;
            assert!(
                Outbox::open(&directory, alice, || panic!(
                    "existing queue must survive a read error"
                ))
                .is_err()
            );
            assert_eq!(fs::read(path)?, b"invalid queue");
            Ok(())
        })();
        fs::remove_dir_all(&directory)?;
        result
    }
}
