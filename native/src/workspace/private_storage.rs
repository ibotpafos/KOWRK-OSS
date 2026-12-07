use std::{
    fs::{self, DirBuilder, OpenOptions},
    io::Write,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, ensure};

pub(crate) fn app_storage_directory(name: &str) -> Result<PathBuf> {
    Ok(std::env::home_dir()
        .context("Не удалось найти домашнюю папку macOS")?
        .join("Library/Application Support/ru.generaldigits.kowrk.swift")
        .join(name))
}

pub(crate) fn prepare_directory(path: &Path) -> Result<()> {
    DirBuilder::new().recursive(true).mode(0o700).create(path)?;
    let metadata = fs::symlink_metadata(path)?;
    ensure!(
        metadata.is_dir() && metadata.permissions().mode() & 0o077 == 0,
        "Папка локального хранилища должна быть доступна только владельцу"
    );
    Ok(())
}

// The caller holds the lock for this path.
pub(crate) fn write_atomically(path: &Path, data: &[u8]) -> Result<()> {
    let temporary = path.with_extension("tmp");
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)?;
    let result = (|| {
        file.write_all(data)?;
        file.sync_all()?;
        fs::rename(&temporary, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(temporary);
    }
    Ok(result?)
}
