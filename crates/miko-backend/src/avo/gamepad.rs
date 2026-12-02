//! Guest driver binding adapted from Avo's Apache-2.0 EngineGamepad.swift.

use std::time::Duration;

use miko_adb::Adb;
use miko_core::{MikoError, MikoResult};
use tokio::time::Instant;

use super::uinput::{Feedback, Uinput};

const DRIVER: &str = "/sys/bus/virtio/drivers/virtio_input";
const IDLE: Duration = Duration::from_secs(15);
const DISCOVER: &str = r#"
set -e
for input in /sys/class/input/input*; do
    if [ "$(cat "$input/name")" = 'Xbox Wireless Controller' ]; then
        id=$(basename "$(readlink -f "$input/device")")
        printf '%s' "$id" > /sys/bus/virtio/drivers/virtio_input/unbind
        echo "$id"
        exit
    fi
done
exit 1
"#;

pub(super) struct Gamepad {
    id: String,
    attached: bool,
    neutral_since: Option<Instant>,
    uinput_command: Option<String>,
    uinput: Option<Uinput>,
    pub(super) feedback: Option<Feedback>,
}

impl Gamepad {
    pub(super) async fn discover(adb: &Adb) -> MikoResult<Self> {
        let id = root(adb, DISCOVER).await?.trim().to_owned();
        if !id.strip_prefix("virtio").is_some_and(|index| {
            !index.is_empty() && index.bytes().all(|digit| digit.is_ascii_digit())
        }) {
            return Err(MikoError::sdk("Android has no Avo Xbox gamepad"));
        }
        const PROBE: &str = "command -v uinput >/dev/null && test -w /dev/uinput";
        let uinput_command = if adb.shell(PROBE).await.is_ok() {
            Some("exec uinput -".to_owned())
        } else if root(adb, PROBE).await.is_ok() {
            Some(super::root_command("exec uinput -"))
        } else {
            None
        };
        Ok(Self {
            id,
            attached: false,
            neutral_since: None,
            uinput_command,
            uinput: None,
            feedback: None,
        })
    }

    pub(super) async fn prepare(&mut self, adb: &Adb, active: bool) -> MikoResult<bool> {
        if active && !self.attached && self.uinput.is_none() {
            if let Some(command) = &self.uinput_command
                && let Some(feedback) = &self.feedback
            {
                match Uinput::start(adb, command, feedback.clone()).await {
                    Ok(pad) => self.uinput = Some(pad),
                    Err(error) => {
                        tracing::warn!(%error, "using the Avo virtio controller instead of Android uinput");
                        self.uinput_command = None;
                    }
                }
            }
            if self.uinput.is_none() {
                root(adb, &format!("printf '%s' {} > {DRIVER}/bind", self.id)).await?;
                self.attached = true;
            }
        }
        let connected = self.attached || self.uinput.is_some();
        if active {
            self.neutral_since = None;
        } else if connected {
            self.neutral_since.get_or_insert_with(Instant::now);
        }
        Ok(connected)
    }

    pub(super) async fn report(&mut self, buttons: u32, axes: [i32; 8]) -> MikoResult<bool> {
        let Some(pad) = &mut self.uinput else {
            return Ok(false);
        };
        pad.report(buttons, axes).await?;
        Ok(true)
    }

    pub(super) fn is_idle(&self) -> bool {
        self.neutral_since
            .is_some_and(|since| since.elapsed() >= IDLE)
    }

    pub(super) async fn unplug(&mut self, adb: &Adb) -> MikoResult<()> {
        if let Some(pad) = self.uinput.take() {
            pad.close().await;
            self.neutral_since = None;
        }
        if self.attached {
            root(adb, &format!("printf '%s' {} > {DRIVER}/unbind", self.id)).await?;
            self.attached = false;
            self.neutral_since = None;
        }
        Ok(())
    }
}

async fn root(adb: &Adb, command: &str) -> MikoResult<String> {
    adb.shell(&super::root_command(command)).await
}
