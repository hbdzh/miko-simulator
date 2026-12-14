//! Avo device lifecycle and input routing during the runtime migration.

mod audio;
mod auto_grant;
mod battery;
mod cacerts;
mod cache;
mod camera;
mod diagnostics;
mod gps;
mod image_download;
pub(crate) mod library;
mod modules;
mod network;
mod presets;
mod props;
mod recording;
mod scripts;
mod sync_commands;
mod wav;

use std::path::{Path, PathBuf};
use std::time::Duration;
use std::time::Instant;

use miko_automation::{DisplayInfo, Event as RecordedEvent, PlaybackOptions, Recorder};
use miko_backend::{GuestClient, GuestEvent};
use miko_core::provider::{CallCtx, CommandProvider, CommandSpec, NoParams};
use miko_core::{AudioTap, DisplaySize, MikoError, MikoResult};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

use crate::avo_images::{self, ImagePath, RemoveImage};

use {
    miko_backend::avo::{
        ConnectionInfo, Instance, LaunchSpec, Location, SHARED_ANDROID_PATH, SharedMount,
    },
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

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct FingerprintTouch {
    device: String,
    /// Virtual finger ID. Use 0 to test an unrecognized finger.
    finger: u32,
    /// Prepare this ID for enrollment in Android Settings before touching.
    #[serde(default)]
    enroll: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct PhoneCall {
    device: String,
    /// incoming, accept, or end.
    action: String,
    /// Caller number for an incoming call.
    #[serde(default)]
    number: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Sms {
    device: String,
    /// Sender number, with an optional leading plus.
    from: String,
    /// SMS text, up to 70 UTF-16 code units.
    text: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct NotificationAction {
    device: String,
    boot_id: Uuid,
    key: String,
    index: u32,
    text: Option<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct MediaAction {
    device: String,
    boot_id: Uuid,
    command: String,
    #[serde(default)]
    position_ms: u64,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct MicrophoneSet {
    device: String,
    enabled: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct OutputMuteSet {
    device: String,
    muted: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct OutputVolumeSet {
    device: String,
    /// Output media volume percentage (0-100); 0 mutes device output.
    volume: u8,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SystemWriteSet {
    device: String,
    enabled: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct RootModeSet {
    device: String,
    /// Root mode: none, adb (Shell Root), or magisk (Full Root).
    mode: String,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    host_web_links: Option<bool>,
    #[serde(default)]
    root_enabled: bool,
    #[serde(default)]
    shell_root: bool,
    #[serde(default)]
    output_muted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    output_volume: Option<u8>,
    #[serde(default)]
    cameras: camera::Cameras,
    #[serde(default)]
    network: network::Settings,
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
    /// New device data partition size in MiB; absent uses the image default.
    #[serde(skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 2048, max = 262144))]
    data_mib: Option<u32>,
    /// Whether Android app media starts unmuted.
    audio_enabled: bool,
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
            data_mib: None,
            audio_enabled: true,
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
            || self
                .data_mib
                .is_some_and(|size| !(2048..=262144).contains(&size))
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
    /// Open Android web links in the Mac browser after the next start.
    host_web_links: Option<bool>,
    /// Enable Magisk Root at the next cold boot.
    root_enabled: Option<bool>,
    /// Enable Android app media audio after the next cold boot.
    audio_enabled: Option<bool>,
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
    /// Default to enabled for one personal device, and disabled for multiple devices.
    host_web_links: Option<bool>,
    /// Enable Magisk Root at the first boot. Defaults to false.
    #[serde(default)]
    root_enabled: bool,
    /// Start adbd as root on debuggable images.
    #[serde(default)]
    shell_root: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct GpsSet {
    device: String,
    #[schemars(range(min = -90, max = 90))]
    latitude: f64,
    #[schemars(range(min = -180, max = 180))]
    longitude: f64,
    /// Altitude in metres, default 0.
    altitude: Option<f64>,
    /// Horizontal accuracy in metres, default 10.
    accuracy: Option<f64>,
    /// Speed in metres per second, default 0.
    speed: Option<f64>,
    /// Bearing in degrees clockwise from north, default 0.
    bearing: Option<f64>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SensorGet {
    device: String,
    sensor: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SensorSet {
    device: String,
    sensor: String,
    values: Vec<f32>,
}

fn sensor_width(sensor: &str) -> MikoResult<usize> {
    match sensor {
        "acceleration" | "gyroscope" | "magnetic_field" => Ok(3),
        "temperature" | "proximity" | "light" | "pressure" | "humidity" => Ok(1),
        _ => Err(MikoError::usage("unknown Android sensor")),
    }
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
    name: Option<String>,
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

pub(crate) fn batch_clone_params(ctx: &CallCtx, source: &str) -> MikoResult<Value> {
    let profiles = registered_profiles(ctx)?;
    let names: BTreeMap<_, _> = profiles
        .iter()
        .map(|p| {
            (
                p.device.as_str(),
                p.display_name.as_deref().unwrap_or(&p.device),
            )
        })
        .collect();
    let title = names
        .get(source)
        .ok_or_else(|| MikoError::not_found(source))?;
    let comparison_key = |name: &str| name.to_lowercase().nfc().collect::<String>();
    let used: BTreeSet<_> = names.values().map(|name| comparison_key(name)).collect();
    for i in 1u64.. {
        let suffix = if i == 1 {
            " Copy".to_owned()
        } else {
            format!(" Copy {i}")
        };
        let limit = 64 - suffix.len();
        let end = title
            .grapheme_indices(true)
            .find(|(offset, cluster)| offset + cluster.len() > limit)
            .map_or(title.len(), |(offset, _)| offset);
        let display = if end == 0 {
            suffix.trim_start().to_owned()
        } else {
            format!("{}{suffix}", &title[..end])
        };
        if !used.contains(&comparison_key(&display)) {
            return Ok(
                json!({"device":source,"name":format!("device-{}",Uuid::new_v4().simple()),"display_name":display}),
            );
        }
    }
    Err(MikoError::busy("no available clone name"))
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

fn host_web_links(ctx: &CallCtx, profile: &Definition) -> MikoResult<bool> {
    match profile.host_web_links {
        Some(enabled) => Ok(enabled),
        None => Ok(!profile.agent_owned && registered_profiles(ctx)?.len() == 1),
    }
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
    if params.root_enabled && params.shell_root {
        return Err(MikoError::usage("choose either Magisk Root or Shell Root"));
    }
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
        host_web_links: params.host_web_links,
        root_enabled: params.root_enabled,
        shell_root: params.shell_root,
        output_muted: false,
        output_volume: None,
        cameras: camera::Cameras::default(),
        network: network::Settings::default(),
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
struct PreviewRequest {
    /// Only show existing windows of this package. Omit for the main displays.
    package: Option<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct OpenAppWindow {
    device: String,
    package: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct OpenWidget {
    device: String,
    provider: String,
    width: u32,
    height: u32,
    slot: Option<Uuid>,
}

#[derive(Deserialize, JsonSchema)]
struct CloseWidget {
    #[serde(flatten)]
    target: AppWindowTarget,
    slot: Uuid,
    remove: Option<bool>,
}

#[derive(Clone, Copy, Deserialize, JsonSchema)]
pub(crate) struct AppWindowTarget {
    pub(crate) boot_id: Uuid,
    pub(crate) window_id: Uuid,
    pub(crate) scanout: u8,
}

#[derive(Deserialize, JsonSchema)]
struct AppWindowResize {
    #[serde(flatten)]
    target: AppWindowTarget,
    width: u32,
    height: u32,
}

#[derive(Deserialize, JsonSchema)]
struct AppWindowInput {
    #[serde(flatten)]
    target: AppWindowTarget,
    position: Option<[u16; 2]>,
    points: Option<Vec<AppWindowPoint>>,
    key: Option<u16>,
    /// Key state; omitted retains the legacy complete key press.
    key_down: Option<bool>,
    /// Android KeyEvent meta-state flags for a key event.
    key_meta: Option<u32>,
    /// Name used for operation recordings.
    key_name: Option<String>,
    text: Option<String>,
    /// Clipboard text to paste into the app window.
    paste: Option<String>,
}

#[derive(Deserialize, JsonSchema)]
struct AppWindowPoint {
    id: u32,
    x: u16,
    y: u16,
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

fn resumed_package(activities: &str) -> Option<&str> {
    ["topResumedActivity", "mResumedActivity", "ResumedActivity:"]
        .into_iter()
        .find_map(|label| {
            activities
                .lines()
                .filter(|line| line.trim_start().starts_with(label))
                .flat_map(str::split_whitespace)
                .find_map(activity_package)
        })
}

fn activity_package(component: &str) -> Option<&str> {
    let (package, _) = component.split_once('/')?;
    (package.contains('.')
        && package.split('.').all(|part| {
            !part.is_empty() && part.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
        }))
    .then_some(package)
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
    #[serde(default)]
    initialize: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct RecordStart {
    boot_id: Uuid,
    width: u32,
    height: u32,
    app_window: Option<AppWindowTarget>,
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
    #[serde(default)]
    hold_active: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct AutoPauseSet {
    minutes: u32,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct MemoryBudgetSet {
    /// Percentage of host physical memory, or 0 to disable the limit.
    percent: u8,
}

fn memory_budget_percent(data: &Path) -> u8 {
    std::fs::read_to_string(data.join("memory-budget-percent"))
        .ok()
        .and_then(|value| value.trim().parse().ok())
        .filter(|value| *value == 0 || (10..=100).contains(value))
        .unwrap_or(0)
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SettingsSet {
    /// Default Root mode for new devices: none, adb, or magisk.
    default_root_mode: Option<presets::RootMode>,
    /// Percentage of host physical memory, or 0 to disable the limit.
    budget_percent: Option<u8>,
    /// Minutes of inactivity before pausing idle devices, or 0 to disable.
    auto_hibernate_minutes: Option<u32>,
}

fn default_root_mode(data: &Path) -> presets::RootMode {
    std::fs::read_to_string(data.join("default-root-mode"))
        .ok()
        .map_or(presets::RootMode::None, |value| {
            presets::RootMode::from_str(&value)
        })
}

pub(crate) fn auto_pause_minutes(data: &Path) -> u32 {
    std::fs::read_to_string(data.join("auto-pause-minutes"))
        .ok()
        .and_then(|value| value.trim().parse().ok())
        .filter(|minutes| [0, 1, 5, 15, 30].contains(minutes))
        .unwrap_or(15)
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
    /// Coordinate mapping and event filters. Omit for the default settings on a new session.
    options: Option<SyncOptions>,
}

#[derive(Clone, Copy, Default, Deserialize, Serialize, JsonSchema, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum SyncAdaptation {
    #[default]
    Stretch,
    Letterbox,
}

#[derive(Clone, Copy, Deserialize, Serialize, JsonSchema, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
struct SyncOptions {
    adaptation: SyncAdaptation,
    sync_keyboard: bool,
    sync_text: bool,
    sync_tool_keys: bool,
    lock_followers: bool,
    jitter_ms: u8,
}

impl Default for SyncOptions {
    fn default() -> Self {
        Self {
            adaptation: SyncAdaptation::Stretch,
            sync_keyboard: true,
            sync_text: true,
            sync_tool_keys: true,
            lock_followers: true,
            jitter_ms: 0,
        }
    }
}

impl SyncOptions {
    async fn delay(self) {
        let max = self.jitter_ms.min(20);
        if max > 0 {
            let delay = Uuid::new_v4().as_bytes()[0] % (max + 1);
            tokio::time::sleep(Duration::from_millis(u64::from(delay))).await;
        }
    }

    fn allows(self, event: &InputEvent) -> bool {
        let tool_key = |code| matches!(code, 113..=116 | 158 | 172);
        match event {
            InputEvent::Key { code, .. } if tool_key(*code) => self.sync_tool_keys,
            InputEvent::NamedKey { key, .. }
                if is_recents(key) || key_code(key).is_ok_and(tool_key) =>
            {
                self.sync_tool_keys
            }
            InputEvent::Text { .. }
            | InputEvent::EditingShortcut {
                key: EditingShortcut::V,
                ..
            } => self.sync_text,
            InputEvent::Key { .. }
            | InputEvent::NamedKey { .. }
            | InputEvent::EditingShortcut { .. } => self.sync_keyboard,
            _ => true,
        }
    }

    fn adapt(
        self,
        event: &InputEvent,
        source: (u32, u32, u32),
        target: (u32, u32, u32),
    ) -> InputEvent {
        let InputEvent::Touch { id, x, y, down } = *event else {
            return event.clone();
        };
        let (x, y) = self.adapt_point(x, y, source, target);
        InputEvent::Touch { id, x, y, down }
    }

    fn adapt_point(
        self,
        x: u16,
        y: u16,
        source: (u32, u32, u32),
        target: (u32, u32, u32),
    ) -> (u16, u16) {
        let oriented = |(width, height, rotation): (u32, u32, u32)| {
            if rotation.is_multiple_of(2) {
                DisplaySize { width, height }
            } else {
                DisplaySize {
                    width: height,
                    height: width,
                }
            }
        };
        if self.adaptation == SyncAdaptation::Letterbox {
            let (x, y) = rotate_touch(x, y, (4 - source.2) % 4);
            let (x, y) = oriented(source).project(
                (f64::from(x) / 32767.0, f64::from(y) / 32767.0),
                oriented(target),
            );
            rotate_touch(
                (x * 32767.0).round() as u16,
                (y * 32767.0).round() as u16,
                target.2,
            )
        } else {
            rotate_touch(x, y, (target.2 + 4 - source.2) % 4)
        }
    }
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
    app_window: Option<AppWindowTarget>,
    app_points: BTreeMap<u32, (u16, u16)>,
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
    clipboard_written: bool,
    microphone_enabled: bool,
    build_props_pending: bool,
    owner: Option<InputOwner>,
    points: BTreeMap<u32, (u16, u16)>,
    keys: BTreeSet<u16>,
    gamepad: bool,
    recording: Option<Recording>,
    playback: Option<scripts::PlaybackControl>,
    location: Option<Location>,
    route: Option<gps::Playback>,
}

impl Session {
    fn new(instance: Instance) -> Self {
        Self {
            instance,
            clipboard_written: false,
            microphone_enabled: false,
            build_props_pending: false,
            owner: None,
            points: BTreeMap::new(),
            keys: BTreeSet::new(),
            gamepad: false,
            recording: None,
            playback: None,
            location: None,
            route: None,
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
            && is_recents(key)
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

fn is_recents(key: &str) -> bool {
    ["AppSwitch", "APP_SWITCH", "Recents"]
        .iter()
        .any(|alias| key.eq_ignore_ascii_case(alias))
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

fn android_key(key: &str) -> MikoResult<u16> {
    let name = key.to_ascii_uppercase();
    let code = match name.as_str() {
        "BACK" | "GOBACK" | "ESCAPE" | "ESC" => Some(4),
        "GOHOME" | "HOME" => Some(3),
        "APPSWITCH" | "RECENTS" => Some(187),
        "POWER" => Some(26),
        "VOLUME_UP" => Some(24),
        "VOLUME_DOWN" => Some(25),
        "ENTER" | "RETURN" => Some(66),
        "TAB" => Some(61),
        "BACKSPACE" => Some(67),
        "DELETE" => Some(112),
        "SPACE" | " " => Some(62),
        "ARROWLEFT" | "LEFT" => Some(21),
        "ARROWRIGHT" | "RIGHT" => Some(22),
        "ARROWUP" | "UP" => Some(19),
        "ARROWDOWN" | "DOWN" => Some(20),
        "MOVEHOME" => Some(122),
        "MOVEEND" => Some(123),
        "SHIFT" => Some(59),
        "CONTROL" | "CTRL" => Some(113),
        "ALT" => Some(57),
        "," => Some(55),
        "." => Some(56),
        "`" => Some(68),
        "-" => Some(69),
        "=" => Some(70),
        "[" => Some(71),
        "]" => Some(72),
        "\\" => Some(73),
        ";" => Some(74),
        "'" => Some(75),
        "/" => Some(76),
        _ if name.len() == 1 && name.as_bytes()[0].is_ascii_uppercase() => {
            Some(29 + u16::from(name.as_bytes()[0] - b'A'))
        }
        _ if name.len() == 1 && name.as_bytes()[0].is_ascii_digit() => {
            Some(7 + u16::from(name.as_bytes()[0] - b'0'))
        }
        _ => None,
    };
    code.ok_or_else(|| MikoError::usage(format!("unsupported app window key: {key}")))
}

#[derive(Clone)]
struct Running {
    pid: Option<u32>,
    boot_id: Uuid,
    session: Arc<Mutex<Option<Session>>>,
    display: Arc<Mutex<()>>,
    network: Arc<Mutex<()>>,
    audio: Arc<Mutex<Option<miko_core::Cancel>>>,
}

#[derive(Clone, Default)]
struct RelayStats {
    forwarded: u64,
    dropped: u64,
    error: Option<String>,
}

impl RelayStats {
    fn record(&mut self, delivered: bool, error: Option<&MikoError>) {
        if delivered {
            self.forwarded += 1;
        } else {
            self.dropped += 1;
        }
        self.error = error.map(|e| e.message.clone());
    }
}

#[derive(Clone, Serialize)]
struct SyncSession {
    paused: BTreeSet<Uuid>,
    #[serde(skip)]
    stats: BTreeMap<Uuid, RelayStats>,
    #[serde(skip)]
    started_at: chrono::DateTime<chrono::Utc>,
    leader: Uuid,
    followers: BTreeSet<Uuid>,
    options: SyncOptions,
    forwarded: u64,
}

#[derive(Default)]
pub(crate) struct AvoProvider {
    library: Mutex<()>,
    running: Mutex<BTreeMap<String, Running>>,
    starting: Mutex<BTreeSet<String>>,
    launches: tokio::sync::RwLock<()>,
    profiles: Mutex<()>,
    image_downloads: tokio::sync::RwLock<()>,
    sync: Mutex<Option<SyncSession>>,
    scripts: std::sync::Arc<std::sync::Mutex<()>>,
}

impl AvoProvider {
    pub(crate) async fn batch_running(&self, ctx: &CallCtx, device: &str) -> MikoResult<bool> {
        read_profile(&profiles(ctx), device)?;
        if self.starting.lock().await.contains(device) {
            return Err(MikoError::busy("the device is starting"));
        }
        Ok(self.running.lock().await.contains_key(device))
    }

    pub(crate) async fn running_count(&self) -> usize {
        self.running.lock().await.len()
    }

    pub(crate) fn is_idle(&self) -> bool {
        self.launches.try_write().is_ok() && self.running.try_lock().is_ok_and(|map| map.is_empty())
    }

    async fn boot_device(
        &self,
        ctx: &CallCtx,
        name: &str,
        profile: Definition,
    ) -> MikoResult<Value> {
        let root = ctx.daemon.paths().data.join("avo");
        let image = profile.image_dir.clone();
        let device = name.to_owned();
        let data_mib = profile.hardware.data_mib;
        ctx.report(None, "Preparing Avo disks");
        let data = tokio::task::spawn_blocking(move || {
            miko_sdk::cuttlefish::prepare_device(&image, &root, &device, data_mib)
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
        let web_links = host_web_links(ctx, &profile)?;
        let spec = LaunchSpec {
            runtime_app: miko_backend::avo::bundled_runtime().unwrap_or(profile.runtime_app),
            image_dir: profile.image_dir,
            device_dir: data,
            adb_path: miko_adb::bundled_binary().unwrap_or(profile.adb_path),
            cache_dir: ctx.daemon.paths().cache.clone(),
            root_enabled: profile.root_enabled,
            shell_root: profile.shell_root,
            cpus: profile.hardware.cpus,
            memory_mib: profile.hardware.memory_mib,
            display: (profile.hardware.width, profile.hardware.height),
            density: profile.hardware.density,
            audio_enabled: profile.hardware.audio_enabled,
            output_muted: profile.output_muted,
            properties: profile.hardware.profile.properties(),
            cameras: profile.cameras.launch(),
        };
        let mut instance = Instance::start(spec, &ctx.cancel).await?;
        network::restore(&mut instance, &profile.network).await;
        if let Some(volume) = profile.output_volume
            && !profile.output_muted
            && volume > 0
        {
            let _ = instance.set_output_volume(volume).await;
        }
        let boot_id = instance.boot_id();
        let events = Arc::downgrade(&ctx.daemon);
        let guest_device = name.to_owned();
        instance.start_guest(profile.sync_mac_environment, web_links, move |event| {
            if let Some(events) = events.upgrade() {
                let (topic, payload) = match event {
                    GuestEvent::Ready => ("device.clipboard.ready", json!({})),
                    GuestEvent::ClipboardChanged => ("device.clipboard.changed", json!({})),
                    GuestEvent::PackagesChanged => ("device.apps.changed", json!({})),
                    GuestEvent::Notification(notification) => (
                        "device.notification.posted",
                        json!({ "notification": notification }),
                    ),
                    GuestEvent::NotificationRemoved(key) => {
                        ("device.notification.removed", json!({ "key": key }))
                    }
                    GuestEvent::Link(url) => ("device.web_link", json!({ "url": url })),
                    GuestEvent::Media(media) => ("device.media", json!({ "media": media })),
                };
                let mut data = json!({ "device": guest_device, "boot_id": boot_id });
                if !topic.starts_with("device.clipboard.") {
                    data["payload"] = payload;
                }
                events.emit(topic, data);
            }
        })?;
        let events = Arc::downgrade(&ctx.daemon);
        let device = name.to_owned();
        instance.on_disk_full(move |full| {
            if let Some(events) = events.upgrade() {
                events.emit(
                    "device.disk_full",
                    json!({"device": device, "boot_id": boot_id, "full": full}),
                );
            }
        });
        let events = Arc::downgrade(&ctx.daemon);
        let device = name.to_owned();
        instance.set_gamepad_feedback(move |vibrating| {
            if let Some(events) = events.upgrade() {
                events.emit(
                    "device.gamepad.feedback",
                    json!({"device": device, "boot_id": boot_id, "vibrating": vibrating}),
                );
            }
        });
        let mut resumed = instance.subscribe_resume();
        let events = Arc::downgrade(&ctx.daemon);
        let resumed_device = name.to_owned();
        tokio::spawn(async move {
            while resumed.changed().await.is_ok() {
                if let Some(events) = events.upgrade() {
                    events.emit("device.changed", json!({"device": resumed_device}));
                } else {
                    break;
                }
            }
        });
        let vm = Running {
            pid: instance.pid(),
            boot_id,
            session: Arc::new(Mutex::new(Some(Session::new(instance)))),
            display: Arc::new(Mutex::new(())),
            network: Arc::new(Mutex::new(())),
            audio: Arc::new(Mutex::new(None)),
        };
        self.running
            .lock()
            .await
            .insert(name.to_owned(), vm.clone());
        Self::info(name, vm, false).await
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

    async fn write_clipboard(vm: &Running, text: &str, initialize: bool) -> MikoResult<bool> {
        let mut slot = vm.session.lock().await;
        let session = slot
            .as_mut()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
        if initialize && session.clipboard_written {
            return Ok(false);
        }
        session.instance.wake().await?;
        let guest = session.instance.guest()?;
        if initialize
            && guest
                .clipboard()
                .await?
                .is_some_and(|text| !text.is_empty())
        {
            session.clipboard_written = true;
            return Ok(false);
        }
        guest.set_clipboard(text).await?;
        session.clipboard_written = true;
        Ok(true)
    }

    async fn guest(vm: &Running) -> MikoResult<GuestClient> {
        let slot = vm.session.lock().await;
        let instance = &slot
            .as_ref()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
            .instance;
        instance.wake().await?;
        instance.guest()
    }

    pub(crate) async fn auto_pause(
        &self,
        minutes: u32,
        global_busy: bool,
        busy_devices: &BTreeSet<Uuid>,
    ) -> Vec<String> {
        if minutes == 0 {
            return Vec::new();
        }
        let mut paused = Vec::new();
        let synchronized = self.sync.lock().await.clone();
        let devices = self.running.lock().await.clone();
        for (device, vm) in devices {
            let Ok(slot) = vm.session.try_lock() else {
                continue;
            };
            let Some(session) = slot.as_ref() else {
                continue;
            };
            if global_busy
                || busy_devices.contains(&vm.boot_id)
                || synchronized.as_ref().is_some_and(|sync| {
                    sync.leader == vm.boot_id || sync.followers.contains(&vm.boot_id)
                })
                || session.owner.is_some()
                || session.recording.is_some()
                || session.playback.is_some()
                || session.route.as_ref().is_some_and(|route| route.active())
            {
                session.instance.defer_pause().await;
                continue;
            }
            match session
                .instance
                .pause_if_idle(Duration::from_secs(u64::from(minutes) * 60))
                .await
            {
                Ok(true) => {
                    tracing::info!(%device, "paused idle Android device");
                    paused.push(device);
                }
                Err(error) => {
                    tracing::warn!(%device, %error, "could not pause idle Android device")
                }
                _ => {}
            }
        }
        paused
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
        if sync.as_ref().is_some_and(|s| {
            s.options.lock_followers && s.followers.contains(&boot) && !s.paused.contains(&boot)
        }) {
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
        session.instance.wake().await?;
        let result = session.apply(owner, &event).await;
        let count = if result.is_ok()
            && let Some(recording) = &mut session.recording
            && recording.app_window.is_none()
            && owner == InputOwner::Client(recording.owner)
        {
            recording.record(&event);
            Some(recording.recorder.event_count())
        } else {
            None
        };
        let released = session.owner.is_none();
        let relay = sync
            .as_mut()
            .filter(|s| s.leader == boot)
            .map(|active| (active, session.instance.geometry()));
        drop(slot);
        if let Some((active, geometry)) = relay {
            if result.is_ok() && !active.options.allows(&event) {
                return result.map(|()| count);
            }
            if result.is_ok() {
                active.options.delay().await;
            }
            let mut failed = Vec::new();
            let mut forwarded = false;
            for id in active.followers.difference(&active.paused) {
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
                    } else if session.owner.is_none_or(|owner| owner == InputOwner::Sync) {
                        let event =
                            active
                                .options
                                .adapt(&event, geometry, session.instance.geometry());
                        if session.apply(InputOwner::Sync, &event).await.is_err() {
                            if session.owner == Some(InputOwner::Sync) {
                                let _ = session.release().await;
                            }
                            failed.push(*id);
                        } else if !matches!(event, InputEvent::Release) {
                            active.stats.entry(*id).or_default().record(true, None);
                            forwarded = true;
                        }
                    } else if !matches!(event, InputEvent::Release) {
                        active.stats.entry(*id).or_default().record(false, None);
                    }
                } else {
                    failed.push(*id);
                }
            }
            for id in failed {
                active.followers.remove(&id);
                active.stats.remove(&id);
            }
            if forwarded && !matches!(event, InputEvent::Release) {
                active.forwarded += 1;
            }
            if active.followers.is_empty() {
                *sync = None;
            }
        }
        result.map(|()| count)
    }

    pub(crate) async fn submit_app_flow(
        &self,
        target: AppWindowTarget,
        owner: u64,
        run: Uuid,
        event: InputEvent,
        points: &mut BTreeMap<u32, (u16, u16)>,
        meta: u32,
    ) -> MikoResult<()> {
        let vm = self.by_boot(target.boot_id).await?;
        let mut sync = self.sync.lock().await;
        let mut slot = vm.session.lock().await;
        let session = slot
            .as_mut()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
        if !session
            .playback
            .as_ref()
            .is_some_and(|playback| playback.id == run && playback.owner == owner)
        {
            return Err(MikoError::busy("app window playback has stopped"));
        }
        let package = session
            .instance
            .app_window_package(target.scanout, target.window_id)?;
        match &event {
            InputEvent::Touch { id, x, y, down } => {
                if *down {
                    points.insert(*id, (*x, *y));
                } else {
                    points.remove(id);
                }
            }
            InputEvent::Release => points.clear(),
            _ => {}
        }
        let snapshot: Vec<_> = points.iter().map(|(&id, &(x, y))| (id, x, y)).collect();
        let geometry = session
            .instance
            .app_window_geometry(target.scanout, target.window_id)?;
        Self::apply_app_flow(
            &mut session.instance,
            target.scanout,
            target.window_id,
            owner,
            &event,
            &snapshot,
            meta,
        )
        .await?;
        drop(slot);
        if let Some(active) = sync
            .as_mut()
            .filter(|active| active.leader == target.boot_id && active.options.allows(&event))
        {
            active.options.delay().await;
            let mut forwarded = false;
            for &boot in active.followers.difference(&active.paused) {
                let result: MikoResult<bool> = async {
                    let follower = self.by_boot(boot).await?;
                    let mut slot = follower.session.lock().await;
                    let session = slot.as_mut().ok_or_else(|| {
                        MikoError::not_found("a synchronization follower stopped")
                    })?;
                    let (scanout, id) = ensure_follower_app_window(
                        &mut session.instance,
                        &package,
                        (geometry.0, geometry.1),
                    )
                    .await?;
                    if session.instance.app_window_input_busy(scanout, id, 0)? {
                        return Ok(false);
                    }
                    let target_geometry = session.instance.app_window_geometry(scanout, id)?;
                    let mapped: Vec<_> = snapshot
                        .iter()
                        .map(|&(id, x, y)| {
                            let (x, y) =
                                active.options.adapt_point(x, y, geometry, target_geometry);
                            (id, x, y)
                        })
                        .collect();
                    Self::apply_app_flow(
                        &mut session.instance,
                        scanout,
                        id,
                        0,
                        &event,
                        &mapped,
                        meta,
                    )
                    .await?;
                    Ok(true)
                }
                .await;
                let delivered = matches!(result, Ok(true));
                forwarded |= delivered;
                if !matches!(event, InputEvent::Release) {
                    active
                        .stats
                        .entry(boot)
                        .or_default()
                        .record(delivered, result.as_ref().err());
                }
                if let Err(error) = result {
                    if let Some(session) = vm.session.lock().await.as_mut() {
                        session
                            .instance
                            .release_app_window_input(target.scanout, target.window_id, owner)
                            .await;
                    }
                    self.release_follower_app(&active.followers, &package).await;
                    points.clear();
                    return Err(error);
                }
            }
            if forwarded && !matches!(event, InputEvent::Release) {
                active.forwarded += 1;
            }
        }
        Ok(())
    }

    async fn apply_app_flow(
        instance: &mut Instance,
        scanout: u8,
        id: Uuid,
        owner: u64,
        event: &InputEvent,
        points: &[(u32, u16, u16)],
        meta: u32,
    ) -> MikoResult<()> {
        match event {
            InputEvent::Touch { .. } => {
                instance
                    .touch_app_window_points(scanout, id, owner, points)
                    .await
            }
            InputEvent::Release => {
                instance.release_app_window_input(scanout, id, owner).await;
                Ok(())
            }
            InputEvent::Text { text } => instance.text_app_window(scanout, id, text).await,
            InputEvent::EditingShortcut {
                key: EditingShortcut::V,
                text: Some(text),
            } => instance.paste_app_window(scanout, id, text).await,
            InputEvent::NamedKey { key, down } => {
                instance
                    .key_app_window_event(scanout, id, owner, android_key(key)?, *down, meta)
                    .await
            }
            _ => Err(MikoError::usage("unsupported app window playback input")),
        }
    }

    async fn release_follower_app(&self, followers: &BTreeSet<Uuid>, package: &str) {
        for &boot in followers {
            if let Ok(vm) = self.by_boot(boot).await
                && let Some(session) = vm.session.lock().await.as_mut()
                && let Some((scanout, id)) = session.instance.app_window_for_package(package)
            {
                session
                    .instance
                    .release_app_window_input(scanout, id, 0)
                    .await;
            }
        }
    }

    async fn release_followers(&self, followers: &BTreeSet<Uuid>) {
        for &id in followers {
            if let Ok(vm) = self.by_boot(id).await
                && let Some(follower) = vm.session.lock().await.as_mut()
            {
                follower.instance.release_app_window_touches(0).await;
                if follower.owner == Some(InputOwner::Sync) {
                    let _ = follower.release().await;
                }
            }
        }
    }

    pub(crate) async fn reap(&self) {
        let running = self.running.lock().await.clone();
        for vm in running.into_values() {
            self.reap_vm(&vm).await;
        }
    }

    async fn reap_vm(&self, vm: &Running) {
        let Ok(mut slot) = vm.session.try_lock() else {
            return;
        };
        let Some(session) = slot.as_mut() else {
            return;
        };
        if session.instance.exited() {
            drop(slot);
            self.stop_boot(vm.boot_id).await;
        } else if session.instance.gamepad_idle() {
            let _ = session.instance.unplug_gamepad().await;
        }
    }

    async fn stop_boot(&self, boot: Uuid) {
        let mut sync = self.sync.lock().await;
        if sync.as_ref().is_some_and(|s| s.leader == boot)
            && let Some(ended) = sync.take()
        {
            self.release_followers(&ended.followers).await;
        } else if let Some(active) = sync.as_mut() {
            active.followers.remove(&boot);
            active.stats.remove(&boot);
            active.paused.remove(&boot);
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
        let _launches = self.launches.write().await;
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
            let (held, app_held) = {
                let mut slot = vm.session.lock().await;
                if let Some(session) = slot.as_mut() {
                    if session.recording.as_ref().is_some_and(|r| r.owner == conn) {
                        session.recording = None;
                    }
                    let app_held = session.instance.release_app_window_touches(conn).await;
                    (session.owner == Some(owner), app_held)
                } else {
                    (false, false)
                }
            };
            if held {
                let _ = self.submit(vm.boot_id, owner, InputEvent::Release).await;
            }
            if app_held {
                let sync = self.sync.lock().await;
                if let Some(active) = sync.as_ref().filter(|active| active.leader == vm.boot_id) {
                    for &boot in active.followers.difference(&active.paused) {
                        if let Ok(follower) = self.by_boot(boot).await
                            && let Some(session) = follower.session.lock().await.as_mut()
                        {
                            session.instance.release_app_window_touches(0).await;
                        }
                    }
                }
            }
        }
    }

    async fn info(device: &str, running: Running, hold_active: bool) -> MikoResult<Value> {
        let slot = running.session.lock().await;
        let Some(session) = slot.as_ref() else {
            return Ok(Value::Null);
        };
        if hold_active {
            session.instance.wake().await?;
        }
        let info: ConnectionInfo = session.instance.info()?;
        #[derive(Serialize)]
        struct Named<'a> {
            device: &'a str,
            rotation: u32,
            shared_mount: Option<&'static str>,
            audio_tap: Option<AudioTap>,
            disk_full: bool,
            #[serde(skip_serializing_if = "Option::is_none")]
            bluetooth_hci_port: Option<u16>,
            #[serde(flatten)]
            info: ConnectionInfo,
        }
        serde_json::to_value(Named {
            device,
            rotation: session.instance.rotation(),
            shared_mount: session.instance.shared_mount().map(SharedMount::as_str),
            audio_tap: session.instance.audio_tap(),
            disk_full: session.instance.disk_full(),
            bluetooth_hci_port: session.instance.bluetooth_hci_port(),
            info,
        })
        .map_err(|e| MikoError::unexpected(e.to_string()))
    }

    async fn set_sync(&self, params: SyncParams) -> MikoResult<Value> {
        let mut state = self.sync.lock().await;
        self.apply_sync(&mut state, params).await
    }

    async fn apply_sync(
        &self,
        state: &mut Option<SyncSession>,
        params: SyncParams,
    ) -> MikoResult<Value> {
        let next = if let Some(leader) = params.leader {
            let followers: BTreeSet<_> = params.followers.into_iter().collect();
            if followers.is_empty() || followers.contains(&leader) {
                return Err(MikoError::usage(
                    "select a leader and at least one other Avo device",
                ));
            }
            if params.options.is_some_and(|options| options.jitter_ms > 20) {
                return Err(MikoError::usage("synchronization jitter must be 0–20 ms"));
            }
            if let Some(current) = state
                .as_mut()
                .filter(|current| current.leader == leader && current.followers == followers)
            {
                if let Some(options) = params.options.filter(|options| *options != current.options)
                {
                    self.release_followers(&current.followers).await;
                    if options.lock_followers && !current.options.lock_followers {
                        for &boot in current.followers.difference(&current.paused) {
                            if let Ok(vm) = self.by_boot(boot).await
                                && let Some(session) = vm.session.lock().await.as_mut()
                            {
                                session.release().await?;
                                session.instance.release_all_app_window_touches().await;
                            }
                        }
                    }
                    current.options = options;
                }
                return Ok(json!(current));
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
                session.instance.release_all_app_window_touches().await;
            }
            Some(SyncSession {
                paused: state
                    .as_ref()
                    .map(|previous| previous.paused.intersection(&followers).copied().collect())
                    .unwrap_or_default(),
                stats: BTreeMap::new(),
                started_at: state
                    .as_ref()
                    .map_or_else(chrono::Utc::now, |s| s.started_at),
                leader,
                followers,
                options: params.options.unwrap_or_default(),
                forwarded: 0,
            })
        } else {
            None
        };
        if let Some(ended) = state.take() {
            self.release_followers(&ended.followers).await;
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
            CommandSpec::new::<presets::FromProfile>(
                "device.create_from_profile",
                "Create a device using a hardware preset and display name",
            ),
            CommandSpec::new::<NoParams>(
                "profile.list",
                "List hardware presets and their defaults",
            ),
            CommandSpec::new::<diagnostics::Export>(
                "diagnostics.export",
                "Write a redacted diagnostics ZIP to the selected file",
            )
            .destructive()
            .long_running(),
            CommandSpec::new::<Create>("device.create", "Register a Cuttlefish arm64 device"),
            CommandSpec::new::<CloneDevice>(
                "device.clone",
                "Clone a stopped Avo device and its persistent disks",
            )
            .long_running(),
            CommandSpec::new::<DeviceParams>("device.start", "Start a saved Avo device")
                .long_running(),
            CommandSpec::new::<DeviceParams>(
                "device.restart",
                "Stop and start a running Avo device",
            )
            .long_running(),
            CommandSpec::new::<DeviceParams>("device.stop", "Stop an Avo device").long_running(),
            CommandSpec::new::<DeviceParams>(
                "device.connect_info",
                "Read the running Avo device connection",
            ),
            CommandSpec::new::<OpenAppWindow>(
                "avo.app_window_open",
                "Launch an installed app on its own Avo scanout",
            ),
            CommandSpec::new::<AppWindowTarget>(
                "avo.app_window_info",
                "Read an app window's shared frame buffer",
            ),
            CommandSpec::new::<AppWindowTarget>(
                "avo.app_window_rotate",
                "Switch an app window between portrait and landscape",
            )
            .long_running(),
            CommandSpec::new::<AppWindowResize>(
                "avo.app_window_resize",
                "Resize an app window's virtual display",
            )
            .long_running(),
            CommandSpec::new::<AppWindowInput>(
                "avo.app_window_input",
                "Send touch or an Android key to an app display",
            ),
            CommandSpec::new::<AppWindowTarget>("avo.app_window_close", "Release an app display"),
            CommandSpec::new::<PhoneCall>(
                "phone.call",
                "Simulate an Android Telecom incoming call",
            ),
            CommandSpec::new::<Sms>(
                "phone.sms",
                "Inject a test SMS into the Android telephony service",
            ),
            CommandSpec::new::<DeviceParams>("widget.list", "List Android widget providers"),
            CommandSpec::new::<OpenWidget>(
                "widget.open",
                "Open an Android widget in its own display",
            ),
            CommandSpec::new::<CloseWidget>("widget.close", "Remove an Android widget display"),
            CommandSpec::new::<DeviceParams>("device.details", "Read a saved Avo device"),
            CommandSpec::new::<NoParams>(
                "auto_pause.get",
                "Read the automatic idle pause interval",
            ),
            CommandSpec::new::<AutoPauseSet>(
                "auto_pause.set",
                "Set the automatic idle pause interval",
            ),
            CommandSpec::new::<NoParams>("settings.get", "Read default device policies"),
            CommandSpec::new::<SettingsSet>("settings.set", "Update default device policies"),
            CommandSpec::new::<NoParams>("memory_budget.get", "Read the device memory budget"),
            CommandSpec::new::<NoParams>(
                "host.budget",
                "Read the device memory budget and VMM resource usage",
            ),
            CommandSpec::new::<MemoryBudgetSet>(
                "memory_budget.set",
                "Set the device memory budget",
            ),
            CommandSpec::new::<NoParams>("cache.list", "List reclaimable download cache"),
            CommandSpec::new::<NoParams>("cache.prune", "Clear reclaimable download cache")
                .destructive(),
            CommandSpec::new::<Edit>("device.edit", "Rename or edit a stopped Avo device"),
            CommandSpec::new::<DeviceParams>("gps.get", "Read the Avo GNSS location override"),
            CommandSpec::new::<GpsSet>("gps.set", "Set the Avo GNSS location"),
            CommandSpec::new::<DeviceParams>("gps.reset", "Clear the Avo GNSS location override"),
            CommandSpec::new::<DeviceParams>("battery.get", "Read Android battery state"),
            CommandSpec::new::<battery::Set>(
                "battery.set",
                "Simulate Android battery level and power",
            ),
            CommandSpec::new::<DeviceParams>("battery.reset", "Restore Android battery readings"),
            CommandSpec::new::<DeviceParams>("sensor.shake", "Shake the Avo virtual device"),
            CommandSpec::new::<SensorGet>("sensor.get", "Read an Android sensor"),
            CommandSpec::new::<SensorSet>("sensor.set", "Override an Android sensor using replay"),
            CommandSpec::new::<DeviceParams>(
                "sensor.reset",
                "Restore normal Android sensor readings",
            ),
            CommandSpec::new::<NotificationAction>(
                "notification.action",
                "Perform an Android notification action",
            ),
            CommandSpec::new::<MediaAction>(
                "media.control",
                "Control the current Android media session",
            ),
            CommandSpec::new::<DeviceParams>(
                "fingerprint.enable",
                "Enable the AOSP virtual fingerprint sensor",
            ),
            CommandSpec::new::<FingerprintTouch>(
                "fingerprint.touch",
                "Touch the AOSP virtual fingerprint sensor",
            ),
            CommandSpec::new::<DeviceParams>("camera.get", "Read the device camera sources"),
            CommandSpec::new::<DeviceParams>(
                "system.activity",
                "Read a running Android device's process and memory usage",
            ),
            CommandSpec::new::<DeviceParams>(
                "microphone.get",
                "Read the running device's Mac microphone setting",
            ),
            CommandSpec::new::<MicrophoneSet>(
                "microphone.set",
                "Enable or disable the Mac microphone for a running device",
            ),
            CommandSpec::new::<DeviceParams>(
                "audio.output.get",
                "Read the device output mute setting",
            ),
            CommandSpec::new::<OutputMuteSet>(
                "audio.output.set",
                "Mute or unmute all device output",
            ),
            CommandSpec::new::<DeviceParams>(
                "audio.volume.get",
                "Read the device output media volume percentage (0-100)",
            ),
            CommandSpec::new::<OutputVolumeSet>(
                "audio.volume.set",
                "Set the device output media volume percentage (0-100)",
            ),
            CommandSpec::new::<camera::Set>(
                "camera.set",
                "Save camera sources for the next device start",
            ),
            CommandSpec::new::<DeviceParams>(
                "device.delete",
                "Delete a stopped Avo device and its data",
            )
            .destructive(),
            CommandSpec::new::<DeviceParams>(
                "device.reset",
                "Reset a stopped device's Android data",
            )
            .long_running()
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
            CommandSpec::new::<PreviewRequest>(
                "avo.previews",
                "List available main or app displays without waking devices",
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
            CommandSpec::new::<NoParams>(
                "image.offer",
                "Find the recommended official Cuttlefish image",
            ),
            CommandSpec::new::<NoParams>(
                "image.offers",
                "List downloadable official Cuttlefish image versions",
            ),
            CommandSpec::new::<image_download::Install>(
                "image.install",
                "Download and install an official Cuttlefish image",
            )
            .long_running(),
            CommandSpec::new::<NoParams>("image.list", "List local Cuttlefish images"),
            CommandSpec::new::<ImagePath>("image.add", "Register an unpacked local image"),
            CommandSpec::new::<modules::Install>(
                "root.module.install",
                "Install a Magisk module for the next device boot",
            )
            .locks_device()
            .long_running()
            .destructive(),
            CommandSpec::new::<cacerts::Install>(
                "root.cacert.install",
                "Stage a system CA certificate on a Magisk device",
            )
            .locks_device()
            .long_running()
            .destructive(),
            CommandSpec::new::<DeviceParams>(
                "root.cacert.list",
                "List miko system CA certificates",
            ),
            CommandSpec::new::<DeviceParams>(
                "root.cacert.verify",
                "Verify miko certificates in the system store",
            ),
            CommandSpec::new::<cacerts::Remove>(
                "root.cacert.remove",
                "Remove a miko system CA certificate",
            )
            .locks_device()
            .long_running()
            .destructive(),
            CommandSpec::new::<auto_grant::Set>(
                "root.auto_grant",
                "Set Magisk automatic Root authorization",
            )
            .locks_device(),
            CommandSpec::new::<DeviceParams>("root.status", "Read the Avo device Root status"),
            CommandSpec::new::<RootModeSet>("root.set", "Set the device Root mode"),
            CommandSpec::new::<SystemWriteSet>(
                "root.system_write",
                "Enable system overlay writes or restore the original system",
            )
            .locks_device()
            .long_running()
            .destructive(),
            CommandSpec::new::<DeviceParams>(
                "root.verify",
                "Verify Magisk Root on a running device",
            ),
            CommandSpec::new::<DeviceParams>(
                "device.props.get",
                "Read configured build properties",
            ),
            CommandSpec::new::<props::SetProps>(
                "device.props.set",
                "Set build properties for the next boot",
            ),
            CommandSpec::new::<NoParams>("image.inventory", "List images and their device usage"),
            CommandSpec::new::<RemoveImage>("image.remove", "Remove an unused managed image")
                .destructive(),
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
            CommandSpec::new::<recording::Params>(
                "media.record",
                "Record the current Android display to a silent MP4 without a player window",
            )
            .long_running()
            .locks_device(),
            CommandSpec::new::<Geometry>(
                "avo.geometry",
                "Read the Android display size and rotation",
            ),
            CommandSpec::new::<Boot>(
                "avo.foreground",
                "Read the foreground Android app and home-screen status",
            ),
            CommandSpec::new::<Boot>("avo.ui_dump", "Read the focused Android accessibility tree"),
            CommandSpec::new::<sync_commands::Start>(
                "sync.start",
                "Synchronize running devices by name",
            ),
            CommandSpec::new::<NoParams>("sync.stop", "End the input synchronization session"),
            CommandSpec::new::<NoParams>(
                "sync.status",
                "Read the current device synchronization session",
            ),
            CommandSpec::new::<DeviceParams>(
                "sync.set_leader",
                "Switch the synchronization leader",
            ),
            CommandSpec::new::<DeviceParams>(
                "sync.pause_follower",
                "Pause forwarding to one follower and release synchronized input",
            ),
            CommandSpec::new::<DeviceParams>(
                "sync.resume_follower",
                "Resume forwarding new events to one paused follower",
            ),
            CommandSpec::new::<DeviceParams>("sync.add_follower", "Add a synchronized device"),
            CommandSpec::new::<DeviceParams>(
                "sync.remove_follower",
                "Remove a synchronized device",
            ),
            CommandSpec::new::<sync_commands::Options>(
                "sync.set_options",
                "Update synchronization options",
            ),
            CommandSpec::new::<SyncParams>("avo.sync", "Start or stop the Avo input synchronizer"),
            CommandSpec::new::<NoParams>(
                "avo.sync_status",
                "Read the Avo input synchronizer state",
            ),
            CommandSpec::new::<Boot>("avo.stop", "Stop an Avo device"),
        ];
        commands.extend(scripts::commands());
        commands.extend(gps::commands());
        commands.extend(network::commands());
        commands.extend(audio::commands());
        commands
    }

    async fn call(&self, ctx: &CallCtx, method: &str, params: Value) -> MikoResult<Value> {
        match method {
            "audio.inject" | "audio.stop" => self.audio_command(ctx, method, params).await,
            "cache.list" => {
                let _: NoParams = parse_params(params)?;
                let guard = self.image_downloads.try_write().ok();
                cache::list(ctx.daemon.paths(), guard.is_some())
            }
            "cache.prune" => {
                let _: NoParams = parse_params(params)?;
                let _guard = self
                    .image_downloads
                    .try_write()
                    .map_err(|_| MikoError::busy("an image download is in progress"))?;
                cache::prune(ctx.daemon.paths())
            }
            "host.budget" => {
                let _: NoParams = parse_params(params)?;
                self.reap().await;
                let percent = memory_budget_percent(&ctx.daemon.paths().data);
                let running = self.running.lock().await.clone();
                let (host, samples) = tokio::join!(
                    tokio::task::spawn_blocking(miko_sdk::host::memory),
                    Instance::resource_usage(running.values().filter_map(|vm| vm.pid)),
                );
                let host = host.map_err(|error| MikoError::unexpected(error.to_string()))??;
                let mut used = 0_u64;
                let mut devices = Vec::new();
                for (device, vm) in running {
                    let profile = read_profile(&profiles(ctx), &device)?;
                    let expected = u64::from(profile.hardware.memory_mib);
                    used += expected;
                    let usage = vm.pid.and_then(|pid| samples.get(&pid).copied());
                    devices.push(json!({"id": device, "name": profile.display_name.unwrap_or_else(|| device.clone()),
                        "expected_mb": expected, "measured_mb": usage.map(|(_, memory)| memory),
                        "cpu_percent": usage.map(|(cpu, _)| cpu)}));
                }
                Ok(
                    json!({"total_mb": host.total_mb, "available_mb": host.available_mb,
                    "budget_percent": percent, "budget_mb": host.total_mb * u64::from(percent) / 100,
                    "used_mb": used, "devices": devices}),
                )
            }
            "memory_budget.get" => {
                let _: NoParams = parse_params(params)?;
                Ok(json!({"percent": memory_budget_percent(&ctx.daemon.paths().data)}))
            }
            "memory_budget.set" => {
                let params: MemoryBudgetSet = parse_params(params)?;
                if params.percent != 0 && !(10..=100).contains(&params.percent) {
                    return Err(MikoError::usage(
                        "memory budget must be 0 or 10–100 percent",
                    ));
                }
                let _start = self.starting.lock().await;
                std::fs::write(
                    ctx.daemon.paths().data.join("memory-budget-percent"),
                    params.percent.to_string(),
                )
                .map_err(|error| MikoError::unexpected(format!("saving memory budget: {error}")))?;
                Ok(json!({"percent": params.percent}))
            }
            "auto_pause.get" => {
                let _: NoParams = parse_params(params)?;
                Ok(json!({"minutes": auto_pause_minutes(&ctx.daemon.paths().data)}))
            }
            "auto_pause.set" => {
                let params: AutoPauseSet = parse_params(params)?;
                if ![0, 1, 5, 15, 30].contains(&params.minutes) {
                    return Err(MikoError::usage("invalid idle pause interval"));
                }
                std::fs::write(
                    ctx.daemon.paths().data.join("auto-pause-minutes"),
                    params.minutes.to_string(),
                )
                .map_err(|error| {
                    MikoError::unexpected(format!("saving automatic pause: {error}"))
                })?;
                if params.minutes == 0 {
                    let devices = self.running.lock().await.clone();
                    for vm in devices.into_values() {
                        if let Some(session) = vm.session.lock().await.as_ref() {
                            session.instance.wake().await?;
                        }
                    }
                }
                Ok(json!({"minutes": params.minutes}))
            }
            "settings.get" => {
                let _: NoParams = parse_params(params)?;
                let data = &ctx.daemon.paths().data;
                Ok(json!({
                    "default_root_mode": default_root_mode(data).as_str(),
                    "budget_percent": memory_budget_percent(data),
                    "auto_hibernate_minutes": auto_pause_minutes(data),
                }))
            }
            "settings.set" => {
                let params: SettingsSet = parse_params(params)?;
                let data = &ctx.daemon.paths().data;
                if let Some(mode) = params.default_root_mode {
                    std::fs::write(data.join("default-root-mode"), mode.as_str()).map_err(
                        |error| MikoError::unexpected(format!("saving default root mode: {error}")),
                    )?;
                }
                if let Some(percent) = params.budget_percent {
                    if percent != 0 && !(10..=100).contains(&percent) {
                        return Err(MikoError::usage(
                            "memory budget must be 0 or 10–100 percent",
                        ));
                    }
                    let _start = self.starting.lock().await;
                    std::fs::write(data.join("memory-budget-percent"), percent.to_string())
                        .map_err(|error| {
                            MikoError::unexpected(format!("saving memory budget: {error}"))
                        })?;
                }
                if let Some(minutes) = params.auto_hibernate_minutes {
                    if ![0, 1, 5, 15, 30].contains(&minutes) {
                        return Err(MikoError::usage("invalid idle pause interval"));
                    }
                    std::fs::write(data.join("auto-pause-minutes"), minutes.to_string()).map_err(
                        |error| MikoError::unexpected(format!("saving automatic pause: {error}")),
                    )?;
                }
                Ok(json!({
                    "default_root_mode": default_root_mode(data).as_str(),
                    "budget_percent": memory_budget_percent(data),
                    "auto_hibernate_minutes": auto_pause_minutes(data),
                }))
            }
            "profile.list" => {
                let _: NoParams = parse_params(params)?;
                Ok(presets::list())
            }
            "diagnostics.export" => self.export_diagnostics(ctx, parse_params(params)?).await,
            "device.create" | "device.create_from_profile" => {
                let _profiles = self.profiles.lock().await;
                let create = if method == "device.create_from_profile" {
                    let default_root = default_root_mode(&ctx.daemon.paths().data);
                    parse_params::<presets::FromProfile>(params)?.create(default_root)?
                } else {
                    parse_params(params)?
                };
                let device = import(ctx, create)?;
                ctx.daemon
                    .emit("device.changed", json!({"device": device.device}));
                Ok(json!(device))
            }
            "device.clone" => {
                let params: CloneDevice = parse_params(params)?;
                let source = name(&params.device)?;
                let target = match &params.name {
                    Some(id) => name(id)?,
                    None => {
                        presets::generated_id(params.display_name.as_deref().unwrap_or_default())?
                    }
                };
                let starting = self.starting.lock().await;
                if starting.contains(&source) {
                    return Err(MikoError::busy("the device is starting"));
                }
                let _profiles = self.profiles.lock().await;
                ctx.cancel.check()?;
                self.reap().await;
                if self.running.lock().await.contains_key(&source) {
                    return Err(MikoError::busy("stop the source device before cloning"));
                }
                let mut profile = read_profile(&profiles(ctx), &source)?;
                profile.device = target.clone();
                profile.display_name = params.display_name;
                profile.host_web_links = None;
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
                let starting = self.starting.lock().await;
                if starting.contains(&device) {
                    return Err(MikoError::busy("the device is starting"));
                }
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
                hardware.audio_enabled = params.audio_enabled.unwrap_or(hardware.audio_enabled);
                hardware.validate()?;
                if let Some(sync) = params.sync_mac_environment {
                    profile.sync_mac_environment = sync;
                }
                if let Some(enabled) = params.host_web_links {
                    profile.host_web_links = Some(enabled);
                }
                if let Some(enabled) = params.root_enabled {
                    profile.root_enabled = enabled;
                    if enabled {
                        profile.shell_root = false;
                    }
                }
                write_profile(ctx, &profile, true)?;
                ctx.daemon.emit("device.changed", json!({"device": device}));
                Ok(json!(profile))
            }
            "device.reset" => {
                let params: DeviceParams = parse_params(params)?;
                let device = name(&params.device)?;
                let starting = self.starting.lock().await;
                if starting.contains(&device) {
                    return Err(MikoError::busy("the device is starting"));
                }
                self.reap().await;
                if self.running.lock().await.contains_key(&device) {
                    return Err(MikoError::busy("stop the device before resetting it"));
                }
                let profile = read_profile(&profiles(ctx), &device)?;
                let root = ctx.daemon.paths().data.join("avo");
                let reset_device = device.clone();
                ctx.report(None, "Resetting Android device data");
                tokio::task::spawn_blocking(move || {
                    miko_sdk::cuttlefish::reset_device(
                        &profile.image_dir,
                        &root,
                        &reset_device,
                        profile.hardware.data_mib,
                    )
                })
                .await
                .map_err(|e| MikoError::unexpected(e.to_string()))??;
                ctx.daemon.emit("device.changed", json!({"device": device}));
                Ok(json!({"device": device}))
            }
            "device.delete" => {
                let params: DeviceParams = parse_params(params)?;
                let device = name(&params.device)?;
                let starting = self.starting.lock().await;
                if starting.contains(&device) {
                    return Err(MikoError::busy("the device is starting"));
                }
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
                    Some(vm) => Self::info(&device, vm, false).await?,
                    None => Value::Null,
                };
                let usage_root = storage.clone();
                let disk_usage =
                    tokio::task::spawn_blocking(move || miko_sdk::cow::disk_usage(&usage_root))
                        .await
                        .map_err(|e| MikoError::unexpected(e.to_string()))?;
                Ok(json!({
                    "disk_usage": disk_usage,
                    "device": profile.device, "display_name": profile.display_name,
                    "image_dir": profile.image_dir, "api": avo_images::api(&profile.image_dir), "runtime_app": profile.runtime_app,
                    "adb_path": profile.adb_path, "agent_owned": profile.agent_owned,
                    "hardware": profile.hardware, "storage": storage,
                    "sync_mac_environment": profile.sync_mac_environment,
                    "host_web_links": host_web_links(ctx, &profile)?,
                    "root_enabled": profile.root_enabled,
                    "root_mode": if profile.root_enabled { "magisk" } else if profile.shell_root { "adb" } else { "none" },
                    "shared_dir": storage.join("shared").is_dir().then(|| storage.join("shared")),
                    "shared_guest_path": SHARED_ANDROID_PATH,
                    "shared_mount": connection.get("shared_mount"),
                    "starting": connection.is_null() && self.starting.lock().await.contains(&device),
                    "running": !connection.is_null(), "adb_serial": connection.get("adb_serial"),
                    "boot_id": connection.get("boot_id"),
                    "disk_full": connection.get("disk_full").and_then(Value::as_bool).unwrap_or(false),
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
                    let fix = Location {
                        latitude: params.latitude,
                        longitude: params.longitude,
                        altitude: params.altitude.unwrap_or(0.0),
                        accuracy: params.accuracy.unwrap_or(10.0),
                        speed: params.speed.unwrap_or(0.0),
                        bearing: params.bearing.unwrap_or(0.0),
                    };
                    if !fix.altitude.is_finite()
                        || !fix.accuracy.is_finite()
                        || fix.accuracy < 1.0
                        || !fix.speed.is_finite()
                        || fix.speed < 0.0
                        || !fix.bearing.is_finite()
                        || !(0.0..360.0).contains(&fix.bearing)
                    {
                        return Err(MikoError::usage(
                            "invalid GPS altitude, accuracy, speed or bearing",
                        ));
                    }
                    (params.device, Some(fix))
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
                    session.route = None;
                }
                Ok(match session.location {
                    Some(fix) => json!(fix),
                    None => {
                        json!({"latitude": null, "longitude": null, "altitude": null, "accuracy": null, "speed": null, "bearing": null})
                    }
                })
            }
            "gps.route" | "gps.route_status" | "gps.route_control" | "gps.route_stop" => {
                self.gps_route_command(ctx, method, params).await
            }
            "network.get"
            | "network.set"
            | "network.shaping.get"
            | "network.shaping.set"
            | "network.proxy.get"
            | "network.proxy.set"
            | "network.proxy.clear"
            | "phone.gsm" => self.network_command(ctx, method, params).await,
            "media.control" => {
                let action: MediaAction = parse_params(params)?;
                if !matches!(
                    action.command.as_str(),
                    "play" | "pause" | "toggle" | "next" | "previous" | "stop" | "seek"
                ) {
                    return Err(MikoError::usage("unknown media command"));
                }
                let vm = self
                    .running
                    .lock()
                    .await
                    .get(&name(&action.device)?)
                    .cloned()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                if vm.boot_id != action.boot_id {
                    return Err(MikoError::not_found(
                        "the media session belongs to an earlier device session",
                    ));
                }
                Self::guest(&vm)
                    .await?
                    .media_action(&action.command, action.position_ms)
                    .await?;
                Ok(json!({}))
            }
            "phone.call" => {
                let call: PhoneCall = parse_params(params)?;
                if !matches!(call.action.as_str(), "incoming" | "accept" | "end") {
                    return Err(MikoError::usage("unknown call action"));
                }
                let number = call.number.strip_prefix('+').unwrap_or(&call.number);
                if call.action == "incoming"
                    && (number.is_empty()
                        || number.len() > 20
                        || !number.bytes().all(|c| c.is_ascii_digit()))
                {
                    return Err(MikoError::usage(
                        "caller number must contain digits and an optional leading plus",
                    ));
                }
                let vm = self.named_running(&name(&call.device)?).await?;
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                session.instance.wake().await?;
                session
                    .instance
                    .phone_call(&call.action, &call.number)
                    .await?;
                Ok(json!({"submitted": true}))
            }
            "phone.sms" => {
                let sms: Sms = parse_params(params)?;
                let number = sms.from.strip_prefix('+').unwrap_or(&sms.from);
                if number.is_empty()
                    || number.len() > 20
                    || !number.bytes().all(|c| c.is_ascii_digit())
                    || sms.text.is_empty()
                    || sms.text.encode_utf16().count() > 70
                {
                    return Err(MikoError::usage(
                        "SMS needs a phone number and 1–70 UTF-16 characters",
                    ));
                }
                let vm = self.named_running(&name(&sms.device)?).await?;
                let guest = Self::guest(&vm).await?;
                // The test SIM can be present before Android has assigned its
                // SMS subscription. Only retry the pre-injection error.
                for attempt in 0..=16 {
                    ctx.cancel.check()?;
                    match guest.inject_sms(&sms.from, &sms.text).await {
                        Ok(()) => break,
                        Err(error)
                            if attempt < 16
                                && error.message.contains("No active SMS subscription") =>
                        {
                            tokio::time::sleep(Duration::from_millis(500)).await;
                        }
                        Err(error) => return Err(error),
                    }
                }
                Ok(json!({"submitted": true}))
            }
            "notification.action" => {
                let action: NotificationAction = parse_params(params)?;
                let vm = self
                    .running
                    .lock()
                    .await
                    .get(&name(&action.device)?)
                    .cloned()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                if vm.boot_id != action.boot_id {
                    return Err(MikoError::not_found(
                        "the notification belongs to an earlier device session",
                    ));
                }
                if action
                    .text
                    .as_ref()
                    .is_some_and(|text| text.len() > miko_core::MAX_GUEST_TEXT_BYTES)
                {
                    return Err(MikoError::usage("notification reply is too long"));
                }
                Self::guest(&vm)
                    .await?
                    .notification_action(&action.key, action.index, action.text.as_deref())
                    .await?;
                Ok(json!({}))
            }
            "sensor.get" | "sensor.set" | "sensor.reset" => {
                let (device, sensor, values) = match method {
                    "sensor.get" => {
                        let p: SensorGet = parse_params(params)?;
                        (p.device, p.sensor, None)
                    }
                    "sensor.set" => {
                        let p: SensorSet = parse_params(params)?;
                        (p.device, p.sensor, Some(p.values))
                    }
                    _ => {
                        let p: DeviceParams = parse_params(params)?;
                        (p.device, String::new(), None)
                    }
                };
                if method != "sensor.reset" {
                    let width = sensor_width(&sensor)?;
                    if values
                        .as_ref()
                        .is_some_and(|v| v.len() != width || v.iter().any(|n| !n.is_finite()))
                    {
                        return Err(MikoError::usage("invalid sensor values"));
                    }
                }
                let vm = self.named_running(&name(&device)?).await?;
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                session.instance.wake().await?;
                session
                    .instance
                    .sensor(
                        method.strip_prefix("sensor.").unwrap_or_default(),
                        &sensor,
                        values.as_deref(),
                    )
                    .await
            }
            "battery.get" | "battery.set" | "battery.reset" | "sensor.shake"
            | "fingerprint.enable" | "fingerprint.touch" => {
                let device = match method {
                    "battery.set" => parse_params::<battery::Set>(params.clone())?.device,
                    "fingerprint.touch" => parse_params::<FingerprintTouch>(params.clone())?.device,
                    _ => parse_params::<DeviceParams>(params.clone())?.device,
                };
                let vm = self
                    .running
                    .lock()
                    .await
                    .get(&name(&device)?)
                    .cloned()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                let mut slot = vm.session.lock().await;
                let instance = &mut slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                    .instance;
                if method.starts_with("fingerprint.") {
                    instance.wake().await?;
                }
                match method {
                    "battery.set" => battery::set(&instance.adb()?, parse_params(params)?).await,
                    "battery.get" => battery::get(&instance.adb()?).await,
                    "battery.reset" => battery::reset(&instance.adb()?).await,
                    "fingerprint.enable" => Ok(
                        json!({"restart_required": instance.enable_virtual_fingerprint().await?}),
                    ),
                    "fingerprint.touch" => {
                        let touch: FingerprintTouch = parse_params(params)?;
                        if touch.enroll && touch.finger == 0 {
                            return Err(MikoError::usage(
                                "a virtual finger to enroll needs a positive ID",
                            ));
                        }
                        instance
                            .touch_fingerprint(touch.finger, touch.enroll)
                            .await?;
                        Ok(json!({}))
                    }
                    _ => {
                        instance.shake().await?;
                        Ok(json!({}))
                    }
                }
            }
            "root.auto_grant" => {
                let request: auto_grant::Set = parse_params(params)?;
                let device = name(&request.device)?;
                if !read_profile(&profiles(ctx), &device)?.root_enabled {
                    return Err(MikoError::usage(
                        "automatic Root authorization requires Magisk Root",
                    ));
                }
                let (_, adb) = self.running_target(&device).await?;
                auto_grant::set(&adb, request.enabled).await?;
                Ok(json!({"device":device,"auto_grant_all":request.enabled}))
            }
            "root.cacert.install"
            | "root.cacert.remove"
            | "root.cacert.list"
            | "root.cacert.verify" => {
                let (device, path, cert) = match method {
                    "root.cacert.install" => {
                        let p: cacerts::Install = parse_params(params)?;
                        (p.device, Some(p.path), None)
                    }
                    "root.cacert.remove" => {
                        let p: cacerts::Remove = parse_params(params)?;
                        (p.device, None, Some(p.cert))
                    }
                    _ => (parse_params::<DeviceParams>(params)?.device, None, None),
                };
                let device = name(&device)?;
                if !read_profile(&profiles(ctx), &device)?.root_enabled {
                    return Err(MikoError::usage(
                        "system CA certificates require Magisk Root",
                    ));
                }
                let (_, adb) = self.running_target(&device).await?;
                match method {
                    "root.cacert.install" => {
                        cacerts::install(
                            &adb,
                            path.as_deref()
                                .ok_or_else(|| MikoError::usage("certificate path required"))?,
                        )
                        .await
                    }
                    "root.cacert.remove" => {
                        cacerts::remove(
                            &adb,
                            cert.as_deref()
                                .ok_or_else(|| MikoError::usage("certificate filename required"))?,
                        )
                        .await
                    }
                    _ => {
                        let state = cacerts::list(&adb).await?;
                        if method == "root.cacert.verify"
                            && state["certs"]
                                .as_array()
                                .is_some_and(|rows| rows.iter().any(|row| row["trusted"] != true))
                        {
                            return Err(MikoError::root_failed(
                                "some certificates are not yet in the system store; restart the device",
                            ));
                        }
                        Ok(state)
                    }
                }
            }
            "root.module.install" => {
                let params: modules::Install = parse_params(params)?;
                let device = name(&params.device)?;
                if !read_profile(&profiles(ctx), &device)?.root_enabled {
                    return Err(MikoError::usage("installing a module requires Magisk Root"));
                }
                let id = modules::inspect(&params.path)?;
                let (_, adb) = self.running_target(&device).await?;
                ctx.report(None, "Installing the Magisk module");
                modules::install(adb, &params.path, &id).await?;
                Ok(json!({"device": device, "module": id, "restart_required": true}))
            }
            "root.set" => {
                let params: RootModeSet = parse_params(params)?;
                let device = name(&params.device)?;
                let starting = self.starting.lock().await;
                if starting.contains(&device) {
                    return Err(MikoError::busy("the device is starting"));
                }
                let _profiles = self.profiles.lock().await;
                self.reap().await;
                if self.running.lock().await.contains_key(&device) {
                    return Err(MikoError::busy("stop the device before changing Root mode"));
                }
                if !matches!(params.mode.as_str(), "none" | "adb" | "magisk") {
                    return Err(MikoError::usage("Root mode must be none, adb or magisk"));
                }
                let mut profile = read_profile(&profiles(ctx), &device)?;
                profile.shell_root = params.mode == "adb";
                profile.root_enabled = params.mode == "magisk";
                write_profile(ctx, &profile, true)?;
                ctx.daemon.emit("device.changed", json!({"device": device}));
                Ok(json!({"device": device, "mode": params.mode}))
            }
            "root.system_write" => {
                let params: SystemWriteSet = parse_params(params)?;
                let device = name(&params.device)?;
                let shell_root = read_profile(&profiles(ctx), &device)?.shell_root;
                let (_, adb) = self.running_target(&device).await?;
                adb.root().await?;
                let ready = adb.raw(&["wait-for-device"]).await?;
                if !ready.success() {
                    return Err(MikoError::root_failed(ready.stderr));
                }
                let command = if params.enabled {
                    "remount"
                } else {
                    "enable-verity"
                };
                let output = adb.raw(&[command]).await?;
                if !shell_root {
                    adb.unroot().await?;
                }
                let text = format!("{}{}", output.stdout, output.stderr);
                let restart = text.to_ascii_lowercase().contains("reboot");
                if !output.success()
                    || (params.enabled && !restart && !text.contains("Remount succeeded"))
                {
                    return Err(MikoError::root_failed(format!(
                        "adb {command}: {}",
                        text.trim()
                    )));
                }
                Ok(json!({"device": device, "restart_required": restart}))
            }
            "root.status" | "root.verify" | "device.props.get" | "device.props.set" => {
                let (device, update) = if method == "device.props.set" {
                    let params: props::SetProps = parse_params(params)?;
                    (params.device, Some(params.props))
                } else {
                    (parse_params::<DeviceParams>(params)?.device, None)
                };
                let device = name(&device)?;
                let profile = read_profile(&profiles(ctx), &device)?;
                let running = self.target(&device).await?;
                if method == "root.verify" {
                    let (_, adb) = running
                        .ok_or_else(|| MikoError::not_found("start the device to verify Root"))?;
                    let command = if profile.root_enabled {
                        "su 0 sh -c 'id -u'"
                    } else if profile.shell_root {
                        "id -u"
                    } else {
                        return Err(MikoError::usage("device does not have Root enabled"));
                    };
                    if adb.shell(command).await?.trim() != "0" {
                        return Err(MikoError::root_failed("Root verification failed"));
                    }
                    return Ok(json!({"verified":true}));
                }
                if method == "root.status" {
                    let system_overlay = if let Some((_, adb)) = &running {
                        let mounts = adb.shell("cat /proc/mounts").await?;
                        mounts.lines().find_map(|line| {
                            let mut fields = line.split_whitespace();
                            let _source = fields.next()?;
                            let target = fields.next()?;
                            let kind = fields.next()?;
                            let options = fields.next()?;
                            (target == "/system" && kind == "overlay")
                                .then(|| options.split(',').any(|option| option == "rw"))
                        })
                    } else {
                        None
                    };
                    let auto_grant = if profile.root_enabled {
                        if let Some((_, adb)) = &running {
                            auto_grant::enabled(adb).await?
                        } else {
                            false
                        }
                    } else {
                        false
                    };
                    let (health, version) = if profile.root_enabled {
                        if let Some((_, adb)) = &running {
                            let version = adb.shell("su 0 magisk -v").await?;
                            ("ok", Some(version.trim().to_string()))
                        } else {
                            ("unverified", None)
                        }
                    } else if profile.shell_root && running.is_some() {
                        let (_, adb) = running
                            .as_ref()
                            .ok_or_else(|| MikoError::not_found("device stopped"))?;
                        (
                            if adb.shell("id -u").await?.trim() == "0" {
                                "ok"
                            } else {
                                "failed"
                            },
                            None,
                        )
                    } else {
                        ("unverified", None)
                    };
                    return Ok(
                        json!({"root":{"mode":if profile.root_enabled {"magisk"} else if profile.shell_root {"adb"} else {"none"},"health":health,"magisk_version":version,"auto_grant_all":auto_grant}, "system_overlay": system_overlay}),
                    );
                }
                if !profile.root_enabled {
                    if update.is_some() {
                        return Err(MikoError::usage("build properties require Magisk Root"));
                    }
                    return Ok(json!({"device":device,"props":{},"applies":false}));
                }
                let (_, adb) = running.ok_or_else(|| {
                    MikoError::not_found("start the device to manage build properties")
                })?;
                let props = if let Some(props) = update {
                    props::set(&adb, props).await?
                } else {
                    props::get(&adb).await?
                };
                let vm = self.named_running(&device).await?;
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                if method == "device.props.set" {
                    session.build_props_pending = true;
                }
                Ok(
                    json!({"device":device,"props":props,"applies":true,"restart_required":session.build_props_pending}),
                )
            }
            "audio.output.get" | "audio.output.set" => {
                let (device, muted) = if method == "audio.output.set" {
                    let request: OutputMuteSet = parse_params(params)?;
                    (request.device, Some(request.muted))
                } else {
                    (parse_params::<DeviceParams>(params)?.device, None)
                };
                let device = name(&device)?;
                let starting = self.starting.lock().await;
                if starting.contains(&device) && muted.is_some() {
                    return Err(MikoError::busy("the device is starting"));
                }
                let _profiles = self.profiles.lock().await;
                let mut profile = read_profile(&profiles(ctx), &device)?;
                if let Some(muted) = muted {
                    let vm = self.running.lock().await.get(&device).cloned();
                    if let Some(vm) = vm {
                        let mut slot = vm.session.lock().await;
                        let session = slot
                            .as_mut()
                            .ok_or_else(|| MikoError::busy("the device is starting"))?;
                        session.instance.wake().await?;
                        session.instance.set_output_muted(muted).await?;
                    }
                    profile.output_muted = muted;
                    if !muted && profile.output_volume == Some(0) {
                        profile.output_volume = None;
                    }
                    write_profile(ctx, &profile, true)?;
                    ctx.daemon.emit("device.changed", json!({"device": device}));
                }
                Ok(json!({"device": device, "muted": profile.output_muted}))
            }
            "audio.volume.get" | "audio.volume.set" => {
                let (device, requested) = if method == "audio.volume.set" {
                    let request: OutputVolumeSet = parse_params(params)?;
                    if request.volume > 100 {
                        return Err(MikoError::usage("volume must be between 0 and 100"));
                    }
                    (request.device, Some(request.volume))
                } else {
                    (parse_params::<DeviceParams>(params)?.device, None)
                };
                let device = name(&device)?;
                let starting = self.starting.lock().await;
                if starting.contains(&device) && requested.is_some() {
                    return Err(MikoError::busy("the device is starting"));
                }
                let _profiles = self.profiles.lock().await;
                let mut profile = read_profile(&profiles(ctx), &device)?;
                // Never hold the device registry while waiting for a session.
                // stop_boot removes the entry after shutting down that session.
                let vm = self.running.lock().await.get(&device).cloned();
                if let Some(requested) = requested {
                    let mut actual = requested;
                    if let Some(vm) = vm {
                        let mut slot = vm.session.lock().await;
                        let session = slot
                            .as_mut()
                            .ok_or_else(|| MikoError::busy("the device is starting"))?;
                        session.instance.wake().await?;
                        if requested == 0 {
                            session.instance.set_output_muted(true).await?;
                            let _ = session.instance.set_output_volume(0).await;
                        } else {
                            actual = session.instance.set_output_volume(requested).await?;
                            if profile.output_muted {
                                session.instance.set_output_muted(false).await?;
                            }
                        }
                    }
                    profile.output_muted = requested == 0;
                    profile.output_volume = Some(actual);
                    write_profile(ctx, &profile, true)?;
                    ctx.daemon.emit("device.changed", json!({"device": device}));
                    return Ok(json!({
                        "device": device,
                        "volume": actual,
                        "muted": profile.output_muted,
                    }));
                }
                drop(_profiles);
                drop(starting);
                let saved = profile.output_volume.unwrap_or(100);
                let volume = if profile.output_muted {
                    0
                } else if let Some(vm) = vm {
                    let slot = vm.session.lock().await;
                    if let Some(session) = slot.as_ref()
                        && !session.instance.paused().await
                    {
                        let adb = session.instance.adb()?;
                        drop(slot);
                        miko_backend::avo::output_volume(&adb)
                            .await
                            .unwrap_or(saved)
                    } else {
                        saved
                    }
                } else {
                    saved
                };
                Ok(json!({
                    "device": device,
                    "volume": volume,
                    "muted": profile.output_muted,
                }))
            }
            "microphone.get" | "microphone.set" => {
                let (device, enabled) = if method == "microphone.set" {
                    let request: MicrophoneSet = parse_params(params)?;
                    (request.device, Some(request.enabled))
                } else {
                    (parse_params::<DeviceParams>(params)?.device, None)
                };
                let vm = self
                    .running
                    .lock()
                    .await
                    .get(&name(&device)?)
                    .cloned()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                let audio = vm.audio.lock().await;
                if enabled == Some(true) && audio.is_some() {
                    return Err(MikoError::busy(
                        "stop microphone file playback before enabling the Mac microphone",
                    ));
                }
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                if let Some(enabled) = enabled {
                    session.instance.set_microphone(enabled).await?;
                    session.microphone_enabled = enabled;
                }
                Ok(json!({"enabled": session.microphone_enabled}))
            }
            "system.activity" => {
                let request: DeviceParams = parse_params(params)?;
                let vm = self
                    .running
                    .lock()
                    .await
                    .get(&name(&request.device)?)
                    .cloned()
                    .ok_or_else(|| MikoError::not_found("the Avo device is stopped"))?;
                let slot = vm.session.lock().await;
                let instance = &slot
                    .as_ref()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                    .instance;
                if instance.paused().await {
                    return Ok(json!({"paused": true, "processes": []}));
                }
                let adb = instance.adb()?;
                drop(slot);
                let output = adb.shell("ps -A -o PID,UID,RSS,TIME+,NAME; echo MIKO_MEMORY; grep -E '^(MemTotal|MemAvailable):' /proc/meminfo").await?;
                let (processes, memory) = output.split_once("MIKO_MEMORY").unwrap_or((&output, ""));
                let rows: Vec<_> = processes.lines().skip(1).filter_map(|line| {
                    let mut fields = line.split_whitespace();
                    let pid = fields.next()?.parse::<u32>().ok()?;
                    let uid = fields.next()?.parse::<u32>().ok()?;
                    let memory_kib = fields.next()?.parse::<u64>().ok()?;
                    let time = fields.next()?;
                    let process = fields.next()?;
                    if uid < 10000 || process.starts_with('[') { return None; }
                    let (minutes, seconds) = time.rsplit_once(':')?;
                    let seconds = seconds.parse::<f64>().ok()?;
                    let elapsed = minutes.split(':').try_fold(0f64, |sum, part| part.parse::<f64>().ok().map(|n| sum * 60.0 + n))? * 60.0 + seconds;
                    Some(json!({"pid": pid, "uid": uid, "memory_kib": memory_kib, "cpu_seconds": elapsed, "name": process}))
                }).collect();
                let value = |key: &str| {
                    memory.lines().find_map(|line| {
                        let mut fields = line.split_whitespace();
                        (fields.next()? == key)
                            .then(|| fields.next()?.parse::<u64>().ok())
                            .flatten()
                    })
                };
                Ok(
                    json!({"paused": false, "processes": rows, "memory_total_kib": value("MemTotal:"), "memory_available_kib": value("MemAvailable:")}),
                )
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
                let starting = self.starting.lock().await.clone();
                let running = self.running.lock().await.clone();
                let mut paused = BTreeSet::new();
                let mut disk_full = BTreeSet::new();
                for (device, vm) in &running {
                    if let Some(session) = vm.session.lock().await.as_ref() {
                        if session.instance.paused().await {
                            paused.insert(device.clone());
                        }
                        if session.instance.disk_full() {
                            disk_full.insert(device.clone());
                        }
                    }
                }
                let result: Vec<_> = registered_profiles(ctx)?
                    .into_iter()
                    .map(|profile| {
                        json!({
                            "device": profile.device,
                            "display_name": profile.display_name,
                            "image_dir": profile.image_dir,
                            "api": avo_images::api(&profile.image_dir),
                            "hardware": profile.hardware,
                            "root_enabled": profile.root_enabled,
                            "root_mode": if profile.root_enabled { "magisk" } else if profile.shell_root { "adb" } else { "none" },
                            "running": running.contains_key(&profile.device),
                            "starting": starting.contains(&profile.device) && !running.contains_key(&profile.device),
                            "boot_id": running.get(&profile.device).map(|vm| vm.boot_id),
                            "paused": paused.contains(&profile.device),
                            "disk_full": disk_full.contains(&profile.device),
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
            "widget.list" | "widget.open" => {
                let (device, widget) = if method == "widget.open" {
                    let widget: OpenWidget = parse_params(params)?;
                    (widget.device.clone(), Some(widget))
                } else {
                    (parse_params::<DeviceParams>(params)?.device, None)
                };
                let vm = self.named_running(&device).await?;
                let mut slot = vm.session.lock().await;
                let instance = &mut slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                    .instance;
                if let Some(widget) = widget {
                    let (display, slot) = instance
                        .open_widget(&widget.provider, widget.width, widget.height, widget.slot)
                        .await?;
                    Ok(json!({"display": display, "slot": slot}))
                } else {
                    Ok(instance.widget_providers().await?)
                }
            }
            "widget.close" => {
                let params: CloseWidget = parse_params(params)?;
                let vm = self.by_boot(params.target.boot_id).await?;
                let mut slot = vm.session.lock().await;
                let instance = &mut slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                    .instance;
                if instance.app_window_package(params.target.scanout, params.target.window_id)?
                    != format!("widget:{}", params.slot)
                {
                    return Err(MikoError::not_found(
                        "the widget does not belong to this display",
                    ));
                }
                instance
                    .close_app_window(params.target.scanout, params.target.window_id)
                    .await?;
                if params.remove.unwrap_or(true) {
                    instance.delete_widget(params.slot).await?;
                }
                Ok(json!({}))
            }
            "avo.app_window_open" => {
                let params: OpenAppWindow = parse_params(params)?;
                let vm = self.named_running(&params.device).await?;
                let mut slot = vm.session.lock().await;
                let instance = &mut slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                    .instance;
                Ok(json!(instance.open_app_window(&params.package).await?))
            }
            "avo.app_window_info" | "avo.app_window_close" | "avo.app_window_rotate" => {
                let target: AppWindowTarget = parse_params(params)?;
                let vm = self.by_boot(target.boot_id).await?;
                if method == "avo.app_window_info" {
                    let mut slot = vm.session.lock().await;
                    let instance = &slot
                        .as_ref()
                        .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                        .instance;
                    let (scanout, id) = (target.scanout, target.window_id);
                    let Some((adb, android)) = instance.app_rotation_source(scanout, id).await?
                    else {
                        return Ok(json!(instance.app_window_info(scanout, id)?));
                    };
                    drop(slot);
                    let rotation = adb.viewport_rotation(android).await;
                    slot = vm.session.lock().await;
                    let instance = &mut slot
                        .as_mut()
                        .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                        .instance;
                    instance.update_app_rotation(scanout, id, android, rotation);
                    return Ok(json!(instance.app_window_info(scanout, id)?));
                }
                let sync = self.sync.lock().await;
                let mut slot = vm.session.lock().await;
                let instance = &mut slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                    .instance;
                let package = instance.app_window_package(target.scanout, target.window_id)?;
                if method == "avo.app_window_rotate" {
                    let updated = instance
                        .rotate_app_window(target.scanout, target.window_id)
                        .await?;
                    drop(slot);
                    self.sync_follower_app_window_size(
                        sync.as_ref(),
                        target.boot_id,
                        &package,
                        updated.width,
                        updated.height,
                    )
                    .await;
                    return Ok(json!(updated));
                }
                instance
                    .close_app_window(target.scanout, target.window_id)
                    .await?;
                drop(slot);
                if let Some(active) = sync
                    .as_ref()
                    .filter(|active| active.leader == target.boot_id)
                {
                    self.release_follower_app(&active.followers, &package).await;
                }
                Ok(json!({}))
            }
            "avo.app_window_resize" => {
                let params: AppWindowResize = parse_params(params)?;
                let target = params.target;
                let vm = self.by_boot(target.boot_id).await?;
                let sync = self.sync.lock().await;
                let mut slot = vm.session.lock().await;
                let instance = &mut slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                    .instance;
                let package = instance.app_window_package(target.scanout, target.window_id)?;
                let updated = instance
                    .resize_app_window(
                        target.scanout,
                        target.window_id,
                        params.width,
                        params.height,
                    )
                    .await?;
                drop(slot);
                self.sync_follower_app_window_size(
                    sync.as_ref(),
                    target.boot_id,
                    &package,
                    updated.width,
                    updated.height,
                )
                .await;
                Ok(json!(updated))
            }
            "avo.app_window_input" => {
                let params: AppWindowInput = parse_params(params)?;
                let target = params.target;
                let vm = self.by_boot(target.boot_id).await?;
                let mut sync = self.sync.lock().await;
                if sync.as_ref().is_some_and(|active| {
                    active.options.lock_followers
                        && active.followers.contains(&target.boot_id)
                        && !active.paused.contains(&target.boot_id)
                }) {
                    return Err(MikoError::busy("Avo synchronization locks follower input"));
                }
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                if session.playback.is_some() {
                    return Err(MikoError::busy("operation recording playback owns input"));
                }
                let instance = &mut session.instance;
                let owner = ctx
                    .connection
                    .ok_or_else(|| MikoError::usage("app input requires a connection"))?;
                if instance.app_window_input_busy(target.scanout, target.window_id, owner)? {
                    return Err(MikoError::busy("another source owns the app window input"));
                }
                let mut touch_points = None;
                if let Some(key) = params.key {
                    if let Some(down) = params.key_down {
                        let conn = ctx
                            .connection
                            .filter(|id| ctx.daemon.connection_alive(*id))
                            .ok_or_else(|| MikoError::not_found("input client disconnected"))?;
                        instance
                            .key_app_window_event(
                                target.scanout,
                                target.window_id,
                                conn,
                                key,
                                down,
                                params.key_meta.unwrap_or(0),
                            )
                            .await?;
                    } else {
                        instance
                            .key_app_window(target.scanout, target.window_id, key)
                            .await?;
                    }
                } else if let Some(text) = &params.paste {
                    instance
                        .paste_app_window(target.scanout, target.window_id, text)
                        .await?;
                } else if let Some(text) = &params.text {
                    instance
                        .text_app_window(target.scanout, target.window_id, text)
                        .await?;
                } else {
                    let conn = ctx
                        .connection
                        .filter(|id| ctx.daemon.connection_alive(*id))
                        .ok_or_else(|| MikoError::not_found("input client disconnected"))?;
                    let points: Vec<_> = if let Some(points) = params.points {
                        if points.len() > 10 {
                            return Err(MikoError::usage("Avo supports up to ten active touches"));
                        }
                        points
                            .into_iter()
                            .map(|point| (point.id, point.x.min(32767), point.y.min(32767)))
                            .collect()
                    } else {
                        params
                            .position
                            .map(|[x, y]| vec![(1, x, y)])
                            .unwrap_or_default()
                    };
                    instance
                        .touch_app_window_points(target.scanout, target.window_id, conn, &points)
                        .await?;
                    touch_points = Some(points);
                }
                let mut event_count = None;
                if let Some(recording) = session.recording.as_mut().filter(|recording| {
                    Some(recording.owner) == ctx.connection
                        && !recording.recorder.is_paused()
                        && recording.app_window.is_some_and(|app| {
                            app.window_id == target.window_id && app.scanout == target.scanout
                        })
                }) {
                    if let Some(points) = &touch_points {
                        let next: BTreeMap<_, _> =
                            points.iter().map(|&(id, x, y)| (id, (x, y))).collect();
                        let previous = std::mem::take(&mut recording.app_points);
                        for (&id, &(x, y)) in &previous {
                            if !next.contains_key(&id) {
                                recording.record(&InputEvent::Touch {
                                    id,
                                    x,
                                    y,
                                    down: false,
                                });
                            }
                        }
                        for (&id, &(x, y)) in &next {
                            if previous.get(&id) != Some(&(x, y)) {
                                recording.record(&InputEvent::Touch {
                                    id,
                                    x,
                                    y,
                                    down: true,
                                });
                            }
                        }
                        recording.app_points = next;
                    } else if let Some(text) = &params.paste {
                        recording.record(&InputEvent::EditingShortcut {
                            key: EditingShortcut::V,
                            text: Some(text.clone()),
                        });
                    } else if let Some(text) = &params.text {
                        recording.record(&InputEvent::Text { text: text.clone() });
                    } else if let (Some(key), Some(down)) = (&params.key_name, params.key_down) {
                        recording.record(&InputEvent::NamedKey {
                            key: key.clone(),
                            down,
                        });
                    } else if let Some(key) = params.key {
                        let name = match key {
                            3 => Some("Home"),
                            4 => Some("Back"),
                            24 => Some("Volume_Up"),
                            25 => Some("Volume_Down"),
                            26 => Some("Power"),
                            187 => Some("AppSwitch"),
                            _ => None,
                        };
                        if let Some(name) = name {
                            for down in [true, false] {
                                recording.record(&InputEvent::NamedKey {
                                    key: name.into(),
                                    down,
                                });
                            }
                        }
                    }
                    event_count = Some(recording.recorder.event_count());
                }
                if let Some(active) = sync
                    .as_mut()
                    .filter(|active| active.leader == target.boot_id)
                {
                    let enabled = match params.key {
                        Some(3 | 4 | 24 | 25 | 26 | 187) => active.options.sync_tool_keys,
                        Some(_) => active.options.sync_keyboard,
                        None => touch_points.is_some() || active.options.sync_text,
                    };
                    if !enabled {
                        return Ok(json!({"event_count": event_count}));
                    }
                    let package = instance.app_window_package(target.scanout, target.window_id)?;
                    let geometry =
                        instance.app_window_geometry(target.scanout, target.window_id)?;
                    drop(slot);
                    active.options.delay().await;
                    let mut forwarded = false;
                    for &boot in active.followers.difference(&active.paused) {
                        let result: MikoResult<bool> = async {
                            let follower = self.by_boot(boot).await?;
                            let mut slot = follower.session.lock().await;
                            let session = slot.as_mut().ok_or_else(|| {
                                MikoError::not_found("a synchronization follower stopped")
                            })?;
                            let (scanout, id) = ensure_follower_app_window(
                                &mut session.instance,
                                &package,
                                (geometry.0, geometry.1),
                            )
                            .await?;
                            if session.instance.app_window_input_busy(scanout, id, 0)? {
                                return Ok(false);
                            }
                            if let Some(points) = &touch_points {
                                let target_geometry =
                                    session.instance.app_window_geometry(scanout, id)?;
                                let mapped: Vec<_> = points
                                    .iter()
                                    .map(|&(id, x, y)| {
                                        let (x, y) = active.options.adapt_point(
                                            x,
                                            y,
                                            geometry,
                                            target_geometry,
                                        );
                                        (id, x, y)
                                    })
                                    .collect();
                                session
                                    .instance
                                    .touch_app_window_points(scanout, id, 0, &mapped)
                                    .await?;
                            } else if let Some(key) = params.key {
                                if let Some(down) = params.key_down {
                                    session
                                        .instance
                                        .key_app_window_event(
                                            scanout,
                                            id,
                                            0,
                                            key,
                                            down,
                                            params.key_meta.unwrap_or(0),
                                        )
                                        .await?;
                                } else {
                                    session.instance.key_app_window(scanout, id, key).await?;
                                }
                            } else if let Some(text) = &params.paste {
                                session.instance.paste_app_window(scanout, id, text).await?;
                            } else if let Some(text) = &params.text {
                                session.instance.text_app_window(scanout, id, text).await?;
                            }
                            Ok(true)
                        }
                        .await;
                        let delivered = matches!(result, Ok(true));
                        forwarded |= delivered;
                        active
                            .stats
                            .entry(boot)
                            .or_default()
                            .record(delivered, result.as_ref().err());
                        if let Err(error) = result {
                            if let Some(session) = vm.session.lock().await.as_mut() {
                                session
                                    .instance
                                    .release_app_window_input(
                                        target.scanout,
                                        target.window_id,
                                        owner,
                                    )
                                    .await;
                            }
                            self.release_follower_app(&active.followers, &package).await;
                            return Err(error);
                        }
                    }
                    if forwarded {
                        active.forwarded += 1;
                    }
                }
                Ok(json!({"event_count": event_count}))
            }
            "device.start" | "avo.start" | "device.restart" => {
                let params: Start = parse_params(params)?;
                let name = name(params.device.as_deref().unwrap_or("avo"))?;
                let _launch = self.launches.read().await;
                let mut starting = self.starting.lock().await;
                if starting.contains(&name) {
                    return Err(MikoError::busy(format!("{name} is already starting")));
                }
                ctx.cancel.check()?;
                self.reap().await;
                let previous = self.running.lock().await.get(&name).map(|vm| vm.boot_id);
                if method == "device.restart" && previous.is_none() {
                    return Err(MikoError::not_found(format!("{name} is stopped")));
                }
                if method != "device.restart" && previous.is_some() {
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
                                host_web_links: None,
                                root_enabled: false,
                                shell_root: false,
                            },
                        )?
                    }
                    Err(error) => return Err(error),
                };
                let percent = memory_budget_percent(&ctx.daemon.paths().data);
                if percent != 0 {
                    let total = miko_sdk::host::memory()?.total_mb;
                    let budget = total * u64::from(percent) / 100;
                    let mut used = 0_u64;
                    let mut reserved = starting.clone();
                    reserved.extend(self.running.lock().await.keys().cloned());
                    reserved.remove(&name);
                    for device in &reserved {
                        used +=
                            u64::from(read_profile(&profiles(ctx), device)?.hardware.memory_mib);
                    }
                    let needed = u64::from(profile.hardware.memory_mib);
                    if used + needed > budget {
                        return Err(MikoError::resource_exhausted(format!(
                            "device memory budget exceeded: need {needed} MiB, using {used} MiB, limit {budget} MiB"
                        )).with_data(json!({"needed_mb": needed, "used_mb": used, "budget_mb": budget})));
                    }
                }
                starting.insert(name.clone());
                drop(starting);
                ctx.daemon.emit("device.changed", json!({"device": name}));
                if let Some(boot) = previous {
                    ctx.report(None, "Stopping before the cold boot");
                    self.stop_boot(boot).await;
                    ctx.daemon.emit("device.changed", json!({"device": name}));
                }
                let result = match ctx.cancel.check() {
                    Ok(()) => self.boot_device(ctx, &name, profile).await,
                    Err(error) => Err(error),
                };
                self.starting.lock().await.remove(&name);
                ctx.daemon.emit("device.changed", json!({"device": name}));
                result
            }
            "avo.status" => {
                let params: Status = parse_params(params)?;
                let device = params
                    .device
                    .as_deref()
                    .unwrap_or("Avo")
                    .to_ascii_lowercase();
                let vm = self.running.lock().await.get(&device).cloned();
                let Some(vm) = vm else {
                    return Ok(Value::Null);
                };
                self.reap_vm(&vm).await;
                Self::info(&device, vm, params.hold_active).await
            }
            "avo.previews" => {
                let params: PreviewRequest = parse_params(params)?;
                let running = self.running.lock().await.clone();
                let mut result = BTreeMap::new();
                for (device, vm) in running {
                    let Ok(slot) = vm.session.try_lock() else {
                        continue;
                    };
                    let Some(session) = slot.as_ref() else {
                        continue;
                    };
                    let instance = &session.instance;
                    if let Some(package) = &params.package {
                        if let Some((scanout, id)) = instance.app_window_for_package(package)
                            && let Ok(display) = instance.app_window_info(scanout, id)
                        {
                            result.insert(device, json!(display));
                        }
                    } else if let Some(frame) = instance.info()?.frame {
                        result.insert(device, json!({
                            "boot_id": vm.boot_id, "frame": frame, "rotation": instance.rotation()
                        }));
                    }
                }
                Ok(json!(result))
            }
            "avo.list" => {
                let _: NoParams = parse_params(params)?;
                self.reap().await;
                let running = self.running.lock().await.clone();
                let mut result = Vec::new();
                for (name, vm) in running {
                    let info = Self::info(&name, vm, false).await?;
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
                Self::write_clipboard(&vm, &params.text, false).await?;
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
                    copies.spawn(async move {
                        Self::write_clipboard(&vm, &text, params.initialize).await
                    });
                }
                let mut updated = 0;
                while let Some(result) = copies.join_next().await {
                    if matches!(result, Ok(Ok(true))) {
                        updated += 1;
                    }
                }
                Ok(json!({"updated": updated}))
            }
            "image.offer" => {
                let _: NoParams = parse_params(params)?;
                serde_json::to_value(image_download::offer().await?)
                    .map_err(|e| MikoError::unexpected(e.to_string()))
            }
            "image.offers" => {
                let _: NoParams = parse_params(params)?;
                serde_json::to_value(image_download::offers().await?)
                    .map_err(|e| MikoError::unexpected(e.to_string()))
            }
            "image.install" => {
                let request: image_download::Install = parse_params(params)?;
                let _guard = self.image_downloads.read().await;
                let root = avo_images::managed_root(ctx)
                    .ok_or_else(|| MikoError::sdk("image directory unavailable"))?;
                image_download::install(ctx, &request.build, root).await
            }
            "image.list" => {
                let _: NoParams = parse_params(params)?;
                image_download::ensure_bundled(ctx).await?;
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
            "image.inventory" => {
                let _: NoParams = parse_params(params)?;
                image_download::ensure_bundled(ctx).await?;
                let _gate = self.profiles.lock().await;
                let profiles = registered_profiles(ctx)?;
                let images = avo_images::list(ctx, profiles.iter().map(|p| p.image_dir.clone()))?;
                let mut rows = Vec::new();
                if let Value::Array(images) = images {
                    for mut image in images {
                        let Some(path) =
                            image.get("path").and_then(Value::as_str).map(PathBuf::from)
                        else {
                            continue;
                        };
                        let used_by: Vec<_> = profiles.iter().filter(|p| p.image_dir.canonicalize().ok().as_deref() == Some(path.as_path()))
                            .map(|p| json!({"id":p.device,"name":p.display_name.as_deref().unwrap_or(&p.device)})).collect();
                        image["managed"] = json!(avo_images::is_managed(ctx, &path));
                        image["used_by"] = json!(used_by);
                        rows.push(image);
                    }
                }
                Ok(json!(rows))
            }
            "image.remove" => {
                let params: RemoveImage = parse_params(params)?;
                let _gate = self.profiles.lock().await;
                if params.source != "managed" || params.image != params.root {
                    return Err(MikoError::usage("only a managed miko image can be removed"));
                }
                let metadata = std::fs::symlink_metadata(&params.image)
                    .map_err(|e| MikoError::usage(e.to_string()))?;
                if !metadata.is_dir() || metadata.file_type().is_symlink() {
                    return Err(MikoError::usage("image must be a managed directory"));
                }
                let image = params
                    .image
                    .canonicalize()
                    .map_err(|e| MikoError::usage(e.to_string()))?;
                if !avo_images::is_managed(ctx, &image) {
                    return Err(MikoError::usage("only a managed miko image can be removed"));
                }
                miko_sdk::cuttlefish::validate_image(&image)?;
                if registered_profiles(ctx)?
                    .iter()
                    .any(|p| p.image_dir.canonicalize().ok().as_deref() == Some(image.as_path()))
                {
                    return Err(MikoError::busy("a device still uses this image"));
                }
                tokio::task::spawn_blocking(move || std::fs::remove_dir_all(image))
                    .await
                    .map_err(|e| MikoError::unexpected(e.to_string()))?
                    .map_err(|e| MikoError::sdk(format!("removing image: {e}")))?;
                Ok(json!({}))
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
                if let Some(target) = params.app_window {
                    if target.boot_id != params.boot_id {
                        return Err(MikoError::usage("app window belongs to a different boot"));
                    }
                    session
                        .instance
                        .app_window_package(target.scanout, target.window_id)?;
                }
                session.recording = Some(Recording {
                    owner,
                    rotation: session.instance.rotation(),
                    display: DisplayInfo {
                        width: params.width,
                        height: params.height,
                    },
                    recorder: Recorder::new(Instant::now()),
                    app_window: params.app_window,
                    app_points: BTreeMap::new(),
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
                if let Some(target) = recording.app_window {
                    let sync = self.sync.lock().await;
                    let mut slot = vm.session.lock().await;
                    if let Some(session) = slot.as_mut() {
                        let instance = &mut session.instance;
                        instance
                            .release_app_window_input(
                                target.scanout,
                                target.window_id,
                                recording.owner,
                            )
                            .await;
                        if let Some(active) = sync
                            .as_ref()
                            .filter(|active| active.leader == params.boot_id)
                            && let Ok(package) =
                                instance.app_window_package(target.scanout, target.window_id)
                        {
                            drop(slot);
                            self.release_follower_app(&active.followers, &package).await;
                        }
                    }
                } else {
                    let _ = self
                        .submit(
                            params.boot_id,
                            InputOwner::Client(recording.owner),
                            InputEvent::Release,
                        )
                        .await;
                }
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
            "media.record" => {
                let params: recording::Params = parse_params(params)?;
                let vm = self.named_running(&params.device).await?;
                let (frame, rotation) = {
                    let slot = vm.session.lock().await;
                    let instance = &slot
                        .as_ref()
                        .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
                        .instance;
                    let frame = instance
                        .info()?
                        .frame
                        .ok_or_else(|| MikoError::busy("the Android display is not ready"))?;
                    (frame, instance.rotation())
                };
                recording::capture(ctx, &frame.shm_name, rotation, params).await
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
            "avo.foreground" => {
                let params: Boot = parse_params(params)?;
                let adb = self.reconnect(params.boot_id).await?;
                let state = adb.shell("dumpsys activity activities && printf '\\n--- home ---\\n' && cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME").await?;
                let (activities, home) =
                    state.split_once("\n--- home ---\n").unwrap_or((&state, ""));
                let package = resumed_package(activities);
                let home = home.split_whitespace().find_map(activity_package);
                Ok(
                    json!({"package": package, "is_launcher": home.zip(package).map(|(home, package)| home == package)}),
                )
            }
            "avo.ui_dump" => {
                let params: Boot = parse_params(params)?;
                Ok(json!(self.ui_dump(params.boot_id).await?))
            }
            method if method.starts_with("sync.") || method == "avo.sync" => {
                let value = if method == "avo.sync" {
                    self.set_sync(parse_params(params)?).await?
                } else {
                    self.sync_command(method, params).await?
                };
                if method != "sync.status" {
                    ctx.daemon.emit("device.sync.changed", json!({}));
                }
                Ok(value)
            }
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

impl AvoProvider {
    async fn sync_follower_app_window_size(
        &self,
        sync: Option<&SyncSession>,
        leader: Uuid,
        package: &str,
        width: u32,
        height: u32,
    ) {
        let Some(active) = sync.filter(|active| active.leader == leader) else {
            return;
        };
        for &boot in active.followers.difference(&active.paused) {
            if let Ok(follower) = self.by_boot(boot).await
                && let Some(session) = follower.session.lock().await.as_mut()
                && let Some((scanout, id)) = session.instance.app_window_for_package(package)
            {
                let _ = session
                    .instance
                    .resize_app_window(scanout, id, width, height)
                    .await;
            }
        }
    }
}

async fn ensure_follower_app_window(
    instance: &mut Instance,
    package: &str,
    leader_size: (u32, u32),
) -> MikoResult<(u8, Uuid)> {
    if let Some(found) = instance.app_window_for_package(package) {
        return Ok(found);
    }
    let opened = instance.open_app_window(package).await?;
    if (opened.width, opened.height) != leader_size {
        let _ = instance
            .resize_app_window(
                opened.scanout,
                opened.window_id,
                leader_size.0,
                leader_size.1,
            )
            .await;
    }
    Ok((opened.scanout, opened.window_id))
}
