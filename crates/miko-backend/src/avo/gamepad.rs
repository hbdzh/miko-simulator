//! Guest driver binding adapted from Avo's Apache-2.0 EngineGamepad.swift.

use std::time::Duration;

use miko_adb::{Adb, shell_quote};
use miko_core::{MikoError, MikoResult};
use tokio::time::Instant;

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
}

impl Gamepad {
    pub(super) async fn discover(adb: &Adb) -> MikoResult<Self> {
        let id = root(adb, DISCOVER).await?.trim().to_owned();
        if !id.strip_prefix("virtio").is_some_and(|index| {
            !index.is_empty() && index.bytes().all(|digit| digit.is_ascii_digit())
        }) {
            return Err(MikoError::sdk("Android has no Avo Xbox gamepad"));
        }
        Ok(Self {
            id,
            attached: false,
            neutral_since: None,
        })
    }

    pub(super) async fn prepare(&mut self, adb: &Adb, active: bool) -> MikoResult<bool> {
        if active && !self.attached {
            root(adb, &format!("printf '%s' {} > {DRIVER}/bind", self.id)).await?;
            self.attached = true;
        }
        if active {
            self.neutral_since = None;
        } else if self.attached {
            self.neutral_since.get_or_insert_with(Instant::now);
        }
        Ok(self.attached)
    }

    pub(super) fn is_idle(&self) -> bool {
        self.neutral_since
            .is_some_and(|since| since.elapsed() >= IDLE)
    }

    pub(super) async fn unplug(&mut self, adb: &Adb) -> MikoResult<()> {
        if self.attached {
            root(adb, &format!("printf '%s' {} > {DRIVER}/unbind", self.id)).await?;
            self.attached = false;
            self.neutral_since = None;
        }
        Ok(())
    }
}

async fn root(adb: &Adb, command: &str) -> MikoResult<String> {
    adb.shell(&format!("su 0 sh -c {}", shell_quote(command)))
        .await
}
