//! Durable checkpoints for explicitly enabled folder sync recovery.
use std::collections::{BTreeMap, BTreeSet};
use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use miko_core::{MikoError, MikoResult};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::{StartParams, SyncInfo};
use crate::state::lock;

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Identity {
    device: u64,
    inode: u64,
}

pub(super) fn identity(path: &Path) -> MikoResult<Identity> {
    let meta = std::fs::metadata(path)
        .map_err(|e| MikoError::sdk(format!("cannot inspect {}: {e}", path.display())))?;
    Ok(Identity {
        device: meta.dev(),
        inode: meta.ino(),
    })
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Record {
    pub info: SyncInfo,
    pub params: StartParams,
    pub local_identity: Identity,
    pub disk_identity: Identity,
    pub initialized: bool,
    pub dirty: bool,
    pub known: BTreeSet<PathBuf>,
    pub baseline: BTreeMap<PathBuf, String>,
}

pub(super) struct Store {
    dir: PathBuf,
    lock: Mutex<()>,
}

impl Store {
    pub fn new(dir: PathBuf) -> Self {
        Self {
            dir,
            lock: Mutex::new(()),
        }
    }

    fn path(&self, id: Uuid) -> PathBuf {
        self.dir.join(format!("{id}.json"))
    }

    pub fn list(&self) -> MikoResult<Vec<Record>> {
        let _guard = lock(&self.lock);
        let entries = match std::fs::read_dir(&self.dir) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(MikoError::sdk(format!("reading sync checkpoints: {e}"))),
        };
        let mut records = Vec::new();
        for entry in entries {
            let path = entry.map_err(|e| MikoError::sdk(e.to_string()))?.path();
            if path.extension().and_then(|s| s.to_str()) != Some("json") {
                continue;
            }
            let bytes = std::fs::read(&path)
                .map_err(|e| MikoError::sdk(format!("reading {}: {e}", path.display())))?;
            let record: Record = serde_json::from_slice(&bytes).map_err(|e| {
                MikoError::sdk(format!("invalid sync checkpoint {}: {e}", path.display()))
            })?;
            if self.path(record.info.id) != path {
                return Err(MikoError::sdk("sync checkpoint identity mismatch"));
            }
            records.push(record);
        }
        Ok(records)
    }

    pub fn write(&self, record: &Record, create: bool) -> MikoResult<()> {
        let _guard = lock(&self.lock);
        std::fs::create_dir_all(&self.dir)
            .map_err(|e| MikoError::sdk(format!("creating sync checkpoint directory: {e}")))?;
        if !create && !self.path(record.info.id).exists() {
            return Err(MikoError::not_found("folder sync recovery was removed"));
        }
        let bytes = serde_json::to_vec(record).map_err(|e| MikoError::unexpected(e.to_string()))?;
        let mut temp = tempfile::NamedTempFile::new_in(&self.dir)
            .map_err(|e| MikoError::sdk(e.to_string()))?;
        temp.write_all(&bytes)
            .and_then(|()| temp.as_file().sync_all())
            .map_err(|e| MikoError::sdk(format!("saving sync checkpoint: {e}")))?;
        temp.persist(self.path(record.info.id))
            .map_err(|e| MikoError::sdk(format!("saving sync checkpoint: {e}")))?;
        std::fs::File::open(&self.dir)
            .and_then(|file| file.sync_all())
            .map_err(|e| MikoError::sdk(format!("syncing checkpoint directory: {e}")))?;
        Ok(())
    }

    pub fn remove(&self, id: Uuid) -> MikoResult<()> {
        let _guard = lock(&self.lock);
        match std::fs::remove_file(self.path(id)) {
            Ok(()) => std::fs::File::open(&self.dir)
                .and_then(|f| f.sync_all())
                .map_err(|e| MikoError::sdk(e.to_string())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(MikoError::sdk(format!("removing sync checkpoint: {e}"))),
        }
    }
}
