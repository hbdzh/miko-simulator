//! Per-device microphone file playback using Android's loopback audio policy.
use super::{AvoProvider, CallCtx, CommandSpec, DeviceParams, name, parse_params, wav};
use miko_core::{Cancel, MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, BufReader};
use uuid::Uuid;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Inject {
    device: String,
    /// WAV file or signed 16-bit PCM file on the Mac.
    path: PathBuf,
    #[serde(default, rename = "loop")]
    repeat: bool,
    /// Sample rate for raw PCM; omit for WAV.
    sample_rate: Option<u32>,
    /// Channel count for raw PCM.
    channels: Option<u16>,
}

pub(super) fn commands() -> Vec<CommandSpec> {
    vec![
        CommandSpec::new::<Inject>(
            "audio.inject",
            "Play audio into this device's Android microphone",
        )
        .long_running(),
        CommandSpec::new::<DeviceParams>("audio.stop", "Stop microphone file playback"),
    ]
}

impl AvoProvider {
    pub(super) async fn audio_command(
        &self,
        ctx: &CallCtx,
        method: &str,
        params: Value,
    ) -> MikoResult<Value> {
        if method == "audio.stop" {
            let request: DeviceParams = parse_params(params)?;
            let vm = self.named_running(&name(&request.device)?).await?;
            let active = vm.audio.lock().await;
            if let Some(stop) = active.as_ref() {
                stop.cancel();
            }
            return Ok(json!({"stopped": active.is_some()}));
        }
        let request: Inject = parse_params(params)?;
        let vm = self.named_running(&name(&request.device)?).await?;
        let stop = Cancel::new();
        {
            let mut active = vm.audio.lock().await;
            if active.is_some() {
                return Err(MikoError::busy(
                    "microphone audio playback is already running",
                ));
            }
            *active = Some(stop.clone());
        }
        let result = async {
            let path = request.path.clone();
            let raw = match (request.sample_rate, request.channels) {
                (Some(rate), channels) => Some((rate, channels.unwrap_or(1))),
                (None, None) => None,
                (None, Some(_)) => return Err(MikoError::usage("channels requires sample_rate")),
            };
            let (rate, channels, duration, pcm) = tokio::task::spawn_blocking(move || {
                let clip = wav::load(&path, raw)?;
                let duration = clip.duration().as_secs_f64();
                let pcm = match clip.format {
                    wav::SampleFormat::S16 => clip.data,
                    wav::SampleFormat::U8 => clip.data.into_iter()
                        .flat_map(|v| ((i16::from(v) - 128) << 8).to_le_bytes())
                        .collect(),
                };
                Ok::<_, MikoError>((clip.rate, clip.channels, duration, pcm))
            }).await.map_err(|e| MikoError::unexpected(e.to_string()))??;
            ctx.cancel.check()?;
            if stop.is_cancelled() { return Ok(json!({"stopped":true})); }
            let adb = {
                let mut slot = vm.session.lock().await;
                let session = slot.as_mut().ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                if session.microphone_enabled { return Err(MikoError::busy("turn off the Mac microphone before playing a file")); }
                session.instance.wake().await?;
                session.instance.prepare_audio_input().await?
            };
            let temp = tempfile::tempdir().map_err(|e| MikoError::sdk(e.to_string()))?;
            let local = temp.path().join("audio.pcm");
            tokio::fs::write(&local, pcm).await.map_err(|e| MikoError::sdk(e.to_string()))?;
            let remote = format!("/data/local/tmp/miko-audio-{}.pcm", Uuid::new_v4().simple());
            let operation = async {
                adb.push_cancellable(&local, &remote, &ctx.cancel).await?;
                ctx.cancel.check()?;
                if stop.is_cancelled() { return Ok(json!({"stopped":true})); }
                let script = format!("CLASSPATH=/data/local/tmp/miko-audio-input.dex app_process / miko.guest.AudioInput {remote} {rate} {channels} {}", request.repeat);
                let command = miko_backend::avo::root_command(&script);
                let mut child = adb.spawn_with_stdio(&["shell", "-T", &command])?;
                let stdin = child.stdin.take().ok_or_else(|| MikoError::sdk("audio helper stdin unavailable"))?;
                let stdout = child.stdout.take().ok_or_else(|| MikoError::sdk("audio helper stdout unavailable"))?;
                let mut stdout = BufReader::new(stdout);
                let mut line = String::new();
                tokio::time::timeout(Duration::from_secs(15), stdout.read_line(&mut line)).await
                    .map_err(|_| MikoError::sdk("audio injection did not start"))?
                    .map_err(|e| MikoError::sdk(e.to_string()))?;
                if line.trim() != "READY" { return Err(MikoError::sdk(format!("audio injection: {}", line.trim()))); }
                ctx.report(None, "Playing audio into Android microphone");
                loop {
                    if stop.is_cancelled() || ctx.cancel.is_cancelled() {
                        drop(stdin);
                        let _ = tokio::time::timeout(Duration::from_secs(5), child.wait()).await;
                        if ctx.cancel.is_cancelled() { ctx.cancel.check()?; }
                        return Ok(json!({"stopped": true}));
                    }
                    if let Some(status) = child.try_wait().map_err(|e| MikoError::sdk(e.to_string()))? {
                        let mut tail = String::new();
                        let _ = stdout.read_line(&mut tail).await;
                        if !status.success() || tail.starts_with("ERROR ") { return Err(MikoError::sdk(format!("audio injection failed: {}", tail.trim()))); }
                        return Ok(json!({"stopped":false,"path":request.path,"duration_s":duration}));
                    }
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }.await;
            let _ = adb.shell(&format!("rm -f {remote}")).await;
            operation
        }.await;
        vm.audio.lock().await.take();
        result
    }
}
