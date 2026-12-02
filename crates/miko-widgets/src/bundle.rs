//! Split APK and OBB selection adapted from Avo's Apache-2.0 PackageInspector.swift.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use miko_adb::{Adb, InstallOptions, shell_quote};
use miko_core::{Cancel, MikoError, MikoResult, provider::CallCtx};
use serde::Deserialize;
use tempfile::TempDir;
use uuid::Uuid;
use zip::ZipArchive;

use crate::apk::read_manifest;

pub(crate) fn is_bundle(path: &Path) -> bool {
    path.extension().is_some_and(|ext| {
        ["xapk", "apkm", "apks"]
            .iter()
            .any(|kind| ext.eq_ignore_ascii_case(kind))
    })
}

struct Bundle {
    _scratch: TempDir,
    package: String,
    apks: Vec<PathBuf>,
    obbs: Vec<Obb>,
    min_sdk: Option<u32>,
    abis: std::collections::BTreeSet<String>,
}

pub(crate) struct Obb {
    pub(crate) name: String,
    pub(crate) local: PathBuf,
}

#[derive(Deserialize)]
struct Metadata {
    #[serde(default)]
    expansions: Vec<Expansion>,
}

#[derive(Deserialize)]
struct Expansion {
    file: String,
    install_path: Option<String>,
}

pub(crate) async fn install(
    ctx: &CallCtx,
    adb: &Adb,
    path: PathBuf,
    options: InstallOptions,
    sdk: u32,
) -> MikoResult<String> {
    ctx.report(None, "Reading the app bundle");
    let cancel = ctx.cancel.clone();
    let bundle = tokio::task::spawn_blocking(move || Bundle::open(&path, &cancel))
        .await
        .map_err(|e| MikoError::unexpected(format!("reading app bundle: {e}")))??;
    crate::apk::check_compatibility(bundle.min_sdk, &bundle.abis, sdk)?;
    install_with_obbs(
        ctx,
        adb,
        &bundle.package,
        &bundle.apks,
        &bundle.obbs,
        options,
    )
    .await?;
    Ok(bundle.package)
}

pub(crate) async fn install_with_obbs(
    ctx: &CallCtx,
    adb: &Adb,
    package: &str,
    apks: &[PathBuf],
    obbs: &[Obb],
    options: InstallOptions,
) -> MikoResult<()> {
    let fresh = if obbs.is_empty() {
        false
    } else {
        let command = format!("pm path {}", shell_quote(package));
        adb.shell_status(&command)
            .await
            .is_ok_and(|(code, output)| code == 1 && output.trim().is_empty())
    };
    ctx.cancel.check()?;
    ctx.report(None, "Installing the app bundle");
    match apks {
        [apk] => adb.install(apk, options).await?,
        apks => adb.install_multiple(apks, options).await?,
    }
    if !obbs.is_empty() {
        ctx.report(None, "Copying OBB data");
        if let Err(error) = copy_obbs(package, obbs, adb, &ctx.cancel).await {
            if fresh && let Err(cleanup) = adb.uninstall(package).await {
                return Err(MikoError::sdk(format!(
                    "copying OBB data: {error}; could not remove the newly installed app: {cleanup}"
                )));
            }
            return Err(error);
        }
    }
    Ok(())
}

impl Bundle {
    fn open(path: &Path, cancel: &Cancel) -> MikoResult<Self> {
        let input = File::open(path).map_err(bundle_error)?;
        let mut archive = ZipArchive::new(input).map_err(bundle_error)?;
        let names: Vec<_> = archive
            .file_names()
            .map(|name| name.map(std::borrow::Cow::into_owned))
            .collect::<Result<_, _>>()
            .map_err(bundle_error)?;
        let mut candidates: Vec<_> = names
            .iter()
            .filter(|name| {
                !name.ends_with('/')
                    && Path::new(name)
                        .extension()
                        .is_some_and(|ext| ext.eq_ignore_ascii_case("apk"))
            })
            .collect();
        if candidates.iter().any(|name| name.starts_with("splits/")) {
            // A bundletool set can also contain standalones for other devices.
            candidates.retain(|name| name.starts_with("splits/"));
        } else if candidates
            .iter()
            .any(|name| name.as_str() == "universal.apk")
        {
            candidates.retain(|name| name.as_str() == "universal.apk");
        }
        candidates.sort();

        let scratch = tempfile::tempdir().map_err(bundle_error)?;
        let mut base = None;
        let mut splits = BTreeMap::new();
        let mut abis = std::collections::BTreeSet::new();
        let mut min_sdk = None;
        for (index, name) in candidates.into_iter().enumerate() {
            let local = scratch.path().join(format!("part-{index}.apk"));
            extract(&mut archive, name, &local, cancel)?;
            let manifest = read_manifest(&local)?;
            abis.extend(crate::apk::native_abis(&local)?);
            if let Some(split) = manifest.split {
                if let Some(abi) = split_abi(&split) {
                    abis.insert(abi.into());
                }
                if unsupported_abi(&split) {
                    continue;
                }
                if splits.insert(split, (manifest.package, local)).is_some() {
                    return Err(MikoError::usage(
                        "the app bundle contains a duplicate split",
                    ));
                }
            } else if base.is_none() {
                min_sdk = manifest.min_sdk;
                base = Some((manifest.package, local));
            }
        }
        let (package, base) =
            base.ok_or_else(|| MikoError::usage("the app bundle has no base APK"))?;
        if splits.values().any(|(name, _)| *name != package) {
            return Err(MikoError::usage(
                "the app bundle contains splits from another package",
            ));
        }
        let apks = std::iter::once(base)
            .chain(splits.into_values().map(|(_, path)| path))
            .collect();

        let prefix = format!("Android/obb/{package}/");
        let mut destinations = BTreeMap::new();
        if let Ok(manifest) = archive.by_name("manifest.json") {
            // APKPure XAPK v2 lists its expansion files and destinations.
            if let Ok(metadata) = serde_json::from_reader::<_, Metadata>(manifest) {
                for expansion in metadata.expansions {
                    let destination = expansion.install_path.as_deref().unwrap_or(&expansion.file);
                    let name = obb_name(destination, &prefix).ok_or_else(|| {
                        MikoError::usage(
                            "an OBB destination is outside this app's Android/obb folder",
                        )
                    })?;
                    if destinations
                        .insert(name.to_owned(), expansion.file)
                        .is_some()
                    {
                        return Err(MikoError::usage("the app bundle contains a duplicate OBB"));
                    }
                }
            }
        }
        if destinations.is_empty() {
            for entry in &names {
                if let Some(name) = obb_name(entry, &prefix) {
                    destinations.insert(name.to_owned(), entry.clone());
                }
            }
        }
        let mut obbs = Vec::new();
        if !destinations.is_empty() && !valid_package(&package) {
            return Err(MikoError::usage("invalid package name for the OBB folder"));
        }
        for (index, (name, entry)) in destinations.into_iter().enumerate() {
            let local = scratch.path().join(format!("data-{index}.obb"));
            extract(&mut archive, &entry, &local, cancel)?;
            obbs.push(Obb { name, local });
        }
        Ok(Self {
            _scratch: scratch,
            package,
            apks,
            obbs,
            min_sdk,
            abis,
        })
    }
}

async fn copy_obbs(package: &str, obbs: &[Obb], adb: &Adb, cancel: &Cancel) -> MikoResult<()> {
    let folder = format!("/sdcard/Android/obb/{package}");
    let stage = format!("{folder}/.miko-install-{}", Uuid::new_v4());
    let quoted_stage = shell_quote(&stage);
    cancel.check()?;
    adb.shell(&format!("mkdir -p -- {quoted_stage}")).await?;
    let result = async {
        for obb in obbs {
            adb.push_cancellable(&obb.local, &format!("{stage}/{}", obb.name), cancel)
                .await?;
        }
        cancel.check()?;
        let mut publish = String::from("set -e\n");
        for obb in obbs {
            let source = shell_quote(&format!("{stage}/{}", obb.name));
            let destination = shell_quote(&format!("{folder}/{}", obb.name));
            publish.push_str(&format!("mv -f -- {source} {destination}\n"));
        }
        adb.shell(&publish).await?;
        Ok(())
    }
    .await;
    let _ = adb.shell(&format!("rm -rf -- {quoted_stage}")).await;
    result
}

fn valid_package(package: &str) -> bool {
    package.split('.').all(|part| {
        !part.is_empty() && part.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
    })
}

fn obb_name<'a>(path: &'a str, prefix: &str) -> Option<&'a str> {
    path.strip_prefix(prefix)
        .filter(|name| !name.contains(['/', '\\']) && name.ends_with(".obb"))
}

fn unsupported_abi(split: &str) -> bool {
    if !split.starts_with("config.") && !split.contains(".config.") {
        return false;
    }
    matches!(
        split.rsplit('.').next(),
        Some("armeabi_v7a" | "armeabi" | "x86" | "x86_64" | "riscv64" | "mips" | "mips64")
    )
}

fn split_abi(split: &str) -> Option<&'static str> {
    if !split.starts_with("config.") && !split.contains(".config.") {
        return None;
    }
    match split.rsplit('.').next()? {
        "arm64_v8a" => Some("arm64-v8a"),
        "armeabi_v7a" => Some("armeabi-v7a"),
        "armeabi" => Some("armeabi"),
        "x86" => Some("x86"),
        "x86_64" => Some("x86_64"),
        "riscv64" => Some("riscv64"),
        "mips" => Some("mips"),
        "mips64" => Some("mips64"),
        _ => None,
    }
}

fn extract(
    archive: &mut ZipArchive<File>,
    name: &str,
    target: &Path,
    cancel: &Cancel,
) -> MikoResult<()> {
    let mut entry = archive.by_name(name).map_err(bundle_error)?;
    let mut output = File::create(target).map_err(bundle_error)?;
    let mut buffer = vec![0; 1024 * 1024];
    loop {
        cancel.check()?;
        let count = entry.read(&mut buffer).map_err(bundle_error)?;
        if count == 0 {
            return Ok(());
        }
        output.write_all(&buffer[..count]).map_err(bundle_error)?;
    }
}

fn bundle_error(error: impl std::fmt::Display) -> MikoError {
    MikoError::usage(format!("reading the app bundle: {error}"))
}
