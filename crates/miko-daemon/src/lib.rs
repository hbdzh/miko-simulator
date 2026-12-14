//! Miko's Avo device supervisor and JSON-RPC daemon.

mod avo;
mod avo_images;
mod batch;
mod flow;
mod flow_device;
mod folder_sync;
pub mod jobs;
mod lifecycle;
mod locks;
mod ocr;
#[doc(hidden)]
pub use ocr::run_ocr_worker;
pub mod protocol_doc;
pub mod registry;
pub use miko_core::rpc;
pub mod server;
mod state;
#[doc(hidden)]
pub mod testing;
pub mod validate;

use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};

use miko_core::MikoResult;
use miko_core::provider::CommandProvider;

pub use miko_core::rpc::Event;
pub use registry::Registry;
pub use state::{DaemonConfig, State};

/// The daemon version clients must match (`hello`).
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

pub struct Daemon {
    pub(crate) state: Arc<State>,
    pub(crate) avo: Arc<avo::AvoProvider>,
    pub(crate) jobs: Arc<jobs::JobManager>,
    pub(crate) folder_sync: Arc<folder_sync::SyncProvider>,
    pub(crate) locks: locks::DeviceLocks,
    idle_timeout: Option<std::time::Duration>,
    /// Fired by `daemon.shutdown`.
    pub(crate) stop: tokio::sync::Notify,
    /// Set when serving ends; open connections close.
    pub(crate) closing: tokio::sync::watch::Sender<bool>,
    pub(crate) registry: Registry,
    pub(crate) version: String,
    clients: AtomicUsize,
    next_conn: AtomicU64,
    /// Drains requests before an orderly quit and blocks new ones.
    pub(crate) command_gate: tokio::sync::RwLock<()>,
    pub(crate) quitting: AtomicBool,
}

impl std::fmt::Debug for Daemon {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Daemon")
            .field("version", &self.version)
            .field("registry", &self.registry)
            .finish()
    }
}

pub struct DaemonBuilder {
    config: DaemonConfig,
    providers: Vec<Arc<dyn CommandProvider>>,
    version: Option<String>,
}

impl DaemonBuilder {
    /// Adds a provider (registered after the core one, in call order).
    pub fn provider(mut self, p: Arc<dyn CommandProvider>) -> Self {
        self.providers.push(p);
        self
    }

    /// Overrides the advertised version (tests of the stale-daemon path).
    pub fn version(mut self, v: &str) -> Self {
        self.version = Some(v.to_string());
        self
    }

    pub fn build(self) -> MikoResult<Arc<Daemon>> {
        let idle_timeout = self.config.idle_timeout;
        let avo = Arc::new(avo::AvoProvider::default());
        let state = Arc::new(State::new(self.config.paths, avo.clone()));
        let jobs = Arc::new(jobs::JobManager::new());
        let mut registry = Registry::new();
        registry.register(Arc::new(jobs::JobsProvider::new(jobs.clone())))?;
        registry.register(Arc::new(flow::FlowProvider::with_avo(avo.clone())))?;
        let folder_sync = Arc::new(folder_sync::SyncProvider::new(state.clone(), avo.clone()));
        registry.register(folder_sync.clone())?;
        registry.register(Arc::new(avo::library::LibraryProvider(avo.clone())))?;
        registry.register(avo.clone())?;
        for p in self.providers {
            registry.register(p)?;
        }
        let locks = locks::DeviceLocks::default();
        let installer = registry
            .get("file.install")
            .map(|(provider, _)| provider.clone());
        registry.register(Arc::new(batch::BatchProvider::new(
            avo.clone(),
            installer,
            locks.clone(),
            jobs.clone(),
        )))?;
        Ok(Arc::new(Daemon {
            state,
            avo,
            jobs,
            folder_sync,
            locks,
            idle_timeout,
            stop: tokio::sync::Notify::new(),
            closing: tokio::sync::watch::channel(false).0,
            registry,
            version: self.version.unwrap_or_else(|| VERSION.to_string()),
            clients: AtomicUsize::new(0),
            next_conn: AtomicU64::new(0),
            command_gate: tokio::sync::RwLock::new(()),
            quitting: AtomicBool::new(false),
        }))
    }
}

impl Daemon {
    pub fn builder(config: DaemonConfig) -> DaemonBuilder {
        DaemonBuilder {
            config,
            providers: Vec::new(),
            version: None,
        }
    }

    pub fn state(&self) -> &Arc<State> {
        &self.state
    }

    pub fn registry(&self) -> &Registry {
        &self.registry
    }

    /// Counts a new client connection and returns its id.
    pub(crate) fn client_connected(&self) -> u64 {
        self.clients.fetch_add(1, Ordering::Relaxed);
        let id = self.next_conn.fetch_add(1, Ordering::Relaxed) + 1;
        self.state.connection_opened(id);
        id
    }

    /// Releases the input held by this connection.
    pub(crate) async fn client_disconnected(&self, conn: u64) {
        self.clients.fetch_sub(1, Ordering::Relaxed);
        self.state.connection_closed(conn);
        self.avo.disconnected(conn).await;
    }

    pub fn client_count(&self) -> usize {
        self.clients.load(Ordering::Relaxed)
    }

    pub fn jobs(&self) -> &Arc<jobs::JobManager> {
        &self.jobs
    }

    pub fn is_idle(&self) -> bool {
        self.avo.is_idle() && self.client_count() == 0 && self.jobs.active() == 0
    }

    /// Binds the socket and serves until shutdown or the configured idle timeout.
    pub async fn serve(self: Arc<Self>, shutdown: impl Future<Output = ()>) -> MikoResult<()> {
        let path = self.state.paths.socket();
        std::fs::create_dir_all(&self.state.paths.data).map_err(|error| {
            miko_core::MikoError::unexpected(format!("creating Miko data directory: {error}"))
        })?;
        let _lease = miko_core::storage_lease::StorageLease::acquire(&self.state.paths.data)
            .map_err(|error| {
                miko_core::MikoError::busy(format!("cannot open Miko storage: {error}"))
            })?;
        let listener = server::bind(&path)?;
        self.folder_sync.listen();
        tracing::info!(socket = %path.display(), version = %self.version, "daemon listening");
        let idle = {
            let me = self.clone();
            let timeout = self.idle_timeout;
            async move {
                match timeout {
                    Some(t) => lifecycle::idle_for(t, || me.is_idle()).await,
                    None => std::future::pending().await,
                }
            }
        };
        let reaper = {
            let avo = self.avo.clone();
            let jobs = self.jobs.clone();
            let data = self.state.paths.data.clone();
            let state = self.state.clone();
            tokio::spawn(async move {
                let mut tick = tokio::time::interval(std::time::Duration::from_secs(2));
                let mut checks = 0;
                loop {
                    tick.tick().await;
                    avo.reap().await;
                    checks += 1;
                    if checks >= 15 {
                        checks = 0;
                        let active = jobs.list(false);
                        let global_busy = active.iter().any(|job| job.device.is_none());
                        let busy_devices = active.iter().filter_map(|job| job.device).collect();
                        for device in avo
                            .auto_pause(
                                crate::avo::auto_pause_minutes(&data),
                                global_busy,
                                &busy_devices,
                            )
                            .await
                        {
                            miko_core::provider::DaemonContext::emit(
                                &*state,
                                "device.changed",
                                serde_json::json!({"device": device}),
                            );
                        }
                    }
                }
            })
        };
        tokio::pin!(shutdown);
        tokio::pin!(idle);
        loop {
            tokio::select! {
                _ = &mut shutdown => break,
                _ = self.stop.notified() => {
                    tracing::info!("shutdown requested");
                    break;
                }
                _ = &mut idle => {
                    tracing::info!("idle; exiting (D4)");
                    break;
                }
                accepted = listener.accept() => match accepted {
                    Ok((stream, _)) => {
                        tokio::spawn(server::handle_connection(self.clone(), stream));
                    }
                    Err(e) => tracing::warn!("accept failed: {e}"),
                },
            }
        }
        reaper.abort();
        self.quitting.store(true, Ordering::Release);
        self.closing.send_replace(true);
        {
            let _gate = self.command_gate.write().await;
            self.jobs.cancel_all();
        }
        self.avo.stop().await;
        drop(listener);
        let _ = std::fs::remove_file(&path);
        Ok(())
    }
}
