//! Magisk's per-device automatic response to superuser requests.

use miko_adb::{Adb, shell_quote};
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;

const PACKAGE: &str = "com.topjohnwu.magisk";
const DIR: &str = "/data/user_de/0/com.topjohnwu.magisk/shared_prefs";
const PREFS: &str =
    "/data/user_de/0/com.topjohnwu.magisk/shared_prefs/com.topjohnwu.magisk_preferences.xml";
const KEY: &str = "su_auto_response";

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Set {
    pub device: String,
    pub enabled: bool,
}

async fn read(adb: &Adb) -> MikoResult<String> {
    let script = format!("if [ -f {PREFS} ]; then cat {PREFS}; else printf '%s' '<map />'; fi");
    adb.shell(&format!("su 0 sh -c {}", shell_quote(&script)))
        .await
}

fn edit(xml: &str, value: &str) -> MikoResult<String> {
    let doc = roxmltree::Document::parse(xml)
        .map_err(|e| MikoError::root_failed(format!("reading Magisk preferences: {e}")))?;
    let map = doc.root_element();
    if map.tag_name().name() != "map" {
        return Err(MikoError::root_failed("invalid Magisk preferences"));
    }
    let entry = format!("<string name=\"{KEY}\">{value}</string>");
    let mut out = xml.to_owned();
    if let Some(node) = map
        .children()
        .find(|node| node.is_element() && node.attribute("name") == Some(KEY))
    {
        out.replace_range(node.range(), &entry);
    } else if let Some(close) = xml.rfind("</map>") {
        out.insert_str(close, &format!("    {entry}\n"));
    } else {
        out.replace_range(map.range(), &format!("<map>\n    {entry}\n</map>"));
    }
    Ok(out)
}

pub(super) async fn enabled(adb: &Adb) -> MikoResult<bool> {
    let xml = read(adb).await?;
    let doc = roxmltree::Document::parse(&xml)
        .map_err(|e| MikoError::root_failed(format!("reading Magisk preferences: {e}")))?;
    Ok(doc.root_element().children().any(|node| {
        node.is_element() && node.attribute("name") == Some(KEY) && node.text() == Some("2")
    }))
}

pub(super) async fn set(adb: &Adb, enabled: bool) -> MikoResult<()> {
    adb.shell(&format!("am force-stop {PACKAGE}")).await?;
    let current = read(adb).await?;
    let updated = edit(&current, if enabled { "2" } else { "0" })?;
    let script = format!(
        "set -e; test -d /data/user_de/0/{PACKAGE}; mkdir -p {DIR}; t={PREFS}.miko-tmp; printf %s {} > \"$t\"; owner=$(stat -c %u:%g /data/user_de/0/{PACKAGE}); chown \"$owner\" {DIR} \"$t\"; chmod 660 \"$t\"; mv -f \"$t\" {PREFS}; restorecon -RF {DIR}; sync",
        shell_quote(&updated)
    );
    adb.shell(&format!("su 0 sh -c {}", shell_quote(&script)))
        .await?;
    if self::enabled(adb).await? != enabled {
        return Err(MikoError::root_failed(
            "Magisk did not save its Root authorization setting",
        ));
    }
    Ok(())
}
