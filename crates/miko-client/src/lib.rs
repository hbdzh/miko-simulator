//! Miko daemon protocol client used by the CLI, the GUI and the MCP server.
//!
//! ```no_run
//! # async fn demo() -> miko_core::MikoResult<()> {
//! let paths = miko_core::MikoPaths::discover()?;
//! let client = miko_client::Client::connect_or_spawn(&paths, "cli", &Default::default()).await?;
//! let devices = client.call("device.list", serde_json::json!({})).await?;
//! let booted = client.run("device.start", serde_json::json!({"device": "Phone"}), |_| {}).await?;
//! # Ok(()) }
//! ```

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use miko_core::rpc::{EVENT_METHOD, Event, HelloResult, Response, RpcError};
use miko_core::{ErrorCode, Job, JobState, MikoError, MikoPaths, MikoResult, ResultExt};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::net::unix::OwnedWriteHalf;
use tokio::sync::{Mutex, broadcast, oneshot, watch};
use tokio::task::JoinHandle;
use uuid::Uuid;

/// The client version sent in `hello`; must equal the daemon's.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// How long to wait for a freshly spawned daemon's socket.
const SPAWN_TIMEOUT: Duration = Duration::from_secs(15);
/// A listening but unresponsive daemon must not stall GUI startup forever.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

type Pending = Arc<std::sync::Mutex<HashMap<u64, oneshot::Sender<Response>>>>;

struct PendingRequest {
    id: u64,
    pending: Pending,
}

impl Drop for PendingRequest {
    fn drop(&mut self) {
        self.pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.id);
    }
}

/// How to start the daemon when none is running (D4: on demand).
#[derive(Debug, Clone, Default)]
pub struct SpawnOptions {
    /// The `miko` binary. Default: `$MIKO_DAEMON_BIN`, then the `miko` shipped
    /// with the current executable ([`bundled_miko`]), then `miko` on `PATH`.
    pub program: Option<PathBuf>,
    /// Replace a daemon of another version instead of failing with `daemon_stale`.
    pub restart_stale: bool,
    /// How long to wait for a spawned daemon (default 15 s).
    pub timeout: Option<Duration>,
}

impl SpawnOptions {
    pub fn program(&self) -> PathBuf {
        if let Some(p) = &self.program {
            return p.clone();
        }
        if let Some(p) = std::env::var_os("MIKO_DAEMON_BIN") {
            return PathBuf::from(p);
        }
        std::env::current_exe()
            .ok()
            .and_then(|exe| bundled_miko(&exe))
            .unwrap_or_else(|| PathBuf::from("miko"))
    }
}

/// The `miko` binary shipped with `exe`: `Contents/Helpers/miko` in the macOS
/// app bundle, else a `miko` next to it. Never `exe` itself: on the default
/// case-insensitive APFS volume, `Miko.app/Contents/MacOS/miko` *is* the GUI
/// `MacOS/Miko`, and spawning the GUI as the daemon makes every copy spawn
/// another one.
pub fn bundled_miko(exe: &Path) -> Option<PathBuf> {
    let dir = exe.parent()?;
    let bundled = dir.parent().map(|path| path.join("Helpers/miko"));
    bundled
        .into_iter()
        .chain(std::iter::once(dir.join("miko")))
        .find(|p| p.is_file() && !same_file(p, exe))
}

/// Whether two paths name the same file on disk (case aliases included).
#[cfg(unix)]
fn same_file(a: &Path, b: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    match (std::fs::metadata(a), std::fs::metadata(b)) {
        (Ok(a), Ok(b)) => a.dev() == b.dev() && a.ino() == b.ino(),
        _ => false,
    }
}

#[cfg(not(unix))]
fn same_file(a: &Path, b: &Path) -> bool {
    matches!((std::fs::canonicalize(a), std::fs::canonicalize(b)), (Ok(a), Ok(b)) if a == b)
}

pub struct Client {
    socket: PathBuf,
    writer: Mutex<OwnedWriteHalf>,
    pending: Pending,
    events: broadcast::Sender<Event>,
    next: AtomicU64,
    reader: JoinHandle<()>,
    closed: watch::Receiver<bool>,
    hello: HelloResult,
}

impl std::fmt::Debug for Client {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Client")
            .field("daemon", &self.hello)
            .finish_non_exhaustive()
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        self.reader.abort();
    }
}

fn is_unavailable(e: &std::io::Error) -> bool {
    matches!(
        e.kind(),
        std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
    )
}

impl Client {
    /// Connects to a running daemon and says hello.
    pub async fn connect(socket: &Path, client: &str) -> MikoResult<Self> {
        tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
            let stream = UnixStream::connect(socket).await.map_err(|e| {
                MikoError::new(
                    ErrorCode::Unexpected,
                    format!("no Miko daemon at {}: {e}", socket.display()),
                )
                .with_data(json!({ "unavailable": is_unavailable(&e) }))
            })?;
            Self::handshake(stream, client, socket.to_owned()).await
        })
        .await
        .map_err(|_| MikoError::unexpected("Miko daemon did not answer the handshake"))?
    }

    async fn handshake(stream: UnixStream, client: &str, socket: PathBuf) -> MikoResult<Self> {
        let (r, w) = stream.into_split();
        let pending: Pending = Arc::default();
        let (events, _) = broadcast::channel(1024);
        let (closed_tx, closed) = watch::channel(false);
        let reader = tokio::spawn(read_loop(
            BufReader::new(r),
            pending.clone(),
            events.clone(),
            closed_tx,
        ));
        let mut c = Self {
            socket,
            writer: Mutex::new(w),
            pending,
            events,
            next: AtomicU64::new(1),
            reader,
            closed,
            hello: HelloResult {
                version: String::new(),
                protocol: String::new(),
                pid: 0,
            },
        };
        let hello = c
            .call("hello", json!({ "version": VERSION, "client": client }))
            .await?;
        c.hello = serde_json::from_value(hello).ctx(ErrorCode::Unexpected, "bad hello reply")?;
        if c.hello.protocol != miko_core::rpc::PROTOCOL_VERSION {
            return Err(MikoError::new(
                ErrorCode::DaemonStale,
                format!(
                    "the running daemon uses protocol {}; this client requires {}",
                    c.hello.protocol,
                    miko_core::rpc::PROTOCOL_VERSION
                ),
            )
            .with_data(json!({"daemon_protocol": c.hello.protocol})));
        }
        Ok(c)
    }

    /// Connects, starting the daemon first if none is running. With
    /// `restart_stale`, a daemon of another version is asked to exit and
    /// replaced.
    pub async fn connect_or_spawn(
        paths: &MikoPaths,
        client: &str,
        opts: &SpawnOptions,
    ) -> MikoResult<Self> {
        let socket = paths.socket();
        match Self::connect(&socket, client).await {
            Ok(c) => return Ok(c),
            Err(e) if e.code == ErrorCode::DaemonStale && opts.restart_stale => {
                shutdown_daemon(&socket).await?;
            }
            Err(e) if is_unavailable_err(&e) => {}
            Err(e) => return Err(e),
        }
        spawn_daemon(paths, opts)?;
        let wait = opts.timeout.unwrap_or(SPAWN_TIMEOUT);
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            match Self::connect(&socket, client).await {
                Ok(c) => return Ok(c),
                Err(e) if !is_unavailable_err(&e) => return Err(e),
                Err(_) if tokio::time::Instant::now() >= deadline => {
                    return Err(MikoError::unexpected(format!(
                        "the Miko daemon did not start within {} s; see {}",
                        wait.as_secs(),
                        paths.logs.join("daemon.log").display()
                    )));
                }
                Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
    }

    /// What the daemon said in `hello`.
    pub fn daemon(&self) -> &HelloResult {
        &self.hello
    }

    /// Socket used by this client, for independently scoped connections.
    pub fn socket(&self) -> &Path {
        &self.socket
    }

    /// Calls a method; JSON-RPC errors become `MikoError`s with their code.
    pub async fn call(&self, method: &str, params: Value) -> MikoResult<Value> {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, tx);
        let _pending_request = PendingRequest {
            id,
            pending: self.pending.clone(),
        };
        let req = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
        let mut line =
            serde_json::to_string(&req).ctx(ErrorCode::Unexpected, "encoding request")?;
        line.push('\n');
        {
            let mut w = self.writer.lock().await;
            if let Err(e) = w.write_all(line.as_bytes()).await {
                self.pending
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&id);
                return Err(MikoError::unexpected(format!(
                    "daemon connection lost: {e}"
                )));
            }
        }
        let resp = rx
            .await
            .map_err(|_| MikoError::unexpected("the daemon closed the connection"))?;
        match (resp.result, resp.error) {
            (_, Some(e)) => Err(e.to_miko()),
            (Some(v), None) => Ok(v),
            (None, None) => Ok(Value::Null),
        }
    }

    /// Typed call.
    pub async fn call_as<P: Serialize, R: DeserializeOwned>(
        &self,
        method: &str,
        params: P,
    ) -> MikoResult<R> {
        let params = serde_json::to_value(params).ctx(ErrorCode::Usage, "encoding params")?;
        let v = self.call(method, params).await?;
        serde_json::from_value(v).ctx(ErrorCode::Unexpected, format!("decoding {method} result"))
    }

    /// Calls a method and, if it started a job, follows the job to the end,
    /// reporting each progress update. Returns the job's result.
    pub async fn run(
        &self,
        method: &str,
        params: Value,
        on_progress: impl Fn(&Job),
    ) -> MikoResult<Value> {
        self.run_with_started(method, params, |_| {}, on_progress)
            .await
    }

    /// Like `run`, but reports the job ID as soon as the daemon accepts it.
    pub async fn run_with_started(
        &self,
        method: &str,
        params: Value,
        on_started: impl Fn(Uuid),
        on_progress: impl Fn(&Job),
    ) -> MikoResult<Value> {
        let v = self.call(method, params).await?;
        let Some(job) = pending_job(&v) else {
            return Ok(v);
        };
        on_started(job);
        let mut last = None;
        loop {
            let j = self.wait_job(job, Some(Duration::from_secs(1))).await?;
            if last.as_ref() != Some(&(j.progress, j.message.clone())) {
                on_progress(&j);
                last = Some((j.progress, j.message.clone()));
            }
            match j.state {
                JobState::Succeeded => return Ok(j.result.unwrap_or(Value::Null)),
                JobState::Failed => {
                    return Err(j
                        .error
                        .unwrap_or_else(|| MikoError::unexpected(format!("{method} failed"))));
                }
                JobState::Cancelled => return Err(miko_core::cancel::cancelled()),
                JobState::Pending | JobState::Running => {}
            }
        }
    }

    /// Waits for a job to end, or `timeout` (then returns it as it is).
    pub async fn wait_job(&self, job: Uuid, timeout: Option<Duration>) -> MikoResult<Job> {
        let params = match timeout {
            Some(t) => json!({ "job": job, "timeout_s": t.as_secs().max(1) }),
            None => json!({ "job": job }),
        };
        self.call_as("jobs.wait", params).await
    }

    pub async fn cancel_job(&self, job: Uuid) -> MikoResult<Job> {
        self.call_as("jobs.cancel", json!({ "job": job })).await
    }

    /// Subscribes to events whose topic starts with any of `topics` (all if
    /// empty) and returns a receiver for them.
    pub async fn subscribe(&self, topics: &[&str]) -> MikoResult<broadcast::Receiver<Event>> {
        let rx = self.events.subscribe();
        self.call("events.subscribe", json!({ "topics": topics }))
            .await?;
        Ok(rx)
    }

    /// A receiver for events on this connection (after `subscribe` or
    /// `logcat.follow`).
    pub fn events(&self) -> broadcast::Receiver<Event> {
        self.events.subscribe()
    }

    /// Waits until the daemon connection closes, including if it has already closed.
    pub async fn wait_closed(&self) {
        let mut closed = self.closed.clone();
        let _ = closed.wait_for(|value| *value).await;
    }
}

/// The job id of a `{job, pending: true}` answer.
pub fn pending_job(v: &Value) -> Option<Uuid> {
    if v.get("pending") != Some(&Value::Bool(true)) {
        return None;
    }
    v.get("job")
        .and_then(Value::as_str)
        .and_then(|s| Uuid::parse_str(s).ok())
}

fn is_unavailable_err(e: &MikoError) -> bool {
    e.data.as_ref().and_then(|d| d.get("unavailable")) == Some(&Value::Bool(true))
}

async fn read_loop(
    mut r: BufReader<tokio::net::unix::OwnedReadHalf>,
    pending: Pending,
    events: broadcast::Sender<Event>,
    closed: watch::Sender<bool>,
) {
    let mut line = String::new();
    loop {
        line.clear();
        match r.read_line(&mut line).await {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let Ok(mut v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if v.get("method").and_then(Value::as_str) == Some(EVENT_METHOD) {
            if let Some(ev) = v
                .get_mut("params")
                .and_then(|p| serde_json::from_value::<Event>(p.take()).ok())
            {
                let _ = events.send(ev);
            }
            continue;
        }
        let Ok(resp) = serde_json::from_value::<Response>(v) else {
            continue;
        };
        let Some(id) = resp.id.as_u64() else {
            // A protocol error without an id (e.g. parse error): nothing to route.
            continue;
        };
        if let Some(tx) = pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id)
        {
            let _ = tx.send(resp);
        }
    }
    // Wake every waiter: their senders drop here.
    pending.lock().unwrap_or_else(|e| e.into_inner()).clear();
    let _ = closed.send(true);
}

/// Asks the daemon at `socket` to exit (allowed before `hello`) and waits for
/// its socket to disappear.
pub async fn shutdown_daemon(socket: &Path) -> MikoResult<()> {
    let mut s = UnixStream::connect(socket).await.ctx(
        ErrorCode::Unexpected,
        format!("connecting to {}", socket.display()),
    )?;
    s.write_all(b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"daemon.shutdown\"}\n")
        .await
        .ctx(ErrorCode::Unexpected, "asking the daemon to exit")?;
    for _ in 0..300 {
        if !socket.exists() {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Err(MikoError::unexpected("the old daemon did not exit"))
}

/// Starts `miko daemon` detached from this process and its terminal.
fn spawn_daemon(paths: &MikoPaths, opts: &SpawnOptions) -> MikoResult<()> {
    std::fs::create_dir_all(&paths.logs).ctx(
        ErrorCode::Unexpected,
        format!("creating {}", paths.logs.display()),
    )?;
    let log_path = paths.logs.join("daemon.log");
    let log = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
        .ctx(
            ErrorCode::Unexpected,
            format!("opening {}", log_path.display()),
        )?;
    let log_err = log
        .try_clone()
        .ctx(ErrorCode::Unexpected, "duplicating log handle")?;
    let program = opts.program();
    let mut cmd = std::process::Command::new(&program);
    cmd.arg("daemon")
        .stdin(Stdio::null())
        .stdout(Stdio::from(log))
        .stderr(Stdio::from(log_err));
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // Its own process group: Ctrl-C in the user's terminal doesn't reach it.
        cmd.process_group(0);
    }
    let child = cmd.spawn().map_err(|e| {
        MikoError::unexpected(format!(
            "cannot start the daemon ({}): {e}",
            program.display()
        ))
    })?;
    reap_child(child)
        .map_err(|e| MikoError::unexpected(format!("cannot watch daemon process: {e}")))?;
    Ok(())
}

/// A long-lived GUI must reap its detached daemon when it exits, otherwise
/// kill(0) still sees a zombie and orderly Quit cannot verify termination.
fn reap_child(mut child: std::process::Child) -> std::io::Result<()> {
    std::thread::Builder::new()
        .name("miko-daemon-reaper".into())
        .spawn(move || {
            let _ = child.wait();
        })?;
    Ok(())
}

/// Turns a raw JSON-RPC error into a `MikoError` (for callers that speak
/// the protocol themselves).
pub fn error_from_rpc(e: &RpcError) -> MikoError {
    e.to_miko()
}

#[cfg(test)]
mod tests {
    use super::{Pending, PendingRequest, bundled_miko, reap_child};
    use std::path::Path;

    #[tokio::test]
    async fn event_decoding_preserves_order_payloads_and_response_routing() {
        use tokio::io::{AsyncWriteExt, BufReader};

        let (client, mut peer) = tokio::net::UnixStream::pair().unwrap();
        let (reader, _writer) = client.into_split();
        let pending: Pending = Default::default();
        let (response, result) = tokio::sync::oneshot::channel();
        let (unanswered, abandoned) = tokio::sync::oneshot::channel();
        pending.lock().unwrap().insert(7, response);
        pending.lock().unwrap().insert(8, unanswered);
        let (events, mut receiver) = tokio::sync::broadcast::channel(16);
        let (closed_tx, mut closed) = tokio::sync::watch::channel(false);
        let reading = tokio::spawn(super::read_loop(
            BufReader::new(reader),
            pending.clone(),
            events,
            closed_tx,
        ));
        let payload = serde_json::json!({
            "z": [{ "text": "设备 العربية 🙂\n".repeat(4096), "n": u64::MAX }],
            "a": null,
        });
        let messages = [
            "invalid JSON\n".to_string(),
            "{\"method\":\"event\",\"params\":{\"topic\":\"missing-data\"}}\n".into(),
            "{\"method\":\"event\",\"params\":null}\n".into(),
            format!(
                "{}\n",
                serde_json::json!({
                    "jsonrpc": "2.0", "method": "event",
                    "params": { "topic": "first", "data": payload, "extra": true },
                })
            ),
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":true}}\n".into(),
            "{\"method\":\"event\",\"params\":{\"topic\":\"second\",\"data\":null}}\n".into(),
            "{\"method\":\"event\",\"params\":42}\n".into(),
            "{\"method\":\"event\",\"params\":{\"topic\":\"third\",\"data\":[1,false]}}\n".into(),
        ];
        for message in messages {
            peer.write_all(message.as_bytes()).await.unwrap();
        }
        drop(peer);
        tokio::time::timeout(std::time::Duration::from_secs(2), reading)
            .await
            .unwrap()
            .unwrap();
        assert!(*closed.borrow_and_update());
        let first = receiver.try_recv().unwrap();
        assert_eq!(first.topic, "first");
        assert_eq!(first.data, payload);
        let second = receiver.try_recv().unwrap();
        assert_eq!(second.topic, "second");
        assert!(second.data.is_null());
        let third = receiver.try_recv().unwrap();
        assert_eq!(third.topic, "third");
        assert_eq!(third.data, serde_json::json!([1, false]));
        assert!(receiver.try_recv().is_err());
        assert_eq!(
            result.await.unwrap().result,
            Some(serde_json::json!({ "ok": true }))
        );
        assert!(abandoned.await.is_err(), "EOF still wakes pending requests");
        assert!(pending.lock().unwrap().is_empty());
    }

    fn touch(p: &Path) {
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, b"bin").unwrap();
    }

    #[test]
    fn cancelled_request_removes_its_pending_response() {
        let pending: Pending = Default::default();
        let (tx, _rx) = tokio::sync::oneshot::channel();
        pending.lock().unwrap().insert(42, tx);
        drop(PendingRequest {
            id: 42,
            pending: pending.clone(),
        });
        assert!(pending.lock().unwrap().is_empty());
    }

    #[test]
    fn the_app_bundle_uses_its_helper() {
        let tmp = tempfile::tempdir().unwrap();
        let contents = tmp.path().join("Miko.app/Contents");
        touch(&contents.join("MacOS/Miko"));
        touch(&contents.join("Helpers/miko"));
        let found = bundled_miko(&contents.join("MacOS/Miko")).unwrap();
        assert_eq!(
            found.canonicalize().unwrap(),
            contents.join("Helpers/miko").canonicalize().unwrap()
        );
    }

    /// Regression: launching Miko.app made the GUI spawn itself as the daemon
    /// (`MacOS/miko` is `MacOS/Miko` on case-insensitive APFS), and every copy
    /// spawned another.
    #[test]
    fn never_the_executable_itself() {
        let tmp = tempfile::tempdir().unwrap();
        let gui = tmp.path().join("Miko.app/Contents/MacOS/Miko");
        touch(&gui);
        assert_eq!(bundled_miko(&gui), None);
    }

    #[test]
    fn a_sibling_miko_outside_a_bundle() {
        let tmp = tempfile::tempdir().unwrap();
        let gui = tmp.path().join("bin/miko-gui");
        touch(&gui);
        touch(&tmp.path().join("bin/miko"));
        assert_eq!(bundled_miko(&gui), Some(tmp.path().join("bin/miko")));
    }

    #[cfg(unix)]
    #[test]
    fn exited_daemon_child_is_reaped() {
        let child = std::process::Command::new("sh")
            .args(["-c", "exit 0"])
            .spawn()
            .unwrap();
        let pid = child.id();
        reap_child(child).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while std::time::Instant::now() < deadline {
            let alive = std::process::Command::new("kill")
                .args(["-0", &pid.to_string()])
                .stderr(std::process::Stdio::null())
                .status()
                .unwrap()
                .success();
            if !alive {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        panic!("exited daemon child was not reaped");
    }
}
