//! Shared local workflow library and multi-engine operations.
use super::*;
use miko_automation::Flow;
use serde::de::DeserializeOwned;
use std::fs;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Id {
    id: Uuid,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SaveFlow {
    /// Omit to create a new managed workflow. Only existing IDs can be updated.
    id: Option<Uuid>,
    flow: Flow,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct History {
    /// Maximum reports, newest first (default 50, maximum 200).
    limit: Option<usize>,
    offset: Option<usize>,
}

fn failure(e: impl std::fmt::Display) -> MikoError {
    MikoError::unexpected(e.to_string())
}

fn read<T: DeserializeOwned>(path: &Path) -> MikoResult<T> {
    let bytes = fs::read(path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            MikoError::not_found("record not found")
        } else {
            failure(e)
        }
    })?;
    serde_json::from_slice(&bytes).map_err(failure)
}

fn save(path: &Path, value: &impl Serialize) -> MikoResult<()> {
    let dir = path
        .parent()
        .ok_or_else(|| MikoError::usage("invalid storage path"))?;
    fs::create_dir_all(dir).map_err(failure)?;
    let mut tmp = tempfile::NamedTempFile::new_in(dir).map_err(failure)?;
    serde_json::to_writer_pretty(&mut tmp, value).map_err(failure)?;
    tmp.persist(path).map_err(failure)?;
    Ok(())
}

fn workflow(ctx: &CallCtx, method: &str, params: Value) -> MikoResult<Value> {
    let root = ctx.daemon.paths().data.join("workflows");
    let logs = ctx.daemon.paths().logs.join("flows");
    match method {
        "flow.list" => {
            let _: NoParams = parse_params(params)?;
            let mut rows = Vec::new();
            if root.exists() {
                for entry in fs::read_dir(root).map_err(failure)? {
                    let path = entry.map_err(failure)?.path();
                    let Some(id) = path
                        .file_stem()
                        .and_then(|s| s.to_str())
                        .and_then(|s| s.parse::<Uuid>().ok())
                    else {
                        continue;
                    };
                    if path.file_name() != Some(std::ffi::OsStr::new(&format!("{id}.json"))) {
                        continue;
                    }
                    let f: Flow = read(&path)?;
                    rows.push(json!({"id":id,"name":f.name,"nodes":f.nodes.len()}));
                }
            }
            rows.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
            Ok(json!({"flows":rows}))
        }
        "flow.save" => {
            let p: SaveFlow = parse_params(params)?;
            p.flow.validate()?;
            let id = p.id.unwrap_or_else(Uuid::new_v4);
            let path = root.join(format!("{id}.json"));
            if p.id.is_some() && !path.is_file() {
                return Err(MikoError::not_found("workflow not found"));
            }
            save(&path, &p.flow)?;
            Ok(json!({"id":id,"name":p.flow.name}))
        }
        "flow.get" | "flow.delete" => {
            let Id { id } = parse_params(params)?;
            let path = root.join(format!("{id}.json"));
            let flow: Flow = read(&path)?;
            if method == "flow.delete" {
                fs::remove_file(path).map_err(failure)?;
                return Ok(json!({"deleted":id}));
            }
            Ok(json!({"id":id,"flow":flow}))
        }
        "flow.report" => {
            let Id { id } = parse_params(params)?;
            let dir = logs.join(id.to_string());
            let report: Value = read(&dir.join("report.json"))?;
            let shot = dir.join("failure.png");
            Ok(
                json!({"id":id,"report":report,"log_dir":dir,"failure_screenshot":shot.is_file().then_some(shot)}),
            )
        }
        "flow.history" => {
            let p: History = parse_params(params)?;
            let mut entries = Vec::new();
            if logs.exists() {
                for item in fs::read_dir(logs).map_err(failure)? {
                    let dir = item.map_err(failure)?.path();
                    let Some(id) = dir
                        .file_name()
                        .and_then(|s| s.to_str())
                        .and_then(|s| s.parse::<Uuid>().ok())
                    else {
                        continue;
                    };
                    let path = dir.join("report.json");
                    if let Ok(time) = path.metadata().and_then(|m| m.modified()) {
                        entries.push((time, id, path));
                    }
                }
            }
            entries.sort_unstable_by(|a, b| b.cmp(a));
            let total = entries.len();
            let mut rows = Vec::new();
            for (time, id, path) in entries
                .into_iter()
                .skip(p.offset.unwrap_or(0))
                .take(p.limit.unwrap_or(50).min(200))
            {
                let r: Value = read(&path)?;
                rows.push(json!({
                    "id":id, "finished_at":chrono::DateTime::<chrono::Utc>::from(time),
                    "device":r["device"], "name":r["name"], "elapsed_ms":r["elapsed_ms"],
                    "error":r["error"], "failed_node":r["failed_node"]
                }));
            }
            Ok(json!({"total":total,"reports":rows}))
        }
        _ => Err(MikoError::usage("unknown library command")),
    }
}

#[derive(Serialize, Deserialize, JsonSchema)]
struct App {
    package: String,
    name: String,
}

#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Preset {
    #[serde(default = "Uuid::new_v4")]
    #[schemars(default)]
    id: Uuid,
    name: String,
    leader: String,
    followers: Vec<String>,
    #[serde(default)]
    options: SyncOptions,
    app: Option<App>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Launch {
    id: Uuid,
    /// Enable input forwarding after starting all members. Defaults to false.
    #[serde(default)]
    synchronize: bool,
}

#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Record {
    #[serde(default = "Uuid::new_v4")]
    #[schemars(default)]
    id: Uuid,
    name: String,
    package: String,
    engine: String,
    #[serde(default)]
    version: String,
    #[serde(default)]
    api: String,
    /// Seconds since 2001-01-01 UTC, matching the desktop library.
    #[serde(default = "now")]
    #[schemars(default)]
    date: f64,
    /// 0 unrated, 1 works, 2 partial, 3 does not run.
    rating: u8,
    #[serde(default)]
    note: String,
    #[serde(default)]
    details: String,
}
fn now() -> f64 {
    chrono::Utc::now().timestamp_millis() as f64 / 1000.0 - 978307200.0
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Filter {
    package: Option<String>,
    rating: Option<u8>,
}

#[derive(Serialize, Deserialize, JsonSchema, PartialEq)]
#[serde(deny_unknown_fields)]
struct Controller {
    name: String,
    vendor: Option<i64>,
    product: Option<i64>,
    package: Option<String>,
}
#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Stick {
    deadzone: f64,
    sensitivity: f64,
    #[serde(default)]
    invert_x: bool,
    #[serde(default)]
    invert_y: bool,
}
#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Tuning {
    left: Stick,
    right: Stick,
    trigger_threshold: f64,
}
#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Pad {
    controller: Controller,
    tuning: Tuning,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Screens {
    devices: Vec<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Instance {
    /// Source device. Only the app installation and OBBs are copied, not user data.
    device: String,
    target: String,
    package: String,
    display_name: Option<String>,
    #[serde(default)]
    agent_owned: bool,
}
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Preference {
    package: String,
    /// Preferred device, or an empty string to clear the preference.
    device: Option<String>,
    favorite: Option<bool>,
}
#[derive(Default, Serialize, Deserialize)]
struct Preferences {
    favorites: BTreeSet<String>,
    devices: BTreeMap<String, String>,
}

fn load<T: DeserializeOwned + Default>(path: &Path) -> MikoResult<T> {
    if path.try_exists().map_err(failure)? {
        read(path)
    } else {
        Ok(T::default())
    }
}

fn records(root: &Path, method: &str, params: Value) -> MikoResult<Value> {
    if method.starts_with("sync.preset.") {
        let path = root.join("sync-presets.json");
        let mut items: Vec<Preset> = load(&path)?;
        match method {
            "sync.preset.list" => {
                let _: NoParams = parse_params(params)?;
                return Ok(json!({"presets":items}));
            }
            "sync.preset.save" => {
                let mut p: Preset = parse_params(params)?;
                p.name = p.name.trim().to_owned();
                p.leader = name(&p.leader)?;
                let mut seen = BTreeSet::from([p.leader.clone()]);
                for id in &mut p.followers {
                    *id = name(id)?;
                    if !seen.insert(id.clone()) {
                        return Err(MikoError::usage("duplicate preset member"));
                    }
                }
                if p.name.is_empty()
                    || p.followers.is_empty()
                    || p.options.jitter_ms > 20
                    || items.iter().any(|it| it.id != p.id && it.name == p.name)
                {
                    return Err(MikoError::usage(
                        "use a unique preset name, followers and jitter_ms 0..20",
                    ));
                }
                if let Some(app) = &p.app {
                    miko_widgets::apps::check_package(&app.package)?;
                }
                let result = json!(p);
                if let Some(row) = items.iter_mut().find(|it| it.id == p.id) {
                    *row = p
                } else {
                    items.push(p)
                }
                save(&path, &items)?;
                return Ok(result);
            }
            "sync.preset.get" | "sync.preset.delete" => {
                let Id { id } = parse_params(params)?;
                let index = items
                    .iter()
                    .position(|it| it.id == id)
                    .ok_or_else(|| MikoError::not_found("preset not found"))?;
                if method == "sync.preset.get" {
                    return Ok(json!(items[index]));
                }
                items.remove(index);
                save(&path, &items)?;
                return Ok(json!({"deleted":id}));
            }
            _ => return Err(MikoError::usage("unknown record command")),
        }
    }
    if method.starts_with("compatibility.") {
        let path = root.join("compatibility.json");
        let mut items: Vec<Record> = load(&path)?;
        match method {
            "compatibility.list" => {
                let q: Filter = parse_params(params)?;
                items.retain(|r| {
                    q.package.as_ref().is_none_or(|s| *s == r.package)
                        && q.rating.is_none_or(|n| n == r.rating)
                });
                return Ok(json!({"records":items}));
            }
            "compatibility.save" => {
                let r: Record = parse_params(params)?;
                miko_widgets::apps::check_package(&r.package)?;
                if r.rating > 3 {
                    return Err(MikoError::usage("rating must be 0..3"));
                }
                items.retain(|i| i.id != r.id);
                items.insert(0, r);
                save(&path, &items)?;
                return Ok(json!(items[0]));
            }
            "compatibility.get" | "compatibility.delete" => {
                let Id { id } = parse_params(params)?;
                let index = items
                    .iter()
                    .position(|r| r.id == id)
                    .ok_or_else(|| MikoError::not_found("record not found"))?;
                if method == "compatibility.get" {
                    return Ok(json!(items[index]));
                }
                items.remove(index);
                save(&path, &items)?;
                return Ok(json!({"deleted":id}));
            }
            _ => return Err(MikoError::usage("unknown record command")),
        }
    }
    let path = root.join("gamepad.json");
    let mut pads: Vec<Pad> = load(&path)?;
    match method {
        "gamepad.list" => {
            let _: NoParams = parse_params(params)?;
            return Ok(json!({"profiles":pads}));
        }
        "gamepad.save" => {
            let pad: Pad = parse_params(params)?;
            let t = &pad.tuning;
            if pad.controller.name.trim().is_empty()
                || !(0.0..=0.95).contains(&t.trigger_threshold)
                || [&t.left, &t.right].iter().any(|s| {
                    !(0.0..=0.95).contains(&s.deadzone) || !(0.1..=5.0).contains(&s.sensitivity)
                })
            {
                return Err(MikoError::usage(
                    "invalid controller, threshold, deadzone or sensitivity",
                ));
            }
            pads.retain(|i| i.controller != pad.controller);
            pads.push(pad);
        }
        "gamepad.get" | "gamepad.delete" => {
            let c: Controller = parse_params(params)?;
            let i = pads
                .iter()
                .position(|p| p.controller == c)
                .ok_or_else(|| MikoError::not_found("controller profile not found"))?;
            if method == "gamepad.get" {
                return Ok(json!(pads[i]));
            }
            pads.remove(i);
        }
        _ => return Err(MikoError::usage("unknown library method")),
    }
    save(&path, &pads)?;
    Ok(json!({"profiles":pads}))
}

pub(crate) struct LibraryProvider(pub(crate) Arc<AvoProvider>);

#[async_trait::async_trait]
impl CommandProvider for LibraryProvider {
    fn name(&self) -> &str {
        "library"
    }
    async fn call(&self, ctx: &CallCtx, method: &str, params: Value) -> MikoResult<Value> {
        let value = self.0.library_command(ctx, method, params).await?;
        if method.ends_with(".save") || method.ends_with(".delete") || method == "app.instance.set"
        {
            ctx.daemon
                .emit("device.library_changed", json!({"method":method}));
        }
        Ok(value)
    }

    fn commands(&self) -> Vec<CommandSpec> {
        vec![
            CommandSpec::new::<NoParams>(
                "flow.list",
                "List managed workflows without reading arbitrary files",
            ),
            CommandSpec::new::<Id>("flow.get", "Read a workflow for editing or flow.run"),
            CommandSpec::new::<SaveFlow>("flow.save", "Validate and save a managed workflow"),
            CommandSpec::new::<Id>("flow.delete", "Delete one managed workflow").destructive(),
            CommandSpec::new::<History>(
                "flow.history",
                "Page through completed local workflow reports",
            ),
            CommandSpec::new::<Id>(
                "flow.report",
                "Read a run report and failure screenshot location",
            ),
            CommandSpec::new::<NoParams>("sync.preset.list", "List multi-engine presets"),
            CommandSpec::new::<Id>("sync.preset.get", "Get a multi-engine preset"),
            CommandSpec::new::<Preset>(
                "sync.preset.save",
                "Create or update a preset by ID, including leader and followers",
            ),
            CommandSpec::new::<Id>("sync.preset.delete", "Remove one multi-engine preset")
                .destructive(),
            CommandSpec::new::<Launch>(
                "sync.preset.launch",
                "Start preset members and open the app on the leader or all members when syncing",
            )
            .long_running(),
            CommandSpec::new::<Filter>(
                "compatibility.list",
                "Filter local compatibility records by package or rating",
            ),
            CommandSpec::new::<Id>("compatibility.get", "Read one compatibility record"),
            CommandSpec::new::<Record>(
                "compatibility.save",
                "Save a local assessment; omit id and date for a new record",
            ),
            CommandSpec::new::<Id>(
                "compatibility.delete",
                "Remove one local compatibility assessment",
            )
            .destructive(),
            CommandSpec::new::<Screens>(
                "media.screenshots",
                "Capture main displays as PNG files in a new local directory",
            )
            .long_running(),
            CommandSpec::new::<NoParams>("gamepad.list", "List saved controller tuning profiles"),
            CommandSpec::new::<Controller>(
                "gamepad.get",
                "Read a controller profile by hardware and optional package",
            ),
            CommandSpec::new::<Pad>(
                "gamepad.save",
                "Save stick sensitivity, inversion, deadzones and trigger threshold",
            ),
            CommandSpec::new::<Controller>("gamepad.delete", "Delete a controller profile")
                .destructive(),
            CommandSpec::new::<Instance>(
                "app.instance.create",
                "Start source and new device, install package and OBBs without user data",
            )
            .long_running(),
            CommandSpec::new::<NoParams>(
                "app.instance.preferences",
                "Read favorite packages and preferred devices",
            ),
            CommandSpec::new::<Preference>(
                "app.instance.set",
                "Set favorite and/or preferred device for a package",
            ),
            CommandSpec::new::<Package>(
                "app.instance.list",
                "Check which running devices have a package; report stopped devices as unknown",
            ),
            CommandSpec::new::<AppTarget>(
                "app.instance.launch",
                "Launch a package on the selected or preferred device",
            )
            .long_running(),
        ]
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Package {
    package: String,
}
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct AppTarget {
    package: String,
    device: Option<String>,
}

// "pm path" exits non-zero on a missing package. A filtered package list
// distinguishes an ordinary miss from a failed ADB request.
async fn installed(adb: &miko_adb::Adb, package: &str) -> MikoResult<bool> {
    let lines = adb
        .shell(&format!("pm list packages --user 0 {package}"))
        .await?;
    Ok(lines
        .lines()
        .any(|s| s.trim().strip_prefix("package:") == Some(package)))
}

impl AvoProvider {
    async fn ensure_running(&self, ctx: &CallCtx, id: &str) -> MikoResult<()> {
        ctx.cancel.check()?;
        if !self.batch_running(ctx, id).await? {
            self.call(ctx, "device.start", json!({"device":id})).await?;
        }
        Ok(())
    }

    async fn create_instance(&self, ctx: &CallCtx, p: Instance) -> MikoResult<Value> {
        miko_widgets::apps::check_package(&p.package)?;
        let source = name(&p.device)?;
        let target = name(&p.target)?;
        let profile = read_profile(&profiles(ctx), &source)?;
        if profiles(ctx).join(format!("{target}.json")).exists() {
            return Err(MikoError::busy("target already exists"));
        }
        self.ensure_running(ctx, &source).await?;
        if !installed(&self.running_target(&source).await?.1, &p.package).await? {
            return Err(MikoError::not_found("package not installed on source"));
        }
        ctx.cancel.check()?;
        {
            let _guard = self.profiles.lock().await;
            let mut definition = import(
                ctx,
                Create {
                    device: target.clone(),
                    display_name: p.display_name,
                    image_dir: profile.image_dir,
                    runtime_app: Some(profile.runtime_app),
                    adb_path: Some(profile.adb_path),
                    agent_owned: p.agent_owned,
                    hardware: profile.hardware,
                    sync_mac_environment: false,
                    host_web_links: None,
                    root_enabled: profile.root_enabled,
                    shell_root: profile.shell_root,
                },
            )?;
            if profile.output_muted {
                definition.output_muted = true;
                write_profile(ctx, &definition, true)?;
            }
        }
        ctx.daemon.emit("device.changed", json!({"device":target}));
        let result = async {
            self.ensure_running(ctx, &target).await?;
            ctx.cancel.check()?;
            miko_widgets::apps::call(
                ctx,
                "app.copy_install",
                json!({"device":source,"target":target,"package":p.package}),
            )
            .await
        }
        .await
        .map_err(|e| e.with_data(json!({"retained_device":target})))?;
        Ok(json!({"device":target,"package":p.package,"installation":result}))
    }

    async fn library_command(
        &self,
        ctx: &CallCtx,
        method: &str,
        params: Value,
    ) -> MikoResult<Value> {
        let root = &ctx.daemon.paths().data;
        let prefs = root.join("app-preferences.json");
        match method {
            "app.instance.create" => self.create_instance(ctx, parse_params(params)?).await,
            "app.instance.preferences" => {
                let _: NoParams = parse_params(params)?;
                Ok(json!(load::<Preferences>(&prefs)?))
            }
            "app.instance.set" => {
                let p: Preference = parse_params(params)?;
                miko_widgets::apps::check_package(&p.package)?;
                let device = match p.device.as_deref() {
                    Some(id) if !id.is_empty() => {
                        let id = name(id)?;
                        let (_, adb) = self.running_target(&id).await?;
                        if !installed(&adb, &p.package).await? {
                            return Err(MikoError::not_found(format!(
                                "{} is not installed on {id}",
                                p.package
                            )));
                        }
                        Some(id)
                    }
                    _ => None,
                };
                let _lock = self.library.lock().await;
                let mut stored: Preferences = load(&prefs)?;
                if let Some(id) = device {
                    stored.devices.insert(p.package.clone(), id);
                } else if p.device.is_some() {
                    stored.devices.remove(&p.package);
                }
                if let Some(favorite) = p.favorite {
                    if favorite {
                        stored.favorites.insert(p.package);
                    } else {
                        stored.favorites.remove(&p.package);
                    }
                }
                save(&prefs, &stored)?;
                Ok(json!(stored))
            }
            "app.instance.list" => {
                let Package { package } = parse_params(params)?;
                miko_widgets::apps::check_package(&package)?;
                let mut rows = Vec::new();
                for profile in registered_profiles(ctx)? {
                    let id = profile.device;
                    let result = async {
                        if let Some((_, adb)) = self.target(&id).await? {
                            installed(&adb, &package).await.map(Some)
                        } else {
                            Ok(None)
                        }
                    }
                    .await;
                    rows.push(match result {
                        Ok(found) => json!({"device":id,"installed":found}),
                        Err(e) => json!({"device":id,"installed":null,"error":e.message}),
                    });
                }
                Ok(json!({"package":package,"devices":rows}))
            }
            "app.instance.launch" => {
                let p: AppTarget = parse_params(params)?;
                miko_widgets::apps::check_package(&p.package)?;
                let device = match p.device {
                    Some(s) => name(&s)?,
                    None => load::<Preferences>(&prefs)?
                        .devices
                        .remove(&p.package)
                        .ok_or_else(|| MikoError::usage("specify a device or set a preference"))?,
                };
                self.ensure_running(ctx, &device).await?;
                miko_widgets::apps::call(
                    ctx,
                    "app.launch",
                    json!({"device":device,"package":p.package}),
                )
                .await
            }
            "sync.preset.launch" => {
                let p: Launch = parse_params(params)?;
                let preset: Preset =
                    parse_params(records(root, "sync.preset.get", json!({"id":p.id}))?)?;
                let conflict =
                    || MikoError::busy("stop the active sync session before launching a preset");
                if self.sync.lock().await.is_some() {
                    return Err(conflict());
                }
                let ids: Vec<_> = std::iter::once(&preset.leader)
                    .chain(&preset.followers)
                    .collect();
                for id in &ids {
                    read_profile(&profiles(ctx), id)?;
                }
                for id in &ids {
                    self.ensure_running(ctx, id).await?;
                }
                if let Some(app) = &preset.app {
                    for id in &ids {
                        ctx.cancel.check()?;
                        miko_widgets::apps::call(
                            ctx,
                            "app.launch",
                            json!({"device":id,"package":app.package}),
                        )
                        .await?;
                        if !p.synchronize {
                            break;
                        }
                    }
                }
                let mut boots = Vec::new();
                if p.synchronize {
                    for id in &ids {
                        let (boot, adb) = self.running_target(id).await?;
                        if let Some(app) = &preset.app {
                            let state = adb.shell("dumpsys activity activities").await?;
                            if resumed_package(&state) != Some(app.package.as_str()) {
                                return Err(MikoError::busy(format!(
                                    "{} is not in the foreground on {id}",
                                    app.package
                                )));
                            }
                        }
                        boots.push(boot);
                    }
                }
                let mut session = self.sync.lock().await;
                ctx.cancel.check()?;
                if session.is_some() {
                    return Err(conflict());
                }
                if let Some((&leader, followers)) = boots.split_first() {
                    self.apply_sync(
                        &mut session,
                        SyncParams {
                            leader: Some(leader),
                            followers: followers.to_vec(),
                            options: Some(preset.options),
                        },
                    )
                    .await?;
                    ctx.daemon.emit("device.sync.changed", json!({}));
                }
                Ok(json!({"members":ids,"synchronized":p.synchronize}))
            }
            "media.screenshots" => {
                let p: Screens = parse_params(params)?;
                if p.devices.is_empty() {
                    return Err(MikoError::usage("select at least one device"));
                }
                let dir = ctx
                    .daemon
                    .paths()
                    .logs
                    .join("screenshots")
                    .join(Uuid::new_v4().to_string());
                tokio::fs::create_dir_all(&dir).await.map_err(failure)?;
                let mut rows = Vec::new();
                for (i, id) in p.devices.iter().enumerate() {
                    ctx.cancel.check()?;
                    let path = dir.join(format!("{i}.png"));
                    match self
                        .call(ctx, "media.screenshot", json!({"device":id,"path":path}))
                        .await
                    {
                        Ok(_) => rows.push(json!({"device":id,"path":path})),
                        Err(e) => rows.push(json!({"device":id,"error":e.message})),
                    }
                }
                Ok(json!({"screenshots":rows}))
            }
            _ => {
                let _guard = self.library.lock().await;
                if method.starts_with("flow.") {
                    workflow(ctx, method, params)
                } else {
                    records(root, method, params)
                }
            }
        }
    }
}
