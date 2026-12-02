//! Android's uinput command exposes force feedback without modifying avo-vmm.

use std::sync::Arc;
use std::time::Duration;

use miko_adb::Adb;
use miko_core::{MikoError, MikoResult};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin};
use tokio::time::{sleep, timeout};

pub(super) type Feedback = Arc<dyn Fn(bool) + Send + Sync>;

// Keep the Xbox One layout of the virtio controller and add FF_RUMBLE.
const NAME: &str = "Xbox Wireless Controller (miko)";
const BUTTONS: [(u8, i32); 11] = [
    (0, 304),
    (1, 305),
    (2, 307),
    (3, 308),
    (4, 310),
    (5, 311),
    (12, 317),
    (13, 318),
    (14, 315),
    (15, 314),
    (16, 316),
];
const AXES: [(i32, i32, i32); 8] = [
    (0, -32768, 32767),
    (1, -32768, 32767),
    (3, -32768, 32767),
    (4, -32768, 32767),
    (2, 0, 1023),
    (5, 0, 1023),
    (16, -1, 1),
    (17, -1, 1),
];

pub(super) struct Uinput {
    child: Child,
    input: ChildStdin,
}

impl Uinput {
    pub(super) async fn start(adb: &Adb, command: &str, feedback: Feedback) -> MikoResult<Self> {
        let mut child = adb.spawn_with_stdio(&["shell", "-T", command])?;
        let input = child
            .stdin
            .take()
            .ok_or_else(|| MikoError::sdk("uinput has no stdin"))?;
        let mut output = child
            .stdout
            .take()
            .ok_or_else(|| MikoError::sdk("uinput has no stdout"))?;
        tokio::spawn(async move {
            let mut buffer = Vec::new();
            let mut chunk = [0u8; 1024];
            let mut vibrating = false;
            while let Ok(count) = output.read(&mut chunk).await {
                if count == 0 {
                    break;
                }
                buffer.extend_from_slice(&chunk[..count]);
                let mut stream = serde_json::Deserializer::from_slice(&buffer).into_iter::<Value>();
                while let Some(Ok(value)) = stream.next() {
                    if value["id"] == 1
                        && value["reason"] == "vibrating"
                        && let Some(status) = value["status"].as_i64()
                    {
                        vibrating = status != 0;
                        feedback(vibrating);
                    }
                }
                let consumed = stream.byte_offset();
                buffer.drain(..consumed);
                if buffer.len() > 16_384 {
                    break;
                }
            }
            if vibrating {
                feedback(false);
            }
        });
        let mut pad = Self { child, input };
        let buttons = json!(BUTTONS.map(|(_, code)| code));
        let axes = json!(AXES.map(|(code, _, _)| code));
        let range = json!(AXES.map(|(code, minimum, maximum)| json!({
            "code": code,
            "info": {"value":0,"minimum":minimum,"maximum":maximum,"fuzz":0,"flat":0,"resolution":0},
        })));
        // The platform parser requires each configuration type before its data.
        let registration = format!(
            r#"{{"id":1,"command":"register","name":"{NAME}","vid":1118,"pid":746,"bus":"usb","configuration":[{{"type":100,"data":[1,3,21]}},{{"type":101,"data":{buttons}}},{{"type":103,"data":{axes}}},{{"type":107,"data":[80]}}],"ff_effects_max":1,"abs_info":{range}}}"#
        );
        pad.write(registration).await?;
        timeout(Duration::from_secs(3), async {
            loop {
                if pad.child.try_wait().map_err(io)?.is_some() {
                    return Err(MikoError::sdk("Android uinput closed during registration"));
                }
                if adb.shell("dumpsys input").await?.contains(NAME) {
                    return Ok(());
                }
                sleep(Duration::from_millis(100)).await;
            }
        })
        .await
        .map_err(|_| MikoError::sdk("Android did not register the uinput controller"))??;
        Ok(pad)
    }

    pub(super) async fn report(&mut self, buttons: u32, axes: [i32; 8]) -> MikoResult<()> {
        let mut events = Vec::with_capacity((BUTTONS.len() + AXES.len() + 1) * 3);
        for (bit, code) in BUTTONS {
            events.extend([1, code, i32::from(buttons & (1 << bit) != 0)]);
        }
        for ((code, min, max), value) in AXES.into_iter().zip(axes) {
            events.extend([3, code, value.clamp(min, max)]);
        }
        events.extend([0, 0, 0]);
        self.write(json!({"id":1,"command":"inject","events":events}).to_string())
            .await
    }

    async fn write(&mut self, mut command: String) -> MikoResult<()> {
        command.push('\n');
        timeout(
            Duration::from_secs(1),
            self.input.write_all(command.as_bytes()),
        )
        .await
        .map_err(|_| MikoError::sdk("Android uinput timed out"))?
        .map_err(io)
    }

    pub(super) async fn close(self) {
        let Self { mut child, input } = self;
        drop(input);
        let _ = timeout(Duration::from_secs(1), child.wait()).await;
    }
}

fn io(error: std::io::Error) -> MikoError {
    MikoError::sdk(format!("Android uinput: {error}"))
}
