//! JSON-RPC 2.0 over newline-delimited JSON on a Unix socket.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use miko_adb::Adb;
use miko_core::provider::{BytesFn, CallCtx, DaemonContext, ProgressFn, parse_params};
use miko_core::rpc::Notification;
use miko_core::{ErrorCode, MikoError, MikoResult, ResultExt};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::broadcast;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::Daemon;
use crate::rpc::{
    self, HelloParams, HelloResult, INVALID_REQUEST, METHOD_NOT_FOUND, PARSE_ERROR, Request,
    Response, RpcError,
};

/// Longest request line we accept (APK paths, not APK bytes, go over the wire).
pub const MAX_LINE: usize = 4 * 1024 * 1024;
/// macOS limits Unix socket paths to 104 bytes.
const MAX_SOCKET_PATH: usize = 100;

/// Binds the daemon socket (mode 0600), replacing a stale one. Fails with
/// `busy` if another daemon is listening.
pub fn bind(path: &Path) -> MikoResult<UnixListener> {
    if path.as_os_str().len() > MAX_SOCKET_PATH {
        return Err(MikoError::usage(format!(
            "socket path is too long for a Unix socket ({} bytes): {}",
            path.as_os_str().len(),
            path.display()
        )));
    }
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)
            .ctx(ErrorCode::Unexpected, format!("creating {}", dir.display()))?;
    }
    if path.exists() {
        if std::os::unix::net::UnixStream::connect(path).is_ok() {
            return Err(MikoError::busy(format!(
                "another Miko daemon is listening on {}",
                path.display()
            )));
        }
        std::fs::remove_file(path).ctx(ErrorCode::Unexpected, "removing stale socket")?;
    }
    let listener = UnixListener::bind(path)
        .ctx(ErrorCode::Unexpected, format!("binding {}", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
            .ctx(ErrorCode::Unexpected, "setting socket permissions")?;
    }
    Ok(listener)
}

fn line(v: &impl serde::Serialize) -> String {
    serde_json::to_string(v).unwrap_or_else(|_| {
        r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"encoding failed"}}"#.into()
    })
}

/// Borrow event data directly; retain the existing notification field order.
fn event_line(event: &rpc::Event) -> String {
    #[derive(serde::Serialize)]
    struct EventNotification<'a> {
        jsonrpc: &'static str,
        method: &'static str,
        params: &'a rpc::Event,
    }

    line(&EventNotification {
        jsonrpc: "2.0",
        method: rpc::EVENT_METHOD,
        params: event,
    })
}

pub(crate) async fn handle_connection(daemon: Arc<Daemon>, stream: UnixStream) {
    let (r, mut w) = stream.into_split();
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let writer = tokio::spawn(async move {
        while let Some(mut l) = rx.recv().await {
            l.push('\n');
            if w.write_all(l.as_bytes()).await.is_err() {
                break;
            }
        }
    });
    let conn = daemon.client_connected();
    let hello = Arc::new(AtomicBool::new(false));
    let mut subscription: Option<JoinHandle<()>> = None;
    let mut closing = daemon.closing.subscribe();
    let mut streams: Vec<JoinHandle<()>> = Vec::new();
    let mut reader = BufReader::new(r);
    let mut buf = Vec::new();
    loop {
        buf.clear();
        let mut limited = tokio::io::AsyncReadExt::take(&mut reader, MAX_LINE as u64 + 1);
        let read = limited.read_until(b'\n', &mut buf);
        let n = tokio::select! {
            r = read => match r {
                Ok(n) => n,
                Err(_) => break,
            },
            _ = closing.wait_for(|c| *c) => break,
        };
        if n == 0 {
            break;
        }
        if buf.len() > MAX_LINE {
            let _ = tx.send(line(&Response::err(
                Value::Null,
                RpcError::new(INVALID_REQUEST, "request line too long"),
            )));
            break;
        }
        let text = String::from_utf8_lossy(&buf);
        let text = text.trim();
        if text.is_empty() {
            continue;
        }
        let value: Value = match serde_json::from_str(text) {
            Ok(v) => v,
            Err(e) => {
                let _ = tx.send(line(&Response::err(
                    Value::Null,
                    RpcError::new(PARSE_ERROR, format!("parse error: {e}")),
                )));
                continue;
            }
        };
        let id = value.get("id").cloned().unwrap_or(Value::Null);
        let req = match serde_json::from_value::<Request>(value) {
            Ok(r) if r.jsonrpc == "2.0" => r,
            Ok(_) => {
                let _ = tx.send(line(&Response::err(
                    id,
                    RpcError::new(INVALID_REQUEST, "jsonrpc must be \"2.0\""),
                )));
                continue;
            }
            Err(e) => {
                let _ = tx.send(line(&Response::err(
                    id,
                    RpcError::new(INVALID_REQUEST, format!("invalid request: {e}")),
                )));
                continue;
            }
        };
        let Some(id) = req.id.clone() else {
            // Notifications from clients have no meaning here.
            continue;
        };
        if req.method == "daemon.shutdown" {
            let _gate = daemon.command_gate.read().await;
            if daemon.quitting.load(Ordering::Acquire) {
                let _ = tx.send(line(&Response::err(
                    id,
                    RpcError::from_miko(&MikoError::busy("orderly quit is in progress")),
                )));
                continue;
            }
            // Allowed before hello, so a newer client can replace a stale
            // daemon, which releases its VM processes on exit.
            let _ = tx.send(line(&Response::ok(id, json!({ "stopping": true }))));
            daemon.stop.notify_one();
            continue;
        }
        if req.method == "hello" {
            let resp = match daemon.hello(req.params) {
                Ok(r) => {
                    hello.store(true, Ordering::Relaxed);
                    Response::ok(id, r)
                }
                Err(e) => Response::err(id, RpcError::from_miko(&e)),
            };
            let _ = tx.send(line(&resp));
            continue;
        }
        if !hello.load(Ordering::Relaxed) {
            let _ = tx.send(line(&Response::err(
                id,
                RpcError::new(INVALID_REQUEST, "call hello first"),
            )));
            continue;
        }
        if req.method == "daemon.quit" {
            let result = match parse_params::<miko_core::provider::NoParams>(req.params) {
                Ok(_) => daemon.prepare_quit().await,
                Err(error) => Err(error),
            };
            let response = match result {
                Ok(()) => Response::ok(id, json!({ "stopping": true })),
                Err(error) => Response::err(id, RpcError::from_miko(&error)),
            };
            let ok = response.error.is_none();
            let _ = tx.send(line(&response));
            if ok {
                daemon.stop.notify_one();
            }
            continue;
        }
        // Connection-scoped streams.
        let stream = match req.method.as_str() {
            "events.subscribe" => Some(daemon.subscribe(req.params.clone(), tx.clone())),
            "logcat.follow" => Some(daemon.logcat_follow(req.params.clone(), tx.clone()).await),
            _ => None,
        };
        if let Some(started) = stream {
            let resp = match started {
                Ok((result, task)) => {
                    if req.method == "events.subscribe" {
                        // A new subscription replaces the previous filter.
                        if let Some(old) = subscription.replace(task) {
                            old.abort();
                        }
                    } else {
                        streams.push(task);
                    }
                    Response::ok(id, result)
                }
                Err(e) => Response::err(id, RpcError::from_miko(&e)),
            };
            let _ = tx.send(line(&resp));
            continue;
        }
        let (daemon, tx) = (daemon.clone(), tx.clone());
        tokio::spawn(async move {
            let resp = daemon.dispatch(conn, id, req.method, req.params).await;
            let _ = tx.send(line(&resp));
        });
    }
    for t in streams.into_iter().chain(subscription) {
        t.abort();
    }
    drop(tx);
    let _ = writer.await;
    daemon.client_disconnected(conn).await;
}

impl Daemon {
    async fn prepare_quit(&self) -> MikoResult<()> {
        let _guard =
            tokio::time::timeout(std::time::Duration::from_secs(5), self.command_gate.write())
                .await
                .map_err(|_| MikoError::busy("A Miko request is still in progress"))?;
        if self.quitting.swap(true, Ordering::AcqRel) {
            return Err(MikoError::busy("orderly quit is in progress"));
        }
        if self.jobs.list(false).iter().any(|job| {
            !matches!(
                job.kind.as_str(),
                "device.start" | "device.restart" | "avo.start"
            )
        }) {
            self.quitting.store(false, Ordering::Release);
            return Err(MikoError::busy(
                "wait for active Miko tasks to finish before quitting",
            ));
        }
        self.jobs.cancel_all();
        self.avo.stop().await;
        Ok(())
    }

    fn hello(&self, params: Value) -> MikoResult<Value> {
        let p: HelloParams = miko_core::provider::parse_params(params)?;
        if p.version != self.version {
            return Err(MikoError::new(
                ErrorCode::DaemonStale,
                format!(
                    "the running daemon is {} but this client is {}; restart the daemon",
                    self.version, p.version
                ),
            )
            .with_data(json!({ "daemon_version": self.version, "client_version": p.version })));
        }
        serde_json::to_value(HelloResult {
            version: self.version.clone(),
            protocol: rpc::PROTOCOL_VERSION.into(),
            pid: std::process::id(),
        })
        .map_err(|e| MikoError::unexpected(e.to_string()))
    }

    /// Runs one request.
    pub(crate) async fn dispatch(
        self: &Arc<Self>,
        conn: u64,
        id: Value,
        method: String,
        params: Value,
    ) -> Response {
        let _gate = self.command_gate.read().await;
        if self.quitting.load(Ordering::Acquire) {
            return Response::err(
                id,
                RpcError::from_miko(&MikoError::busy("orderly quit is in progress")),
            );
        }
        if method == "daemon.status" {
            return Response::ok(
                id,
                json!({
                    "version": self.version,
                    "pid": std::process::id(),
                    "socket": self.state.paths.socket(),
                    "running": self.avo.running_count().await,
                }),
            );
        }
        if method == "commands.list" {
            return Response::ok(
                id,
                serde_json::to_value(self.registry.list()).unwrap_or(Value::Null),
            );
        }
        let Some((provider, spec)) = self.registry.get(&method) else {
            return Response::err(
                id,
                RpcError::new(METHOD_NOT_FOUND, format!("unknown method {method}")),
            );
        };
        let flow_start = (method == "flow.run").then(|| {
            (
                params["device"].as_str().unwrap_or_default().to_owned(),
                params
                    .pointer("/flow/name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned(),
                std::time::Instant::now(),
            )
        });
        let result: MikoResult<Value> = async {
            crate::validate::validate(&spec.params, &params)?;
            let selector = params.get("device").and_then(Value::as_str);
            let device = match selector {
                Some(name) if spec.locks_device || spec.long_running => {
                    self.avo.target(name).await?.map(|(boot, _)| boot)
                }
                _ => None,
            };
            let guard = if spec.locks_device {
                let name = selector.ok_or_else(|| MikoError::usage("a device is required"))?;
                let boot = device.ok_or_else(|| MikoError::not_found(format!("Avo device {name} is not running")))?;
                Some(self.locks.try_lock(boot, name, &method, None)?)
            } else {
                None
            };
            let daemon: Arc<dyn DaemonContext> = self.state.clone();
            if !spec.long_running {
                let ctx = CallCtx::new(daemon).on_connection(conn);
                return provider.call(&ctx, &method, params).await;
            }
            let (job, cancel) = self.jobs.create(&method, device);
            if let Some(device) = device.filter(|_| spec.locks_device) {
                self.locks.set_job(device, job);
            }
            let (jobs, events) = (self.jobs.clone(), daemon.clone());
            let progress: ProgressFn = Arc::new(move |fraction, message| {
                jobs.progress(job, fraction, message);
                events.emit("job.progress", json!({ "job": job, "progress": fraction, "message": message }));
            });
            let (jobs, events) = (self.jobs.clone(), daemon.clone());
            let bytes: BytesFn = Arc::new(move |fraction, message, done, total| {
                jobs.progress_bytes(job, fraction, message, done, total);
                events.emit("job.progress", json!({ "job": job, "progress": fraction, "message": message, "bytes": {"done": done, "total": total} }));
            });
            let ctx = CallCtx { daemon: daemon.clone(), progress, bytes, cancel, connection: Some(conn) };
            let jobs = self.jobs.clone();
            let provider = provider.clone();
            daemon.emit("job.started", json!({"job": job, "kind": method, "device": device}));
            tokio::spawn(async move {
                let _guard = guard;
                let result = provider.call(&ctx, &method, params).await;
                crate::jobs::run_job(jobs, daemon, job, async { result }).await;
            });
            Ok(json!({ "job": job, "pending": true }))
        }.await;
        match result {
            Ok(v) => Response::ok(id, v),
            Err(mut e) => {
                if let Some((device, name, started)) = flow_start {
                    let dir = self
                        .state
                        .paths
                        .logs
                        .join("flows")
                        .join(uuid::Uuid::new_v4().to_string());
                    crate::flow::log_start_failure(
                        &dir,
                        &name,
                        &device,
                        started.elapsed().as_millis() as u64,
                        &mut e,
                    )
                    .await;
                }
                Response::err(id, RpcError::from_miko(&e))
            }
        }
    }

    /// `events.subscribe {topics}`: forwards matching events to this connection.
    fn subscribe(
        &self,
        params: Value,
        tx: mpsc::UnboundedSender<String>,
    ) -> MikoResult<(Value, JoinHandle<()>)> {
        let p: SubscribeParams = parse_params(params)?;
        let mut rx = self.state.subscribe();
        let topics = p.topics.clone();
        let task = tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(ev) => {
                        if (topics.is_empty()
                            || topics.iter().any(|t| ev.topic.starts_with(t.as_str())))
                            && tx.send(event_line(&ev)).is_err()
                        {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(n)) => {
                        let n = Notification::new(
                            rpc::EVENT_METHOD,
                            json!({ "topic": "events.lagged", "data": { "missed": n } }),
                        );
                        let _ = tx.send(line(&n));
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
        });
        Ok((json!({ "subscribed": p.topics }), task))
    }

    /// `logcat.follow {device, filter}`: streams `logcat` events to this connection.
    async fn logcat_follow(
        &self,
        params: Value,
        tx: mpsc::UnboundedSender<String>,
    ) -> MikoResult<(Value, JoinHandle<()>)> {
        let p: LogcatFollowParams = parse_params(params)?;
        let info = self.state.connect_info(&p.device).await?;
        let mut args = vec!["-v", "threadtime"];
        args.extend(p.filter.iter().map(String::as_str));
        let mut stream = Adb::new(info.adb_path)
            .device(info.adb_serial)
            .logcat_follow(&args)?;
        let id = info.boot_id;
        let task = tokio::spawn(async move {
            while let Some(l) = stream.lines.recv().await {
                let ev = json!({ "topic": "logcat", "data": { "device": id, "line": l } });
                if tx
                    .send(line(&Notification::new(rpc::EVENT_METHOD, ev)))
                    .is_err()
                {
                    break;
                }
            }
            stream.stop().await;
        });
        Ok((json!({ "following": id }), task))
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct SubscribeParams {
    /// Topic prefixes, e.g. `["device.", "job."]`; empty = everything.
    #[serde(default)]
    pub topics: Vec<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct LogcatFollowParams {
    pub device: String,
    /// logcat filter specs.
    #[serde(default)]
    pub filter: Vec<String>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn borrowed_event_encoding_preserves_notification_bytes() {
        for data in [
            Value::Null,
            json!([true, false, -7, u64::MAX, 0.125, "设备\n🙂"]),
            json!({ "z": { "nested": [1, null, "العربية"] }, "a": "x".repeat(65536) }),
        ] {
            let event = rpc::Event {
                topic: "device.test".into(),
                data,
            };
            let original =
                Notification::new(rpc::EVENT_METHOD, serde_json::to_value(&event).unwrap());
            assert_eq!(event_line(&event), line(&original));
            assert_eq!(
                serde_json::from_str::<Notification>(&event_line(&event)).unwrap(),
                original
            );
        }
    }
}
