use miko_adb::Adb;
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};

#[derive(Clone, Copy, PartialEq, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum Charger {
    None,
    Ac,
    Usb,
    Wireless,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Set {
    pub device: String,
    /// Simulated charge between 0 and 100 percent.
    #[schemars(range(max = 100))]
    level: u8,
    charger: Charger,
}

// Avo's MacState.swift overrides BatteryService until dumpsys battery reset.
pub(super) async fn set(adb: &Adb, params: Set) -> MikoResult<Value> {
    let Set { level, charger, .. } = params;
    if level > 100 {
        return Err(MikoError::usage("battery level must be between 0 and 100"));
    }
    let ac = u8::from(charger == Charger::Ac);
    let usb = u8::from(charger == Charger::Usb);
    let wireless = u8::from(charger == Charger::Wireless);
    let status = match charger {
        Charger::None => 3,
        _ if level == 100 => 5,
        _ => 2,
    };
    adb.shell(&format!(
        "dumpsys battery set ac {ac} && dumpsys battery set usb {usb} && dumpsys battery set wireless {wireless} && dumpsys battery set status {status} && dumpsys battery set level {level}"
    )).await?;
    get(adb).await
}

pub(super) async fn reset(adb: &Adb) -> MikoResult<Value> {
    adb.shell("dumpsys battery reset").await?;
    get(adb).await
}

pub(super) async fn get(adb: &Adb) -> MikoResult<Value> {
    let status = adb.shell("dumpsys battery").await?;
    let field = |key: &str| {
        status.lines().find_map(|line| {
            let (name, value) = line.trim().split_once(':')?;
            (name == key).then(|| value.trim())
        })
    };
    let level = field("level")
        .and_then(|value| value.parse::<u8>().ok())
        .ok_or_else(|| MikoError::sdk("Android did not report a battery level"))?;
    let charger = [
        ("AC powered", "ac"),
        ("USB powered", "usb"),
        ("Wireless powered", "wireless"),
    ]
    .into_iter()
    .find_map(|(key, charger)| (field(key) == Some("true")).then_some(charger))
    .unwrap_or("none");
    Ok(json!({"level": level, "charger": charger}))
}
