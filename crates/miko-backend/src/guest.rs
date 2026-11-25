//! Per-boot Avo guest helper connection. ADB only installs and starts app_process.

use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use base64::{Engine, engine::general_purpose::STANDARD};
use miko_adb::{Adb, avo::connect_vsock};
use miko_core::{DisplaySize, MAX_GUEST_TEXT_BYTES, MikoError, MikoResult};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::{sleep, timeout};

const PORT: u32 = 6010;
const TIMEOUT: Duration = Duration::from_secs(5);
const DEX: &str = "/data/local/tmp/miko-guest.dex";
const VSOCK_LIB: &str = "/data/local/tmp/miko-guest-vsock.so";

pub enum GuestEvent {
    Ready,
    ClipboardChanged,
}

struct Request {
    command: String,
    reply: oneshot::Sender<MikoResult<Option<String>>>,
}

#[derive(Clone)]
pub struct GuestClient(mpsc::Sender<Request>);

impl GuestClient {
    async fn call(&self, command: String) -> MikoResult<Option<String>> {
        let (reply, result) = oneshot::channel();
        timeout(TIMEOUT, async {
            self.0
                .send(Request { command, reply })
                .await
                .map_err(|_| unavailable())?;
            result.await.map_err(|_| unavailable())?
        })
        .await
        .map_err(|_| unavailable())?
    }

    pub async fn clipboard(&self) -> MikoResult<Option<String>> {
        self.call("get".into()).await
    }

    pub async fn set_clipboard(&self, text: &str) -> MikoResult<()> {
        self.send_text("set", text).await
    }

    pub async fn input_text(&self, text: &str) -> MikoResult<()> {
        self.send_text("text", text).await
    }

    async fn send_text(&self, command: &str, text: &str) -> MikoResult<()> {
        if text.len() > MAX_GUEST_TEXT_BYTES {
            return Err(MikoError::usage("clipboard text exceeds 256 KiB"));
        }
        self.call(format!("{command} {}", STANDARD.encode(text)))
            .await?;
        Ok(())
    }

    pub async fn ui_tree(&self) -> MikoResult<String> {
        self.call("ui".into())
            .await?
            .ok_or_else(|| MikoError::unexpected("guest returned no UI tree"))
    }

    pub async fn display_size(&self) -> MikoResult<DisplaySize> {
        let text = self.call("size".into()).await?;
        text.as_deref()
            .and_then(miko_adb::parse_display_size)
            .map(|(width, height)| DisplaySize { width, height })
            .filter(|size| size.is_valid())
            .ok_or_else(|| MikoError::unexpected("guest returned no display size"))
    }

    pub async fn open_recents(&self) -> MikoResult<()> {
        self.call("recents".into()).await.map(|_| ())
    }
}

pub(crate) struct Guest {
    pub(crate) client: GuestClient,
    task: JoinHandle<()>,
}

impl Guest {
    pub(crate) fn start(
        adb: Adb,
        runtime: PathBuf,
        sync_mac_environment: bool,
        notify: impl Fn(GuestEvent) + Send + Sync + 'static,
    ) -> Self {
        let (sender, mut requests) = mpsc::channel(16);
        let task = tokio::spawn(async move {
            let adb = adb.with_timeout(TIMEOUT);
            let mut installed = false;
            let mut environment = if sync_mac_environment {
                Some(mac_environment().await)
            } else {
                None
            };
            loop {
                let connection = async {
                    adb.reconnect_device().await?;
                    if !installed {
                        install(&adb, &runtime).await?;
                        installed = true;
                    }
                    serve(&adb, &runtime, &mut requests, &mut environment, &notify).await
                };
                if let Err(error) = connection.await {
                    tracing::debug!(error = %error, "Avo guest helper disconnected");
                }
                if requests.is_closed() {
                    break;
                }
                sleep(Duration::from_secs(1)).await;
            }
        });
        Self {
            client: GuestClient(sender),
            task,
        }
    }
}

async fn mac_environment() -> String {
    async fn preference(key: &str) -> String {
        tokio::process::Command::new("/usr/bin/defaults")
            .args(["read", "-g", key])
            .output()
            .await
            .ok()
            .filter(|out| out.status.success())
            .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_owned())
            .unwrap_or_default()
    }
    let zone = std::fs::read_link("/etc/localtime")
        .ok()
        .and_then(|path| {
            path.to_str()?
                .split_once("/zoneinfo/")
                .map(|(_, zone)| zone.to_owned())
        })
        .unwrap_or_default();
    let (languages, style) = tokio::join!(
        preference("AppleLanguages"),
        preference("AppleInterfaceStyle")
    );
    let languages = languages
        .trim_matches(['(', ')'])
        .split(',')
        .map(|part| part.trim().trim_matches('"').replace('_', "-"))
        .filter(|tag| {
            !tag.is_empty() && tag.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
        .take(8)
        .collect::<Vec<_>>()
        .join(",");
    let night = if style == "Dark" { "yes" } else { "no" };
    format!(
        "env {}",
        STANDARD.encode(format!("{zone}\n{languages}\n{night}"))
    )
}

impl Drop for Guest {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn install(adb: &Adb, runtime: &Path) -> MikoResult<()> {
    for (name, remote, bytes) in [
        (
            "guest.dex",
            DEX,
            include_bytes!("../guest/clipboard.dex").as_slice(),
        ),
        (
            "guest-vsock.so",
            VSOCK_LIB,
            include_bytes!("../guest/guest-vsock.so").as_slice(),
        ),
    ] {
        let path = runtime.join(name);
        tokio::fs::write(&path, bytes).await.map_err(guest_io)?;
        adb.push(&path, remote).await?;
    }
    Ok(())
}

async fn serve(
    adb: &Adb,
    runtime: &Path,
    requests: &mut mpsc::Receiver<Request>,
    environment: &mut Option<String>,
    notify: &impl Fn(GuestEvent),
) -> MikoResult<()> {
    let mut child = adb.spawn_with_stdio(&[
        "shell",
        "-T",
        &format!("CLASSPATH={DEX} app_process / miko.guest.GuestHelper"),
    ])?;
    // Stdin stays open for the bootstrap process lifetime. Payloads use vsock.
    let path = runtime.join("vsock.sock");
    let socket = timeout(TIMEOUT, async {
        loop {
            if let Some(status) = child.try_wait()? {
                let mut stderr = String::new();
                if let Some(mut pipe) = child.stderr.take() {
                    pipe.read_to_string(&mut stderr).await?;
                }
                return Err(io::Error::other(format!(
                    "app_process exited with {status}: {}",
                    stderr.trim()
                )));
            }
            if let Ok(Ok(socket)) =
                timeout(Duration::from_millis(300), connect_vsock(&path, PORT)).await
            {
                return Ok(socket);
            }
            sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .map_err(|_| unavailable())?
    .map_err(guest_io)?;
    let (reader, mut writer) = socket.into_split();
    let mut lines = BufReader::new(reader).lines();
    if timeout(TIMEOUT, lines.next_line())
        .await
        .map_err(|_| unavailable())?
        .map_err(guest_io)?
        .as_deref()
        != Some("ready 1")
    {
        return Err(MikoError::unexpected("unsupported guest helper greeting"));
    }
    if let Some(command) = environment.as_deref() {
        let response = exchange(&mut writer, &mut lines, command, notify).await?;
        if let Some(body) = response.strip_prefix("error ") {
            tracing::warn!(error = %decode(body)?, "applying the Mac environment in Android");
        } else if response != "ok" {
            return Err(MikoError::unexpected("invalid guest environment reply"));
        }
        *environment = None;
    }
    notify(GuestEvent::Ready);
    loop {
        tokio::select! {
            next = lines.next_line() => {
                let line = next.map_err(guest_io)?.ok_or_else(unavailable)?;
                if line.starts_with("clip") { notify(GuestEvent::ClipboardChanged); }
            }
            request = requests.recv() => {
                let Some(request) = request else { return Ok(()) };
                if request.reply.is_closed() { continue; }
                let response = exchange(&mut writer, &mut lines, &request.command, notify).await?;
                let result = if response == "ok" {
                    Ok(None)
                } else if let Some(body) = response.strip_prefix("ok ") {
                    decode(body).map(Some)
                } else if let Some(body) = response.strip_prefix("error ") {
                    Err(MikoError::sdk(format!("Android helper: {}", decode(body)?)))
                } else {
                    return Err(MikoError::unexpected("invalid guest helper reply"));
                };
                let _ = request.reply.send(result);
            }
        }
    }
}

async fn exchange(
    writer: &mut (impl tokio::io::AsyncWrite + Unpin),
    lines: &mut tokio::io::Lines<impl tokio::io::AsyncBufRead + Unpin>,
    command: &str,
    notify: &impl Fn(GuestEvent),
) -> MikoResult<String> {
    timeout(TIMEOUT, async {
        writer.write_all(command.as_bytes()).await?;
        writer.write_all(b"\n").await?;
        loop {
            let line = lines
                .next_line()
                .await?
                .ok_or(io::ErrorKind::UnexpectedEof)?;
            if line.starts_with("clip") {
                notify(GuestEvent::ClipboardChanged);
            } else {
                return Ok(line);
            }
        }
    })
    .await
    .map_err(|_| unavailable())?
    .map_err(guest_io)
}

fn decode(value: &str) -> MikoResult<String> {
    let bytes = STANDARD.decode(value).map_err(|error| {
        MikoError::unexpected(format!("invalid guest helper encoding: {error}"))
    })?;
    String::from_utf8(bytes)
        .map_err(|error| MikoError::unexpected(format!("invalid guest helper text: {error}")))
}

fn guest_io(error: io::Error) -> MikoError {
    MikoError::sdk(format!("Avo guest helper: {error}"))
}

fn unavailable() -> MikoError {
    MikoError::sdk("Avo guest helper is not connected")
}
