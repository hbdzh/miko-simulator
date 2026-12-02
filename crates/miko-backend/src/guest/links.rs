//! Provision the Android web intent handler and identify its logcat writer.

use std::path::Path;

use miko_adb::{Adb, InstallOptions, shell_quote};
use miko_core::{MikoError, MikoResult};

use crate::avo::root_command;

const PACKAGE: &str = "miko.guest.links";
const ROLE: &str = "android.app.role.BROWSER";
const PREVIOUS: &str = "miko_links_previous_browser";

async fn browser(adb: &Adb) -> MikoResult<Option<String>> {
    let output = adb
        .shell(&root_command(&format!("cmd role get-role-holders {ROLE}")))
        .await?;
    Ok(output
        .split(|c: char| c.is_whitespace() || matches!(c, '[' | ']' | ','))
        .find(|word| {
            word.contains('.')
                && word
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_'))
        })
        .map(str::to_owned))
}

pub(super) async fn configure(adb: &Adb, runtime: &Path, enabled: bool) -> MikoResult<Option<u32>> {
    let (status, _) = adb.shell_status(&format!("pm path {PACKAGE}")).await?;
    if !enabled {
        if status != 0 {
            return Ok(None);
        }
        if browser(adb).await?.as_deref() == Some(PACKAGE) {
            let previous = adb
                .shell(&format!("settings get global {PREVIOUS}"))
                .await?;
            let previous = previous.trim();
            if previous != "null" && !previous.is_empty() {
                let _ = adb
                    .shell(&root_command(&format!(
                        "cmd role add-role-holder {ROLE} {}",
                        shell_quote(previous)
                    )))
                    .await;
            }
        }
        adb.shell(&format!("pm uninstall {PACKAGE}")).await?;
        adb.shell(&format!("settings delete global {PREVIOUS}"))
            .await?;
        return Ok(None);
    }

    if status != 0 {
        let path = runtime.join("miko-links.apk");
        tokio::fs::write(&path, include_bytes!("../../guest/links/links.apk"))
            .await
            .map_err(super::guest_io)?;
        adb.install(&path, InstallOptions::default()).await?;
    }
    let previous = browser(adb).await?;
    if previous.as_deref() != Some(PACKAGE) {
        if let Some(previous) = previous {
            adb.shell(&format!(
                "settings put global {PREVIOUS} {}",
                shell_quote(&previous)
            ))
            .await?;
        }
        adb.shell(&root_command(&format!(
            "cmd role add-role-holder {ROLE} {PACKAGE}"
        )))
        .await?;
        if browser(adb).await?.as_deref() != Some(PACKAGE) {
            return Err(MikoError::sdk(
                "Android did not assign miko Links as the browser",
            ));
        }
    }

    let output = adb.shell(&format!("pm list packages -U {PACKAGE}")).await?;
    output
        .lines()
        .find_map(|line| {
            line.strip_prefix(&format!("package:{PACKAGE} uid:"))?
                .trim()
                .parse()
                .ok()
        })
        .map(Some)
        .ok_or_else(|| MikoError::sdk("Android did not report the miko Links UID"))
}
