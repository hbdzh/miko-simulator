//! Avo device lifecycle and input routing during the runtime migration.

mod camera;
mod scripts;

use std::path::PathBuf;
use std::time::Instant;

use miko_automation::{DisplayInfo, Event as RecordedEvent, PlaybackOptions, Recorder};
use miko_backend::{GuestClient, GuestEvent};
use miko_core::provider::{CallCtx, CommandProvider, CommandSpec, NoParams};
use miko_core::{AudioTap, DisplaySize, MikoError, MikoResult};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use crate::avo_images::{self, ImagePath};

use {
    miko_backend::avo::{ConnectionInfo, Instance, LaunchSpec, SHARED_ANDROID_PATH, SharedMount},
    miko_core::provider::{DeviceParams, parse_params},
    serde_json::json,
    std::{
        collections::{BTreeMap, BTreeSet},
        sync::Arc,
    },
    tokio::sync::Mutex,
};

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Start {
    /// Device name, consisting of letters, numbers, hyphens or underscores.
    device: Option<String>,
    runtime_app: Option<PathBuf>,
    image_dir: Option<PathBuf>,
    adb_path: Option<PathBuf>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Definition {
    device: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    display_name: Option<String>,
    image_dir: PathBuf,
    runtime_app: PathBuf,
    adb_path: PathBuf,
    #[serde(default)]
    agent_owned: bool,
    #[serde(default)]
    hardware: Hardware,
    #[serde(default)]
    sync_mac_environment: bool,
    #[serde(default)]
    root_enabled: bool,
    #[serde(default)]
    cameras: camera::Cameras,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum DeviceProfile {
    #[default]
    Cuttlefish,
    Pixel7,
    PixelTablet,
}

impl DeviceProfile {
    fn properties(self) -> &'static str {
        match self {
            Self::Cuttlefish => "",
            Self::Pixel7 => {
                "ro.product.brand=google\nro.product.manufacturer=Google\nro.product.model=Pixel 7\nro.product.device=panther\nro.product.name=panther\n"
            }
            Self::PixelTablet => {
                "ro.product.brand=google\nro.product.manufacturer=Google\nro.product.model=Pixel Tablet\nro.product.device=tangorpro\nro.product.name=tangorpro\n"
            }
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, JsonSchema)]
#[serde(default, deny_unknown_fields)]
struct Hardware {
    #[schemars(range(min = 1, max = 16))]
    cpus: u8,
    #[schemars(range(min = 1024, max = 16384))]
    memory_mib: u32,
    #[schemars(range(min = 320, max = 2560))]
    width: u32,
    #[schemars(range(min = 320, max = 2560))]
    height: u32,
    #[schemars(range(min = 72, max = 1000))]
    density: u32,
    profile: DeviceProfile,
}

impl Default for Hardware {
    fn default() -> Self {
        Self {
            cpus: 4,
            memory_mib: 3072,
            width: 720,
            height: 1280,
            density: 320,
            profile: DeviceProfile::default(),
        }
    }
}

impl Hardware {
    fn validate(self) -> MikoResult<()> {
        if !(1..=16).contains(&self.cpus)
            || !(1024..=16384).contains(&self.memory_mib)
            || !(320..=2560).contains(&self.width)
            || !(320..=2560).contains(&self.height)
            || !(72..=1000).contains(&self.density)
        {
            return Err(MikoError::usage(
                "Avo hardware is outside the supported range",
            ));
        }
        Ok(())
    }
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Edit {
    device: String,
    name: Option<String>,
    cpus: Option<u8>,
    ram_mb: Option<u32>,
    width: Option<u32>,
    height: Option<u32>,
    density: Option<u32>,
    sync_mac_environment: Option<bool>,
    /// Enable Magisk Root at the next cold boot.
    root_enabled: Option<bool>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Create {
    /// Device name, consisting of ASCII letters, numbers, hyphens or underscores.
    device: String,
    /// Name shown in the desktop device library.
    display_name: Option<String>,
    /// Directory containing an unpacked Cuttlefish arm64 image.
    image_dir: PathBuf,
    /// Avo.app, when installed outside the Applications directories.
    runtime_app: Option<PathBuf>,
    /// The platform-tools adb executable.
    adb_path: Option<PathBuf>,
    #[serde(default)]
    agent_owned: bool,
    /// Initial VM hardware and Android product profile.
    #[serde(default)]
    hardware: Hardware,
    #[serde(default)]
    sync_mac_environment: bool,
    /// Enable Magisk Root at the first boot. Defaults to false.
    #[serde(default)]
    root_enabled: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct GpsSet {
    device: String,
    #[schemars(range(min = -90, max = 90))]
    latitude: f64,
    #[schemars(range(min = -180, max = 180))]
    longitude: f64,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Rotate {
    boot_id: Uuid,
    /// Direction: clockwise (1, the default) or counterclockwise (-1).
    direction: Option<i8>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Resize {
    boot_id: Uuid,
    #[schemars(range(min = 320, max = 2560))]
    width: u32,
    #[schemars(range(min = 320, max = 2560))]
    height: u32,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct CloneDevice {
    device: String,
    name: String,
    display_name: Option<String>,
}

pub(crate) fn name(value: &str) -> MikoResult<String> {
    if value.is_empty()
        || value.len() > 48
        || !value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return Err(MikoError::usage(
            "Avo device name must be 1–48 ASCII letters, numbers, hyphens or underscores",
        ));
    }
    Ok(value.to_ascii_lowercase())
}

fn profiles(ctx: &CallCtx) -> PathBuf {
    ctx.daemon.paths().data.join("avo/profiles")
}

fn device_root(ctx: &CallCtx) -> PathBuf {
    ctx.daemon.paths().data.join("avo/devices")
}

fn registered_profiles(ctx: &CallCtx) -> MikoResult<Vec<Definition>> {
    let root = profiles(ctx);
    let directory = match std::fs::read_dir(&root) {
        Ok(directory) => directory,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(MikoError::unexpected(format!(
                "reading Avo profiles: {error}"
            )));
        }
    };
    let mut result = Vec::new();
    for item in directory {
        let path = item
            .map_err(|e| MikoError::unexpected(e.to_string()))?
            .path();
        if path.extension().and_then(|ext| ext.to_str()) == Some("json")
            && let Some(name) = path.file_stem().and_then(|name| name.to_str())
        {
            result.push(read_profile(&root, name)?);
        }
    }
    result.sort_by(|a, b| a.device.cmp(&b.device));
    Ok(result)
}

fn read_profile(root: &std::path::Path, device: &str) -> MikoResult<Definition> {
    let path = root.join(format!("{device}.json"));
    let bytes = std::fs::read(path).map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            MikoError::not_found(format!("no Avo device named {device}"))
        } else {
            MikoError::unexpected(format!("reading Avo device {device}: {error}"))
        }
    })?;
    serde_json::from_slice(&bytes)
        .map_err(|error| MikoError::unexpected(format!("reading Avo device {device}: {error}")))
}

fn import(ctx: &CallCtx, params: Create) -> MikoResult<Definition> {
    let device = name(&params.device)?;
    params.hardware.validate()?;
    let image_dir = params.image_dir.canonicalize().map_err(|error| {
        MikoError::usage(format!("select a Cuttlefish image directory: {error}"))
    })?;
    miko_sdk::cuttlefish::validate_image(&image_dir)?;
    let runtime_app = miko_backend::avo::bundled_runtime()
        .or(params.runtime_app)
        .or_else(miko_backend::avo::find_runtime)
        .ok_or_else(|| MikoError::usage("no bundled avo-vmm; select a local Avo.app"))?;
    let runtime_app = miko_backend::avo::validate_runtime(&runtime_app)?;
    let adb_path = miko_adb::bundled_binary()
        .or(params.adb_path)
        .map_or_else(|| ctx.daemon.adb_path(), Ok)?
        .canonicalize()
        .map_err(|error| MikoError::usage(format!("select platform-tools adb: {error}")))?;
    if !adb_path.is_file() {
        return Err(MikoError::usage("select the platform-tools adb executable"));
    }
    let definition = Definition {
        display_name: params.display_name.filter(|s| !s.trim().is_empty()),
        device,
        image_dir,
        runtime_app,
        adb_path,
        agent_owned: params.agent_owned,
        hardware: params.hardware,
        sync_mac_environment: params.sync_mac_environment,
        root_enabled: params.root_enabled,
        cameras: camera::Cameras::default(),
    };
    write_profile(ctx, &definition, false)?;
    Ok(definition)
}

fn write_profile(ctx: &CallCtx, definition: &Definition, replace: bool) -> MikoResult<()> {
    let profiles = profiles(ctx);
    let result = (|| -> std::io::Result<()> {
        std::fs::create_dir_all(&profiles)?;
        let mut file = tempfile::NamedTempFile::new_in(&profiles)?;
        serde_json::to_writer_pretty(&mut file, definition)?;
        file.as_file().sync_all()?;
        let path = profiles.join(format!("{}.json", definition.device));
        if replace {
            file.persist(path)?;
        } else {
            file.persist_noclobber(path)?;
        }
        Ok(())
    })();
    result.map_err(|error| {
        if error.kind() == std::io::ErrorKind::AlreadyExists {
            MikoError::busy(format!("{} already exists", definition.device))
        } else {
            MikoError::unexpected(format!("saving Avo device: {error}"))
        }
    })
}

fn delete_device(profile: PathBuf, data: PathBuf) -> std::io::Result<()> {
    if !data.exists() {
        return std::fs::remove_file(profile);
    }
    let staging = tempfile::tempdir_in(data.parent().ok_or(std::io::ErrorKind::InvalidInput)?)?;
    let staged = staging.path().join("device");
    std::fs::rename(&data, &staged)?;
    if let Err(error) = std::fs::remove_file(profile) {
        if let Err(restore) = std::fs::rename(&staged, data) {
            let path = staging.keep();
            return Err(std::io::Error::other(format!(
                "{error}; restoring device data failed: {restore}; data at {}",
                path.display()
            )));
        }
        return Err(error);
    }
    staging.close()
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Boot {
    boot_id: Uuid,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Geometry {
    boot_id: Uuid,
    /// Include the oriented Android display size as logical_screen.
    #[serde(default)]
    include_logical: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ScreenshotFile {
    device: String,
    path: PathBuf,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "format", rename_all = "lowercase")]
pub(crate) enum UiDump {
    Json { tree: Value, screen: DisplaySize },
    Xml { xml: String, screen: DisplaySize },
}

fn android_screen(wm_size: &str, rotation: u32) -> MikoResult<DisplaySize> {
    let (mut width, mut height) = miko_adb::parse_wm_size(wm_size)
        .ok_or_else(|| MikoError::unexpected("Android returned no display size"))?;
    if !rotation.is_multiple_of(2) {
        std::mem::swap(&mut width, &mut height);
    }
    let size = DisplaySize { width, height };
    if !size.is_valid() {
        return Err(MikoError::unexpected(
            "Android returned an empty display size",
        ));
    }
    Ok(size)
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ClipboardSet {
    device: String,
    text: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ClipboardSync {
    text: String,
    only_boot_id: Option<Uuid>,
    except_boot_id: Option<Uuid>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct RecordStart {
    boot_id: Uuid,
    width: u32,
    height: u32,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct RecordStop {
    boot_id: Uuid,
    name: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Status {
    device: Option<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Touch {
    boot_id: Uuid,
    point: Option<Point>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Point {
    x: u16,
    y: u16,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Input {
    boot_id: Uuid,
    event: InputEvent,
}

#[derive(Clone, Debug, Deserialize, Serialize, JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case")]
pub(crate) enum InputEvent {
    /// Native touchscreen units, 0..32767.
    Touch {
        id: u32,
        x: u16,
        y: u16,
        down: bool,
    },
    Key {
        code: u16,
        down: bool,
    },
    NamedKey {
        key: String,
        down: bool,
    },
    Text {
        text: String,
    },
    EditingShortcut {
        key: EditingShortcut,
        text: Option<String>,
    },
    Gamepad {
        buttons: u32,
        axes: [i32; 8],
    },
    Release,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum EditingShortcut {
    A,
    C,
    V,
    X,
    Z,
    LineStart,
    LineEnd,
    DocumentStart,
    DocumentEnd,
    DeleteLineStart,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SyncParams {
    /// The source VM's boot ID. Omit to end synchronization.
    leader: Option<Uuid>,
    #[serde(default)]
    followers: Vec<Uuid>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum InputOwner {
    Client(u64),
    Flow(Uuid),
    Sync,
}

struct Recording {
    owner: u64,
    display: DisplayInfo,
    rotation: u32,
    recorder: Recorder,
}

impl Recording {
    fn record(&mut self, event: &InputEvent) {
        let point = |x, y| {
            let (x, y) = rotate_touch(x, y, (4 - self.rotation) % 4);
            (f64::from(x) / 32767.0, f64::from(y) / 32767.0)
        };
        let event = match event {
            InputEvent::Touch { id, x, y, down } if *id == 1 => {
                let (x, y) = point(*x, *y);
                RecordedEvent::Touch { x, y, down: *down }
            }
            InputEvent::Touch { id, x, y, down } if (3..=9).contains(id) => {
                let (x, y) = point(*x, *y);
                RecordedEvent::MappedTouch {
                    id: *id as i32,
                    x,
                    y,
                    down: *down,
                }
            }
            InputEvent::NamedKey { key, down } => RecordedEvent::Key {
                key: key.clone(),
                down: *down,
            },
            InputEvent::Text { text } => RecordedEvent::Text { text: text.clone() },
            InputEvent::EditingShortcut {
                key: EditingShortcut::V,
                text: Some(text),
            } => RecordedEvent::Paste { text: text.clone() },
            _ => return,
        };
        if event.fits_format() {
            let _ = self.recorder.record(event, Instant::now());
        }
    }
}

fn rotate_touch(x: u16, y: u16, rotation: u32) -> (u16, u16) {
    let (x, y) = (x.min(32767), y.min(32767));
    match rotation % 4 {
        1 => (32767 - y, x),
        2 => (32767 - x, 32767 - y),
        3 => (y, 32767 - x),
        _ => (x, y),
    }
}

struct Session {
    instance: Instance,
    owner: Option<InputOwner>,
    points: BTreeMap<u32, (u16, u16)>,
    keys: BTreeSet<u16>,
    gamepad: bool,
    recording: Option<Recording>,
    playback: Option<scripts::PlaybackControl>,
    location: Option<(f64, f64)>,
}

impl Session {
    fn new(instance: Instance) -> Self {
        Self {
            instance,
            owner: None,
            points: BTreeMap::new(),
            keys: BTreeSet::new(),
            gamepad: false,
            recording: None,
            playback: None,
            location: None,
        }
    }

    async fn release(&mut self) -> MikoResult<()> {
        if let Some(rec) = &mut self.recording {
            let _ = rec.recorder.release_inputs(Instant::now());
        }
        let mut result = self.instance.touch(&[]).await;
        self.points.clear();
        for key in std::mem::take(&mut self.keys) {
            result = result.and(self.instance.key(key, false).await);
        }
        if std::mem::take(&mut self.gamepad) {
            result = result.and(self.instance.gamepad(0, [0; 8]).await);
        }
        result = result.and(self.instance.unplug_gamepad().await);
        self.owner = None;
        result
    }

    async fn chord(&mut self, modifier: Option<u16>, key: u16) -> MikoResult<()> {
        let modifier = modifier.filter(|code| !self.keys.contains(code));
        if let Some(code) = modifier {
            self.keys.insert(code);
            self.instance.key(code, true).await?;
        }
        self.keys.insert(key);
        self.instance.key(key, true).await?;
        self.instance.key(key, false).await?;
        self.keys.remove(&key);
        if let Some(code) = modifier {
            self.instance.key(code, false).await?;
            self.keys.remove(&code);
        }
        Ok(())
    }

    async fn editing_shortcut(
        &mut self,
        key: EditingShortcut,
        text: Option<&str>,
    ) -> MikoResult<()> {
        const CTRL: Option<u16> = Some(29);
        match key {
            EditingShortcut::A => self.chord(CTRL, 30).await,
            EditingShortcut::C => self.chord(CTRL, 46).await,
            EditingShortcut::V => {
                if let Some(text) = text {
                    self.instance.guest()?.set_clipboard(text).await?;
                }
                self.chord(CTRL, 47).await
            }
            EditingShortcut::X => self.chord(CTRL, 45).await,
            EditingShortcut::Z => self.chord(CTRL, 44).await,
            EditingShortcut::LineStart => self.chord(None, 102).await,
            EditingShortcut::LineEnd => self.chord(None, 107).await,
            EditingShortcut::DocumentStart => self.chord(CTRL, 102).await,
            EditingShortcut::DocumentEnd => self.chord(CTRL, 107).await,
            EditingShortcut::DeleteLineStart => {
                self.chord(Some(42), 102).await?;
                self.chord(None, 14).await
            }
        }
    }

    async fn apply(&mut self, owner: InputOwner, event: &InputEvent) -> MikoResult<()> {
        if self.owner.is_some_and(|current| current != owner) {
            return Err(MikoError::busy("another source owns the Avo device input"));
        }
        // The stock virtual keyboard advertises evdev codes 1–248 and
        // Android's Recents key (KEY_APPSELECT) is outside that range.
        if let InputEvent::NamedKey { key, down } = event
            && ["AppSwitch", "APP_SWITCH", "Recents"]
                .iter()
                .any(|alias| key.eq_ignore_ascii_case(alias))
        {
            if *down {
                self.instance.guest()?.open_recents().await?;
            }
            return Ok(());
        }
        let event = match event {
            InputEvent::NamedKey { key, down } => InputEvent::Key {
                code: key_code(key)?,
                down: *down,
            },
            other => other.clone(),
        };
        let result = match event {
            InputEvent::Touch { id, x, y, down } => {
                if down {
                    if self.points.len() == 10 && !self.points.contains_key(&id) {
                        return Err(MikoError::usage("Avo supports up to ten active touches"));
                    }
                    self.points.insert(id, (x.min(32767), y.min(32767)));
                } else {
                    self.points.remove(&id);
                }
                let points: Vec<_> = self
                    .points
                    .iter()
                    .map(|(&id, &(x, y))| (id, x, y))
                    .collect();
                self.instance.touch(&points).await
            }
            InputEvent::Key { code, down } => {
                if down {
                    self.keys.insert(code);
                }
                let result = self.instance.key(code, down).await;
                if !down && result.is_ok() {
                    self.keys.remove(&code);
                }
                result
            }
            InputEvent::Gamepad { buttons, axes } => {
                self.gamepad = true;
                let result = self.instance.gamepad(buttons, axes).await;
                if buttons == 0 && axes == [0; 8] && result.is_ok() {
                    self.gamepad = false;
                }
                result
            }
            InputEvent::Text { ref text } => self.instance.guest()?.input_text(text).await,
            InputEvent::EditingShortcut { key, ref text } => {
                self.editing_shortcut(key, text.as_deref()).await
            }
            InputEvent::Release => return self.release().await,
            InputEvent::NamedKey { .. } => return Err(MikoError::usage("unknown Avo key")),
        };
        if result.is_err() {
            let _ = self.release().await;
        } else {
            self.owner =
                (!self.points.is_empty() || !self.keys.is_empty() || self.gamepad).then_some(owner);
        }
        result
    }

    async fn stop(mut self) {
        let _ = self.release().await;
        self.instance.stop().await;
    }
}

fn key_code(key: &str) -> MikoResult<u16> {
    let upper = key.to_ascii_uppercase();
    let row = |row: &str, base| {
        row.find(&upper)
            .filter(|_| upper.len() == 1)
            .map(|i| base + i as u16)
    };
    let code = match upper.as_str() {
        "ESC" | "ESCAPE" => Some(1),
        "-" => Some(12),
        "=" => Some(13),
        "BACKSPACE" | "DELETE" => Some(14),
        "TAB" => Some(15),
        "[" => Some(26),
        "]" => Some(27),
        "ENTER" | "RETURN" | "DPAD_CENTER" => Some(28),
        "CONTROL" | "CTRL" => Some(29),
        ";" => Some(39),
        "'" => Some(40),
        "`" => Some(41),
        "SHIFT" => Some(42),
        "\\" => Some(43),
        "," => Some(51),
        "." => Some(52),
        "/" => Some(53),
        "ALT" => Some(56),
        "SPACE" | " " => Some(57),
        "ARROWUP" | "UP" | "DPAD_UP" => Some(103),
        "ARROWLEFT" | "LEFT" | "DPAD_LEFT" => Some(105),
        "ARROWRIGHT" | "RIGHT" | "DPAD_RIGHT" => Some(106),
        "ARROWDOWN" | "DOWN" | "DPAD_DOWN" => Some(108),
        "MUTE" => Some(113),
        "VOLUME_DOWN" => Some(114),
        "VOLUME_UP" => Some(115),
        "POWER" => Some(116),
        "BACK" | "GOBACK" => Some(158),
        "GOHOME" | "HOME" => Some(172),
        _ => row("1234567890", 2)
            .or_else(|| row("QWERTYUIOP", 16))
            .or_else(|| row("ASDFGHJKL", 30))
            .or_else(|| row("ZXCVBNM", 44)),
    };
    code.ok_or_else(|| MikoError::usage(format!("unsupported Avo key: {key}")))
}

#[derive(Clone)]
struct Running {
    boot_id: Uuid,
    session: Arc<Mutex<Option<Session>>>,
    display: Arc<Mutex<()>>,
}

#[derive(Clone, Serialize)]
struct SyncSession {
    leader: Uuid,
    followers: BTreeSet<Uuid>,
}

#[derive(Default)]
pub(crate) struct AvoProvider {
    running: Mutex<BTreeMap<String, Running>>,
    starting: Mutex<()>,
    profiles: Mutex<()>,
    sync: Mutex<Option<SyncSession>>,
    scripts: std::sync::Arc<std::sync::Mutex<()>>,
}

impl AvoProvider {
    pub(crate) async fn running_count(&self) -> usize {
        self.running.lock().await.len()
    }

    pub(crate) fn is_idle(&self) -> bool {
        self.starting.try_lock().is_ok() && self.running.try_lock().is_ok_and(|map| map.is_empty())
    }

    async fn by_boot(&self, boot: Uuid) -> MikoResult<Running> {
        self.running
            .lock()
            .await
            .values()
            .find(|vm| vm.boot_id == boot)
            .cloned()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))
    }

    async fn guest(vm: &Running) -> MikoResult<GuestClient> {
        vm.session
            .lock()
            .await
            .as_ref()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
            .instance
            .guest()
    }

    async fn named_running(&self, device: &str) -> MikoResult<Running> {
        let device = name(device)?;
        self.running
            .lock()
            .await
            .get(&device)
            .cloned()
            .ok_or_else(|| MikoError::not_found(format!("Avo device {device} is stopped")))
    }

    pub(crate) async fn target(&self, name: &str) -> MikoResult<Option<(Uuid, miko_adb::Adb)>> {
        let vm = self
            .running
            .lock()
            .await
            .get(&name.to_ascii_lowercase())
            .cloned();
        let Some(vm) = vm else {
            return Ok(None);
        };
        let slot = vm.session.lock().await;
        slot.as_ref()
            .map(|s| Ok((vm.boot_id, s.instance.adb()?)))
            .transpose()
    }

    pub(crate) async fn running_target(&self, name: &str) -> MikoResult<(Uuid, miko_adb::Adb)> {
        self.target(name)
            .await?
            .ok_or_else(|| MikoError::not_found(format!("Avo device {name} is not running")))
    }

    pub(crate) async fn reconnect(&self, boot: Uuid) -> MikoResult<miko_adb::Adb> {
        let vm = self.by_boot(boot).await?;
        let mut slot = vm.session.lock().await;
        let instance = &mut slot
            .as_mut()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
            .instance;
        if instance.exited() {
            return Err(MikoError::not_found("the Avo boot has stopped"));
        }
        let adb = instance.adb()?;
        drop(slot);
        adb.reconnect_device().await?;
        Ok(adb)
    }

    pub(crate) async fn connection(&self, name: &str) -> MikoResult<ConnectionInfo> {
        let (boot, _) = self.running_target(name).await?;
        let vm = self.by_boot(boot).await?;
        let slot = vm.session.lock().await;
        let info = slot
            .as_ref()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
            .instance
            .info()?;
        drop(slot);
        self.reconnect(boot).await?;
        Ok(info)
    }

    pub(crate) async fn screenshot(&self, boot: Uuid) -> MikoResult<Vec<u8>> {
        let vm = self.by_boot(boot).await?;
        let source = vm
            .session
            .lock()
            .await
            .as_ref()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
            .instance
            .screenshot_source()?;
        source.png().await
    }

    pub(crate) async fn geometry(&self, boot: Uuid) -> MikoResult<(u32, u32, u32)> {
        let vm = self.by_boot(boot).await?;
        let slot = vm.session.lock().await;
        let session = slot
            .as_ref()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
        Ok(session.instance.geometry())
    }

    pub(crate) async fn ui_dump(&self, boot: Uuid) -> MikoResult<UiDump> {
        let vm = self.by_boot(boot).await?;
        if let Ok(guest) = Self::guest(&vm).await
            && let Ok(text) = guest.ui_tree().await
            && let Ok(UiDump::Json { tree, screen }) = serde_json::from_str::<UiDump>(&text)
            && tree.is_object()
            && screen.is_valid()
        {
            return Ok(UiDump::Json { tree, screen });
        }
        let adb = self.reconnect(boot).await?;
        let path = format!("/data/local/tmp/miko-ui-{}.xml", Uuid::new_v4());
        let xml = adb
            .shell(&format!(
                "trap 'rm -f {path}' EXIT; wm size; uiautomator dump {path} >/dev/null && cat {path}"
            ))
            .await?;
        let start = xml
            .find("<?xml")
            .or_else(|| xml.find("<hierarchy"))
            .ok_or_else(|| MikoError::unexpected("UI dump returned no hierarchy"))?;
        Ok(UiDump::Xml {
            xml: xml[start..].trim().to_owned(),
            screen: android_screen(&xml[..start], self.geometry(boot).await?.2)?,
        })
    }

    async fn logical_screen(&self, boot: Uuid, rotation: u32) -> MikoResult<DisplaySize> {
        let vm = self.by_boot(boot).await?;
        if let Ok(guest) = Self::guest(&vm).await
            && let Ok(screen) = guest.display_size().await
        {
            return Ok(screen);
        }
        let adb = self.reconnect(boot).await?;
        android_screen(&adb.shell("wm size").await?, rotation)
    }

    pub(crate) async fn submit(
        &self,
        boot: Uuid,
        owner: InputOwner,
        event: InputEvent,
    ) -> MikoResult<Option<usize>> {
        let vm = self.by_boot(boot).await?;
        let mut sync = self.sync.lock().await;
        if sync.as_ref().is_some_and(|s| s.followers.contains(&boot)) {
            return Err(MikoError::busy("Avo synchronization locks follower input"));
        }
        let mut slot = vm.session.lock().await;
        let session = slot
            .as_mut()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
        if session
            .playback
            .as_ref()
            .is_some_and(|run| owner != InputOwner::Flow(run.id))
        {
            return Err(MikoError::busy("operation recording playback owns input"));
        }
        if session.owner.is_some_and(|current| current != owner) {
            return Err(MikoError::busy("another source owns the Avo device input"));
        }
        let result = session.apply(owner, &event).await;
        let count = if result.is_ok()
            && let Some(recording) = &mut session.recording
            && owner == InputOwner::Client(recording.owner)
        {
            recording.record(&event);
            Some(recording.recorder.event_count())
        } else {
            None
        };
        let released = session.owner.is_none();
        let rotation = session.instance.rotation();
        drop(slot);
        if let Some(active) = sync.as_mut().filter(|s| s.leader == boot) {
            let mut failed = Vec::new();
            for id in &active.followers {
                let Ok(follower) = self.by_boot(*id).await else {
                    failed.push(*id);
                    continue;
                };
                let mut follower = follower.session.lock().await;
                if let Some(session) = follower.as_mut() {
                    if result.is_err() {
                        if released && session.owner == Some(InputOwner::Sync) {
                            let _ = session.release().await;
                        }
                    } else {
                        let event = match event {
                            InputEvent::Touch { id, x, y, down } => {
                                let turns = (session.instance.rotation() + 4 - rotation) % 4;
                                let (x, y) = rotate_touch(x, y, turns);
                                InputEvent::Touch { id, x, y, down }
                            }
                            ref event => event.clone(),
                        };
                        if session.apply(InputOwner::Sync, &event).await.is_err() {
                            failed.push(*id);
                        }
                    }
                }
            }
            for id in failed {
                active.followers.remove(&id);
            }
            if active.followers.is_empty() {
                *sync = None;
            }
        }
        result.map(|()| count)
    }

    async fn release_followers(&self, session: SyncSession) {
        for id in session.followers {
            if let Ok(vm) = self.by_boot(id).await
                && let Some(follower) = vm.session.lock().await.as_mut()
                && follower.owner == Some(InputOwner::Sync)
            {
                let _ = follower.release().await;
            }
        }
    }

    pub(crate) async fn reap(&self) {
        let running = self.running.lock().await.clone();
        for vm in running.into_values() {
            let exited = match vm.session.try_lock() {
                Ok(mut slot) => {
                    if let Some(session) = slot.as_mut() {
                        let exited = session.instance.exited();
                        if !exited && session.instance.gamepad_idle() {
                            let _ = session.instance.unplug_gamepad().await;
                        }
                        exited
                    } else {
                        false
                    }
                }
                Err(_) => false,
            };
            if exited {
                self.stop_boot(vm.boot_id).await;
            }
        }
    }

    async fn stop_boot(&self, boot: Uuid) {
        let mut sync = self.sync.lock().await;
        if sync.as_ref().is_some_and(|s| s.leader == boot)
            && let Some(ended) = sync.take()
        {
            self.release_followers(ended).await;
        } else if let Some(active) = sync.as_mut() {
            active.followers.remove(&boot);
            if active.followers.is_empty() {
                *sync = None;
            }
        }
        if let Ok(vm) = self.by_boot(boot).await {
            // Leave the device registered until the VMM releases its disk lock.
            let mut slot = vm.session.lock().await;
            let session = slot.take();
            drop(sync);
            if let Some(session) = session {
                session.stop().await;
            }
            self.running.lock().await.retain(|_, vm| vm.boot_id != boot);
        }
    }

    pub(crate) async fn stop(self: &Arc<Self>) {
        let mut stopping = tokio::task::JoinSet::new();
        let mut started = BTreeSet::new();
        // Stop the running VMs while the cancelled launch unwinds.
        for vm in self.running.lock().await.values() {
            let avo = self.clone();
            let boot = vm.boot_id;
            started.insert(boot);
            stopping.spawn(async move { avo.stop_boot(boot).await });
        }
        let _start = self.starting.lock().await;
        for vm in self.running.lock().await.values() {
            let avo = self.clone();
            let boot = vm.boot_id;
            if started.insert(boot) {
                stopping.spawn(async move { avo.stop_boot(boot).await });
            }
        }
        while stopping.join_next().await.is_some() {}
    }

    pub(crate) async fn disconnected(&self, conn: u64) {
        let running = self.running.lock().await.clone();
        for vm in running.into_values() {
            let owner = InputOwner::Client(conn);
            let held = {
                let mut slot = vm.session.lock().await;
                if let Some(session) = slot.as_mut() {
                    if session.recording.as_ref().is_some_and(|r| r.owner == conn) {
                        session.recording = None;
                    }
                    session.owner == Some(owner)
                } else {
                    false
                }
            };
            if held {
                let _ = self.submit(vm.boot_id, owner, InputEvent::Release).await;
            }
        }
    }

    async fn info(device: &str, running: Running) -> MikoResult<Value> {
        let slot = running.session.lock().await;
        let Some(session) = slot.as_ref() else {
            return Ok(Value::Null);
        };
        let info: ConnectionInfo = session.instance.info()?;
        #[derive(Serialize)]
        struct Named<'a> {
            device: &'a str,
            rotation: u32,
            shared_mount: Option<&'static str>,
            audio_tap: Option<AudioTap>,
            #[serde(flatten)]
            info: ConnectionInfo,
        }
        serde_json::to_value(Named {
            device,
            rotation: session.instance.rotation(),
            shared_mount: session.instance.shared_mount().map(SharedMount::as_str),
            audio_tap: session.instance.audio_tap(),
            info,
        })
        .map_err(|e| MikoError::unexpected(e.to_string()))
    }

    async fn set_sync(&self, params: SyncParams) -> MikoResult<Value> {
        let mut state = self.sync.lock().await;
        let next = if let Some(leader) = params.leader {
            let followers: BTreeSet<_> = params.followers.into_iter().collect();
            if followers.is_empty() || followers.contains(&leader) {
                return Err(MikoError::usage(
                    "select a leader and at least one other Avo device",
                ));
            }
            let mut slots = Vec::with_capacity(followers.len() + 1);
            for boot in followers.iter().copied().chain([leader]) {
                let slot = self.by_boot(boot).await?.session.lock_owned().await;
                if slot.is_none() {
                    return Err(MikoError::not_found("the Avo boot has stopped"));
                }
                if slot
                    .as_ref()
                    .is_some_and(|session| session.playback.is_some())
                {
                    return Err(MikoError::busy(
                        "stop playback before changing input synchronization",
                    ));
                }
                slots.push(slot);
            }
            for session in slots.iter_mut().filter_map(|slot| slot.as_mut()) {
                session.release().await?;
            }
            Some(SyncSession { leader, followers })
        } else {
            None
        };
        if let Some(ended) = state.take() {
            self.release_followers(ended).await;
        }
        *state = next;
        Ok(json!(*state))
    }
}

#[async_trait::async_trait]
impl CommandProvider for AvoProvider {
    fn name(&self) -> &str {
        "avo"
    }

    fn commands(&self) -> Vec<CommandSpec> {
        let mut commands = vec![
            CommandSpec::new::<Create>("device.create", "Register a Cuttlefish arm64 device"),
            CommandSpec::new::<CloneDevice>(
                "device.clone",
                "Clone a stopped Avo device and its persistent disks",
            )
            .long_running(),
            CommandSpec::new::<DeviceParams>("device.start", "Start a saved Avo device")
                .long_running(),
            CommandSpec::new::<DeviceParams>("device.stop", "Stop an Avo device").long_running(),
            CommandSpec::new::<DeviceParams>(
                "device.connect_info",
                "Read the running Avo device connection",
            ),
            CommandSpec::new::<DeviceParams>("device.details", "Read a saved Avo device"),
            CommandSpec::new::<Edit>("device.edit", "Rename or edit a stopped Avo device"),
            CommandSpec::new::<DeviceParams>("gps.get", "Read the Avo GNSS location override"),
            CommandSpec::new::<GpsSet>("gps.set", "Set the Avo GNSS location"),
            CommandSpec::new::<DeviceParams>("gps.reset", "Clear the Avo GNSS location override"),
            CommandSpec::new::<DeviceParams>("camera.get", "Read the device camera sources"),
            CommandSpec::new::<camera::Set>(
                "camera.set",
                "Save camera sources for the next device start",
            ),
            CommandSpec::new::<DeviceParams>(
                "device.delete",
                "Delete a stopped Avo device and its data",
            )
            .destructive(),
            CommandSpec::new::<NoParams>(
                "device.list",
                "List saved Avo devices and their running state",
            ),
            CommandSpec::new::<Start>("avo.start", "Start a named Avo device from a local runtime")
                .long_running()
                .destructive(),
            CommandSpec::new::<Status>(
                "avo.status",
                "Read a named Avo device's connection and display layout",
            ),
            CommandSpec::new::<NoParams>("avo.list", "List running Avo devices"),
            CommandSpec::new::<NoParams>(
                "avo.scripts",
                "List operation recordings available to Avo mappings",
            ),
            CommandSpec::new::<RecordStart>("avo.record_start", "Start recording player input"),
            CommandSpec::new::<RecordStop>("avo.record_stop", "Save the current player recording"),
            CommandSpec::new::<Rotate>("avo.rotate", "Switch between portrait and landscape"),
            CommandSpec::new::<Resize>("avo.resize", "Change a running Android display resolution"),
            CommandSpec::new::<NoParams>("image.list", "List local Cuttlefish images"),
            CommandSpec::new::<ImagePath>("image.add", "Register an unpacked local image"),
            CommandSpec::new::<Touch>("avo.touch", "Update or release one Avo touch"),
            CommandSpec::new::<Input>(
                "avo.input",
                "Inject normalized Avo touch, keyboard or gamepad input",
            ),
            CommandSpec::new::<DeviceParams>("clipboard.get", "Read the running Android clipboard"),
            CommandSpec::new::<ClipboardSet>(
                "clipboard.set",
                "Write text to the running Android clipboard",
            ),
            CommandSpec::new::<ClipboardSync>(
                "avo.clipboard_sync",
                "Sync Mac clipboard text to running Avo devices",
            ),
            CommandSpec::new::<Boot>(
                "avo.screenshot",
                "Capture the current Android display as PNG without a window",
            ),
            CommandSpec::new::<ScreenshotFile>(
                "media.screenshot",
                "Save the current Android display as a PNG",
            ),
            CommandSpec::new::<Geometry>(
                "avo.geometry",
                "Read the Android display size and rotation",
            ),
            CommandSpec::new::<Boot>("avo.ui_dump", "Read the focused Android accessibility tree"),
            CommandSpec::new::<SyncParams>("avo.sync", "Start or stop the Avo input synchronizer"),
            CommandSpec::new::<NoParams>(
                "avo.sync_status",
                "Read the Avo input synchronizer state",
            ),
            CommandSpec::new::<Boot>("avo.stop", "Stop an Avo device"),
        ];
        commands.extend(scripts::commands());
        commands
    }

    async fn call(&self, ctx: &CallCtx, method: &str, params: Value) -> MikoResult<Value> {
        match method {
            "device.create" => {
                let _profiles = self.profiles.lock().await;
                let device = import(ctx, parse_params(params)?)?;
                ctx.daemon
                    .emit("device.changed", json!({"device": device.device}));
                Ok(json!(device))
            }
            "device.clone" => {
                let params: CloneDevice = parse_params(params)?;
                let source = name(&params.device)?;
                let target = name(&params.name)?;
                let _start = self.starting.lock().await;
                let _profiles = self.profiles.lock().await;
                ctx.cancel.check()?;
                self.reap().await;
                if self.running.lock().await.contains_key(&source) {
                    return Err(MikoError::busy("stop the source device before cloning"));
                }
                let mut profile = read_profile(&profiles(ctx), &source)?;
                profile.device = target.clone();
                profile.display_name = params.display_name;
                write_profile(ctx, &profile, false)?;
                let dir = device_root(ctx);
                let copy = tokio::task::spawn_blocking(move || {
                    miko_sdk::cuttlefish::clone_device(&dir, &source, &target)
                })
                .await
                .map_err(|e| MikoError::unexpected(e.to_string()))
                .and_then(|result| result);
                if let Err(error) = copy {
                    let _ = std::fs::remove_file(
                        profiles(ctx).join(format!("{}.json", profile.device)),
                    );
                    return Err(error);
                }
                ctx.daemon
                    .emit("device.changed", json!({"device": profile.device}));
                Ok(json!(profile))
            }
            "device.edit" => {
                let params: Edit = parse_params(params)?;
                let device = name(&params.device)?;
                let _start = self.starting.lock().await;
                let _profiles = self.profiles.lock().await;
                self.reap().await;
                if self.running.lock().await.contains_key(&device) {
                    return Err(MikoError::busy("stop the device before editing it"));
                }
                let mut profile = read_profile(&profiles(ctx), &device)?;
                if let Some(title) = &params.name {
                    let title = title.trim();
                    if title.is_empty() {
                        return Err(MikoError::usage("the device name cannot be empty"));
                    }
                    profile.display_name = Some(title.to_owned());
                }
                let hardware = &mut profile.hardware;
                hardware.cpus = params.cpus.unwrap_or(hardware.cpus);
                hardware.memory_mib = params.ram_mb.unwrap_or(hardware.memory_mib);
                hardware.width = params.width.unwrap_or(hardware.width);
                hardware.height = params.height.unwrap_or(hardware.height);
                hardware.density = params.density.unwrap_or(hardware.density);
                hardware.validate()?;
                if let Some(sync) = params.sync_mac_environment {
                    profile.sync_mac_environment = sync;
                }
                if let Some(enabled) = params.root_enabled {
                    profile.root_enabled = enabled;
                }
                write_profile(ctx, &profile, true)?;
                ctx.daemon.emit("device.changed", json!({"device": device}));
                Ok(json!(profile))
            }
            "device.delete" => {
                let params: DeviceParams = parse_params(params)?;
                let device = name(&params.device)?;
                let _start = self.starting.lock().await;
                let _profiles = self.profiles.lock().await;
                self.reap().await;
                if self.running.lock().await.contains_key(&device) {
                    return Err(MikoError::busy("stop the device before deleting it"));
                }
                read_profile(&profiles(ctx), &device)?;
                let profile = profiles(ctx).join(format!("{device}.json"));
                let data = device_root(ctx).join(&device);
                tokio::task::spawn_blocking(move || delete_device(profile, data))
                    .await
                    .map_err(|e| MikoError::unexpected(e.to_string()))?
                    .map_err(|e| MikoError::unexpected(format!("deleting Avo device: {e}")))?;
                ctx.daemon.emit("device.changed", json!({"device": device}));
                Ok(json!({}))
            }
            "device.details" => {
                let params: DeviceParams = parse_params(params)?;
                let device = name(&params.device)?;
                let profile = read_profile(&profiles(ctx), &device)?;
                let storage = device_root(ctx).join(&device);
                let running = self.running.lock().await.get(&device).cloned();
                let connection = match running {
                    Some(vm) => Self::info(&device, vm).await?,
                    None => Value::Null,
                };
                Ok(json!({
                    "device": profile.device, "display_name": profile.display_name,
                    "image_dir": profile.image_dir, "runtime_app": profile.runtime_app,
                    "adb_path": profile.adb_path, "agent_owned": profile.agent_owned,
                    "hardware": profile.hardware, "storage": storage,
                    "sync_mac_environment": profile.sync_mac_environment,
                    "root_enabled": profile.root_enabled,
                    "shared_dir": storage.join("shared").is_dir().then(|| storage.join("shared")),
                    "shared_guest_path": SHARED_ANDROID_PATH,
                    "shared_mount": connection.get("shared_mount"),
                    "running": !connection.is_null(), "adb_serial": connection.get("adb_serial"),
                }))
            }
            "gps.get" | "gps.reset" | "gps.set" => {
                let (device, location) = if method == "gps.set" {
                    let params: GpsSet = parse_params(params)?;
                    if !(-90.0..=90.0).contains(&params.latitude)
                        || !(-180.0..=180.0).contains(&params.longitude)
                    {
                        return Err(MikoError::usage("invalid latitude or longitude"));
                    }
                    (params.device, Some((params.latitude, params.longitude)))
                } else {
                    let params: DeviceParams = parse_params(params)?;
                    (params.device, None)
                };
                let vm = self
                    .running
                    .lock()
                    .await
                    .get(&name(&device)?)
                    .cloned()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                if method != "gps.get" {
                    session.instance.set_location(location).await?;
                    session.location = location;
                }
                Ok(match session.location {
                    Some((latitude, longitude)) => {
                        json!({"latitude": latitude, "longitude": longitude})
                    }
                    None => json!({"latitude": null, "longitude": null}),
                })
            }
            "camera.get" => {
                let params: DeviceParams = parse_params(params)?;
                Ok(read_profile(&profiles(ctx), &name(&params.device)?)?
                    .cameras
                    .response())
            }
            "camera.set" => {
                let params: camera::Set = parse_params(params)?;
                let device = name(&params.device)?;
                let cameras = params.sources()?;
                let _profiles = self.profiles.lock().await;
                let mut profile = read_profile(&profiles(ctx), &device)?;
                profile.cameras = cameras;
                write_profile(ctx, &profile, true)?;
                Ok(profile.cameras.response())
            }
            "device.list" => {
                let _: NoParams = parse_params(params)?;
                self.reap().await;
                let running = self.running.lock().await;
                let result: Vec<_> = registered_profiles(ctx)?
                    .into_iter()
                    .map(|profile| {
                        json!({
                            "device": profile.device,
                            "display_name": profile.display_name,
                            "image_dir": profile.image_dir,
                            "hardware": profile.hardware,
                            "root_enabled": profile.root_enabled,
                            "running": running.contains_key(&profile.device),
                        })
                    })
                    .collect();
                Ok(json!(result))
            }
            "device.stop" => {
                let params: DeviceParams = parse_params(params)?;
                let (boot, _) = self.running_target(&params.device).await?;
                self.stop_boot(boot).await;
                ctx.daemon
                    .emit("device.changed", json!({"device": params.device}));
                Ok(json!({}))
            }
            "device.connect_info" => {
                let params: DeviceParams = parse_params(params)?;
                Ok(json!(self.connection(&params.device).await?))
            }
            "device.start" | "avo.start" => {
                let params: Start = parse_params(params)?;
                let name = name(params.device.as_deref().unwrap_or("avo"))?;
                let _start = self.starting.lock().await;
                ctx.cancel.check()?;
                self.reap().await;
                if self.running.lock().await.contains_key(&name) {
                    return Err(MikoError::busy(format!("{name} is already running")));
                }
                let profile = match read_profile(&profiles(ctx), &name) {
                    Ok(profile) => profile,
                    Err(error) if error.code == miko_core::ErrorCode::NotFound => {
                        let Some(image_dir) = params.image_dir else {
                            return Err(error);
                        };
                        let _profiles = self.profiles.lock().await;
                        import(
                            ctx,
                            Create {
                                device: name.clone(),
                                display_name: None,
                                image_dir,
                                runtime_app: params.runtime_app,
                                adb_path: params.adb_path,
                                agent_owned: false,
                                hardware: Hardware::default(),
                                sync_mac_environment: false,
                                root_enabled: false,
                            },
                        )?
                    }
                    Err(error) => return Err(error),
                };
                let root = ctx.daemon.paths().data.join("avo");
                let image = profile.image_dir.clone();
                let device = name.clone();
                ctx.report(None, "Preparing Avo disks");
                let data = tokio::task::spawn_blocking(move || {
                    miko_sdk::cuttlefish::prepare_device(&image, &root, &device)
                })
                .await
                .map_err(|e| MikoError::unexpected(e.to_string()))??;
                ctx.cancel.check()?;
                ctx.report(
                    None,
                    if profile.root_enabled {
                        "Starting the Avo device with Magisk Root"
                    } else {
                        "Starting the Avo device"
                    },
                );
                let spec = LaunchSpec {
                    runtime_app: miko_backend::avo::bundled_runtime()
                        .unwrap_or(profile.runtime_app),
                    image_dir: profile.image_dir,
                    device_dir: data,
                    adb_path: miko_adb::bundled_binary().unwrap_or(profile.adb_path),
                    cache_dir: ctx.daemon.paths().cache.clone(),
                    root_enabled: profile.root_enabled,
                    cpus: profile.hardware.cpus,
                    memory_mib: profile.hardware.memory_mib,
                    display: (profile.hardware.width, profile.hardware.height),
                    density: profile.hardware.density,
                    properties: profile.hardware.profile.properties(),
                    cameras: profile.cameras.launch(),
                };
                let mut instance = Instance::start(spec, &ctx.cancel).await?;
                let boot_id = instance.boot_id();
                let events = Arc::downgrade(&ctx.daemon);
                let guest_device = name.clone();
                instance.start_guest(profile.sync_mac_environment, move |event| {
                    let topic = match event {
                        GuestEvent::Ready => "device.clipboard.ready",
                        GuestEvent::ClipboardChanged => "device.clipboard.changed",
                    };
                    if let Some(events) = events.upgrade() {
                        events.emit(topic, json!({"device": guest_device, "boot_id": boot_id}));
                    }
                })?;
                let vm = Running {
                    boot_id,
                    session: Arc::new(Mutex::new(Some(Session::new(instance)))),
                    display: Arc::new(Mutex::new(())),
                };
                self.running.lock().await.insert(name.clone(), vm.clone());
                ctx.daemon.emit("device.changed", json!({"device": name}));
                Self::info(&name, vm).await
            }
            "avo.status" => {
                let params: Status = parse_params(params)?;
                let device = params
                    .device
                    .as_deref()
                    .unwrap_or("Avo")
                    .to_ascii_lowercase();
                self.reap().await;
                let vm = self.running.lock().await.get(&device).cloned();
                match vm {
                    Some(vm) => Self::info(&device, vm).await,
                    None => Ok(Value::Null),
                }
            }
            "avo.list" => {
                let _: NoParams = parse_params(params)?;
                self.reap().await;
                let running = self.running.lock().await.clone();
                let mut result = Vec::new();
                for (name, vm) in running {
                    let info = Self::info(&name, vm).await?;
                    if !info.is_null() {
                        result.push(info);
                    }
                }
                Ok(json!(result))
            }
            "avo.scripts" => self.script_library(ctx, "script.list", params).await,
            "clipboard.get" => {
                let params: DeviceParams = parse_params(params)?;
                let vm = self.named_running(&params.device).await?;
                let text = Self::guest(&vm).await?.clipboard().await?;
                Ok(json!({"text": text, "boot_id": vm.boot_id}))
            }
            "clipboard.set" => {
                let params: ClipboardSet = parse_params(params)?;
                let vm = self.named_running(&params.device).await?;
                Self::guest(&vm).await?.set_clipboard(&params.text).await?;
                Ok(json!({}))
            }
            "avo.clipboard_sync" => {
                let params: ClipboardSync = parse_params(params)?;
                let vms: Vec<_> = self
                    .running
                    .lock()
                    .await
                    .values()
                    .filter(|vm| {
                        params.only_boot_id.is_none_or(|boot| boot == vm.boot_id)
                            && params.except_boot_id != Some(vm.boot_id)
                    })
                    .cloned()
                    .collect();
                let text: Arc<str> = params.text.into();
                let mut copies = tokio::task::JoinSet::new();
                for vm in vms {
                    let text = text.clone();
                    copies.spawn(async move { Self::guest(&vm).await?.set_clipboard(&text).await });
                }
                let mut updated = 0;
                while let Some(result) = copies.join_next().await {
                    if matches!(result, Ok(Ok(()))) {
                        updated += 1;
                    }
                }
                Ok(json!({"updated": updated}))
            }
            "image.list" => {
                let _: NoParams = parse_params(params)?;
                avo_images::list(
                    ctx,
                    registered_profiles(ctx)?.into_iter().map(|p| p.image_dir),
                )
            }
            "image.add" => {
                let params: ImagePath = parse_params(params)?;
                let _gate = self.profiles.lock().await;
                avo_images::add(ctx, &params.image_dir)
            }
            "avo.resize" => {
                let p: Resize = parse_params(params)?;
                if !(320..=2560).contains(&p.width) || !(320..=2560).contains(&p.height) {
                    return Err(MikoError::usage(
                        "display size is outside the supported range",
                    ));
                }
                let vm = self.by_boot(p.boot_id).await?;
                let _display = vm.display.lock().await;
                let change = {
                    let mut slot = vm.session.lock().await;
                    let session = slot
                        .as_mut()
                        .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                    session.instance.set_display(p.width, p.height).await?
                };
                let native = change.apply().await?;
                Ok(json!({"width": p.width, "height": p.height, "native": native}))
            }
            "avo.rotate" => {
                let params: Rotate = parse_params(params)?;
                let direction = params.direction.unwrap_or(1);
                if !matches!(direction, -1 | 1) {
                    return Err(MikoError::usage("rotation direction must be 1 or -1"));
                }
                let vm = self.by_boot(params.boot_id).await?;
                let mut session = vm.session.lock().await;
                let session = session
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                if session.recording.is_some() || session.playback.is_some() {
                    return Err(MikoError::busy("finish the recording before rotating"));
                }
                session.release().await?;
                session.instance.rotate(direction).await?;
                Ok(json!({}))
            }
            "avo.record_start" => {
                let params: RecordStart = parse_params(params)?;
                let owner = ctx
                    .connection
                    .ok_or_else(|| MikoError::usage("recording needs a player connection"))?;
                let vm = self.by_boot(params.boot_id).await?;
                let sync = self.sync.lock().await;
                if sync
                    .as_ref()
                    .is_some_and(|s| s.followers.contains(&params.boot_id))
                {
                    return Err(MikoError::busy(
                        "a synchronization follower cannot start recording",
                    ));
                }
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                if session.recording.is_some() || session.playback.is_some() {
                    return Err(MikoError::busy(
                        "an operation recording or playback is already active",
                    ));
                }
                session.recording = Some(Recording {
                    owner,
                    rotation: session.instance.rotation(),
                    display: DisplayInfo {
                        width: params.width,
                        height: params.height,
                    },
                    recorder: Recorder::new(Instant::now()),
                });
                Ok(json!({}))
            }
            "avo.record_stop" => {
                let params: RecordStop = parse_params(params)?;
                let (device, vm) = self
                    .running
                    .lock()
                    .await
                    .iter()
                    .find(|(_, vm)| vm.boot_id == params.boot_id)
                    .map(|(name, vm)| (name.clone(), vm.clone()))
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                let mut slot = vm.session.lock().await;
                let recording = slot
                    .as_mut()
                    .and_then(|session| {
                        if session
                            .recording
                            .as_ref()
                            .is_some_and(|r| Some(r.owner) == ctx.connection)
                        {
                            session.recording.take()
                        } else {
                            None
                        }
                    })
                    .ok_or_else(|| MikoError::not_found("no active recording for this player"))?;
                drop(slot);
                let _ = self
                    .submit(
                        params.boot_id,
                        InputOwner::Client(recording.owner),
                        InputEvent::Release,
                    )
                    .await;
                let script = recording.recorder.finish(
                    params.name,
                    device,
                    recording.display,
                    PlaybackOptions::default(),
                    Instant::now(),
                )?;
                self.with_script_store(ctx, move |store| {
                    store.save(&script)?;
                    Ok(json!({"id": script.id, "name": script.name, "script": script.summary()}))
                })
                .await
            }
            "avo.touch" | "avo.input" => {
                let input: Input = if method == "avo.touch" {
                    let legacy: Touch = parse_params(params)?;
                    let event = legacy
                        .point
                        .map_or(InputEvent::Release, |p| InputEvent::Touch {
                            id: 1,
                            x: p.x,
                            y: p.y,
                            down: true,
                        });
                    Input {
                        boot_id: legacy.boot_id,
                        event,
                    }
                } else {
                    parse_params(params)?
                };
                let conn = ctx
                    .connection
                    .filter(|id| ctx.daemon.connection_alive(*id))
                    .ok_or_else(|| MikoError::not_found("input client disconnected"))?;
                let event_count = self
                    .submit(input.boot_id, InputOwner::Client(conn), input.event)
                    .await?;
                Ok(match event_count {
                    Some(count) => json!({"event_count": count}),
                    None => json!({}),
                })
            }
            "avo.screenshot" => {
                use base64::Engine as _;
                let params: Boot = parse_params(params)?;
                let bytes = self.screenshot(params.boot_id).await?;
                Ok(json!({"png": base64::engine::general_purpose::STANDARD.encode(bytes)}))
            }
            "media.screenshot" => {
                let params: ScreenshotFile = parse_params(params)?;
                let vm = self.named_running(&params.device).await?;
                let png = self.screenshot(vm.boot_id).await?;
                tokio::fs::write(&params.path, png)
                    .await
                    .map_err(|e| MikoError::unexpected(format!("writing screenshot: {e}")))?;
                Ok(json!({"path": params.path}))
            }
            "avo.geometry" => {
                let params: Geometry = parse_params(params)?;
                let (width, height, rotation) = self.geometry(params.boot_id).await?;
                let mut response = json!({"width": width, "height": height, "rotation": rotation});
                if params.include_logical {
                    response["logical_screen"] =
                        json!(self.logical_screen(params.boot_id, rotation).await?);
                }
                Ok(response)
            }
            "avo.ui_dump" => {
                let params: Boot = parse_params(params)?;
                Ok(json!(self.ui_dump(params.boot_id).await?))
            }
            "avo.sync" => self.set_sync(parse_params(params)?).await,
            "avo.sync_status" => {
                let _: NoParams = parse_params(params)?;
                Ok(json!(*self.sync.lock().await))
            }
            "avo.stop" => {
                let params: Boot = parse_params(params)?;
                self.stop_boot(params.boot_id).await;
                ctx.daemon.emit("device.changed", json!({}));
                Ok(json!({}))
            }
            "avo.record_control" => self.record_control(ctx, parse_params(params)?).await,
            "script.play" => self.play_script(ctx, parse_params(params)?).await,
            "script.play_control" => self.play_control(ctx, parse_params(params)?).await,
            method if method.starts_with("script.") => {
                self.script_library(ctx, method, params).await
            }
            _ => Err(MikoError::not_found(method)),
        }
    }
}
