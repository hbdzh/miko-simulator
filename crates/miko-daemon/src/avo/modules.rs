//! Install a checked Magisk module into one running guest.

use miko_adb::{Adb, shell_quote};
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;
use std::{fs::File, io::Read, path::PathBuf, time::Duration};
use uuid::Uuid;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Install {
    pub device: String,
    /// Path to a Magisk module ZIP on the Mac.
    pub path: PathBuf,
}

pub(super) fn inspect(path: &std::path::Path) -> MikoResult<String> {
    let file =
        File::open(path).map_err(|e| MikoError::usage(format!("cannot open module ZIP: {e}")))?;
    let mut zip = zip::ZipArchive::new(file)
        .map_err(|e| MikoError::usage(format!("invalid module ZIP: {e}")))?;
    if zip
        .file_names()
        .any(|entry| entry.is_ok_and(|name| name.starts_with("riru/")))
    {
        return Err(MikoError::usage("Riru modules are not supported"));
    }
    let prop = zip
        .by_name("module.prop")
        .map_err(|_| MikoError::usage("module.prop must be at the root of the ZIP"))?;
    if prop.size() > 64 * 1024 {
        return Err(MikoError::usage("module.prop is too large"));
    }
    let mut text = String::new();
    prop.take(64 * 1024)
        .read_to_string(&mut text)
        .map_err(|e| MikoError::usage(format!("invalid module.prop: {e}")))?;
    let id = text
        .lines()
        .find_map(|line| {
            let (key, value) = line.trim_start_matches('\u{feff}').split_once('=')?;
            (key.trim() == "id").then(|| value.trim())
        })
        .ok_or_else(|| MikoError::usage("module.prop has no module id"))?;
    let mut chars = id.chars();
    if id.len() < 3
        || !chars.next().is_some_and(|c| c.is_ascii_alphabetic())
        || !chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        || id.to_ascii_lowercase().starts_with("miko_")
        || id == "riru-core"
    {
        return Err(MikoError::usage("invalid or reserved Magisk module id"));
    }
    Ok(id.to_string())
}

pub(super) async fn install(adb: Adb, path: &std::path::Path, id: &str) -> MikoResult<()> {
    let adb = adb.with_timeout(Duration::from_secs(300));
    let remote = format!("/data/local/tmp/miko-module-{}.zip", Uuid::new_v4());
    adb.push(path, &remote).await?;
    let command = format!("magisk --install-module {}", shell_quote(&remote));
    let result = adb
        .shell(&format!("su 0 sh -c {}", shell_quote(&command)))
        .await;
    let _ = adb.shell(&format!("rm -f {}", shell_quote(&remote))).await;
    result.map_err(|e| MikoError::root_failed(format!("installing Magisk module {id}: {e}")))?;
    let check = format!(
        "test -f /data/adb/modules_update/{id}/module.prop || test -f /data/adb/modules/{id}/module.prop"
    );
    adb.shell(&format!("su 0 sh -c {}", shell_quote(&check)))
        .await
        .map_err(|e| MikoError::root_failed(format!("Magisk did not stage module {id}: {e}")))?;
    adb.sync().await?;
    Ok(())
}
