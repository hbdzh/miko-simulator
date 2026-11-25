use std::time::Duration;

use miko_adb::{Adb, shell_quote};
use miko_core::MikoResult;

pub(super) async fn prepare(adb: &Adb, custom_cameras: bool) {
    const BUILD: &str = "generic/aosp_cf_arm64_only_phone/vsoc_arm64_only:17/CP2A.260605.016/16644040:userdebug/test-keys";
    let supported = adb
        .getprop("ro.vendor.build.fingerprint")
        .await
        .is_ok_and(|fingerprint| fingerprint == BUILD);
    if !supported {
        return;
    }
    let adb = adb.clone().with_timeout(Duration::from_secs(8));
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
    adb.shell(&format!("su 0 sh -c {}", shell_quote(script)))
        .await?;
    Ok(())
}
