//! Android sensor replay through SensorService's HAL-bypass test mode.

use miko_adb::Adb;
use miko_core::{MikoError, MikoResult};
use serde_json::Value;
use std::path::Path;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout};
use tokio::time::timeout;

const REMOTE: &str = "/data/local/tmp/miko-sensors.dex";

pub(super) async fn install(adb: &Adb, runtime: &Path) -> MikoResult<()> {
    let local = runtime.join("input.dex");
    tokio::fs::write(&local, include_bytes!("../../guest/clipboard.dex"))
        .await
        .map_err(|e| MikoError::sdk(format!("preparing guest input helper: {e}")))?;
    adb.push(&local, REMOTE).await
}

pub(super) async fn install_audio(adb: &Adb, runtime: &Path) -> MikoResult<()> {
    let local = runtime.join("audio-input.dex");
    tokio::fs::write(&local, include_bytes!("../../guest/clipboard.dex"))
        .await
        .map_err(|e| MikoError::sdk(format!("preparing guest input helper: {e}")))?;
    adb.push(&local, "/data/local/tmp/miko-audio-input.dex")
        .await
}

pub(super) struct SensorReplay {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
}

impl SensorReplay {
    pub async fn start(adb: &Adb, runtime: &Path) -> MikoResult<Self> {
        install(adb, runtime).await?;
        let command = super::root_command(&format!(
            "CLASSPATH={REMOTE} app_process / miko.guest.SensorInput"
        ));
        let mut child = adb.spawn_with_stdio(&["shell", "-T", &command])?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| MikoError::sdk("sensor helper stdin unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| MikoError::sdk("sensor helper stdout unavailable"))?;
        let mut replay = Self {
            child,
            stdin,
            stdout: BufReader::new(stdout),
        };
        let ready = replay.line().await?;
        if ready != "READY" {
            let _ = timeout(Duration::from_secs(5), replay.child.wait()).await;
            return Err(MikoError::sdk(format!(
                "sensor replay unavailable: {ready}"
            )));
        }
        Ok(replay)
    }

    async fn line(&mut self) -> MikoResult<String> {
        let mut line = String::new();
        timeout(Duration::from_secs(12), self.stdout.read_line(&mut line))
            .await
            .map_err(|_| MikoError::sdk("sensor helper timed out"))?
            .map_err(|e| MikoError::sdk(format!("sensor helper: {e}")))?;
        if line.is_empty() {
            return Err(MikoError::sdk("sensor helper disconnected"));
        }
        Ok(line.trim().to_owned())
    }

    pub async fn request(&mut self, value: &Value) -> MikoResult<Value> {
        self.stdin
            .write_all(format!("{value}\n").as_bytes())
            .await
            .map_err(|e| MikoError::sdk(format!("sensor helper: {e}")))?;
        let line = self.line().await?;
        let json = line
            .strip_prefix("OK ")
            .ok_or_else(|| MikoError::sdk(format!("sensor helper: {line}")))?;
        serde_json::from_str(json).map_err(|e| MikoError::sdk(format!("invalid sensor reply: {e}")))
    }

    pub async fn stop(mut self) {
        let _ = self.request(&serde_json::json!({"op":"reset"})).await;
        let _ = timeout(Duration::from_secs(5), self.child.wait()).await;
    }
}

pub(super) async fn read(adb: &Adb, runtime: &Path, sensor: &str) -> MikoResult<Value> {
    install(adb, runtime).await?;
    let command = super::root_command(&format!(
        "CLASSPATH={REMOTE} app_process / miko.guest.SensorInput read {sensor}"
    ));
    let (status, output) = adb.shell_status(&command).await?;
    let value = output.lines().find_map(|line| line.strip_prefix("OK "));
    if status != 0 || value.is_none() {
        return Err(MikoError::sdk(format!("sensor read failed: {output}")));
    }
    serde_json::from_str(value.unwrap_or_default())
        .map_err(|e| MikoError::sdk(format!("invalid sensor reply: {e}")))
}
