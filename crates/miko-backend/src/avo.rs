//! Process and host socket integration with an unmodified avo-vmm.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use miko_adb::{
    Adb,
    avo::{AdbForwarder, PauseGate},
    shell_quote,
};
use miko_core::{AudioTap, Cancel, MikoError, MikoResult};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::process::{Child, Command};
use tokio::sync::watch;
use tokio::task::JoinHandle;
use tokio::time::{Instant, sleep, timeout};
use uuid::Uuid;

use crate::frames::FrameRing;
use crate::guest::{Guest, GuestClient, GuestEvent};

mod app_window;
mod camera_16;
mod gamepad;
mod guest_hal;
mod magisk;
mod network;
mod phone;
mod sensors;
mod shared;
mod uinput;
pub use app_window::AppWindow;
pub use network::{apply_shaping, shaping_interfaces};
pub use shared::{SHARED_ANDROID_PATH, SharedMount};

#[derive(Clone, Copy, Debug, Serialize)]
pub struct Location {
    pub latitude: f64,
    pub longitude: f64,
    pub altitude: f64,
    pub accuracy: f64,
    pub speed: f64,
    pub bearing: f64,
}

type Control = BufReader<UnixStream>;
const RPC_TIMEOUT: Duration = Duration::from_secs(12);
// A fresh userdata image expands Android's APEX packages before boot completes.
const START_TIMEOUT: Duration = Duration::from_secs(240);
// First boot may spend several minutes unpacking Android system modules.
const ANDROID_BOOT_TIMEOUT: Duration = Duration::from_secs(600);
const EARLY_SCREENSHOT: Duration = Duration::from_secs(20);

pub fn root_command(script: &str) -> String {
    let script = shell_quote(script);
    format!("if command -v magisk >/dev/null; then su -M -c {script}; else su 0 sh -c {script}; fi")
}

struct FrameSource {
    layout: FrameLayout,
    ring: Result<Arc<FrameRing>, String>,
}

#[derive(Default)]
struct Frames {
    source: Option<FrameSource>,
    app_windows: BTreeMap<u8, FrameLayout>,
    published: bool,
    audio: Option<AudioTap>,
    playback: bool,
    capture: bool,
    cameras: std::collections::BTreeSet<u8>,
    disk_full: bool,
    bluetooth_controller: bool,
    bluetooth_hci_port: Option<u16>,
}

pub struct DisplayChange {
    frames: watch::Receiver<Frames>,
    adb: Adb,
    width: u32,
    height: u32,
}

impl DisplayChange {
    /// Stock Cuttlefish's composer can ignore a new mode on an attached display.
    pub async fn apply(mut self) -> MikoResult<bool> {
        let native = match timeout(
            Duration::from_secs(2),
            self.frames.wait_for(|state| {
                state
                    .source
                    .as_ref()
                    .and_then(|frame| frame.ring.as_ref().ok())
                    .is_some_and(|ring| ring.size() == (self.width, self.height))
            }),
        )
        .await
        {
            Ok(Ok(_)) => true,
            Ok(Err(_)) => return Err(MikoError::not_found("the Avo boot has stopped")),
            Err(_) => false,
        };
        let command = if native {
            "wm size reset".into()
        } else {
            format!("wm size {}x{}", self.width, self.height)
        };
        self.adb.shell(&command).await?;
        Ok(native)
    }
}

pub enum ScreenshotSource {
    Frame { ring: Arc<FrameRing>, rotation: u32 },
    Starting(Adb),
}

impl ScreenshotSource {
    pub async fn png(self) -> MikoResult<Vec<u8>> {
        match self {
            Self::Frame { ring, rotation } => {
                tokio::task::spawn_blocking(move || ring.png(rotation))
                    .await
                    .map_err(|e| MikoError::unexpected(format!("capturing Avo frame: {e}")))?
                    .map_err(boot_io)
            }
            Self::Starting(adb) => {
                adb.reconnect_device().await?;
                adb.screenshot_png().await
            }
        }
    }
}

#[derive(Debug)]
pub struct LaunchSpec {
    pub runtime_app: PathBuf,
    pub image_dir: PathBuf,
    pub device_dir: PathBuf,
    pub adb_path: PathBuf,
    pub cache_dir: PathBuf,
    pub root_enabled: bool,
    pub shell_root: bool,
    pub cpus: u8,
    pub memory_mib: u32,
    pub display: (u32, u32),
    pub density: u32,
    pub audio_enabled: bool,
    pub output_muted: bool,
    pub properties: &'static str,
    pub cameras: Option<[Option<CameraFile>; 2]>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CameraFile {
    Image(PathBuf),
    Video(PathBuf),
    Mac(String),
}

pub use miko_core::{ConnectInfo as ConnectionInfo, FrameLayout};

fn bluetooth_controller(spec: &LaunchSpec) -> Option<PathBuf> {
    let bundled = spec
        .runtime_app
        .join("Contents/Resources/bluetooth/rootcanal");
    let sdk = spec
        .adb_path
        .parent()
        .and_then(Path::parent)
        .map(Path::to_owned);
    std::iter::once(bundled)
        .chain(
            [
                sdk,
                std::env::var_os("ANDROID_HOME").map(PathBuf::from),
                std::env::var_os("ANDROID_SDK_ROOT").map(PathBuf::from),
                dirs::home_dir().map(|home| home.join("Library/Android/sdk")),
            ]
            .into_iter()
            .flatten()
            .map(|root| root.join("emulator/netsimd")),
        )
        .find(|path| {
            use std::os::unix::fs::PermissionsExt;
            path.metadata()
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
}

fn runtime_paths(bundle: &Path) -> (PathBuf, PathBuf) {
    let contents = bundle.join("Contents");
    let bundled = contents.join("Helpers/avo-vmm");
    let executable = if bundled.is_file() {
        bundled
    } else {
        contents.join("MacOS/avo-vmm")
    };
    (executable, contents.join("Resources/gfxstream"))
}

pub fn validate_runtime(bundle: &Path) -> MikoResult<PathBuf> {
    let (executable, renderer) = runtime_paths(bundle);
    if !executable.is_file() || !renderer.join("lib64/libgfxstream_backend.dylib").is_file() {
        return Err(MikoError::usage(
            "the runtime app must contain avo-vmm and gfxstream",
        ));
    }
    bundle.canonicalize().map_err(boot_io)
}

pub fn bundled_runtime() -> Option<PathBuf> {
    let app = miko_core::paths::current_app_bundle()?;
    validate_runtime(&app).ok()
}

pub fn find_runtime() -> Option<PathBuf> {
    bundled_runtime()
        .or_else(|| std::env::var_os("MIKO_AVO_RUNTIME_APP").map(PathBuf::from))
        .or_else(|| {
            let user = dirs::home_dir().map(|home| home.join("Applications/Avo.app"));
            user.into_iter()
                .chain([PathBuf::from("/Applications/Avo.app")])
                .find(|path| validate_runtime(path).is_ok())
        })
}

pub struct Instance {
    boot_id: Uuid,
    child: Child,
    control: Option<Control>,
    runtime: tempfile::TempDir,
    frames: Option<(watch::Receiver<Frames>, JoinHandle<()>)>,
    forwarder: Option<AdbForwarder>,
    adb: Adb,
    log: PathBuf,
    guest: Option<Guest>,
    sensors: Option<sensors::SensorReplay>,
    shared: Option<shared::SharedFolder>,
    gamepad: Option<gamepad::Gamepad>,
    camera_feed: Option<Child>,
    camera_provider: Option<JoinHandle<()>>,
    rotation: u32,
    display: (u32, u32),
    density: u32,
    ready_at: Instant,
    app_windows: BTreeMap<u8, app_window::Display>,
    activity: Arc<PauseGate>,
    clock_task: Option<JoinHandle<()>>,
}

impl Instance {
    pub async fn start(spec: LaunchSpec, cancel: &Cancel) -> MikoResult<Self> {
        let mut instance = if spec.root_enabled {
            magisk::start(&spec, cancel).await?
        } else {
            Self::boot(&spec, None, cancel).await?
        };
        let custom_cameras = spec
            .cameras
            .as_ref()
            .is_some_and(|cameras| cameras.iter().any(Option::is_some));
        let adb = instance.adb()?;
        let camera_16 = custom_cameras && adb.getprop("ro.vendor.build.fingerprint").await.is_ok_and(|v|
            v == "generic/aosp_cf_arm64_only_phone/vsoc_arm64_only:16/BP4A.251205.006/15581820:userdebug/test-keys");
        if camera_16 {
            if adb.shell("getenforce").await?.trim() != "Permissive" {
                instance.stop().await;
                return Err(MikoError::sdk(
                    "Android 16 custom cameras require the image's permissive SELinux mode",
                ));
            }
            if let Err(error) = camera_16::download(&spec.cache_dir).await {
                instance.stop().await;
                return Err(error);
            }
            if !camera_16::has_manifest(&adb).await? {
                let needs_reboot = match camera_16::remount(&adb).await {
                    Ok(restart) => restart,
                    Err(error) => {
                        instance.stop().await;
                        return Err(error);
                    }
                };
                if needs_reboot {
                    instance.stop().await;
                    instance = if spec.root_enabled {
                        magisk::start(&spec, cancel).await?
                    } else {
                        Self::boot(&spec, None, cancel).await?
                    };
                    let adb = instance.adb()?;
                    if camera_16::remount(&adb).await? {
                        instance.stop().await;
                        return Err(MikoError::sdk(
                            "Android 16 camera overlay still requires a reboot",
                        ));
                    }
                }
                if let Err(error) = camera_16::install_manifest(&instance.adb()?).await {
                    instance.stop().await;
                    return Err(error);
                }
                instance.stop().await;
                instance = if spec.root_enabled {
                    magisk::start(&spec, cancel).await?
                } else {
                    Self::boot(&spec, None, cancel).await?
                };
            }
        }
        if spec.shell_root {
            let adb = instance.adb()?;
            let result = async {
                let mut requested = false;
                let deadline = Instant::now() + Duration::from_secs(60);
                loop {
                    cancel.check()?;
                    if adb.reconnect_device().await.is_ok() {
                        if adb.shell("id -u").await.is_ok_and(|uid| uid.trim() == "0") {
                            break Ok(());
                        }
                        if !requested {
                            match adb.root().await {
                                Ok(()) => requested = true,
                                Err(error)
                                    if error.code == miko_core::ErrorCode::NotFound
                                        || error.code == miko_core::ErrorCode::Busy
                                        || error
                                            .message
                                            .contains("unable to connect for root: closed") => {}
                                Err(error) => break Err(error),
                            }
                        }
                    }
                    if Instant::now() >= deadline {
                        break Err(MikoError::root_failed("adb did not restart as root"));
                    }
                    sleep(Duration::from_millis(500)).await;
                }
            }
            .await;
            if let Err(error) = result {
                instance.stop().await;
                return Err(error);
            }
        }
        if camera_16 {
            match camera_16::start(&instance.adb()?, &spec.cache_dir).await {
                Ok(provider) => instance.camera_provider = Some(provider),
                Err(error) => {
                    instance.stop().await;
                    return Err(error);
                }
            }
        }
        // Without an HCI controller Cuttlefish retries a crashing Bluetooth stack.
        let has_controller = instance
            .frames
            .as_ref()
            .is_some_and(|(rx, _)| rx.borrow().bluetooth_controller);
        if !has_controller
            && let Err(error) = instance
                .adb()?
                .shell(&root_command("cmd bluetooth_manager disable"))
                .await
        {
            tracing::warn!(%error, "turning off Bluetooth without a controller");
        }
        guest_hal::prepare(&instance.adb()?, custom_cameras).await;
        if let Err(error) =
            crate::guest::configure_audio(&instance.adb()?, spec.audio_enabled).await
        {
            instance.stop().await;
            return Err(error);
        }
        cancel.check()?;
        if let Some(cameras) = spec.cameras
            && cameras.iter().any(Option::is_some)
        {
            match instance.start_cameras(cameras, camera_16).await {
                Ok(feed) => instance.camera_feed = Some(feed),
                Err(error) => {
                    instance.stop().await;
                    return Err(error);
                }
            }
        }
        instance.shared = Some(shared::SharedFolder::start(instance.adb()?));
        match gamepad::Gamepad::discover(&instance.adb()?).await {
            Ok(pad) => instance.gamepad = Some(pad),
            Err(error) => tracing::warn!(%error, "setting up Avo gamepad hotplug"),
        }
        if let Ok(rotation) = instance.read_rotation().await {
            instance.rotation = rotation;
        }
        instance.ready_at = Instant::now();
        Ok(instance)
    }

    async fn boot(
        spec: &LaunchSpec,
        init_boot: Option<&Path>,
        cancel: &Cancel,
    ) -> MikoResult<Self> {
        if !cfg!(all(target_os = "macos", target_arch = "aarch64")) {
            return Err(MikoError::usage(
                "Avo requires Apple Silicon and macOS 15 or later",
            ));
        }
        let (executable, renderer) = runtime_paths(&validate_runtime(&spec.runtime_app)?);
        let data = spec.device_dir.canonicalize().map_err(boot_io)?;
        let shared_dir = data.join("shared");
        std::fs::create_dir_all(&shared_dir).map_err(boot_io)?;
        let runtime = tempfile::Builder::new()
            .prefix("miko-avo-")
            .tempdir_in("/tmp")
            .map_err(boot_io)?;
        let log = data.join("vmm.log");
        let output = std::fs::File::create(&log).map_err(boot_io)?;
        let adb = Adb::new(&spec.adb_path).with_timeout(RPC_TIMEOUT);
        adb.run(&["start-server"]).await?;
        cancel.check()?;
        let mut command = Command::new(executable);
        command
            // A timed-out Metal command buffer can recover. Marking the whole Vulkan
            // device lost here makes gfxstream abort every guest process with the VM.
            .env("MVK_CONFIG_RESUME_LOST_DEVICE", "1")
            .env("AVO_GPU_CACHE_DIR", data.join("gpu-cache"))
            .env(
                "AVO_VMM_OUTPUT_MUTED",
                if spec.output_muted { "1" } else { "0" },
            )
            .arg("cuttlefish")
            .arg(&spec.image_dir)
            .arg("--instance")
            .arg(&data)
            .arg("--disks")
            .arg(data.join("disks"))
            .arg("--shared-dir")
            .arg(shared_dir)
            .arg("--runtime")
            .arg(runtime.path())
            .arg("--gfxstream-dir")
            .arg(renderer)
            .args(["--gpu", "gfxstream", "--no-microphone", "--exit-on-reboot"])
            .arg("--display")
            .arg(format!("{}x{}", spec.display.0, spec.display.1))
            .arg("--density")
            .arg(spec.density.to_string())
            .arg("--cpus")
            .arg(spec.cpus.to_string())
            .arg("--mem")
            .arg(spec.memory_mib.to_string());
        if let Some(controller) = bluetooth_controller(spec) {
            command.arg("--bluetooth").arg(controller);
        }
        if spec.output_muted {
            command.arg("--output-mute-capable");
        }
        if let Some(init_boot) = init_boot {
            command.arg("--init-boot").arg(init_boot);
        }
        // The player attaches after boot. Avoid rendering an invisible boot animation.
        let properties = runtime.path().join("device.properties");
        std::fs::write(
            &properties,
            format!("debug.sf.nobootanimation=1\n{}", spec.properties),
        )
        .map_err(boot_io)?;
        command.arg("--properties").arg(properties);
        if let Some([back, front]) = &spec.cameras {
            let cameras = match (back.is_some(), front.is_some()) {
                (true, true) => "back,front",
                (true, false) => "back",
                (false, true) => "front",
                (false, false) => "none",
            };
            command.args(["--cameras", cameras]);
        }
        let child = command
            .stdin(Stdio::null())
            .stdout(output.try_clone().map_err(boot_io)?)
            .stderr(output)
            .kill_on_drop(true)
            .spawn()
            .map_err(boot_io)?;
        let activity = Arc::new(PauseGate::new(runtime.path().join("control.sock")));
        let mut instance = Self {
            boot_id: Uuid::new_v4(),
            child,
            control: None,
            runtime,
            frames: None,
            forwarder: None,
            adb,
            log,
            guest: None,
            sensors: None,
            shared: None,
            gamepad: None,
            camera_feed: None,
            camera_provider: None,
            rotation: 0,
            display: spec.display,
            density: spec.density,
            ready_at: Instant::now(),
            app_windows: BTreeMap::new(),
            activity,
            clock_task: None,
        };
        if let Err(error) = instance.wait_until_ready(cancel).await {
            instance.stop().await;
            return Err(error);
        }
        Ok(instance)
    }

    async fn start_cameras(
        &self,
        cameras: [Option<CameraFile>; 2],
        camera_16: bool,
    ) -> MikoResult<Child> {
        let adb = self.adb()?;
        let (status, _) = adb
            .shell_status("test -f /apex/com.google.emulated.camera.provider.hal/lib64/camera.device-external-impl.so")
            .await?;
        if status != 0 && !camera_16 {
            return Err(MikoError::sdk(
                "this Cuttlefish image does not have the external V4L2 camera HAL",
            ));
        }
        for (index, camera) in cameras.iter().enumerate() {
            if camera.is_some() {
                let (status, _) = adb
                    .shell_status(&format!("test -c /dev/video{}", index + 1))
                    .await?;
                if status != 0 {
                    return Err(MikoError::sdk(
                        "the Android kernel did not expose the Avo virtio camera device",
                    ));
                }
            }
        }
        let binary = std::env::var_os("MIKO_CAMERA_FEED_BIN")
            .map(PathBuf::from)
            .or_else(|| {
                let exe = std::env::current_exe().ok()?;
                Some(exe.parent()?.parent()?.join("MacOS/Miko"))
            })
            .filter(|path| path.is_file())
            .ok_or_else(|| MikoError::sdk("custom cameras require the Miko macOS app"))?;
        let mut command = Command::new(binary);
        command
            .arg("--avo-camera-feed")
            .arg(self.runtime.path().join("control.sock"));
        for source in cameras {
            match source {
                Some(CameraFile::Image(path)) => {
                    command.arg("image").arg(path);
                }
                Some(CameraFile::Video(path)) => {
                    command.arg("video").arg(path);
                }
                Some(CameraFile::Mac(id)) => {
                    command.arg("mac").arg(id);
                }
                None => {
                    command.args(["none", ""]);
                }
            }
        }
        command
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(boot_io)
    }

    async fn wait_until_ready(&mut self, cancel: &Cancel) -> MikoResult<()> {
        let deadline = Instant::now() + START_TIMEOUT;
        let control_path = self.runtime.path().join("control.sock");
        let vsock = self.runtime.path().join("vsock.sock");
        let subscriber = loop {
            self.check_boot(deadline, cancel)?;
            if let Ok(socket) = UnixStream::connect(&control_path).await {
                break BufReader::new(socket);
            }
            sleep(Duration::from_millis(200)).await;
        };
        self.frames = Some(subscribe(subscriber).await?);
        // Platform-tools adb creates its host key under HOME/.android.
        let key_path = dirs::home_dir()
            .map(|home| home.join(".android/adbkey"))
            .filter(|key| key.is_file())
            .or_else(|| {
                std::env::var_os("ANDROID_USER_HOME").map(|dir| PathBuf::from(dir).join("adbkey"))
            })
            .ok_or_else(|| MikoError::sdk("cannot locate the host ADB key"))?;
        let key = self
            .adb
            .run(&["pubkey", &key_path.to_string_lossy()])
            .await?;
        let forwarder = AdbForwarder::start(vsock, &key.stdout, self.activity.clone())
            .await
            .map_err(|error| MikoError::sdk(format!("cannot start Avo ADB relay: {error}")))?;
        let serial = forwarder.address().to_string();
        self.forwarder = Some(forwarder);
        let guest = self.adb.device(&serial);
        let deadline = Instant::now() + ANDROID_BOOT_TIMEOUT;
        let mut check_data_space = Instant::now() + Duration::from_secs(30);
        loop {
            self.check_boot(deadline, cancel)?;
            let boot_completed = guest.getprop("sys.boot_completed").await;
            if boot_completed
                .as_deref()
                .is_ok_and(|value| value.trim() == "1")
            {
                let mut resumed = self.activity.subscribe_resume();
                let adb = guest.clone();
                self.clock_task = Some(tokio::spawn(async move {
                    while resumed.changed().await.is_ok() {
                        let pause = *resumed.borrow_and_update();
                        if pause < Duration::from_secs(1) {
                            continue;
                        }
                        let Ok(auto) = adb.shell("settings get global auto_time").await else {
                            continue;
                        };
                        let target = if auto.trim() != "0" {
                            let Ok(time) =
                                std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
                            else {
                                continue;
                            };
                            time.as_millis().min(i64::MAX as u128) as i64
                        } else {
                            let Ok(now) = adb.shell("date +%s%3N").await else {
                                continue;
                            };
                            let Ok(now) = now.trim().parse::<i64>() else {
                                continue;
                            };
                            now.saturating_add(pause.as_millis().min(i64::MAX as u128) as i64)
                        };
                        if let Err(error) = adb
                            .shell(&root_command(&format!("cmd alarm set-time {target}")))
                            .await
                        {
                            tracing::warn!(%error, "could not correct Android clock after idle pause");
                        }
                    }
                }));
                return Ok(());
            }
            if Instant::now() >= check_data_space {
                check_data_space = Instant::now() + Duration::from_secs(30);
                if guest.shell("df -Pk /data").await.is_ok_and(|out| {
                    out.lines()
                        .skip(1)
                        .any(|row| row.split_whitespace().nth(3) == Some("0"))
                }) {
                    return Err(MikoError::boot_timeout(
                        "Android could not start because its data partition is full",
                    ));
                }
            }
            if boot_completed.is_err() {
                let _ = self.adb.connect(&serial).await;
            }
            sleep(Duration::from_millis(150)).await;
        }
    }

    fn check_boot(&mut self, deadline: Instant, cancel: &Cancel) -> MikoResult<()> {
        cancel.check()?;
        if let Some(status) = self.child.try_wait().map_err(boot_io)? {
            if std::fs::read_to_string(&self.log)
                .is_ok_and(|log| log.contains("unknown argument --output-mute-capable"))
            {
                return Err(MikoError::sdk(
                    "the Avo runtime does not support device output mute; update the runtime",
                ));
            }
            return Err(MikoError::unexpected(format!(
                "avo-vmm exited with {status}; log: {}",
                self.log.display()
            )));
        }
        if Instant::now() >= deadline {
            return Err(MikoError::boot_timeout(format!(
                "Android did not boot; log: {}",
                self.log.display()
            )));
        }
        Ok(())
    }

    pub fn info(&self) -> MikoResult<ConnectionInfo> {
        let (Some(forwarder), Some((frames, _))) = (&self.forwarder, &self.frames) else {
            return Err(MikoError::unexpected("Avo is still starting"));
        };
        Ok(ConnectionInfo {
            boot_id: self.boot_id,
            adb_serial: forwarder.address().to_string(),
            adb_path: self.adb.bin().to_path_buf(),
            frame: frames
                .borrow()
                .source
                .as_ref()
                .map(|source| source.layout.clone()),
        })
    }

    pub fn geometry(&self) -> (u32, u32, u32) {
        let (width, height) = self
            .frames
            .as_ref()
            .and_then(|(frames, _)| {
                frames
                    .borrow()
                    .source
                    .as_ref()
                    .and_then(|source| source.ring.as_ref().ok())
                    .map(|ring| ring.size())
            })
            .unwrap_or(self.display);
        (width, height, self.rotation)
    }

    pub fn screenshot_source(&self) -> MikoResult<ScreenshotSource> {
        let (frames, _) = self
            .frames
            .as_ref()
            .ok_or_else(|| MikoError::unexpected("Avo is still starting"))?;
        let frames = frames.borrow();
        if let Some(source) = &frames.source {
            let ring = source
                .ring
                .as_ref()
                .map_err(|err| MikoError::unexpected(err.clone()))?;
            if ring.has_frame() {
                return Ok(ScreenshotSource::Frame {
                    ring: ring.clone(),
                    rotation: self.rotation,
                });
            }
        }
        if !frames.published && self.ready_at.elapsed() < EARLY_SCREENSHOT {
            return Ok(ScreenshotSource::Starting(self.adb()?));
        }
        Err(MikoError::unexpected("Avo scanout 0 has no active frame"))
    }

    pub fn exited(&mut self) -> bool {
        self.child.try_wait().is_ok_and(|status| status.is_some())
    }

    pub fn boot_id(&self) -> Uuid {
        self.boot_id
    }

    pub fn adb(&self) -> MikoResult<Adb> {
        let Some(forwarder) = &self.forwarder else {
            return Err(MikoError::unexpected("Avo is still starting"));
        };
        Ok(self.adb.device(forwarder.address().to_string()))
    }

    pub async fn shake(&mut self) -> MikoResult<()> {
        if self.sensors.is_none() {
            match self.send("shake".into()).await {
                Ok(()) => return Ok(()),
                Err(error) if error.message.contains("Android's sensors are not up yet") => {}
                Err(error) => return Err(error),
            }
        }
        let temporary = self.sensors.is_none();
        let current = self.sensor("get", "acceleration", None).await?;
        let original: Vec<f32> = serde_json::from_value(current["values"].clone())
            .map_err(|e| MikoError::sdk(format!("invalid accelerometer reading: {e}")))?;
        let mut result = Ok(());
        for step in 0..10 {
            let mut sample = original.clone();
            sample[0] += if step % 2 == 0 { 15.0 } else { -15.0 };
            if let Err(error) = self.sensor("set", "acceleration", Some(&sample)).await {
                result = Err(error);
                break;
            }
            sleep(Duration::from_millis(100)).await;
        }
        let restore = self.sensor("set", "acceleration", Some(&original)).await;
        if temporary {
            let _ = self.sensor("reset", "", None).await;
        }
        result.and(restore.map(|_| ()))
    }

    pub async fn sensor(
        &mut self,
        op: &str,
        sensor: &str,
        values: Option<&[f32]>,
    ) -> MikoResult<serde_json::Value> {
        if op == "reset" {
            if let Some(replay) = self.sensors.take() {
                replay.stop().await;
            }
            return Ok(serde_json::json!({}));
        }
        if op == "get" && self.sensors.is_none() {
            return sensors::read(&self.adb()?, self.runtime.path(), sensor).await;
        }
        let started = self.sensors.is_none();
        if started {
            self.sensors =
                Some(sensors::SensorReplay::start(&self.adb()?, self.runtime.path()).await?);
        }
        let replay = self
            .sensors
            .as_mut()
            .ok_or_else(|| MikoError::sdk("sensor replay unavailable"))?;
        let result = replay
            .request(&serde_json::json!({"op": op, "sensor": sensor, "values": values}))
            .await;
        if result.is_err()
            && started
            && let Some(replay) = self.sensors.take()
        {
            replay.stop().await;
        }
        result
    }

    pub async fn prepare_audio_input(&self) -> MikoResult<Adb> {
        let adb = self.adb()?;
        sensors::install_audio(&adb, self.runtime.path()).await?;
        Ok(adb)
    }

    pub async fn set_microphone(&mut self, enabled: bool) -> MikoResult<()> {
        self.send(
            if enabled {
                "microphone on"
            } else {
                "microphone off"
            }
            .into(),
        )
        .await
    }

    pub async fn enable_virtual_fingerprint(&self) -> MikoResult<bool> {
        let adb = self.adb()?;
        let supported = adb
            .shell("[ \"$(getprop ro.debuggable)\" = 1 ] && if [ -d /apex/com.android.hardware.biometrics.fingerprint.virtual ] || [ -x /vendor/bin/hw/android.hardware.biometrics.fingerprint-service.example ]; then echo yes; fi")
            .await?;
        if supported.trim() != "yes" {
            return Err(MikoError::sdk(
                "this image does not provide the AOSP virtual fingerprint sensor",
            ));
        }
        let ready = adb
            .shell("settings get secure biometric_fingerprint_virtual_enabled")
            .await?
            .trim()
            == "1";
        if !ready {
            adb.shell(&root_command(
                "settings put secure biometric_fingerprint_virtual_enabled 1",
            ))
            .await?;
        }
        Ok(!ready)
    }

    pub async fn touch_fingerprint(&self, finger: u32, enroll: bool) -> MikoResult<()> {
        let adb = self.adb()?;
        if adb
            .shell("settings get secure biometric_fingerprint_virtual_enabled")
            .await?
            .trim()
            != "1"
        {
            return Err(MikoError::usage(
                "enable the virtual fingerprint sensor first",
            ));
        }
        let mut command = String::new();
        if enroll {
            command = format!(
                "setprop vendor.fingerprint.virtual.next_enrollment {finger}:100,100,100:true && "
            );
        }
        command.push_str(&format!("setprop vendor.fingerprint.virtual.enrollment_hit {finger} && cmd fingerprint fingerdown"));
        adb.shell(&root_command(&command)).await?;
        Ok(())
    }

    pub fn shared_mount(&self) -> Option<SharedMount> {
        self.shared.as_ref().map(shared::SharedFolder::status)
    }

    pub fn audio_tap(&self) -> Option<AudioTap> {
        self.frames
            .as_ref()
            .and_then(|(state, _)| state.borrow().audio.clone())
    }

    pub fn bluetooth_hci_port(&self) -> Option<u16> {
        self.frames
            .as_ref()
            .and_then(|(state, _)| state.borrow().bluetooth_hci_port)
    }

    /// True while the VMM reports that disk writes are waiting for space.
    pub fn disk_full(&self) -> bool {
        self.frames
            .as_ref()
            .is_some_and(|(state, _)| state.borrow().disk_full)
    }

    pub fn on_disk_full(&self, notify: impl Fn(bool) + Send + 'static) {
        let Some((state, _)) = self.frames.as_ref() else {
            return;
        };
        let mut state = state.clone();
        let mut previous = state.borrow().disk_full;
        tokio::spawn(async move {
            while state.changed().await.is_ok() {
                let current = state.borrow_and_update().disk_full;
                if current != previous {
                    previous = current;
                    notify(current);
                }
            }
        });
    }

    pub fn rotation(&self) -> u32 {
        self.rotation
    }

    async fn read_rotation(&self) -> MikoResult<u32> {
        let display = self.adb()?.shell("dumpsys display").await?;
        miko_adb::display_orientation(&display)
            .ok_or_else(|| MikoError::sdk("cannot read Android display orientation"))
    }

    /// Rotate Android's logical display. Scanout 0 stays in natural coordinates.
    pub async fn rotate(&mut self, direction: i8) -> MikoResult<()> {
        let adb = self.adb()?;
        adb.reconnect_device().await?;
        self.rotation = self.read_rotation().await?;
        let target = (self.rotation as i32 + i32::from(direction)).rem_euclid(4) as u32;
        adb.shell(&format!("wm user-rotation lock {target}"))
            .await?;
        for _ in 0..8 {
            self.rotation = self.read_rotation().await?;
            if self.rotation == target {
                return Ok(());
            }
            sleep(Duration::from_millis(100)).await;
        }
        // Some launchers request a fixed orientation. Apply the user's manual
        // rotation to the main display only when Android ignored it above.
        let previous = adb.shell("wm fixed-to-user-rotation").await?;
        let previous = previous.trim();
        adb.shell("wm fixed-to-user-rotation enabled").await?;
        for _ in 0..8 {
            self.rotation = self.read_rotation().await?;
            if self.rotation == target {
                return Ok(());
            }
            sleep(Duration::from_millis(100)).await;
        }
        if matches!(
            previous,
            "default" | "enabled" | "disabled" | "enabled_if_no_auto_rotation"
        ) {
            let _ = adb
                .shell(&format!("wm fixed-to-user-rotation {previous}"))
                .await;
        }
        Err(MikoError::busy(
            "Android did not apply the requested rotation",
        ))
    }

    pub fn start_guest(
        &mut self,
        sync_mac_environment: bool,
        host_web_links: bool,
        notify: impl Fn(GuestEvent) + Send + Sync + 'static,
    ) -> MikoResult<()> {
        self.guest = Some(Guest::start(
            self.adb()?,
            self.runtime.path().to_path_buf(),
            sync_mac_environment,
            host_web_links,
            notify,
        ));
        Ok(())
    }

    pub fn guest(&self) -> MikoResult<GuestClient> {
        self.guest
            .as_ref()
            .map(|guest| guest.client.clone())
            .ok_or_else(|| MikoError::sdk("Avo guest helper is not connected"))
    }

    pub async fn set_output_muted(&mut self, muted: bool) -> MikoResult<()> {
        let command = if muted {
            "output-mute on"
        } else {
            "output-mute off"
        };
        self.send(command.into()).await.map_err(|error| {
            if error.message.contains("unknown command: output-mute") {
                MikoError::sdk(
                    "the Avo runtime does not support device output mute; update the runtime",
                )
            } else {
                error
            }
        })
    }

    pub async fn set_output_volume(&mut self, level: u8) -> MikoResult<u8> {
        if level > 100 {
            return Err(MikoError::usage("volume must be between 0 and 100"));
        }
        let adb = self.adb()?;
        let (current, min, max) = output_volume_range(&adb).await?;
        let target = percent_to_volume(level, min, max);
        if current == target {
            return Ok(volume_to_percent(current, min, max));
        }
        // Android 15 can deny shell volume writes while returning exit status 0.
        let command = root_command(&format!(
            "cmd media_session volume --stream 3 --set {target} --get"
        ));
        let (status, output) = adb.shell_status(&command).await?;
        if status != 0 {
            return Err(MikoError::sdk(format!(
                "setting Android media volume failed: {}",
                output.trim()
            )));
        }
        let (actual, min, max) = parse_media_volume(&output)?;
        if actual != target {
            return Err(MikoError::sdk("Android did not apply the media volume"));
        }
        Ok(volume_to_percent(actual, min, max))
    }

    pub async fn wake(&self) -> MikoResult<()> {
        self.activity.wake().await.map_err(boot_io)
    }

    pub async fn paused(&self) -> bool {
        self.activity.paused().await
    }

    pub fn subscribe_resume(&self) -> watch::Receiver<Duration> {
        self.activity.subscribe_resume()
    }

    pub async fn defer_pause(&self) {
        self.activity.defer_pause().await;
    }

    pub fn pid(&self) -> Option<u32> {
        self.child.id()
    }

    /// Sample all running VMMs in one process, outside the input session locks.
    pub async fn resource_usage(pids: impl Iterator<Item = u32>) -> BTreeMap<u32, (u64, u64)> {
        let mut samples = BTreeMap::new();
        let ids = pids
            .map(|pid| pid.to_string())
            .collect::<Vec<_>>()
            .join(",");
        if ids.is_empty() {
            return samples;
        }
        let Ok(output) = Command::new("/bin/ps")
            .args(["-p", &ids, "-o", "pid=,%cpu=,rss="])
            .output()
            .await
        else {
            return samples;
        };
        for line in String::from_utf8_lossy(&output.stdout).lines() {
            let mut fields = line.split_whitespace();
            if let (Some(pid), Some(cpu), Some(rss)) = (
                fields.next().and_then(|s| s.parse().ok()),
                fields.next().and_then(|s| s.parse::<f64>().ok()),
                fields.next().and_then(|s| s.parse::<u64>().ok()),
            ) {
                samples.insert(pid, (cpu.round() as u64, rss.div_ceil(1024)));
            }
        }
        samples
    }

    pub async fn pause_if_idle(&self, idle: Duration) -> MikoResult<bool> {
        if !self.app_windows.is_empty()
            || self.frames.as_ref().is_none_or(|(frames, _)| {
                let frames = frames.borrow();
                frames.disk_full || frames.playback || frames.capture || !frames.cameras.is_empty()
            })
        {
            self.activity.defer_pause().await;
            return Ok(false);
        }
        let Some(pid) = self.child.id() else {
            return Ok(false);
        };
        let output = Command::new("/bin/ps")
            .args(["-p", &pid.to_string(), "-o", "%cpu="])
            .output()
            .await
            .map_err(boot_io)?;
        let cpu = String::from_utf8_lossy(&output.stdout)
            .trim()
            .parse::<f64>()
            .ok();
        if !output.status.success() || cpu.is_none_or(|cpu| cpu >= 30.0) {
            self.activity.defer_pause().await;
            return Ok(false);
        }
        self.activity.pause_if_idle(idle).await.map_err(boot_io)
    }

    pub async fn touch(&mut self, points: &[(u32, u16, u16)]) -> MikoResult<()> {
        self.touch_scanout(0, points).await
    }

    async fn touch_scanout(&mut self, scanout: u8, points: &[(u32, u16, u16)]) -> MikoResult<()> {
        let mut command = format!("touch {scanout}");
        for (id, x, y) in points {
            let _ = write!(command, " {id}:{x}:{y}");
        }
        self.send(command).await
    }

    pub async fn key(&mut self, code: u16, down: bool) -> MikoResult<()> {
        self.send(format!("key {code} {}", u8::from(down))).await
    }

    pub async fn set_location(&mut self, location: Option<Location>) -> MikoResult<()> {
        self.send(match location {
            Some(fix) => format!(
                "location {} {} {} {} {} {}",
                fix.latitude, fix.longitude, fix.altitude, fix.accuracy, fix.speed, fix.bearing
            ),
            None => "location off".into(),
        })
        .await
    }

    pub async fn set_network_speed(
        &mut self,
        (down, up, latency): (u32, u32, u32),
    ) -> MikoResult<()> {
        self.send(if (down, up, latency) == (0, 0, 0) {
            "network off".into()
        } else {
            format!("network {down} {up} {latency}")
        })
        .await
    }

    pub async fn set_cellular(&mut self, enabled: bool, signal: u8) -> MikoResult<()> {
        self.send(if enabled {
            format!("cellular lte {signal}")
        } else {
            "cellular off".into()
        })
        .await
    }

    pub async fn set_display(&mut self, width: u32, height: u32) -> MikoResult<DisplayChange> {
        let frames = self
            .frames
            .as_ref()
            .ok_or_else(|| MikoError::not_found("Avo display is unavailable"))?
            .0
            .clone();
        self.send(format!("display 0 {width} {height}")).await?;
        Ok(DisplayChange {
            frames,
            adb: self.adb()?,
            width,
            height,
        })
    }

    pub async fn gamepad(&mut self, buttons: u32, axes: [i32; 8]) -> MikoResult<()> {
        let active = buttons != 0 || axes != [0; 8];
        let adb = self.adb()?;
        let Some(pad) = &mut self.gamepad else {
            return if active {
                Err(MikoError::sdk("Avo gamepad hotplug is unavailable"))
            } else {
                Ok(())
            };
        };
        if !pad.prepare(&adb, active).await? || pad.report(buttons, axes).await? {
            return Ok(());
        }
        let mut command = format!("gamepad {buttons}");
        for axis in axes {
            let _ = write!(command, " {axis}");
        }
        self.send(command).await
    }

    pub fn set_gamepad_feedback(&mut self, feedback: impl Fn(bool) + Send + Sync + 'static) {
        if let Some(pad) = &mut self.gamepad {
            pad.feedback = Some(Arc::new(feedback));
        }
    }

    pub fn gamepad_idle(&self) -> bool {
        self.gamepad.as_ref().is_some_and(gamepad::Gamepad::is_idle)
    }

    pub async fn unplug_gamepad(&mut self) -> MikoResult<()> {
        let adb = self.adb()?;
        if let Some(pad) = &mut self.gamepad {
            pad.unplug(&adb).await?;
        }
        Ok(())
    }

    async fn send(&mut self, mut command: String) -> MikoResult<()> {
        self.activity.wake().await.map_err(boot_io)?;
        command.push('\n');
        // An interrupted command may leave an unread reply, so reuse the
        // connection only after the full request has completed.
        let mut control = match self.control.take() {
            Some(control) => control,
            None => BufReader::new(
                UnixStream::connect(self.runtime.path().join("control.sock"))
                    .await
                    .map_err(boot_io)?,
            ),
        };
        request(&mut control, &command).await?;
        self.control = Some(control);
        Ok(())
    }

    pub async fn stop(mut self) {
        let _ = self.activity.wake().await;
        if let Some(replay) = self.sensors.take() {
            replay.stop().await;
        }
        if let Some(task) = self.clock_task.take() {
            task.abort();
        }
        drop(self.guest.take());
        drop(self.shared.take());
        drop(self.camera_feed.take());
        if let Some(provider) = self.camera_provider.take() {
            provider.abort();
        }
        // Flush guest changes before terminating the VMM on stop or restart.
        if let Some(forwarder) = &self.forwarder {
            let adb = self.adb.device(forwarder.address().to_string());
            let _ = timeout(Duration::from_secs(5), adb.shell("sync")).await;
        }
        if let Some((_, task)) = self.frames.take() {
            task.abort();
        }
        let forwarder = self.forwarder.take();
        let disconnect = async {
            let Some(forwarder) = forwarder else { return };
            let serial = forwarder.address().to_string();
            drop(forwarder);
            let _ = self.adb.disconnect(&serial).await;
        };
        let stop = async {
            if !matches!(self.child.try_wait(), Ok(Some(_)))
                && let Some(pid) = self.child.id()
            {
                let _ = Command::new("/bin/kill")
                    .args(["-TERM", &pid.to_string()])
                    .status()
                    .await;
                if timeout(Duration::from_secs(12), self.child.wait())
                    .await
                    .is_err()
                {
                    let _ = self.child.kill().await;
                }
            }
        };
        tokio::join!(disconnect, stop);
    }
}

async fn request(control: &mut Control, command: &str) -> MikoResult<()> {
    timeout(RPC_TIMEOUT, async {
        control
            .get_mut()
            .write_all(command.as_bytes())
            .await
            .map_err(boot_io)?;
        let mut reply = String::new();
        control.read_line(&mut reply).await.map_err(boot_io)?;
        if reply.trim() == "ok" {
            Ok(())
        } else {
            Err(MikoError::unexpected(format!(
                "Avo control: {}",
                reply.trim()
            )))
        }
    })
    .await
    .map_err(|_| MikoError::unexpected("Avo control timed out"))?
}

async fn subscribe(mut control: Control) -> MikoResult<(watch::Receiver<Frames>, JoinHandle<()>)> {
    request(&mut control, "subscribe\n").await?;
    let (sender, receiver) = watch::channel(Frames::default());
    let task = tokio::spawn(async move {
        let mut line = String::new();
        let mut published = false;
        while control
            .read_line(&mut line)
            .await
            .is_ok_and(|size| size != 0)
        {
            let mut words = line.split_whitespace();
            match (words.next(), words.next()) {
                (Some("frames"), Some(index)) => {
                    if let (Ok(index), Some(Ok(generation)), Some(name)) = (
                        index.parse::<u8>(),
                        words.next().map(str::parse),
                        words.nth(4).and_then(|value| value.strip_prefix("shm:")),
                    ) {
                        let layout = FrameLayout {
                            generation,
                            shm_name: name.into(),
                        };
                        if index == 0 {
                            let ring = FrameRing::open(name, generation)
                                .map(Arc::new)
                                .map_err(|error| format!("mapping Avo scanout 0: {error}"));
                            sender.send_modify(|frames| {
                                frames.source = Some(FrameSource { layout, ring })
                            });
                        } else {
                            sender.send_modify(|frames| {
                                frames.app_windows.insert(index, layout);
                            });
                        }
                    }
                }
                (Some("frame"), Some("0")) if !published => {
                    published = true;
                    sender.send_modify(|frames| frames.published = true);
                }
                (Some("frames-off"), Some(index)) => {
                    if let Ok(index) = index.parse::<u8>() {
                        sender.send_modify(|frames| {
                            if index == 0 {
                                frames.source = None;
                            } else {
                                frames.app_windows.remove(&index);
                            }
                        });
                    }
                }
                (Some("bluetooth"), Some("hci")) => {
                    let port = words.next().and_then(|value| value.parse::<u16>().ok());
                    sender.send_modify(|frames| {
                        frames.bluetooth_controller = true;
                        frames.bluetooth_hci_port = port;
                    });
                }
                (Some("audio"), Some("playback")) => {
                    if let (Some(Ok(epoch)), Some(name)) = (
                        words.next().map(str::parse),
                        words.next().and_then(|value| value.strip_prefix("shm:")),
                    ) {
                        sender.send_modify(|frames| {
                            frames.audio = Some(AudioTap {
                                epoch,
                                shm_name: name.into(),
                            });
                        });
                    }
                }
                (Some("sound"), Some(kind)) => {
                    let active = words.next() == Some("on");
                    sender.send_modify(|frames| match kind {
                        "playback" => frames.playback = active,
                        "capture" => frames.capture = active,
                        _ => {}
                    });
                }
                (Some("disk"), Some("full")) => match words.next() {
                    Some("on") => sender.send_modify(|frames| frames.disk_full = true),
                    Some("off") => sender.send_modify(|frames| frames.disk_full = false),
                    _ => {}
                },
                (Some("camera"), Some(index)) => {
                    if let (Ok(index), Some(state)) = (index.parse::<u8>(), words.next()) {
                        sender.send_modify(|frames| {
                            if state == "on" {
                                frames.cameras.insert(index);
                            } else if state == "off" {
                                frames.cameras.remove(&index);
                            }
                        });
                    }
                }
                _ => {}
            }
            line.clear();
        }
        sender.send_modify(|frames| {
            frames.source = None;
            frames.audio = None;
        });
    });
    Ok((receiver, task))
}

fn boot_io(error: std::io::Error) -> MikoError {
    MikoError::unexpected(format!("Avo runtime: {error}"))
}

pub async fn output_volume(adb: &Adb) -> MikoResult<u8> {
    let (cur, min, max) = output_volume_range(adb).await?;
    Ok(volume_to_percent(cur, min, max))
}

async fn output_volume_range(adb: &Adb) -> MikoResult<(u32, u32, u32)> {
    let (status, output) = adb
        .shell_status("cmd media_session volume --stream 3 --get")
        .await?;
    if status != 0 {
        return Err(MikoError::sdk(format!(
            "reading Android media volume failed: {}",
            output.trim()
        )));
    }
    parse_media_volume(&output)
}

fn parse_media_volume(output: &str) -> MikoResult<(u32, u32, u32)> {
    for line in output.lines() {
        let Some((_, after_cur)) = line.split_once("volume is ") else {
            continue;
        };
        let Some((cur, rest)) = after_cur.split_once(" in range [") else {
            continue;
        };
        let Some((bounds, _)) = rest.split_once(']') else {
            continue;
        };
        let Some((min, max)) = bounds.split_once("..") else {
            continue;
        };
        if let (Ok(cur), Ok(min), Ok(max)) = (
            cur.trim().parse::<u32>(),
            min.trim().parse::<u32>(),
            max.trim().parse::<u32>(),
        ) && max > min
        {
            return Ok((cur.clamp(min, max), min, max));
        }
    }
    Err(MikoError::sdk("cannot read the Android media volume range"))
}

fn volume_to_percent(cur: u32, min: u32, max: u32) -> u8 {
    if max <= min || cur <= min {
        return 0;
    }
    let span = f64::from(max - min);
    let ratio = f64::from(cur.saturating_sub(min)) / span;
    (ratio * 100.0).round().clamp(0.0, 100.0) as u8
}

fn percent_to_volume(level: u8, min: u32, max: u32) -> u32 {
    if max <= min || level == 0 {
        return min;
    }
    let span = f64::from(max - min);
    let scaled = min + ((f64::from(level) / 100.0) * span).round() as u32;
    let nonzero_floor = if min == 0 && max > 0 { 1 } else { min };
    scaled.clamp(nonzero_floor, max)
}
