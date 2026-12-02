//! Camera provider compatibility for the Android 16 Cuttlefish image.
//!
//! The provider is obtained at runtime from Google's public AOSP build. No
//! Android image or guest component is included in the application bundle.

use std::io::{Cursor, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use miko_adb::Adb;
use miko_core::{MikoError, MikoResult};
use sha2::{Digest, Sha256};
use tokio::task::JoinHandle;

const API: &str = "https://androidbuild-pa.googleapis.com/v4/builds/16644040/aosp_cf_arm64_only_phone-userdebug/attempts/latest/artifacts/aosp_cf_arm64_only_phone-target_files-16644040.zip/url";
// Public Android Build API key used by Google's Cuttlefish tools.
const KEY: &str = "X-goog-api-key: AIzaSyBIelMvbjtNkpa5O96eqbm_IuSUA5WsO14";
const SIZE: u64 = 2_223_018_844;
const APEX: &str = "VENDOR/apex/com.google.emulated.camera.provider.hal.v4l2.apex";
const HASH: &str = "41f2385491171eeefcb9287f6e47ac9878e5f63ab8090e355aacc5380cd13fc1";
const PAYLOAD_HASH: &str = "95d3ad122305e8ca46529d0852549342a188c86b2ecf60c7ee1da04d98b9ba3f";
const ROOT: &str = "/data/local/tmp/miko-camera-16";
const MANIFEST: &str = "/vendor/etc/vintf/manifest/miko-external-camera.xml";

fn error(message: impl std::fmt::Display) -> MikoError {
    MikoError::sdk(format!("Android 16 camera: {message}"))
}

fn curl(args: &[&str]) -> MikoResult<Vec<u8>> {
    let out = Command::new("/usr/bin/curl")
        .args([
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "20",
            "--max-time",
            "90",
        ])
        .args(args)
        .output()
        .map_err(error)?;
    if !out.status.success() {
        return Err(error("could not download the official camera component"));
    }
    Ok(out.stdout)
}

/// A cached range reader allows extracting one APEX without downloading the
/// complete multi-gigabyte AOSP target-files archive.
struct RemoteZip {
    url: String,
    pos: u64,
    start: u64,
    cache: Vec<u8>,
}

impl Read for RemoteZip {
    fn read(&mut self, output: &mut [u8]) -> std::io::Result<usize> {
        if self.pos >= SIZE || output.is_empty() {
            return Ok(0);
        }
        if self.pos < self.start || self.pos >= self.start + self.cache.len() as u64 {
            self.start = self.pos;
            let end = (self.start + 4 * 1024 * 1024).min(SIZE) - 1;
            let range = format!("{}-{end}", self.start);
            self.cache = curl(&["--range", &range, &self.url])
                .map_err(|e| std::io::Error::other(e.message))?;
            if self.cache.len() as u64 != end - self.start + 1 {
                return Err(std::io::Error::other("invalid HTTP range response"));
            }
        }
        let offset = (self.pos - self.start) as usize;
        let count = output.len().min(self.cache.len() - offset);
        output[..count].copy_from_slice(&self.cache[offset..offset + count]);
        self.pos += count as u64;
        Ok(count)
    }
}

impl Seek for RemoteZip {
    fn seek(&mut self, from: SeekFrom) -> std::io::Result<u64> {
        let pos = match from {
            SeekFrom::Start(p) => i128::from(p),
            SeekFrom::End(p) => i128::from(SIZE) + i128::from(p),
            SeekFrom::Current(p) => i128::from(self.pos) + i128::from(p),
        };
        self.pos = u64::try_from(pos).map_err(|_| std::io::Error::other("invalid zip offset"))?;
        Ok(self.pos)
    }
}

fn payload(cache: &Path) -> MikoResult<PathBuf> {
    let path = cache.join("camera-16").join("aosp-16644040-payload.img");
    if std::fs::read(&path).is_ok_and(|data| hex::encode(Sha256::digest(data)) == PAYLOAD_HASH) {
        return Ok(path);
    }
    let response: serde_json::Value =
        serde_json::from_slice(&curl(&["-H", KEY, API])?).map_err(error)?;
    let url = response["signedUrl"]
        .as_str()
        .filter(|v| v.starts_with("https://"))
        .ok_or_else(|| error("official build has no download link"))?;
    let mut zip = zip::ZipArchive::new(RemoteZip {
        url: url.into(),
        pos: 0,
        start: 0,
        cache: Vec::new(),
    })
    .map_err(error)?;
    let mut apex = Vec::new();
    zip.by_name(APEX)
        .map_err(error)?
        .read_to_end(&mut apex)
        .map_err(error)?;
    if hex::encode(Sha256::digest(&apex)) != HASH {
        return Err(error("camera component checksum mismatch"));
    }
    let mut archive = zip::ZipArchive::new(Cursor::new(apex)).map_err(error)?;
    let mut bytes = Vec::new();
    archive
        .by_name("apex_payload.img")
        .map_err(error)?
        .read_to_end(&mut bytes)
        .map_err(error)?;
    if hex::encode(Sha256::digest(&bytes)) != PAYLOAD_HASH {
        return Err(error("camera payload checksum mismatch"));
    }
    let dir = path
        .parent()
        .ok_or_else(|| error("invalid camera cache path"))?;
    std::fs::create_dir_all(dir).map_err(error)?;
    let mut file = tempfile::NamedTempFile::new_in(dir).map_err(error)?;
    std::io::Write::write_all(&mut file, &bytes).map_err(error)?;
    file.persist(&path).map_err(error)?;
    Ok(path)
}

pub(super) async fn has_manifest(adb: &Adb) -> MikoResult<bool> {
    Ok(adb
        .shell_status(&format!(
            "test -f {MANIFEST} && test -f /vendor/etc/permissions/miko-camera-features.xml"
        ))
        .await?
        .0
        == 0)
}

pub(super) async fn download(cache: &Path) -> MikoResult<()> {
    let cache = cache.to_owned();
    tokio::task::spawn_blocking(move || payload(&cache))
        .await
        .map_err(error)??;
    Ok(())
}

/// Prepare Android's standard overlayfs. Returns true if a reboot is needed
/// before the caller can install the VINTF declaration.
pub(super) async fn remount(adb: &Adb) -> MikoResult<bool> {
    for attempt in 0..3 {
        match adb.root().await {
            Ok(()) => break,
            Err(error)
                if attempt < 2 && error.message.contains("unable to connect for root: closed") =>
            {
                tokio::time::sleep(Duration::from_millis(500)).await;
                adb.reconnect_device().await?;
            }
            Err(error) => return Err(error),
        }
    }
    let ready = adb.raw(&["wait-for-device"]).await?;
    if !ready.success() {
        return Err(error(ready.stderr));
    }
    let out = adb.raw(&["remount"]).await?;
    let text = format!("{}{}", out.stdout, out.stderr);
    let restart = text.to_ascii_lowercase().contains("reboot");
    if !out.success() || (!restart && !text.contains("Remount succeeded")) {
        return Err(error(format!("adb remount: {}", text.trim())));
    }
    Ok(restart)
}

pub(super) async fn install_manifest(adb: &Adb) -> MikoResult<()> {
    let script = format!(
        r#"set -e
cat > {MANIFEST} <<'EOF'
<manifest version="9.0" type="device"><hal format="aidl"><name>android.hardware.camera.provider</name><fqname>ICameraProvider/external/0</fqname></hal></manifest>
EOF
cat > /vendor/etc/permissions/miko-camera-features.xml <<'EOF'
<permissions><feature name="android.hardware.camera"/><feature name="android.hardware.camera.any"/><feature name="android.hardware.camera.front"/><feature name="android.hardware.camera.autofocus"/></permissions>
EOF
restorecon {MANIFEST} /vendor/etc/permissions/miko-camera-features.xml
sync"#
    );
    adb.shell(&script).await?;
    Ok(())
}

pub(super) async fn start(adb: &Adb, cache: &Path) -> MikoResult<JoinHandle<()>> {
    let cache = cache.to_owned();
    let image = tokio::task::spawn_blocking(move || payload(&cache))
        .await
        .map_err(error)??;
    adb.shell(&super::root_command(&format!(
        "mkdir -p {ROOT}/apex {ROOT}/lib64"
    )))
    .await?;
    adb.push(&image, &format!("{ROOT}/payload.img")).await?;
    let script = format!(
        r#"set -e
loop=$(losetup -f)
losetup "$loop" {ROOT}/payload.img
mount -t ext4 -o ro "$loop" {ROOT}/apex
cp -a {ROOT}/apex/lib64/. {ROOT}/lib64/
cp /system/lib64/libcamera_metadata.so {ROOT}/lib64/
"#
    );
    adb.shell(&super::root_command(&script)).await?;
    let script = include_str!("../../guest/avo-camera.sh").replace(
        "binary=/apex/com.google.emulated.camera.provider.hal/lib64/camera.device-external-impl.so",
        &format!("binary={ROOT}/apex/lib64/camera.device-external-impl.so"),
    );
    let (patch, _) = script
        .split_once("chcon ")
        .ok_or_else(|| error("camera patch is invalid"))?;
    let patch = format!("{patch}\ncp \"$staged\" {ROOT}/lib64/camera.device-external-impl.so\n");
    adb.shell(&super::root_command(&patch)).await?;
    let command = format!(
        "su 0 env LD_LIBRARY_PATH={ROOT}/lib64 {ROOT}/apex/bin/hw/android.hardware.camera.provider-V1-external-service"
    );
    let mut child = adb.spawn_with_stdio(&["shell", &command])?;
    for _ in 0..40 {
        if child.try_wait().map_err(error)?.is_some() {
            return Err(error("camera service exited"));
        }
        if adb
            .shell("service check android.hardware.camera.provider.ICameraProvider/external/0")
            .await
            .is_ok_and(|s| s.trim().ends_with(": found"))
        {
            let adb = adb.clone();
            return Ok(tokio::spawn(async move {
                loop {
                    let _ = child.wait().await;
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    loop {
                        match adb.spawn_with_stdio(&["shell", &command]) {
                            Ok(next) => {
                                child = next;
                                break;
                            }
                            Err(_) => tokio::time::sleep(Duration::from_secs(1)).await,
                        }
                    }
                    for _ in 0..40 {
                        if child.try_wait().ok().flatten().is_some() {
                            break;
                        }
                        if adb.shell("service check android.hardware.camera.provider.ICameraProvider/external/0")
                            .await.is_ok_and(|s| s.trim().ends_with(": found")) {
                            let _ = adb.shell(&super::root_command("setprop ctl.restart cameraserver")).await;
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(250)).await;
                    }
                }
            }));
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    Err(error("camera service did not register"))
}
