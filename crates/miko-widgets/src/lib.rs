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
                if bundle::is_bundle(&p.apk) {
                    let package = bundle::install(ctx, &adb, p.apk.clone(), options).await?;
                    return Ok(json!({"installed": p.apk, "package": package}));
                }
                adb.install(&p.apk, options).await?;
                Ok(json!({"installed": p.apk}))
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
            _ => apps::call(ctx, method, params).await,
        }
    }
}
