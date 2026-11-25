//! Isolated daemon harness for tests of the control protocol.

use std::{path::Path, sync::Arc, time::Duration};

use miko_core::{MikoError, MikoPaths, MikoResult};
use tokio::{sync::oneshot, task::JoinHandle};

use crate::{Daemon, DaemonConfig};

pub struct TestDaemon {
    pub paths: MikoPaths,
    shutdown: oneshot::Sender<()>,
    serving: JoinHandle<MikoResult<()>>,
}

impl TestDaemon {
    pub async fn start(root: &Path) -> MikoResult<Self> {
        let paths = MikoPaths::under(root);
        let daemon = Daemon::builder(DaemonConfig {
            paths: paths.clone(),
            idle_timeout: None,
        })
        .build()?;
        Self::serve(paths, daemon).await
    }

    pub async fn serve(paths: MikoPaths, daemon: Arc<Daemon>) -> MikoResult<Self> {
        let (shutdown, signal) = oneshot::channel();
        let serving = tokio::spawn(daemon.serve(async {
            let _ = signal.await;
        }));
        let ready = tokio::time::timeout(Duration::from_secs(5), async {
            while !paths.socket().exists() && !serving.is_finished() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        if ready.is_err() || !paths.socket().exists() {
            let _ = shutdown.send(());
            return Err(MikoError::unexpected("isolated daemon did not start"));
        }
        Ok(Self {
            paths,
            shutdown,
            serving,
        })
    }

    pub async fn stop(self) {
        let _ = self.shutdown.send(());
        let _ = self.serving.await;
    }
}
