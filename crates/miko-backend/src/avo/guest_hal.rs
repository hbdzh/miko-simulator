use std::time::Duration;

use miko_adb::Adb;
use miko_core::MikoResult;

const ENSURE_VIRTIO_SOUND_CARD0: &str = r#"
grep -q 'virtio-snd' /proc/asound/cards 2>/dev/null || exit 0
if grep -q '^ *0 \[.*virtio-snd' /proc/asound/cards 2>/dev/null; then
  exit 0
fi
mod=""
for candidate in /vendor_dlkm/lib/modules/virtio_snd.ko /vendor/lib/modules/virtio_snd.ko; do
  if [ -f "$candidate" ]; then mod="$candidate"; break; fi
done
[ -n "$mod" ] || exit 0
stop audioserver
stop vendor.audio-hal-aidl 2>/dev/null || true
stop vendor.audio-hal 2>/dev/null || true
i=0
while [ "$i" -lt 15 ]; do
  rmmod snd_aloop 2>/dev/null && break
  i=$((i + 1))
  sleep 0.1
done
i=0
while [ "$i" -lt 15 ]; do
  if rmmod virtio_snd 2>/dev/null; then
    insmod "$mod"
    break
  fi
  i=$((i + 1))
  sleep 0.1
done
start vendor.audio-hal-aidl 2>/dev/null || true
start vendor.audio-hal 2>/dev/null || true
start audioserver
i=0
while [ "$i" -lt 30 ]; do
  case "$(cmd audio is-stream-mute 3 2>/dev/null)" in
    true|false) break ;;
  esac
  i=$((i + 1))
  sleep 0.1
done
"#;

pub(super) async fn prepare(adb: &Adb, custom_cameras: bool) {
    let adb = adb.clone().with_timeout(Duration::from_secs(12));
    if let Err(error) = install(&adb, ENSURE_VIRTIO_SOUND_CARD0).await {
        tracing::warn!(%error, "moving virtio-snd to ALSA card 0");
    }
    const BUILD: &str = "generic/aosp_cf_arm64_only_phone/vsoc_arm64_only:17/CP2A.260605.016/16644040:userdebug/test-keys";
    let supported = adb
        .getprop("ro.vendor.build.fingerprint")
        .await
        .is_ok_and(|fingerprint| fingerprint == BUILD);
    if !supported {
        return;
    }
    if let Err(error) = install(&adb, include_str!("../../guest/avo-composer.sh")).await {
        tracing::warn!(%error, "applying Avo's guest composer support");
    }
    if custom_cameras
        && let Err(error) = install(&adb, include_str!("../../guest/avo-camera.sh")).await
    {
        tracing::warn!(%error, "applying Avo's guest camera support");
    }
}

async fn install(adb: &Adb, script: &str) -> MikoResult<()> {
    adb.shell(&super::root_command(script)).await?;
    Ok(())
}
