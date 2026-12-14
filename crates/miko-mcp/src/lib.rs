//! MCP server exposing Miko to AI agents (`miko mcp`, stdio).
//!
//! Generic tools cover every protocol command (`command_list`,
//! `command_run`, `jobs_*`); typed tools cover the hot paths of driving a
//! device (`screenshot`, `tap`, `swipe`, `type_text`, `press_key`, `ui_dump`,
//! `logcat_tail`). Destructive commands follow D5.

pub mod device;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::Engine;
use miko_client::Client;
use miko_core::provider::CommandSpec;
use miko_core::{ConnectInfo, MikoError, MikoResult};
use rmcp::model::{
    CallToolRequestParams, CallToolResponse, CallToolResult, ContentBlock, Implementation,
    JsonObject, ListToolsResult, PaginatedRequestParams, ServerCapabilities, ServerConfig, Tool,
    ToolAnnotations,
};
use rmcp::service::RequestContext;
use rmcp::{ErrorData as McpError, RoleServer, ServerHandler, ServiceExt};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::device::DeviceIo;

/// Methods that only make sense on a raw protocol connection.
const NOT_CALLABLE: &[&str] = &[
    "hello",
    "events.subscribe",
    "logcat.follow",
    "daemon.shutdown",
    "daemon.quit",
];
const DEFAULT_RUN_TIMEOUT_S: u64 = 900;
const UI_DUMP_LIMIT: usize = 400_000;

#[derive(Debug, Clone, Default)]
pub struct McpOptions {
    /// Allow destructive commands on devices the agent doesn't own (D5).
    pub allow_destructive: bool,
}

pub struct MikoMcp {
    client: Arc<Client>,
    opts: McpOptions,
    input_tasks: Arc<InputTasks>,
}

struct InputTasks {
    state: std::sync::Mutex<(bool, usize)>,
    finished: tokio::sync::Notify,
    shutdown: tokio::sync::watch::Sender<bool>,
}

impl InputTasks {
    fn new() -> Self {
        Self {
            state: std::sync::Mutex::new((false, 0)),
            finished: tokio::sync::Notify::new(),
            shutdown: tokio::sync::watch::channel(false).0,
        }
    }

    async fn shutdown(&self) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).0 = true;
        self.shutdown.send_replace(true);
        loop {
            let finished = self.finished.notified();
            if self.state.lock().unwrap_or_else(|e| e.into_inner()).1 == 0 {
                return;
            }
            finished.await;
        }
    }

    fn begin(self: &Arc<Self>) -> Option<InputTaskGuard> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if state.0 {
            return None;
        }
        state.1 += 1;
        Some(InputTaskGuard(self.clone()))
    }
}

struct InputTaskGuard(Arc<InputTasks>);
impl Drop for InputTaskGuard {
    fn drop(&mut self) {
        self.0.state.lock().unwrap_or_else(|e| e.into_inner()).1 -= 1;
        self.0.finished.notify_one();
    }
}

impl std::fmt::Debug for MikoMcp {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MikoMcp")
            .field("opts", &self.opts)
            .finish_non_exhaustive()
    }
}

/// Serves MCP on stdin/stdout until the client disconnects.
pub async fn serve_stdio(client: Client, opts: McpOptions) -> MikoResult<()> {
    let handler = MikoMcp::new(client, opts);
    let input_tasks = handler.input_tasks.clone();
    let service = handler
        .serve(rmcp::transport::stdio())
        .await
        .map_err(|e| MikoError::unexpected(format!("MCP initialize failed: {e}")))?;
    let result = service
        .waiting()
        .await
        .map_err(|e| MikoError::unexpected(format!("MCP server: {e}")));
    input_tasks.shutdown().await;
    result.map(|_| ())
}

// ---- tool params --------------------------------------------------------

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct CommandListArgs {
    /// Only commands whose id starts with this, e.g. `device.`.
    #[serde(default)]
    prefix: Option<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct CommandRunArgs {
    /// Command id from command_list, e.g. `device.start`.
    command: String,
    /// Params object matching the command's schema.
    #[serde(default)]
    params: Option<Value>,
    /// For long-running commands: wait at most this long (default 900 s),
    /// then return the job so it can be checked with jobs_list.
    #[serde(default)]
    timeout_s: Option<u64>,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct JobsListArgs {
    /// Include finished jobs.
    #[serde(default)]
    all: bool,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct JobArgs {
    /// Job id.
    job: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct DeviceArgs {
    /// Device name or id.
    device: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct RecordScreenArgs {
    /// Running device name or id.
    device: String,
    /// Absolute path to a new MP4 on the Mac.
    path: PathBuf,
    /// Duration in seconds (default 10).
    #[schemars(range(min = 1))]
    seconds: Option<u32>,
}

#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Coords {
    /// Pixels of the screenshot tool's image (default).
    #[default]
    Screenshot,
    /// Raw device pixels.
    Device,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct TapArgs {
    device: String,
    x: f64,
    y: f64,
    /// Coordinate space of x/y (default: the screenshot image).
    #[serde(default)]
    coords: Coords,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SwipeArgs {
    device: String,
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
    /// Gesture duration in ms (default 300).
    #[serde(default)]
    duration_ms: Option<u32>,
    #[serde(default)]
    coords: Coords,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct TypeArgs {
    device: String,
    /// Unicode text to paste into the focused field via the Guest Helper.
    text: String,
    /// Press Enter afterwards.
    #[serde(default)]
    enter: bool,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct KeyArgs {
    device: String,
    /// `GoHome`, `GoBack`, `AppSwitch`, `Enter`, `Power`, `AudioVolumeUp`,
    /// `AudioVolumeDown`, `Tab`, `Backspace`, `ArrowUp`/`Down`/`Left`/`Right`.
    key: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct LogcatArgs {
    device: String,
    /// Number of recent lines (default 200).
    #[serde(default)]
    lines: Option<u32>,
    /// logcat filter specs, e.g. `["ActivityManager:I", "*:S"]`.
    #[serde(default)]
    filter: Vec<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct EmptyArgs {}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SyncStartArgs {
    leader: String,
    followers: Vec<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SavedRun {
    /// Managed workflow ID returned by flow_list.
    id: uuid::Uuid,
    devices: Vec<String>,
    /// Optional one-time Unix timestamp within the next 24 hours.
    start_at: Option<i64>,
    #[serde(default)]
    failure_screenshot: bool,
    #[serde(default)]
    breakpoints: Vec<usize>,
}

#[derive(JsonSchema, serde::Serialize)]
struct ReportArgs {
    id: uuid::Uuid,
}
#[derive(JsonSchema, serde::Serialize)]
struct HistoryArgs {
    limit: Option<usize>,
    offset: Option<usize>,
}
#[derive(JsonSchema, serde::Serialize)]
struct PresetArgs {
    id: uuid::Uuid,
    synchronize: Option<bool>,
}
#[derive(JsonSchema, serde::Serialize)]
struct ScreensArgs {
    devices: Vec<String>,
}
#[derive(JsonSchema, serde::Serialize)]
struct AppCheckArgs {
    device: String,
    package: String,
}
#[derive(JsonSchema, serde::Serialize)]
struct ControlArgs {
    device: String,
    /// pause, resume, step, stop, start_now or reschedule
    command: String,
    run_id: Option<uuid::Uuid>,
    start_at: Option<i64>,
}

fn schema<T: JsonSchema>() -> JsonObject {
    let mut v = serde_json::to_value(schemars::schema_for!(T))
        .unwrap_or_else(|_| json!({ "type": "object" }));
    if let Some(o) = v.as_object_mut() {
        o.remove("$schema");
        o.remove("title");
    }
    match v {
        Value::Object(o) => o,
        _ => JsonObject::new(),
    }
}

fn tool<T: JsonSchema>(name: &'static str, desc: &'static str, ann: ToolAnnotations) -> Tool {
    Tool::new(name, desc, Arc::new(schema::<T>())).with_annotations(ann)
}

fn read_only() -> ToolAnnotations {
    ToolAnnotations::new()
        .read_only(true)
        .destructive(false)
        .idempotent(true)
        .open_world(false)
}

fn interacts() -> ToolAnnotations {
    ToolAnnotations::new()
        .read_only(false)
        .destructive(false)
        .idempotent(false)
        .open_world(false)
}

fn idempotent() -> ToolAnnotations {
    ToolAnnotations::new()
        .read_only(false)
        .destructive(false)
        .idempotent(true)
        .open_world(false)
}

fn parse<T: serde::de::DeserializeOwned>(args: Option<JsonObject>) -> MikoResult<T> {
    miko_core::provider::parse_params(Value::Object(args.unwrap_or_default()))
}

/// A Miko error as a tool result the agent can read and act on.
fn tool_error(e: &MikoError) -> CallToolResult {
    let mut r = CallToolResult::error(vec![ContentBlock::text(format!(
        "{}: {}",
        e.code, e.message
    ))]);
    r.structured_content = Some(json!({ "code": e.code, "message": e.message, "data": e.data }));
    r
}

fn ok_json(v: Value) -> CallToolResult {
    let text = serde_json::to_string_pretty(&v).unwrap_or_default();
    let mut r = CallToolResult::success(vec![ContentBlock::text(text)]);
    r.structured_content = Some(if v.is_object() {
        v
    } else {
        json!({ "result": v })
    });
    r
}

impl MikoMcp {
    pub fn new(client: Client, opts: McpOptions) -> Self {
        Self {
            client: Arc::new(client),
            opts,
            input_tasks: Arc::new(InputTasks::new()),
        }
    }

    pub fn tools() -> Vec<Tool> {
        vec![
            tool::<EmptyArgs>("flow_list", "List managed workflows and IDs", read_only()),
            tool::<SavedRun>(
                "flow_run",
                "Submit a saved workflow on one or more devices. Returns job IDs immediately, including scheduled runs",
                interacts(),
            ),
            tool::<EmptyArgs>(
                "flow_schedules",
                "List all pending schedules with device and run_id",
                read_only(),
            ),
            tool::<ControlArgs>(
                "flow_control",
                "Pause, resume, step, stop, start now or reschedule a run",
                interacts(),
            ),
            tool::<HistoryArgs>("flow_history", "List recent local run reports", read_only()),
            tool::<ReportArgs>(
                "flow_report",
                "Read one local run report by ID",
                read_only(),
            ),
            tool::<EmptyArgs>(
                "sync_preset_list",
                "List saved multi-engine setups",
                read_only(),
            ),
            tool::<PresetArgs>(
                "sync_preset_launch",
                "Start preset engines without an active sync session. With synchronize=true, open the specified app on all members before forwarding input",
                interacts(),
            ),
            tool::<ScreensArgs>(
                "screenshots",
                "Save multiple device screenshots locally and return per-device PNG paths or errors",
                interacts(),
            ),
            tool::<AppCheckArgs>(
                "app_diagnose",
                "Check compatibility of an installed Android app",
                read_only(),
            ),
            tool::<CommandListArgs>(
                "command_list",
                "List Avo device, app, file and workflow commands with their schemas and flags. Use with command_run.",
                read_only(),
            ),
            tool::<CommandRunArgs>(
                "command_run",
                "Run any Miko command by id, e.g. {\"command\":\"device.start\",\"params\":{\"device\":\"Phone\"}}. Long-running commands are waited for. Destructive commands only work on devices you created (agent-owned) unless the server allows them.",
                ToolAnnotations::new()
                    .read_only(false)
                    .destructive(true)
                    .idempotent(false)
                    .open_world(false),
            ),
            tool::<JobsListArgs>(
                "jobs_list",
                "Long-running operations (boots, installs) and their progress.",
                read_only(),
            ),
            tool::<JobArgs>(
                "jobs_cancel",
                "Cancel a running job; the device stays as it was before.",
                ToolAnnotations::new()
                    .read_only(false)
                    .destructive(false)
                    .idempotent(true)
                    .open_world(false),
            ),
            tool::<DeviceArgs>(
                "screenshot",
                "PNG of a running Avo device at native resolution. tap/swipe take coordinates in this image.",
                read_only(),
            ),
            tool::<RecordScreenArgs>(
                "record_screen",
                "Save a silent MP4 of a running device without a player window. Returns a pending job for longer recordings.",
                interacts(),
            ),
            tool::<TapArgs>("tap", "Tap a point on a running device.", interacts()),
            tool::<SwipeArgs>(
                "swipe",
                "Swipe/drag between two points (scroll, open the app drawer, …).",
                interacts(),
            ),
            tool::<TypeArgs>(
                "type_text",
                "Type text into the focused field of a running device.",
                interacts(),
            ),
            tool::<KeyArgs>(
                "press_key",
                "Press a device key: GoHome, GoBack, AppSwitch, Enter, Power, volume…",
                interacts(),
            ),
            tool::<DeviceArgs>(
                "ui_dump",
                "The on-screen UI hierarchy, normally JSON with text, resource-id and bounds, or fallback XML. Pass coords=device when using bounds with tap or swipe.",
                read_only(),
            ),
            tool::<LogcatArgs>(
                "logcat_tail",
                "Recent device log lines, optionally filtered.",
                read_only(),
            ),
            tool::<SyncStartArgs>(
                "sync_start",
                "Start an input synchronizer session (one session at a time): mirrors player input from leader to followers while the leader's player window is open.",
                interacts(),
            ),
            tool::<EmptyArgs>(
                "sync_stop",
                "Stop the active input synchronizer session.",
                idempotent(),
            ),
            tool::<EmptyArgs>(
                "sync_status",
                "Return the active input synchronizer session, or null.",
                read_only(),
            ),
        ]
    }

    async fn specs(&self) -> MikoResult<Vec<CommandSpec>> {
        self.client.call_as("commands.list", json!({})).await
    }

    async fn io(&self, selector: &str) -> MikoResult<DeviceIo> {
        let info: Option<ConnectInfo> = self
            .client
            .call_as("avo.status", json!({"device":selector}))
            .await?;
        let info = info
            .ok_or_else(|| MikoError::not_found(format!("Avo device {selector} is not running")))?;
        Ok(DeviceIo::new(info, self.client.clone()))
    }

    async fn run_input<T, F, Fut>(&self, operation: F) -> MikoResult<T>
    where
        T: Send + 'static,
        F: FnOnce(tokio::sync::watch::Receiver<bool>) -> Fut + Send + 'static,
        Fut: std::future::Future<Output = MikoResult<T>> + Send + 'static,
    {
        // Keep the input connection alive long enough to lift the final touch.
        let (request_alive, mut request_closed) = tokio::sync::oneshot::channel::<()>();
        let tasks = self.input_tasks.clone();
        let mut shutdown = tasks.shutdown.subscribe();
        let guard = tasks.begin().ok_or_else(miko_core::cancel::cancelled)?;
        let task = tokio::spawn(async move {
            let _guard = guard;
            let (cancel, receiver) = tokio::sync::watch::channel(false);
            let operation = operation(receiver);
            tokio::pin!(operation);
            tokio::select! {
                result = &mut operation => return result,
                _ = &mut request_closed => {},
                _ = shutdown.wait_for(|closing| *closing) => {},
            }
            cancel.send_replace(true);
            let _ = operation.await;
            Err(miko_core::cancel::cancelled())
        });
        let result = task
            .await
            .map_err(|error| MikoError::unexpected(format!("input task failed: {error}")))?;
        drop(request_alive);
        result
    }

    /// D5: destructive commands need `--allow-destructive` or an agent-owned device.
    async fn check_policy(&self, spec: &CommandSpec, params: &Value) -> MikoResult<()> {
        if !spec.destructive || self.opts.allow_destructive {
            return Ok(());
        }
        let denied = |target: &str| {
            MikoError::usage(format!(
                "{} is destructive and {} isn't agent-owned; ask the user to run it, or start `miko mcp --allow-destructive`",
                spec.id, target
            ))
            .with_data(json!({ "policy": "D5", "command": spec.id }))
        };
        let targets: Vec<&Value> = if spec.id == "batch.submit" {
            params["devices"].as_array().into_iter().flatten().collect()
        } else {
            vec![&params["device"]]
        };
        if targets.is_empty() {
            return Err(denied("the target"));
        }
        for target in targets {
            let device = target.as_str().ok_or_else(|| denied("the target"))?;
            if self
                .client
                .call("device.details", json!({"device":device}))
                .await?["agent_owned"]
                != true
            {
                return Err(denied(device));
            }
        }
        Ok(())
    }

    async fn command_run(&self, args: CommandRunArgs) -> MikoResult<Value> {
        if NOT_CALLABLE.contains(&args.command.as_str()) {
            return Err(MikoError::usage(format!(
                "{} can't be called through MCP",
                args.command
            )));
        }
        let specs = self.specs().await?;
        let spec = specs.iter().find(|s| s.id == args.command).ok_or_else(|| {
            MikoError::usage(format!(
                "unknown command {}; see command_list",
                args.command
            ))
        })?;
        let mut params = args.params.unwrap_or_else(|| json!({}));
        // Devices an agent creates are its own (D5), unless it says otherwise.
        if matches!(
            spec.id.as_str(),
            "device.create" | "device.create_from_profile" | "app.instance.create"
        ) && let Some(o) = params.as_object_mut()
        {
            o.entry("agent_owned").or_insert(json!(true));
        }
        self.check_policy(spec, &params).await?;
        let v = self.client.call(&spec.id, params).await?;
        let Some(job) = miko_client::pending_job(&v) else {
            return Ok(v);
        };
        let deadline =
            Instant::now() + Duration::from_secs(args.timeout_s.unwrap_or(DEFAULT_RUN_TIMEOUT_S));
        loop {
            let j = self
                .client
                .wait_job(job, Some(Duration::from_secs(5)))
                .await?;
            match j.state {
                miko_core::JobState::Succeeded => return Ok(j.result.unwrap_or(Value::Null)),
                miko_core::JobState::Failed => {
                    return Err(j
                        .error
                        .unwrap_or_else(|| MikoError::unexpected(format!("{} failed", spec.id))));
                }
                miko_core::JobState::Cancelled => return Err(miko_core::cancel::cancelled()),
                _ if Instant::now() >= deadline => {
                    return Ok(
                        json!({ "job": j, "pending": true, "note": "still running; check jobs_list or cancel with jobs_cancel" }),
                    );
                }
                _ => {}
            }
        }
    }

    fn point(x: f64, y: f64) -> (u32, u32) {
        (x.max(0.0).round() as u32, y.max(0.0).round() as u32)
    }

    async fn dispatch(&self, name: &str, args: Option<JsonObject>) -> MikoResult<CallToolResult> {
        let shortcut = match name {
            "flow_list" => Some("flow.list"),
            "flow_schedules" => Some("flow.schedules"),
            "flow_control" => Some("flow.control"),
            "flow_history" => Some("flow.history"),
            "flow_report" => Some("flow.report"),
            "sync_preset_list" => Some("sync.preset.list"),
            "sync_preset_launch" => Some("sync.preset.launch"),
            "screenshots" => Some("media.screenshots"),
            "app_diagnose" => Some("app.diagnose"),
            _ => None,
        };
        if let Some(command) = shortcut {
            return Ok(ok_json(
                self.command_run(CommandRunArgs {
                    command: command.into(),
                    params: args.map(Value::Object),
                    timeout_s: None,
                })
                .await?,
            ));
        }
        match name {
            "flow_run" => {
                let a: SavedRun = parse(args)?;
                if a.devices.is_empty() {
                    return Err(MikoError::usage("select at least one device"));
                }
                let saved = self.client.call("flow.get", json!({"id":a.id})).await?;
                let mut rows = Vec::new();
                let mut seen = std::collections::BTreeSet::new();
                for device in a.devices {
                    if !seen.insert(device.to_ascii_lowercase()) {
                        continue;
                    }
                    let mut params = json!({"device":device,"flow":saved["flow"],"breakpoints":a.breakpoints,"failure_screenshot":a.failure_screenshot});
                    if let Some(time) = a.start_at {
                        params["start_at"] = json!(time);
                    }
                    let reply = match self.client.call("flow.run", params).await {
                        Ok(v) => json!({"device":device,"job":miko_client::pending_job(&v)}),
                        Err(e) => json!({"device":device,"error":e.message}),
                    };
                    rows.push(reply);
                }
                Ok(ok_json(json!({"runs":rows})))
            }
            "command_list" => {
                let a: CommandListArgs = parse(args)?;
                let specs: Vec<CommandSpec> = self
                    .specs()
                    .await?
                    .into_iter()
                    .filter(|s| a.prefix.as_deref().is_none_or(|p| s.id.starts_with(p)))
                    .collect();
                Ok(ok_json(json!({ "commands": specs })))
            }
            "command_run" => Ok(ok_json(self.command_run(parse(args)?).await?)),
            "jobs_list" => {
                let a: JobsListArgs = parse(args)?;
                Ok(ok_json(
                    json!({ "jobs": self.client.call("jobs.list", json!({ "all": a.all })).await? }),
                ))
            }
            "jobs_cancel" => {
                let a: JobArgs = parse(args)?;
                Ok(ok_json(
                    self.client
                        .call("jobs.cancel", json!({ "job": a.job }))
                        .await?,
                ))
            }
            "screenshot" => {
                let a: DeviceArgs = parse(args)?;
                let io = self.io(&a.device).await?;
                let (png, w, h) = io.screenshot().await?;
                let b64 = base64::engine::general_purpose::STANDARD.encode(&png);
                let note = format!("Screenshot {w}×{h}. tap/swipe accept these pixel coordinates.");
                let mut r = CallToolResult::success(vec![
                    ContentBlock::image(b64, "image/png"),
                    ContentBlock::text(note),
                ]);
                r.structured_content =
                    Some(json!({ "width": w, "height": h, "screen": { "width": w, "height": h } }));
                Ok(r)
            }
            "record_screen" => {
                let args: RecordScreenArgs = parse(args)?;
                Ok(ok_json(
                    self.command_run(CommandRunArgs {
                        command: "media.record".into(),
                        params: Some(
                            json!({"device":args.device,"path":args.path,"seconds":args.seconds}),
                        ),
                        timeout_s: Some(20),
                    })
                    .await?,
                ))
            }
            "tap" => {
                let a: TapArgs = parse(args)?;
                let io = self.io(&a.device).await?;
                let (x, y) = Self::point(a.x, a.y);
                self.run_input(
                    move |_| async move { io.tap(x, y, a.coords == Coords::Device).await },
                )
                .await?;
                Ok(ok_json(json!({ "tapped": { "x": x, "y": y } })))
            }
            "swipe" => {
                let a: SwipeArgs = parse(args)?;
                let io = self.io(&a.device).await?;
                let from = Self::point(a.x1, a.y1);
                let to = Self::point(a.x2, a.y2);
                self.run_input(move |cancel| async move {
                    io.swipe(
                        from,
                        to,
                        a.duration_ms.unwrap_or(300).clamp(10, 10_000),
                        a.coords == Coords::Device,
                        cancel,
                    )
                    .await
                })
                .await?;
                Ok(ok_json(
                    json!({ "swiped": { "from": [from.0, from.1], "to": [to.0, to.1] } }),
                ))
            }
            "type_text" => {
                let a: TypeArgs = parse(args)?;
                let io = self.io(&a.device).await?;
                let text = a.text.clone();
                let enter = a.enter;
                self.run_input(move |cancel| async move {
                    io.type_text(&text).await?;
                    if enter && !*cancel.borrow() {
                        io.press_key("Enter").await?;
                    }
                    Ok(())
                })
                .await?;
                Ok(ok_json(json!({ "typed": a.text.chars().count() })))
            }
            "press_key" => {
                let a: KeyArgs = parse(args)?;
                let io = self.io(&a.device).await?;
                let key = a.key.clone();
                self.run_input(move |_| async move { io.press_key(&key).await })
                    .await?;
                Ok(ok_json(json!({ "pressed": a.key })))
            }
            "ui_dump" => {
                let a: DeviceArgs = parse(args)?;
                let dump = self.io(&a.device).await?.ui_dump().await?;
                let text = if let Some(tree) = dump.get("tree") {
                    tree.to_string()
                } else {
                    let mut xml = dump["xml"]
                        .as_str()
                        .ok_or_else(|| MikoError::unexpected("UI hierarchy is missing"))?
                        .to_owned();
                    if xml.len() > UI_DUMP_LIMIT {
                        let cut = (0..=UI_DUMP_LIMIT)
                            .rev()
                            .find(|i| xml.is_char_boundary(*i))
                            .unwrap_or(0);
                        xml.truncate(cut);
                        xml.push_str("\n<!-- truncated -->");
                    }
                    xml
                };
                let mut result = CallToolResult::success(vec![ContentBlock::text(text)]);
                result.structured_content = Some(json!({
                    "format": dump["format"], "screen": dump["screen"], "coords": "device"
                }));
                Ok(result)
            }
            "logcat_tail" => {
                let a: LogcatArgs = parse(args)?;
                let v = self
                    .client
                    .call("logcat.dump", json!({ "device": a.device, "lines": a.lines.unwrap_or(200), "filter": a.filter }))
                    .await?;
                Ok(CallToolResult::success(vec![ContentBlock::text(
                    v["text"].as_str().unwrap_or_default(),
                )]))
            }
            "sync_start" => {
                let a: SyncStartArgs = parse(args)?;
                let leader = self.io(&a.leader).await?.boot_id();
                let mut followers = Vec::with_capacity(a.followers.len());
                for name in a.followers {
                    followers.push(self.io(&name).await?.boot_id());
                }
                Ok(ok_json(
                    self.client
                        .call("avo.sync", json!({"leader": leader, "followers":followers}))
                        .await?,
                ))
            }
            "sync_stop" => {
                let _: EmptyArgs = parse(args)?;
                Ok(ok_json(self.client.call("avo.sync", json!({})).await?))
            }
            "sync_status" => {
                let _: EmptyArgs = parse(args)?;
                Ok(ok_json(
                    self.client.call("avo.sync_status", json!({})).await?,
                ))
            }
            other => Err(MikoError::usage(format!("unknown tool {other}"))),
        }
    }
}

impl ServerHandler for MikoMcp {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
            .with_server_info(Implementation::new("miko", env!("CARGO_PKG_VERSION")))
            .with_instructions(
                "Miko runs Cuttlefish arm64 Android devices with Avo. Use command_run with device.list to find a saved device and device.start to start it. screenshot, tap, swipe, type_text and ui_dump work without a player window. Use flow_list and flow_run for saved workflows, flow_schedules and flow_control for scheduling, and screenshots for multiple devices. command_list lists the available commands.",
            )
    }

    fn list_tools(
        &self,
        _request: Option<PaginatedRequestParams>,
        _context: RequestContext<RoleServer>,
    ) -> impl Future<Output = Result<ListToolsResult, McpError>> + Send + '_ {
        std::future::ready(Ok(ListToolsResult::with_all_items(Self::tools())))
    }

    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        _context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, McpError> {
        let name = request.name.to_string();
        if !Self::tools().iter().any(|t| t.name == name) {
            return Err(McpError::invalid_params(
                format!("unknown tool {name}"),
                None,
            ));
        }
        let started = Instant::now();
        let result = match self.dispatch(&name, request.arguments).await {
            Ok(r) => r,
            Err(e) => tool_error(&e),
        };
        tracing::debug!(tool = %name, ms = started.elapsed().as_millis() as u64, "tool call");
        Ok(CallToolResponse::Complete(result))
    }
}
