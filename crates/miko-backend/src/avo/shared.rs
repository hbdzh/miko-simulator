//! Mount the native avo_shared export once user 0's emulated storage is ready.
//! The mount and media bind follow Avo's Apache-2.0 SharedFolderBridge.swift.

use std::time::Duration;

use miko_adb::{Adb, shell_quote};
use tokio::{sync::watch, task::JoinHandle, time::sleep};

pub const SHARED_ANDROID_PATH: &str = "/sdcard/Miko Shared";

const MOUNT: &str = r#"
set -e
M=/mnt/avo_shared
S='/data/media/0/Miko Shared'
mkdir -p "$M"
if ! grep -Fq ' /mnt/avo_shared virtiofs ' /proc/mounts; then
    mount -t virtiofs -o nosuid,nodev,noexec,noatime,context=u:object_r:media_rw_data_file:s0 avo_shared "$M"
fi
if ! grep -Fq ' /data/media/0/Miko\040Shared virtiofs ' /proc/mounts; then
    if [ -d "$S" ] && [ -n "$(ls -A "$S")" ]; then
        backup="$S (Android)"
        while [ -e "$backup" ]; do backup="$backup.1"; done
        mv "$S" "$backup"
    fi
    mkdir -p "$S"
    chown 1023:1023 "$S"
    chmod 2770 "$S"
    mount --bind "$M" "$S"
fi
# vold's separate lower-filesystem view does not inherit a later child mount.
# Bind there as well so MediaProvider keeps serving the folder through FUSE.
if grep -Eq ' /mnt/pass_through/0/emulated (ext4|f2fs) ' /proc/mounts &&
    ! grep -Fq ' /mnt/pass_through/0/emulated/0/Miko\040Shared virtiofs ' /proc/mounts; then
    mount --bind "$M" '/mnt/pass_through/0/emulated/0/Miko Shared'
fi
"#;

#[derive(Clone, Copy)]
pub enum SharedMount {
    Waiting,
    Mounted,
    Failed,
}

impl SharedMount {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Waiting => "waiting",
            Self::Mounted => "mounted",
            Self::Failed => "failed",
        }
    }
}

pub(super) struct SharedFolder {
    state: watch::Receiver<SharedMount>,
    task: JoinHandle<()>,
}

impl SharedFolder {
    pub(super) fn start(adb: Adb) -> Self {
        let (status, state) = watch::channel(SharedMount::Waiting);
        let task = tokio::spawn(async move {
            while !adb
                .shell_status(r#"test "$(getprop sys.user.0.ce_available)" = true && test -d /sdcard/Android"#)
                .await
                .is_ok_and(|(status, _)| status == 0)
            {
                sleep(Duration::from_secs(2)).await;
            }
            let command = format!("su 0 sh -c {}", shell_quote(MOUNT));
            let mounted = match adb.shell(&command).await {
                Ok(_) => SharedMount::Mounted,
                Err(error) => {
                    tracing::warn!(%error, "mounting the Avo shared folder");
                    SharedMount::Failed
                }
            };
            status.send_replace(mounted);
        });
        Self { state, task }
    }

    pub(super) fn status(&self) -> SharedMount {
        *self.state.borrow()
    }
}

impl Drop for SharedFolder {
    fn drop(&mut self) {
        self.task.abort();
    }
}
