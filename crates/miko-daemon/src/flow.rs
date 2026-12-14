//! Conditional workflow jobs exposed to all daemon clients.
use crate::flow_device::FlowDevice;
use async_trait::async_trait;
use miko_automation::{Flow, FlowAction, FlowHost, Locator, Point, run_flow};
use miko_core::{
    Cancel, ErrorCode, MikoError, MikoResult,
    provider::{CallCtx, CommandProvider, CommandSpec, parse_params},
};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use uuid::Uuid;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct RunParams {
    device: String,
    flow: Flow,
    #[serde(default)]
    start_paused: bool,
    /// One-based top-level nodes to pause before.
    #[serde(default)]
    breakpoints: Vec<usize>,
    /// One-time start on this boot, in Unix seconds.
    start_at: Option<i64>,
    #[serde(default)]
    failure_screenshot: bool,
    #[serde(default)]
    screenshots: bool,
}
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ControlParams {
    device: String,
    command: String,
    /// Required for reschedule. Unix timestamp, up to 24 hours from now.
    start_at: Option<i64>,
    /// Restrict the command to the observed workflow run.
    run_id: Option<Uuid>,
}
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct StatusParams {
    device: String,
}
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct FindParams {
    device: String,
    locator: Locator,
}
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ValidateParams {
    flow: Flow,
}

#[derive(Default)]
struct SessionState {
    start_at: Option<i64>,
    paused: bool,
    steps: u32,
    current: String,
}
struct Session {
    device: String,
    run_id: Uuid,
    name: String,
    state: Mutex<SessionState>,
    cancel: Cancel,
}
#[derive(Default)]
pub struct FlowProvider {
    sessions: Mutex<HashMap<Uuid, Arc<Session>>>,
    avo: Arc<crate::avo::AvoProvider>,
}

struct Host<'a> {
    device: FlowDevice<'a>,
    session: Arc<Session>,
    ctx: &'a CallCtx,
    screenshots: bool,
    breakpoints: Vec<usize>,
    dir: PathBuf,
}

fn connection_lost(error: &MikoError) -> bool {
    if error
        .data
        .as_ref()
        .and_then(|d| d.get("flow_fatal"))
        .and_then(Value::as_bool)
        == Some(true)
    {
        return false;
    }
    if matches!(error.code, ErrorCode::NotFound | ErrorCode::Busy)
        && error.data.as_ref().and_then(|d| d.get("serial")).is_some()
    {
        return true;
    }
    matches!(
        error.code,
        ErrorCode::Sdk | ErrorCode::Busy | ErrorCode::NotFound
    ) && [
        "device offline",
        "device not found",
        "no devices/emulators found",
        "device still authorizing",
    ]
    .iter()
    .any(|s| error.message.to_lowercase().contains(s))
}

impl Host<'_> {
    async fn reconnect(
        &mut self,
        started: std::time::Instant,
        original: &MikoError,
        cancel: &Cancel,
    ) -> MikoResult<()> {
        self.ctx.report(None, "Waiting for device reconnect");
        while started.elapsed() < Duration::from_secs(30) {
            self.ctx.cancel.check()?;
            cancel.check()?;
            tokio::time::sleep(Duration::from_millis(500)).await;
            self.ctx.cancel.check()?;
            cancel.check()?;
            match self.device.reconnect().await {
                Err(error) if error.code == ErrorCode::NotFound => return Err(error),
                Ok(()) => return Ok(()),
                Err(_) => continue,
            }
        }
        Err(original.clone())
    }
}

#[async_trait]
trait ScreenshotRecovery: Send {
    async fn capture(&mut self) -> MikoResult<Vec<u8>>;
    async fn restore(
        &mut self,
        started: std::time::Instant,
        error: &MikoError,
        cancel: &Cancel,
    ) -> MikoResult<()>;
}

#[async_trait]
impl ScreenshotRecovery for Host<'_> {
    async fn capture(&mut self) -> MikoResult<Vec<u8>> {
        self.device.screenshot_png().await
    }
    async fn restore(
        &mut self,
        started: std::time::Instant,
        error: &MikoError,
        cancel: &Cancel,
    ) -> MikoResult<()> {
        self.reconnect(started, error, cancel).await
    }
}

async fn capture_with_recovery(
    host: &mut impl ScreenshotRecovery,
    cancel: &Cancel,
) -> MikoResult<Vec<u8>> {
    let mut started = None;
    loop {
        cancel.check()?;
        let result = {
            let capture = host.capture();
            tokio::pin!(capture);
            loop {
                tokio::select! {
                    result = &mut capture => break result,
                    () = tokio::time::sleep(Duration::from_millis(20)) => { cancel.check()?; }
                }
            }
        };
        match result {
            Err(error) if connection_lost(&error) => {
                let since = *started.get_or_insert_with(std::time::Instant::now);
                host.restore(since, &error, cancel).await?;
            }
            result => return result,
        }
    }
}

#[async_trait]
impl FlowHost for Host<'_> {
    async fn find(&mut self, locator: &Locator) -> MikoResult<Option<Point>> {
        let mut started = None;
        loop {
            match self.device.find(locator).await {
                Err(error) if connection_lost(&error) => {
                    let since = *started.get_or_insert_with(std::time::Instant::now);
                    let cancel = self.ctx.cancel.clone();
                    self.reconnect(since, &error, &cancel).await?;
                }
                result => return result,
            }
        }
    }
    async fn action(&mut self, action: &FlowAction, cancel: &Cancel) -> MikoResult<()> {
        let mut started = None;
        loop {
            match self.device.action(action, cancel).await {
                Err(error) if connection_lost(&error) => {
                    cancel.check()?;
                    let since = *started.get_or_insert_with(std::time::Instant::now);
                    self.reconnect(since, &error, cancel).await?;
                }
                result => return result,
            }
        }
    }
    async fn checkpoint(&mut self, node: &str, cancel: &Cancel) -> MikoResult<()> {
        {
            let mut state = crate::state::lock(&self.session.state);
            state.current = node.to_owned();
            if node
                .parse::<usize>()
                .is_ok_and(|index| self.breakpoints.contains(&index))
            {
                state.paused = true;
                state.steps = 0;
            }
        }
        self.ctx.report(None, &format!("flow node {node}"));
        loop {
            cancel.check()?;
            let proceed = {
                let mut s = crate::state::lock(&self.session.state);
                if !s.paused {
                    true
                } else if s.steps > 0 {
                    s.steps -= 1;
                    true
                } else {
                    false
                }
            };
            if proceed {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        if self.screenshots {
            let png = capture_with_recovery(self, cancel).await?;
            tokio::fs::write(
                self.dir
                    .join(format!("node-{}-{}.png", node, Uuid::new_v4())),
                png,
            )
            .await
            .map_err(|e| MikoError::unexpected(format!("saving flow screenshot: {e}")))?;
        }
        Ok(())
    }
}

fn safe_error(mut error: MikoError) -> MikoError {
    let mut data = error.data.take().unwrap_or_else(|| json!({}));
    if let Some(map) = data.as_object_mut() {
        map.insert("input_released".into(), json!(true));
    }
    error.data = Some(data);
    error
}

/// Records a rejected or failed start even when no node has executed.
pub(crate) async fn log_start_failure(
    dir: &std::path::Path,
    name: &str,
    device: &str,
    elapsed_ms: u64,
    error: &mut MikoError,
) {
    let report = miko_automation::FlowReport {
        name: name.to_owned(),
        elapsed_ms,
        logs: vec![miko_automation::FlowLog {
            node: "startup".into(),
            elapsed_ms,
            outcome: error.message.clone(),
        }],
        failed_node: Some("startup".into()),
        error: Some(error.message.clone()),
    };
    let written = async {
        tokio::fs::create_dir_all(dir).await?;
        let mut value = json!(report);
        value["device"] = json!(device);
        let bytes = serde_json::to_vec_pretty(&value).map_err(std::io::Error::other)?;
        let temp = dir.join("report.tmp");
        tokio::fs::write(&temp, bytes).await?;
        tokio::fs::rename(temp, dir.join("report.json")).await
    }
    .await;
    let data = error.data.get_or_insert_with(|| json!({}));
    if let Some(map) = data.as_object_mut() {
        match written {
            Ok(()) => {
                map.insert("log_dir".into(), json!(dir));
            }
            Err(e) => {
                map.insert("log_error".into(), json!(e.to_string()));
            }
        }
    }
}

impl FlowProvider {
    pub(crate) fn with_avo(avo: Arc<crate::avo::AvoProvider>) -> Self {
        Self {
            avo,
            sessions: Mutex::default(),
        }
    }

    async fn target(&self, name: &str) -> MikoResult<Uuid> {
        self.avo.running_target(name).await.map(|(boot, _)| boot)
    }

    async fn run(&self, ctx: &CallCtx, params: Value) -> MikoResult<Value> {
        let started = std::time::Instant::now();
        let name = params
            .pointer("/flow/name")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        let device = params["device"].as_str().unwrap_or_default().to_owned();
        let run_id = Uuid::new_v4();
        let dir = ctx
            .daemon
            .paths()
            .logs
            .join("flows")
            .join(run_id.to_string());
        let mut execution_started = false;
        let result = self
            .run_inner(ctx, params, run_id, &dir, &mut execution_started)
            .await;
        match result {
            Err(mut error) => {
                if !execution_started && !dir.join("report.json").exists() {
                    log_start_failure(
                        &dir,
                        &name,
                        &device,
                        started.elapsed().as_millis() as u64,
                        &mut error,
                    )
                    .await;
                }
                Err(error)
            }
            result => result,
        }
    }

    async fn run_inner(
        &self,
        ctx: &CallCtx,
        params: Value,
        run_id: Uuid,
        dir: &std::path::Path,
        execution_started: &mut bool,
    ) -> MikoResult<Value> {
        tokio::fs::create_dir_all(dir).await.map_err(|error| {
            safe_error(MikoError::unexpected(format!("creating flow log: {error}")))
        })?;
        let p: RunParams = parse_params(params).map_err(safe_error)?;
        p.flow.validate().map_err(safe_error)?;
        if p.breakpoints
            .iter()
            .any(|index| !(1..=p.flow.nodes.len()).contains(index))
        {
            return Err(safe_error(MikoError::usage("breakpoint outside workflow")));
        }
        let now = chrono::Utc::now().timestamp();
        if p.start_at.is_some_and(|at| at <= now || at > now + 86_400) {
            return Err(safe_error(MikoError::usage(
                "choose a start within the next 24 hours",
            )));
        }
        let data = ctx.daemon.paths().data.clone();
        let (id, _) = self
            .avo
            .running_target(&p.device)
            .await
            .map_err(safe_error)?;
        let device = FlowDevice::new(&self.avo, id, run_id, data);
        let session = Arc::new(Session {
            device: p.device.clone(),
            run_id,
            name: p.flow.name.clone(),
            state: Mutex::new(SessionState {
                start_at: p.start_at,
                paused: p.start_paused,
                current: if p.start_at.is_some() {
                    "scheduled".into()
                } else {
                    String::new()
                },
                ..Default::default()
            }),
            cancel: ctx.cancel.clone(),
        });
        {
            let mut sessions = crate::state::lock(&self.sessions);
            if sessions.contains_key(&id) {
                return Err(safe_error(MikoError::busy("workflow already running")));
            }
            sessions.insert(id, session.clone());
        }
        if p.start_at.is_some() {
            let ready = async {
                let mut next_boot_check = tokio::time::Instant::now() + Duration::from_secs(2);
                loop {
                    ctx.cancel.check()?;
                    if tokio::time::Instant::now() >= next_boot_check {
                        if self.target(&p.device).await? != id {
                            return Err(MikoError::busy("scheduled device restarted"));
                        }
                        next_boot_check = tokio::time::Instant::now() + Duration::from_secs(2);
                    }
                    let now = chrono::Utc::now().timestamp();
                    {
                        let mut state = crate::state::lock(&session.state);
                        if let Some(at) = state.start_at
                            && at <= now
                        {
                            if now > at + 60 {
                                return Err(MikoError::busy("scheduled start expired"));
                            }
                            state.start_at = None;
                            state.current = "starting".into();
                            break;
                        }
                    }
                    tokio::time::sleep(Duration::from_millis(250)).await;
                }
                if self.target(&p.device).await? != id {
                    return Err(MikoError::busy("scheduled device restarted"));
                }
                ctx.cancel.check()
            }
            .await;
            if let Err(error) = ready {
                crate::state::lock(&self.sessions).remove(&id);
                return Err(safe_error(error));
            }
        }
        let mut host = Host {
            device,
            session,
            ctx,
            screenshots: p.screenshots,
            breakpoints: p.breakpoints,
            dir: dir.to_path_buf(),
        };
        *execution_started = true;
        let result = run_flow(&p.flow, &mut host, &ctx.cancel).await;
        let release = host.device.release().await;
        crate::state::lock(&self.sessions).remove(&id);
        let mut report = match result {
            Ok(report) => report,
            Err(error) => {
                release?;
                return Err(safe_error(error));
            }
        };
        if let Err(error) = release.as_ref() {
            report.error = Some(format!("input release failed: {}", error.message));
        }
        if p.failure_screenshot && report.error.is_some() && !ctx.cancel.is_cancelled() {
            match host.device.screenshot_png().await {
                Ok(png) => {
                    if let Err(error) = tokio::fs::write(dir.join("failure.png"), png).await {
                        tracing::warn!(%error, "saving workflow failure screenshot");
                    }
                }
                Err(error) => tracing::warn!(%error, "capturing workflow failure screenshot"),
            }
        }
        let mut logged = json!(report);
        logged["device"] = json!(p.device);
        let bytes =
            serde_json::to_vec_pretty(&logged).map_err(|e| MikoError::unexpected(e.to_string()))?;
        let saved = async {
            let temp = dir.join("report.tmp");
            tokio::fs::write(&temp, bytes).await?;
            tokio::fs::rename(temp, dir.join("report.json")).await
        }
        .await
        .map_err(|e| MikoError::unexpected(format!("saving flow log: {e}")));
        if let Err(mut error) = release {
            error.data = Some(json!({"report":report,"log_dir":dir}));
            return Err(error);
        }
        saved.map_err(safe_error)?;
        if let Some(error) = report.error.as_ref() {
            let mut err = if ctx.cancel.is_cancelled() {
                miko_core::cancel::cancelled()
            } else {
                MikoError::unexpected(error)
            };
            err.data = Some(
                json!({"input_released":true,"cancelled":ctx.cancel.is_cancelled(),"report":report,"log_dir":dir}),
            );
            return Err(err);
        }
        Ok(json!({"report": report, "log_dir": dir}))
    }
}

#[async_trait]
impl CommandProvider for FlowProvider {
    fn name(&self) -> &str {
        "flow"
    }
    fn commands(&self) -> Vec<CommandSpec> {
        vec![
            CommandSpec::new::<miko_core::provider::NoParams>(
                "flow.schedules",
                "List pending workflows across all running devices",
            ),
            CommandSpec::new::<RunParams>("flow.run", "Run a conditional workflow on one device")
                .long_running(),
            CommandSpec::new::<FindParams>(
                "flow.find",
                "Preview a locator without injecting input",
            ),
            CommandSpec::new::<ValidateParams>("flow.validate", "Validate a conditional workflow"),
            CommandSpec::new::<StatusParams>("flow.status", "Get the device workflow state"),
            CommandSpec::new::<ControlParams>(
                "flow.control",
                "Pause, resume, step or stop a workflow",
            ),
        ]
    }
    async fn call(&self, ctx: &CallCtx, method: &str, params: Value) -> MikoResult<Value> {
        match method {
            "flow.schedules" => {
                let _: miko_core::provider::NoParams = parse_params(params)?;
                let mut rows: Vec<_> = crate::state::lock(&self.sessions).iter().filter_map(|(boot,s)| {
                    let time = crate::state::lock(&s.state).start_at?;
                    Some(json!({"device":s.device,"boot_id":boot,"run_id":s.run_id,"name":s.name,"start_at":time}))
                }).collect();
                rows.sort_by_key(|r| r["start_at"].as_i64());
                Ok(json!({"schedules":rows}))
            }
            "flow.find" => {
                let p: FindParams = parse_params(params)?;
                p.locator.validate()?;
                let (boot, _) = self.avo.running_target(&p.device).await?;
                let mut device = FlowDevice::new(
                    &self.avo,
                    boot,
                    Uuid::new_v4(),
                    ctx.daemon.paths().data.clone(),
                );
                Ok(json!({"point":device.find(&p.locator).await?}))
            }
            "flow.validate" => {
                let p: ValidateParams = parse_params(params)?;
                p.flow.validate()?;
                Ok(json!({"valid":true}))
            }
            "flow.run" => self.run(ctx, params).await,
            "flow.status" | "flow.control" => {
                let (device, control) = if method == "flow.control" {
                    let p: ControlParams = parse_params(params)?;
                    (p.device.clone(), Some(p))
                } else {
                    let p: StatusParams = parse_params(params)?;
                    (p.device, None)
                };
                let device = self.target(&device).await?;
                let session = crate::state::lock(&self.sessions)
                    .get(&device)
                    .cloned()
                    .ok_or_else(|| MikoError::not_found("no running workflow"))?;
                let mut state = crate::state::lock(&session.state);
                if let Some(p) = control {
                    if p.run_id.is_some_and(|id| id != session.run_id) {
                        return Err(MikoError::busy("the selected workflow has changed"));
                    }
                    if p.start_at.is_some() && p.command != "reschedule" {
                        return Err(MikoError::usage("start_at requires reschedule"));
                    }
                    match p.command.as_str() {
                        "start_now" | "reschedule" => {
                            if state.start_at.is_none() {
                                return Err(MikoError::busy("workflow is no longer scheduled"));
                            }
                            let now = chrono::Utc::now().timestamp();
                            state.start_at = Some(if p.command == "start_now" {
                                now
                            } else {
                                p.start_at
                                    .filter(|at| *at > now && *at <= now + 86_400)
                                    .ok_or_else(|| {
                                        MikoError::usage("choose a start within the next 24 hours")
                                    })?
                            });
                        }
                        "pause" => {
                            state.paused = true;
                            state.steps = 0;
                        }
                        "resume" => {
                            state.paused = false;
                            state.steps = 0;
                        }
                        "step" => {
                            state.paused = true;
                            state.steps = 1;
                        }
                        "stop" => session.cancel.cancel(),
                        _ => {
                            return Err(MikoError::usage(
                                "command must be pause, resume, step, stop, start_now or reschedule",
                            ));
                        }
                    }
                }
                Ok(
                    json!({"device":device,"paused":state.paused,"node":state.current,"name":session.name,"run_id":session.run_id,"start_at":state.start_at}),
                )
            }
            _ => Err(MikoError::usage("unknown workflow command")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct DisconnectedScreenshot {
        attempts: u32,
        reconnects: u32,
    }
    #[async_trait]
    impl ScreenshotRecovery for DisconnectedScreenshot {
        async fn capture(&mut self) -> MikoResult<Vec<u8>> {
            self.attempts += 1;
            if self.attempts == 1 {
                Err(MikoError::sdk("adb: device offline"))
            } else {
                Ok(vec![1, 2, 3])
            }
        }
        async fn restore(
            &mut self,
            _: std::time::Instant,
            _: &MikoError,
            cancel: &Cancel,
        ) -> MikoResult<()> {
            cancel.check()?;
            self.reconnects += 1;
            Ok(())
        }
    }

    #[tokio::test]
    async fn node_screenshot_recovers_after_disconnect() {
        let mut screenshot = DisconnectedScreenshot::default();
        assert_eq!(
            capture_with_recovery(&mut screenshot, &Cancel::new())
                .await
                .unwrap(),
            vec![1, 2, 3]
        );
        assert_eq!((screenshot.attempts, screenshot.reconnects), (2, 1));
    }

    #[test]
    fn reconnect_only_for_transient_and_safe_failures() {
        let offline = MikoError::sdk("adb: device offline");
        assert!(connection_lost(&offline));
        let missing = MikoError::not_found("device '127.0.0.1:5555' not found")
            .with_data(json!({"serial":"127.0.0.1:5555"}));
        assert!(connection_lost(&missing));
        let uncertain = MikoError::sdk("device offline").with_data(json!({"flow_fatal":true}));
        assert!(!connection_lost(&uncertain));
        assert!(!connection_lost(&MikoError::not_found("script missing")));
    }
}
