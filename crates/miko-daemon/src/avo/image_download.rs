//! Download public AOSP Cuttlefish builds without distributing an image.

use miko_core::{MikoError, MikoResult, provider::CallCtx};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use std::{
    io::{Read, Write},
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::process::Command;

const API: &str = "https://androidbuild-pa.googleapis.com/v4";
// Public Android Build API key used by Google's Cuttlefish tool.
const KEY: &str = "AIzaSyBIelMvbjtNkpa5O96eqbm_IuSUA5WsO14";
const BRANCH: &str = "aosp-android-latest-release";
const TARGET: &str = "aosp_cf_arm64_only_phone-userdebug";
const PRODUCT: &str = "aosp_cf_arm64_only_phone";
const FILES: &[&str] = &[
    "boot.img",
    "init_boot.img",
    "vendor_boot.img",
    "super.img",
    "userdata.img",
    "vbmeta.img",
    "vbmeta_system.img",
    "vbmeta_system_dlkm.img",
    "vbmeta_vendor_dlkm.img",
    "android-info.txt",
    "fastboot-info.txt",
    "cuttlefish_example_custom.img",
];

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Install {
    pub build: String,
}
#[derive(Serialize)]
pub(super) struct Offer {
    pub build: String,
    pub version: String,
    pub api: u32,
    pub size_bytes: u64,
}

fn sdk(error: impl std::fmt::Display) -> MikoError {
    MikoError::sdk(format!("Android image download: {error}"))
}

async fn fetch(url: &str, api: bool) -> MikoResult<Vec<u8>> {
    if !url.starts_with("https://") {
        return Err(sdk("invalid download URL"));
    }
    let mut command = Command::new("/usr/bin/curl");
    command.args([
        "--fail",
        "--silent",
        "--location",
        "--proto",
        "=https",
        "--proto-redir",
        "=https",
        "--connect-timeout",
        "20",
        "--max-time",
        "45",
    ]);
    if api {
        command.args(["-H", &format!("X-goog-api-key: {KEY}")]);
    }
    let out = command
        .arg(url)
        .kill_on_drop(true)
        .output()
        .await
        .map_err(sdk)?;
    if !out.status.success() {
        return Err(sdk("could not reach the official Android build service"));
    }
    Ok(out.stdout)
}
async fn json_api(path: &str) -> MikoResult<serde_json::Value> {
    serde_json::from_slice(&fetch(&format!("{API}/{path}"), true).await?).map_err(sdk)
}
fn checked_build(build: &str) -> MikoResult<()> {
    if build.is_empty() || build.len() > 16 || !build.bytes().all(|c| c.is_ascii_digit()) {
        return Err(MikoError::usage("invalid Android build number"));
    }
    Ok(())
}
async fn signed(build: &str, artifact: &str) -> MikoResult<String> {
    let value = json_api(&format!(
        "builds/{build}/{TARGET}/attempts/latest/artifacts/{artifact}/url"
    ))
    .await?;
    value["signedUrl"]
        .as_str()
        .filter(|url| url.starts_with("https://"))
        .map(str::to_string)
        .ok_or_else(|| sdk("the build has no download link"))
}
async fn metadata(build: &str) -> MikoResult<(u64, String)> {
    checked_build(build)?;
    let artifact = format!("{PRODUCT}-img-{build}.zip");
    let pattern = artifact.replace('.', "%5C.");
    let value = json_api(&format!(
        "builds/{build}/{TARGET}/attempts/latest/artifacts?pageSize=10&nameRegexp=%5E{pattern}%24"
    ))
    .await?;
    let item = value["artifacts"]
        .as_array()
        .and_then(|items| items.iter().find(|item| item["name"] == artifact))
        .ok_or_else(|| sdk("the selected image is no longer available"))?;
    let size = item["size"]
        .as_str()
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|n| *n > 0)
        .ok_or_else(|| sdk("image size is unavailable"))?;
    let md5 = item["md5"]
        .as_str()
        .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or_else(|| sdk("image checksum is unavailable"))?
        .to_ascii_lowercase();
    Ok((size, md5))
}
pub(super) async fn offer() -> MikoResult<Offer> {
    let builds = json_api(&format!("builds?buildAttemptStatus=complete&buildType=submitted&pageSize=1&successful=true&branches={BRANCH}&targets={TARGET}")).await?;
    let build = builds["builds"][0]["buildId"]
        .as_str()
        .ok_or_else(|| sdk("no current Cuttlefish build"))?;
    checked_build(build)?;
    let (size_bytes, _) = metadata(build).await?;
    let prop_url = signed(build, "build.prop").await?;
    let properties = String::from_utf8(fetch(&prop_url, false).await?).map_err(sdk)?;
    let prop = |name: &str| properties.lines().find_map(|line| line.strip_prefix(name));
    let version = prop("ro.build.version.release=")
        .filter(|s| s.bytes().all(|b| b.is_ascii_digit() || b == b'.'))
        .ok_or_else(|| sdk("Android version is unavailable"))?
        .to_string();
    let api = prop("ro.build.version.sdk=")
        .and_then(|s| s.parse::<u32>().ok())
        .filter(|n| *n >= 36)
        .ok_or_else(|| sdk("unsupported Android API version"))?;
    Ok(Offer {
        build: build.to_string(),
        version,
        api,
        size_bytes,
    })
}

async fn download(ctx: &CallCtx, url: &str, path: &Path, size: u64) -> MikoResult<()> {
    let mut child = Command::new("/usr/bin/curl")
        .args([
            "--fail",
            "--silent",
            "--location",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "20",
            "--retry",
            "2",
            "--output",
        ])
        .arg(path)
        .arg(url)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(sdk)?;
    loop {
        if ctx.cancel.is_cancelled() {
            let _ = child.kill().await;
            return ctx.cancel.check();
        }
        let done = tokio::fs::metadata(path)
            .await
            .map(|m| m.len())
            .unwrap_or(0)
            .min(size);
        ctx.report_bytes(
            Some((done as f64 / size as f64 * 0.75) as f32),
            "Downloading the Android image",
            done,
            size,
        );
        if let Some(status) = child.try_wait().map_err(sdk)? {
            if !status.success() {
                return Err(sdk("download failed; check your network and try again"));
            }
            if tokio::fs::metadata(path).await.map_err(sdk)?.len() != size {
                return Err(sdk("downloaded image has an unexpected size"));
            }
            return Ok(());
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

fn require_space(path: &Path, needed: u64) -> MikoResult<()> {
    let out = std::process::Command::new("/bin/df")
        .arg("-Pk")
        .arg(path)
        .output()
        .map_err(sdk)?;
    let text = String::from_utf8_lossy(&out.stdout);
    let available = text
        .lines()
        .last()
        .and_then(|line| line.split_whitespace().nth(3))
        .and_then(|value| value.parse::<u64>().ok())
        .map(|blocks| blocks.saturating_mul(1024))
        .ok_or_else(|| sdk("cannot check available disk space"))?;
    if available < needed {
        return Err(sdk("not enough disk space for the image"));
    }
    Ok(())
}

fn unpack(ctx: &CallCtx, zip_path: &Path, dest: &Path) -> MikoResult<()> {
    let file = std::fs::File::open(zip_path).map_err(sdk)?;
    let mut zip = zip::ZipArchive::new(file).map_err(sdk)?;
    let total: u64 = FILES
        .iter()
        .filter_map(|name| zip.by_name(name).ok().map(|f| f.size()))
        .sum();
    require_space(dest, total.saturating_add(1024 * 1024 * 1024))?;
    let mut done = 0u64;
    let mut reported = 0u64;
    for name in FILES {
        ctx.cancel.check()?;
        let mut entry = match zip.by_name(name) {
            Ok(e) => e,
            Err(_) => continue,
        };
        if !entry.is_file() || entry.unix_mode().is_some_and(|m| m & 0o170000 == 0o120000) {
            return Err(sdk("invalid image archive entry"));
        }
        let mut out = std::fs::File::create(dest.join(name)).map_err(sdk)?;
        let mut buf = vec![0u8; 1024 * 1024];
        loop {
            ctx.cancel.check()?;
            let n = entry.read(&mut buf).map_err(sdk)?;
            if n == 0 {
                break;
            }
            out.write_all(&buf[..n]).map_err(sdk)?;
            done += n as u64;
            if total > 0 && (done.saturating_sub(reported) >= 32 * 1024 * 1024 || done == total) {
                reported = done;
                ctx.report(
                    Some(0.80 + (done as f64 / total as f64 * 0.19) as f32),
                    "Unpacking the Android image",
                );
            }
        }
    }
    miko_sdk::cuttlefish::validate_image(dest)?;
    Ok(())
}

pub(super) async fn install(
    ctx: &CallCtx,
    build: &str,
    root: PathBuf,
) -> MikoResult<serde_json::Value> {
    checked_build(build)?;
    let current = offer().await?;
    if current.build != build {
        return Err(MikoError::usage(
            "the available image changed; refresh the image list",
        ));
    }
    let (size, expected) = metadata(build).await?;
    tokio::fs::create_dir_all(&root).await.map_err(sdk)?;
    require_space(
        &root,
        size.saturating_mul(3).saturating_add(1024 * 1024 * 1024),
    )?;
    let destination = root.join(format!("android-{}-{build}", current.version));
    if destination.exists() {
        return Err(MikoError::busy("this image is already installed"));
    }
    let stage = tempfile::Builder::new()
        .prefix(".miko-image-")
        .tempdir_in(&root)
        .map_err(sdk)?;
    let archive = stage.path().join("image.zip");
    let artifact = format!("{PRODUCT}-img-{build}.zip");
    let link = signed(build, &artifact).await?;
    download(ctx, &link, &archive, size).await?;
    ctx.cancel.check()?;
    ctx.report(Some(0.76), "Verifying the Android image");
    let output = Command::new("/sbin/md5")
        .arg("-q")
        .arg(&archive)
        .kill_on_drop(true)
        .output()
        .await
        .map_err(sdk)?;
    if !output.status.success() || String::from_utf8_lossy(&output.stdout).trim() != expected {
        return Err(sdk("image checksum did not match the official build"));
    }
    let context = ctx.clone();
    let source = archive.clone();
    let directory = stage.path().to_path_buf();
    tokio::task::spawn_blocking(move || unpack(&context, &source, &directory))
        .await
        .map_err(sdk)??;
    ctx.cancel.check()?;
    tokio::fs::remove_file(&archive).await.map_err(sdk)?;
    tokio::fs::write(stage.path().join("manifest.json"), serde_json::to_vec(&serde_json::json!({"build":build,"version":current.version,"api":current.api,"source":"AOSP Android Build"})).map_err(sdk)?).await.map_err(sdk)?;
    tokio::fs::rename(stage.path(), &destination)
        .await
        .map_err(sdk)?;
    Ok(
        serde_json::json!({"path":destination,"build":build,"version":current.version,"api":current.api}),
    )
}
