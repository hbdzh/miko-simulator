//! Run the bundled Metal recorder without creating a player window.

use std::path::PathBuf;
use std::time::Duration;

use miko_core::provider::CallCtx;
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::process::Command;
use tokio::time::{sleep, timeout};

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Params {
    pub(super) device: String,
    /// Absolute path to a new MP4 on the host.
    path: PathBuf,
    /// Duration in seconds (default 10).
    #[schemars(range(min = 1))]
    seconds: Option<u32>,
}

pub(super) async fn capture(
    ctx: &CallCtx,
    shm_name: &str,
    rotation: u32,
    params: Params,
) -> MikoResult<Value> {
    let seconds = params.seconds.unwrap_or(10);
    if seconds == 0 || !params.path.is_absolute() {
        return Err(MikoError::usage(
            "recording needs an absolute output path and at least one second",
        ));
    }
    if params.path.exists() {
        return Err(MikoError::usage(format!(
            "{} already exists",
            params.path.display()
        )));
    }
    let parent = params
        .path
        .parent()
        .ok_or_else(|| MikoError::usage("missing output directory"))?;
    let output = tempfile::Builder::new()
        .suffix(".mp4")
        .tempfile_in(parent)
        .map_err(|error| {
            MikoError::usage(format!(
                "cannot create recording in {}: {error}",
                parent.display()
            ))
        })?
        .into_temp_path();
    // AVAssetWriter needs an unused output path. TempPath still owns cleanup.
    std::fs::remove_file(&output).map_err(io)?;
    let binary = std::env::current_exe()
        .ok()
        .and_then(|exe| Some(exe.parent()?.parent()?.join("MacOS/Miko")))
        .filter(|path| path.is_file())
        .ok_or_else(|| MikoError::sdk("screen recording requires the miko macOS app bundle"))?;
    ctx.cancel.check()?;
    let mut command = Command::new(binary);
    command
        .arg("--avo-record-screen")
        .arg(shm_name)
        .arg(rotation.to_string())
        .arg(seconds.to_string())
        .arg(&output)
        .kill_on_drop(true);
    let recording = timeout(
        Duration::from_secs(u64::from(seconds) + 15),
        command.output(),
    );
    tokio::pin!(recording);
    ctx.report(None, "Recording the Android display");
    let result = loop {
        tokio::select! {
            result = &mut recording => {
                break result.map_err(|_| MikoError::sdk("screen recording timed out"))?.map_err(io)?;
            }
            _ = sleep(Duration::from_millis(200)) => ctx.cancel.check()?,
        }
    };
    ctx.cancel.check()?;
    if !result.status.success() {
        return Err(MikoError::sdk(format!(
            "screen recorder exited with {}: {}",
            result.status,
            String::from_utf8_lossy(&result.stderr).trim()
        )));
    }
    let bytes = std::fs::metadata(&output).map_err(io)?.len();
    output.persist_noclobber(&params.path).map_err(|error| {
        MikoError::usage(format!("cannot save {}: {error}", params.path.display()))
    })?;
    Ok(json!({"path": params.path, "bytes": bytes, "audio": false}))
}

fn io(error: std::io::Error) -> MikoError {
    MikoError::sdk(format!("screen recorder: {error}"))
}
