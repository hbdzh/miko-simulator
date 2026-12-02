//! Change app-scoped Android IDs using the existing rooted guest implementation.
use std::time::{Duration, Instant};

use miko_core::provider::CallCtx;
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::device;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Set {
    pub device: String,
    /// Sixteen hexadecimal digits; restarts Android and updates installed apps.
    pub android_id: String,
}

pub async fn set(ctx: &CallCtx, params: Set) -> MikoResult<Value> {
    let id = params.android_id.to_ascii_lowercase();
    if id.len() != 16 || !id.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(MikoError::usage("Android ID must be 16 hexadecimal digits"));
    }
    let executable = std::env::current_exe()
        .ok()
        .and_then(|path| {
            path.parent()?
                .parent()
                .map(|parent| parent.join("Resources/miko-identity-guest"))
        })
        .filter(|path| path.is_file())
        .ok_or_else(|| {
            MikoError::sdk("Android ID helper is missing from the application bundle")
        })?;
    let adb = device::target(ctx, &params.device)
        .await?
        .adb()
        .with_timeout(Duration::from_secs(180));
    let (status, root) = adb.shell_status("su -c 'id -u'").await?;
    if status != 0 || root.trim() != "0" {
        return Err(MikoError::root_failed(
            "changing Android ID requires a rooted device",
        ));
    }
    let previous = adb.shell("pidof system_server").await.unwrap_or_default();
    let remote = "/data/local/tmp/miko-identity-guest";
    adb.push(&executable, remote).await?;
    adb.shell(&format!("chmod 755 {remote}")).await?;
    ctx.report(Some(0.1), "Updating Android IDs and restarting Android");
    adb.shell(&format!("su -c '{remote} {id}'")).await?;
    let deadline = Instant::now() + Duration::from_secs(240);
    loop {
        let pid = adb.shell("pidof system_server").await.unwrap_or_default();
        let booted = adb
            .getprop("service.bootanim.exit")
            .await
            .unwrap_or_default();
        if !pid.trim().is_empty() && pid.trim() != previous.trim() && booted.trim() == "1" {
            break;
        }
        if Instant::now() >= deadline {
            return Err(MikoError::unexpected(
                "Android did not finish restarting after changing the ID",
            ));
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    adb.shell(&format!("settings put secure android_id {id}"))
        .await?;
    adb.shell("sync").await?;
    let actual = adb.shell("settings get secure android_id").await?;
    if actual.trim() != id {
        return Err(MikoError::unexpected("Android ID could not be read back"));
    }
    Ok(json!({"android_id": id}))
}
