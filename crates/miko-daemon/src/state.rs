//! Process-wide daemon services shared by command providers.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};

use async_trait::async_trait;
use miko_core::provider::DaemonContext;
use miko_core::rpc::Event;
use miko_core::{ConnectInfo, MikoPaths, MikoResult};
use serde_json::Value;
use tokio::sync::broadcast;

use crate::avo::AvoProvider;

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

pub struct DaemonConfig {
    pub paths: MikoPaths,
    pub idle_timeout: Option<std::time::Duration>,
}

impl DaemonConfig {
    pub fn new(paths: MikoPaths) -> Self {
        Self {
            paths,
            idle_timeout: Some(crate::lifecycle::IDLE_TIMEOUT),
        }
    }
}

pub struct State {
    pub paths: MikoPaths,
    avo: Arc<AvoProvider>,
    events: broadcast::Sender<Event>,
    connections: Mutex<BTreeSet<u64>>,
}

impl State {
    pub(crate) fn new(paths: MikoPaths, avo: Arc<AvoProvider>) -> Self {
        Self {
            paths,
            avo,
            events: broadcast::channel(256).0,
            connections: Mutex::default(),
        }
    }

    pub(crate) fn connection_opened(&self, id: u64) {
        lock(&self.connections).insert(id);
    }

    pub(crate) fn connection_closed(&self, id: u64) {
        lock(&self.connections).remove(&id);
    }

    pub(crate) fn subscribe(&self) -> broadcast::Receiver<Event> {
        self.events.subscribe()
    }
}

#[async_trait]
impl DaemonContext for State {
    fn paths(&self) -> &MikoPaths {
        &self.paths
    }

    fn connection_alive(&self, id: u64) -> bool {
        lock(&self.connections).contains(&id)
    }

    fn adb_path(&self) -> MikoResult<PathBuf> {
        miko_adb::find_binary()
    }

    async fn connect_info(&self, device: &str) -> MikoResult<ConnectInfo> {
        self.avo.connection(device).await
    }

    fn emit(&self, topic: &str, data: Value) {
        let _ = self.events.send(Event {
            topic: topic.to_owned(),
            data,
        });
    }
}
