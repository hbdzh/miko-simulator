//! Process and host socket integration with an unmodified avo-vmm.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use miko_adb::{Adb, avo::AdbForwarder, shell_quote};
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

mod gamepad;
mod guest_hal;
mod magisk;
mod shared;
pub use shared::{SHARED_ANDROID_PATH, SharedMount};

type Control = BufReader<UnixStream>;
const RPC_TIMEOUT: Duration = Duration::from_secs(3);
// A fresh userdata image expands Android's APEX packages before boot completes.
const START_TIMEOUT: Duration = Duration::from_secs(240);
const EARLY_SCREENSHOT: Duration = Duration::from_secs(20);

fn root_command(script: &str) -> String {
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
    published: bool,
    audio: Option<AudioTap>,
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
    pub cpus: u8,
    pub memory_mib: u32,
    pub display: (u32, u32),
    pub density: u32,
    pub properties: &'static str,
    pub cameras: Option<[Option<CameraFile>; 2]>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CameraFile {
    Image(PathBuf),
    Video(PathBuf),
}

pub use miko_core::{ConnectInfo as ConnectionInfo, FrameLayout};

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
    shared: Option<shared::SharedFolder>,
    gamepad: Option<gamepad::Gamepad>,
    camera_feed: Option<Child>,
    rotation: u32,
    display: (u32, u32),
    ready_at: Instant,
}

impl Instance {
    pub async fn start(spec: LaunchSpec, cancel: &Cancel) -> MikoResult<Self> {
        let mut instance = if spec.root_enabled {
            magisk::start(&spec, cancel).await?
        } else {
            Self::boot(&spec, None, cancel).await?
        };
        let file_cameras = spec
            .cameras
            .as_ref()
            .is_some_and(|cameras| cameras.iter().any(Option::is_some));
        guest_hal::prepare(&instance.adb()?, file_cameras).await;
        cancel.check()?;
        if let Some(cameras) = spec.cameras
            && cameras.iter().any(Option::is_some)
        {
            match instance.start_cameras(cameras).await {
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
            .env("AVO_GPU_CACHE_DIR", data.join("gpu-cache"))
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
        if let Some(init_boot) = init_boot {
            command.arg("--init-boot").arg(init_boot);
        }
        if !spec.properties.is_empty() {
            let properties = runtime.path().join("device.properties");
            std::fs::write(&properties, spec.properties).map_err(boot_io)?;
            command.arg("--properties").arg(properties);
        }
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
            shared: None,
            gamepad: None,
            camera_feed: None,
            rotation: 0,
            display: spec.display,
            ready_at: Instant::now(),
        };
        if let Err(error) = instance.wait_until_ready(cancel).await {
            instance.stop().await;
            return Err(error);
        }
        Ok(instance)
    }

    async fn start_cameras(&self, cameras: [Option<CameraFile>; 2]) -> MikoResult<Child> {
        let adb = self.adb()?;
        let (status, _) = adb
            .shell_status("test -f /apex/com.google.emulated.camera.provider.hal/lib64/camera.device-external-impl.so")
            .await?;
        if status != 0 {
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
            .ok_or_else(|| MikoError::sdk("camera files require the Miko macOS app"))?;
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
        let forwarder = AdbForwarder::start(vsock, &key.stdout)
            .await
            .map_err(|error| MikoError::sdk(format!("cannot start Avo ADB relay: {error}")))?;
        let serial = forwarder.address().to_string();
        self.forwarder = Some(forwarder);
        let guest = self.adb.device(&serial);
        loop {
            self.check_boot(deadline, cancel)?;
            if guest
                .getprop("sys.boot_completed")
                .await
                .is_ok_and(|value| value.trim() == "1")
            {
                return Ok(());
            }
            let _ = self.adb.connect(&serial).await;
            sleep(Duration::from_millis(350)).await;
        }
    }

    fn check_boot(&mut self, deadline: Instant, cancel: &Cancel) -> MikoResult<()> {
        cancel.check()?;
        if let Some(status) = self.child.try_wait().map_err(boot_io)? {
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
        Ok(self.adb.device(self.info()?.adb_serial))
    }

    pub fn shared_mount(&self) -> Option<SharedMount> {
        self.shared.as_ref().map(shared::SharedFolder::status)
    }

    pub fn audio_tap(&self) -> Option<AudioTap> {
        self.frames
            .as_ref()
            .and_then(|(state, _)| state.borrow().audio.clone())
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
        Err(MikoError::busy(
            "Android did not apply the requested rotation",
        ))
    }

    pub fn start_guest(
        &mut self,
        sync_mac_environment: bool,
        notify: impl Fn(GuestEvent) + Send + Sync + 'static,
    ) -> MikoResult<()> {
        self.guest = Some(Guest::start(
            self.adb()?,
            self.runtime.path().to_path_buf(),
            sync_mac_environment,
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

    pub async fn touch(&mut self, points: &[(u32, u16, u16)]) -> MikoResult<()> {
        let mut command = String::from("touch 0");
        for (id, x, y) in points {
            let _ = write!(command, " {id}:{x}:{y}");
        }
        self.send(command).await
    }

    pub async fn key(&mut self, code: u16, down: bool) -> MikoResult<()> {
        self.send(format!("key {code} {}", u8::from(down))).await
    }

    pub async fn set_location(&mut self, location: Option<(f64, f64)>) -> MikoResult<()> {
        self.send(match location {
            Some((latitude, longitude)) => format!("location {latitude} {longitude}"),
            None => "location off".into(),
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
        if !pad.prepare(&adb, active).await? {
            return Ok(());
        }
        let mut command = format!("gamepad {buttons}");
        for axis in axes {
            let _ = write!(command, " {axis}");
        }
        self.send(command).await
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
        drop(self.guest.take());
        drop(self.shared.take());
        drop(self.camera_feed.take());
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
                (Some("frames"), Some("0")) => {
                    if let (Some(Ok(generation)), Some(name)) = (
                        words.next().map(str::parse),
                        words.nth(4).and_then(|value| value.strip_prefix("shm:")),
                    ) {
                        let ring = FrameRing::open(name, generation)
                            .map(Arc::new)
                            .map_err(|error| format!("mapping Avo scanout 0: {error}"));
                        sender.send_modify(|frames| {
                            frames.source = Some(FrameSource {
                                layout: FrameLayout {
                                    generation,
                                    shm_name: name.into(),
                                },
                                ring,
                            })
                        });
                    }
                }
                (Some("frame"), Some("0")) if !published => {
                    published = true;
                    sender.send_modify(|frames| frames.published = true);
                }
                (Some("frames-off"), Some("0")) => {
                    sender.send_modify(|frames| frames.source = None);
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
