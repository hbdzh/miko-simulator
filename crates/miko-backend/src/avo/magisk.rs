//! Patch the device's init_boot with the official Magisk APK inside Android.

use std::path::{Path, PathBuf};
use std::time::Duration;

use miko_adb::{Adb, InstallOptions, shell_quote};
use miko_core::{Cancel, MikoError, MikoResult};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use tokio::process::Command;
use tokio::time::{Instant, sleep};

use super::{Instance, LaunchSpec};

#[derive(Deserialize)]
struct Pins {
    magisk: Vec<Release>,
}

#[derive(Deserialize)]
struct Release {
    version: String,
    url: String,
    sha256: String,
}

// Run the APK's own patch script, as Avo does. The host never writes the image.
const PATCH: &str = r#"
set -e
unzip -oq magisk.apk 'assets/*' 'lib/arm64-v8a/*'
for tool in magiskboot magiskinit magisk init-ld; do
    cp "lib/arm64-v8a/lib$tool.so" "$tool"
    chmod 755 "$tool"
done
cp assets/boot_patch.sh assets/util_functions.sh assets/stub.apk .
BOOTMODE=true KEEPVERITY=true KEEPFORCEENCRYPT=true sh ./boot_patch.sh init_boot.img
chmod 644 new-boot.img
if [ ! -d /data/adb/magisk ]; then
    mkdir -p -m 700 /data/adb
    envdir=$(mktemp -d /data/adb/miko-magisk.XXXXXX)
    trap 'rm -rf "$envdir"' EXIT
    cp assets/*.sh assets/stub.apk "$envdir/"
    cp -r assets/chromeos "$envdir/"
    for file in lib/arm64-v8a/lib*.so; do
        name=${file##*/lib}
        cp "$file" "$envdir/${name%.so}"
    done
    chmod -R 755 "$envdir"
    mv "$envdir" /data/adb/magisk
fi
"#;

const SHELL_POLICY: &str = r#"
m=/debug_ramdisk/magisk
[ -x "$m" ] || m=magisk
"$m" --sqlite 'REPLACE INTO policies (uid,policy,until,logging,notification) VALUES(2000,2,0,0,0)' >/dev/null && "$m" -v
"#;

fn io(error: impl std::fmt::Display) -> MikoError {
    MikoError::root_failed(format!("preparing Magisk init_boot: {error}"))
}

fn digest(path: &Path) -> std::io::Result<String> {
    std::fs::read(path).map(|bytes| hex::encode(Sha256::digest(bytes)))
}

pub(super) async fn start(spec: &LaunchSpec, cancel: &Cancel) -> MikoResult<Instance> {
    let pins: Pins =
        toml::from_str(include_str!("../../../../assets/magisk-pins.toml")).map_err(io)?;
    let release = pins
        .magisk
        .first()
        .ok_or_else(|| io("missing Magisk release pin"))?;
    let source = spec.image_dir.join("init_boot.img");
    let disks = spec.device_dir.join("disks");
    let patched = disks.join(format!(
        "init_boot-magisk-{}-{}.img",
        release.version,
        digest(&source).map_err(io)?
    ));
    if !patched.is_file() {
        let apk = download(&spec.cache_dir.join("magisk"), release).await?;
        cancel.check()?;
        let stock = Instance::boot(spec, None, cancel).await?;
        let result = patch(&stock.adb()?, &source, &apk, &patched, cancel).await;
        stock.stop().await;
        result?;
    }

    cancel.check()?;
    let rooted = Instance::boot(spec, Some(&patched), cancel).await?;
    if let Err(error) = allow_shell(&rooted.adb()?, &release.version, cancel).await {
        rooted.stop().await;
        return Err(error);
    }
    Ok(rooted)
}

async fn download(cache: &Path, release: &Release) -> MikoResult<PathBuf> {
    let apk = cache.join(format!("Magisk-v{}.apk", release.version));
    if digest(&apk).is_ok_and(|hash| hash == release.sha256) {
        return Ok(apk);
    }
    std::fs::create_dir_all(cache).map_err(io)?;
    let file = tempfile::NamedTempFile::new_in(cache).map_err(io)?;
    let output = Command::new("/usr/bin/curl")
        .args([
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--max-time",
            "120",
            "--output",
        ])
        .arg(file.path())
        .arg(&release.url)
        .kill_on_drop(true)
        .output()
        .await
        .map_err(io)?;
    if !output.status.success() {
        return Err(io(format!(
            "downloading Magisk: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    if digest(file.path()).map_err(io)? != release.sha256 {
        return Err(io("Magisk APK SHA-256 does not match the pinned release"));
    }
    file.persist(&apk).map_err(io)?;
    Ok(apk)
}

async fn patch(
    adb: &Adb,
    source: &Path,
    apk: &Path,
    output: &Path,
    cancel: &Cancel,
) -> MikoResult<()> {
    let adb = adb.clone().with_timeout(Duration::from_secs(120));
    let remote = adb
        .shell("mktemp -d /data/local/tmp/miko-root.XXXXXX")
        .await?;
    let remote = remote.trim();
    let dir = shell_quote(remote);
    let result = async {
        adb.push(source, &format!("{remote}/init_boot.img")).await?;
        adb.push(apk, &format!("{remote}/magisk.apk")).await?;
        cancel.check()?;
        let patch = format!("cd {dir}\n{PATCH}");
        adb.shell(&format!("su 0 sh -c {}", shell_quote(&patch)))
            .await?;
        let file = tempfile::NamedTempFile::new_in(
            output
                .parent()
                .ok_or_else(|| io("missing device disk directory"))?,
        )
        .map_err(io)?;
        adb.pull(&format!("{remote}/new-boot.img"), file.path())
            .await?;
        let image = std::fs::read(file.path()).map_err(io)?;
        if image.len() <= 4096 || !image.starts_with(b"ANDROID!") {
            return Err(io("Magisk returned an invalid boot image"));
        }
        cancel.check()?;
        adb.install(
            apk,
            InstallOptions {
                replace: true,
                ..InstallOptions::default()
            },
        )
        .await?;
        adb.sync().await?;
        file.as_file().sync_all().map_err(io)?;
        file.persist(output).map_err(io)?;
        Ok(())
    }
    .await;
    let _ = adb.shell(&format!("su 0 rm -rf {dir}")).await;
    result
}

async fn allow_shell(adb: &Adb, version: &str, cancel: &Cancel) -> MikoResult<()> {
    let verify = |result: &str| result.trim().split(':').next() == Some(version);
    let command = format!(
        "timeout 3 sh -c {}",
        shell_quote(&super::root_command(SHELL_POLICY))
    );
    if adb
        .shell(&command)
        .await
        .is_ok_and(|result| verify(&result))
    {
        return Ok(());
    }
    // A configured Magisk manager may intercept su. Temporarily use ADB's
    // existing debug root to allow only the Android shell UID, then restore it.
    adb.root().await?;
    wait_for_adbd(adb, "0", cancel).await?;
    let result = adb.shell(SHELL_POLICY).await;
    adb.unroot().await?;
    wait_for_adbd(adb, "2000", cancel).await?;
    if verify(&result?) {
        Ok(())
    } else {
        Err(io("Magisk did not start from the patched init_boot"))
    }
}

async fn wait_for_adbd(adb: &Adb, uid: &str, cancel: &Cancel) -> MikoResult<()> {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        cancel.check()?;
        if adb.reconnect_device().await.is_ok()
            && adb
                .shell("id -u")
                .await
                .is_ok_and(|value| value.trim() == uid)
        {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(io(
                "ADB did not reconnect after changing its debug root mode",
            ));
        }
        sleep(Duration::from_millis(350)).await;
    }
}
