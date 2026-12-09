//! Per-boot Avo guest helper connection. ADB only installs and starts app_process.

use std::collections::HashSet;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

mod links;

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

pub(crate) async fn configure_audio(adb: &Adb, enabled: bool) -> MikoResult<()> {
    let previous = adb
        .shell("settings get global miko_media_mute_before")
        .await?;
    let previous = previous.trim();
    if enabled && !matches!(previous, "true" | "false") {
        return Ok(());
    }
    if !enabled && !matches!(previous, "true" | "false") {
        let state = adb.shell("cmd audio is-stream-mute 3").await?;
        let state = state.trim();
        if !matches!(state, "true" | "false") {
            return Err(MikoError::sdk("cannot read the Android media mute state"));
        }
        adb.shell(&format!(
            "settings put global miko_media_mute_before {state}"
        ))
        .await?;
    }
    let action = if enabled && previous == "false" {
        "adj-unmute"
    } else {
        "adj-mute"
    };
    let command = super::avo::root_command(&format!("cmd audio {action} 3"));
    let (status, output) = adb.shell_status(&command).await?;
    if status != 0 {
        return Err(MikoError::sdk(format!(
            "setting media audio failed: {output}"
        )));
    }
    let state = adb.shell("cmd audio is-stream-mute 3").await?;
    let expected = if enabled && previous == "false" {
        "false"
    } else {
        "true"
    };
    if state.trim() != expected {
        return Err(MikoError::sdk(
            "Android did not apply the media audio setting",
        ));
    }
    if enabled {
        adb.shell("settings delete global miko_media_mute_before")
            .await?;
    }
    Ok(())
}

#[derive(serde::Deserialize, serde::Serialize)]
pub struct GuestNotification {
    key: String,
    package: String,
    title: String,
    body: String,
    #[serde(default)]
    actions: Vec<GuestNotificationAction>,
}

#[derive(serde::Deserialize, serde::Serialize)]
struct GuestNotificationAction {
    index: u32,
    title: String,
    reply: bool,
    hint: String,
}

pub enum GuestEvent {
    Ready,
    ClipboardChanged,
    PackagesChanged,
    Notification(GuestNotification),
    NotificationRemoved(String),
    Media(serde_json::Value),
    Link(String),
}

struct Request {
    command: String,
    reply: oneshot::Sender<MikoResult<Option<String>>>,
}

#[derive(Default)]
struct TypingClipboard {
    saved: Option<Option<String>>,
    typed: HashSet<String>,
    restore_task: Option<JoinHandle<()>>,
}

#[derive(Clone)]
pub struct GuestClient {
    tx: mpsc::Sender<Request>,
    typing: Arc<StdMutex<TypingClipboard>>,
}

impl GuestClient {
    pub async fn media_action(&self, command: &str, position_ms: u64) -> MikoResult<()> {
        let value = serde_json::json!({"command": command, "position_ms": position_ms});
        self.call(format!(
            "media_action {}",
            STANDARD.encode(value.to_string())
        ))
        .await?;
        Ok(())
    }
    pub async fn inject_sms(&self, from: &str, text: &str) -> MikoResult<()> {
        let value = serde_json::json!({"from": from, "text": text});
        self.call(format!("sms {}", STANDARD.encode(value.to_string())))
            .await?;
        Ok(())
    }
    pub async fn notification_action(
        &self,
        key: &str,
        index: u32,
        text: Option<&str>,
    ) -> MikoResult<()> {
        let value = serde_json::json!({"key": key, "index": index, "text": text});
        self.call(format!(
            "notification_action {}",
            STANDARD.encode(value.to_string())
        ))
        .await?;
        Ok(())
    }
    async fn call(&self, command: String) -> MikoResult<Option<String>> {
        let (reply, result) = oneshot::channel();
        timeout(TIMEOUT, async {
            self.tx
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
        if let Ok(mut state) = self.typing.lock()
            && state.saved.is_some()
        {
            state.saved = Some(Some(text.to_owned()));
        }
        self.send_text("set", text).await
    }

    pub async fn input_text(&self, text: &str) -> MikoResult<()> {
        self.paste_temporary(None, text).await
    }

    pub async fn input_text_on_display(&self, display: u32, text: &str) -> MikoResult<()> {
        self.paste_temporary(Some(display), text).await
    }

    pub async fn paste_on_display(&self, display: u32, text: &str) -> MikoResult<()> {
        self.set_clipboard(text).await?;
        const KEYCODE_V: u16 = 50;
        const META_CTRL_ON: u32 = 0x1000;
        self.display_key(display, KEYCODE_V, true, META_CTRL_ON)
            .await?;
        self.display_key(display, KEYCODE_V, false, META_CTRL_ON)
            .await
    }

    async fn paste_temporary(&self, display: Option<u32>, text: &str) -> MikoResult<()> {
        if text.len() > MAX_GUEST_TEXT_BYTES {
            return Err(MikoError::usage("clipboard text exceeds 256 KiB"));
        }
        let needs_snapshot = {
            let mut state = self
                .typing
                .lock()
                .map_err(|_| MikoError::unexpected("clipboard state lock poisoned"))?;
            if let Some(task) = state.restore_task.take() {
                task.abort();
            }
            state.saved.is_none()
        };
        if needs_snapshot {
            let current = self.clipboard().await.ok().flatten();
            if let Ok(mut state) = self.typing.lock()
                && state.saved.is_none()
            {
                state.saved = Some(current);
            }
        }
        if let Ok(mut state) = self.typing.lock() {
            state.typed.insert(text.to_owned());
        }
        let result = match display {
            None => self.send_text("text", text).await,
            Some(display) => {
                self.send_text("set", text).await?;
                const KEYCODE_V: u16 = 50;
                const META_CTRL_ON: u32 = 0x1000;
                self.display_key(display, KEYCODE_V, true, META_CTRL_ON)
                    .await?;
                self.display_key(display, KEYCODE_V, false, META_CTRL_ON)
                    .await
            }
        };
        let client = self.clone();
        let task = tokio::spawn(async move {
            sleep(Duration::from_secs(1)).await;
            let previous = {
                let Ok(mut state) = client.typing.lock() else {
                    return;
                };
                state.typed.clear();
                state.restore_task = None;
                state.saved.take().map(|saved| saved.unwrap_or_default())
            };
            if let Some(previous) = previous {
                let _ = client.send_text("set", &previous).await;
            }
        });
        if let Ok(mut state) = self.typing.lock() {
            state.restore_task = Some(task);
        } else {
            task.abort();
        }
        result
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

    pub async fn display_key(
        &self,
        display: u32,
        key: u16,
        down: bool,
        meta: u32,
    ) -> MikoResult<()> {
        self.call(format!("display_key {display} {key} {down} {meta}"))
            .await
            .map(|_| ())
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
        host_web_links: bool,
        notify: impl Fn(GuestEvent) + Send + Sync + 'static,
    ) -> Self {
        let (sender, mut requests) = mpsc::channel(16);
        let typing = Arc::new(StdMutex::new(TypingClipboard::default()));
        let task_typing = typing.clone();
        let task = tokio::spawn(async move {
            let adb = adb.with_timeout(TIMEOUT);
            let mut installed = false;
            let mut links_uid = None;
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
                        let browser_adb = adb.clone().with_timeout(Duration::from_secs(25));
                        match links::configure(&browser_adb, &runtime, host_web_links).await {
                            Ok(uid) => links_uid = uid,
                            Err(error) => {
                                tracing::warn!(%error, "configuring Android web link forwarding")
                            }
                        }
                        installed = true;
                    }
                    serve(
                        &adb,
                        &runtime,
                        &mut requests,
                        &mut environment,
                        links_uid,
                        &task_typing,
                        &notify,
                    )
                    .await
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
            client: GuestClient { tx: sender, typing },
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
    links_uid: Option<u32>,
    typing: &StdMutex<TypingClipboard>,
    notify: &impl Fn(GuestEvent),
) -> MikoResult<()> {
    let uid = links_uid.map_or_else(|| "-1".into(), |uid| uid.to_string());
    // ClipboardService expects the UID for com.android.shell, including on rooted adbd.
    let command = format!(
        "set -- env CLASSPATH={DEX} app_process / miko.guest.GuestHelper {uid}; \
         if [ \"$(id -u)\" = 0 ]; then set -- /system/xbin/su 2000 \"$@\"; fi; exec \"$@\""
    );
    let mut child = adb.spawn_with_stdio(&["shell", "-T", &command])?;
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
        let response = exchange(&mut writer, &mut lines, command, typing, notify).await?;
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
                receive_event(&line, typing, notify);
            }
            request = requests.recv() => {
                let Some(request) = request else { return Ok(()) };
                if request.reply.is_closed() { continue; }
                let response = exchange(&mut writer, &mut lines, &request.command, typing, notify).await?;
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
    typing: &StdMutex<TypingClipboard>,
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
            if !receive_event(&line, typing, notify) {
                return Ok(line);
            }
        }
    })
    .await
    .map_err(|_| unavailable())?
    .map_err(guest_io)
}

fn receive_event(
    line: &str,
    typing: &StdMutex<TypingClipboard>,
    notify: &impl Fn(GuestEvent),
) -> bool {
    if line == "packages_changed" {
        notify(GuestEvent::PackagesChanged);
        return true;
    }
    if line == "clip" {
        notify(GuestEvent::ClipboardChanged);
        return true;
    }
    if let Some(body) = line.strip_prefix("clip ") {
        if let Ok(text) = decode(body)
            && let Ok(mut state) = typing.lock()
        {
            if state.typed.contains(&text) {
                return true;
            }
            if state.saved.is_some() {
                state.saved = Some(Some(text));
            }
        }
        notify(GuestEvent::ClipboardChanged);
        return true;
    }
    let Some((kind, body)) = line.split_once(' ') else {
        return false;
    };
    if !matches!(
        kind,
        "notification" | "notification_removed" | "link" | "media"
    ) {
        return false;
    }
    if let Ok(body) = decode(body) {
        match kind {
            "notification" => {
                if let Ok(notification) = serde_json::from_str(&body) {
                    notify(GuestEvent::Notification(notification));
                }
            }
            "notification_removed" => notify(GuestEvent::NotificationRemoved(body)),
            "link" => notify(GuestEvent::Link(body)),
            "media" => {
                if let Ok(value) = serde_json::from_str(&body) {
                    notify(GuestEvent::Media(value));
                }
            }
            _ => {}
        }
    }
    true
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
