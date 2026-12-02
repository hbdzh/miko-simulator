//! App and file tools backed by the running Avo device's ADB connection.

use std::path::PathBuf;
use std::sync::Arc;

use async_trait::async_trait;
use miko_adb::InstallOptions;
use miko_core::provider::{CallCtx, CommandProvider, CommandSpec, DeviceParams, parse_params};
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};

pub mod apk;
pub mod apps;
mod bundle;
mod device;
mod game_list;
mod identity;

pub fn provider() -> Arc<dyn CommandProvider> {
    Arc::new(WidgetsProvider)
}

struct WidgetsProvider;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Install {
    device: String,
    /// Path to an APK, XAPK, APKM or APKS file on the Mac.
    apk: PathBuf,
    #[serde(default = "yes")]
    replace: bool,
    #[serde(default)]
    grant_permissions: bool,
    #[serde(default)]
    downgrade: bool,
}

fn yes() -> bool {
    true
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct File {
    device: String,
    local: PathBuf,
    remote: Option<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Logcat {
    device: String,
    lines: Option<u32>,
    #[serde(default)]
    filter: Vec<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct DeveloperOptions {
    device: String,
    show_taps: bool,
    pointer_location: bool,
    layout_bounds: bool,
    animation_scale: f64,
}

#[async_trait]
impl CommandProvider for WidgetsProvider {
    fn name(&self) -> &str {
        "widgets"
    }

    fn commands(&self) -> Vec<CommandSpec> {
        let mut commands = apps::specs();
        commands.extend([
            CommandSpec::new::<Install>(
                "file.install",
                "Install an APK, XAPK, APKM or APKS on Android",
            )
            .long_running()
            .locks_device(),
            CommandSpec::new::<File>("file.push", "Copy a local file to the Android device")
                .long_running()
                .locks_device(),
            CommandSpec::new::<File>("file.pull", "Copy a file from the Android device")
                .long_running(),
            CommandSpec::new::<Logcat>("logcat.dump", "Read the Android log"),
            CommandSpec::new::<DeviceParams>("logcat.clear", "Clear the Android log").destructive(),
            CommandSpec::new::<DeviceParams>("dev.get", "Read Android developer display options"),
            CommandSpec::new::<DeviceParams>(
                "identity.get",
                "Read the Android system ID and available IMEI",
            ),
            CommandSpec::new::<identity::Set>(
                "identity.set",
                "Change installed apps' Android IDs and restart Android",
            )
            .long_running()
            .locks_device(),
            CommandSpec::new::<DeveloperOptions>(
                "dev.set",
                "Set Android developer display options",
            )
            .locks_device(),
        ]);
        commands
    }

    async fn call(&self, ctx: &CallCtx, method: &str, params: Value) -> MikoResult<Value> {
        match method {
            "file.install" => {
                let p: Install = parse_params(params)?;
                let adb = device::target(ctx, &p.device).await?.adb();
                ctx.cancel.check()?;
                let options = InstallOptions {
                    replace: p.replace,
                    grant_permissions: p.grant_permissions,
                    downgrade: p.downgrade,
                };
                let sdk = adb
                    .shell("getprop ro.build.version.sdk")
                    .await?
                    .trim()
                    .parse::<u32>()
                    .map_err(|_| {
                        MikoError::unexpected("unable to read the device Android API level")
                    })?;
                if bundle::is_bundle(&p.apk) {
                    let package = bundle::install(ctx, &adb, p.apk.clone(), options, sdk).await?;
                    ctx.daemon
                        .emit("device.apps.changed", json!({"device": p.device}));
                    return Ok(json!({"installed": p.apk, "package": package}));
                }
                let manifest = apk::read_manifest(&p.apk)?;
                let abis = apk::native_abis(&p.apk)?;
                apk::check_compatibility(manifest.min_sdk, &abis, sdk)?;
                ctx.report(None, "Installing APK");
                adb.install(&p.apk, options).await?;
                ctx.daemon
                    .emit("device.apps.changed", json!({"device": p.device}));
                Ok(json!({"installed": p.apk, "package": manifest.package}))
            }
            "file.push" | "file.pull" => {
                let p: File = parse_params(params)?;
                let adb = device::target(ctx, &p.device).await?.adb();
                ctx.cancel.check()?;
                if method == "file.push" {
                    let remote = p.remote.as_deref().unwrap_or("/sdcard/Download/");
                    adb.push(&p.local, remote).await?;
                } else {
                    let remote = p
                        .remote
                        .ok_or_else(|| MikoError::usage("a remote file path is required"))?;
                    adb.pull(&remote, &p.local).await?;
                }
                Ok(json!({"path": p.local}))
            }
            "logcat.dump" => {
                let p: Logcat = parse_params(params)?;
                let adb = device::target(ctx, &p.device).await?.adb();
                let lines = p.lines.unwrap_or(200).to_string();
                let mut args = vec!["-t", &lines];
                args.extend(p.filter.iter().map(String::as_str));
                Ok(json!({"text":adb.logcat_dump(&args).await?}))
            }
            "logcat.clear" => {
                let p: DeviceParams = parse_params(params)?;
                device::target(ctx, &p.device)
                    .await?
                    .adb()
                    .logcat_clear()
                    .await?;
                Ok(json!({}))
            }
            "identity.set" => identity::set(ctx, parse_params(params)?).await,
            "identity.get" => {
                let p: DeviceParams = parse_params(params)?;
                let adb = device::target(ctx, &p.device).await?.adb();
                let system_id = adb.shell("settings get secure android_id").await?;
                let system_id = system_id.trim();
                let imei = adb
                    .shell("service call iphonesubinfo 1 s16 com.android.shell")
                    .await
                    .ok()
                    .and_then(|dump| {
                        let digits: String = dump
                            .lines()
                            .filter_map(|line| {
                                let start = line.find('\'')?;
                                let end = line.rfind('\'')?;
                                (end > start).then(|| &line[start + 1..end])
                            })
                            .flat_map(str::chars)
                            .filter(char::is_ascii_digit)
                            .collect();
                        (digits.len() == 15).then_some(digits)
                    });
                Ok(
                    json!({"android_id": (!system_id.is_empty() && system_id != "null").then_some(system_id), "imei": imei}),
                )
            }
            "dev.get" => {
                let p: DeviceParams = parse_params(params)?;
                let adb = device::target(ctx, &p.device).await?.adb();
                let taps = adb.shell("settings get system show_touches").await?;
                let pointer = adb.shell("settings get system pointer_location").await?;
                let bounds = adb.getprop("debug.layout").await?;
                let scale = adb
                    .shell("settings get global animator_duration_scale")
                    .await?;
                let animation_scale = scale.trim().parse::<f64>().unwrap_or(1.0);
                Ok(
                    json!({"show_taps": taps.trim() == "1", "pointer_location": pointer.trim() == "1",
                    "layout_bounds": bounds.trim() == "true" || bounds.trim() == "1", "animation_scale": animation_scale}),
                )
            }
            "dev.set" => {
                let p: DeveloperOptions = parse_params(params)?;
                if ![0.0, 0.5, 1.0, 1.5, 2.0, 5.0, 10.0].contains(&p.animation_scale) {
                    return Err(MikoError::usage("invalid animation scale"));
                }
                let adb = device::target(ctx, &p.device).await?.adb();
                adb.shell(&format!(
                    "settings put system show_touches {}",
                    u8::from(p.show_taps)
                ))
                .await?;
                adb.shell(&format!(
                    "settings put system pointer_location {}",
                    u8::from(p.pointer_location)
                ))
                .await?;
                adb.shell(&format!("setprop debug.layout {}", p.layout_bounds))
                    .await?;
                for name in [
                    "window_animation_scale",
                    "transition_animation_scale",
                    "animator_duration_scale",
                ] {
                    adb.shell(&format!("settings put global {name} {}", p.animation_scale))
                        .await?;
                }
                Ok(json!({}))
            }
            _ => apps::call(ctx, method, params).await,
        }
    }
}
