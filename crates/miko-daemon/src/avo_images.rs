//! Catalogues unpacked local Android images without modifying their contents.
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use miko_core::{MikoError, MikoResult, provider::CallCtx};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct ImagePath {
    /// Directory containing an unpacked Cuttlefish arm64 image.
    pub image_dir: PathBuf,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct RemoveImage {
    pub image: PathBuf,
    pub source: String,
    pub root: PathBuf,
}

pub(crate) fn managed_root(ctx: &CallCtx) -> Option<PathBuf> {
    ctx.daemon
        .paths()
        .data
        .parent()
        .map(|root| root.join("images"))
}

pub(crate) fn is_managed(ctx: &CallCtx, image: &Path) -> bool {
    managed_root(ctx)
        .and_then(|root| root.canonicalize().ok())
        .is_some_and(|root| image.parent() == Some(root.as_path()))
}

fn catalog(ctx: &CallCtx) -> PathBuf {
    ctx.daemon.paths().data.join("avo/images.json")
}

fn saved(ctx: &CallCtx) -> MikoResult<BTreeSet<PathBuf>> {
    match std::fs::read(catalog(ctx)) {
        Ok(data) => serde_json::from_slice(&data).map_err(read_error),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(BTreeSet::new()),
        Err(error) => Err(read_error(error)),
    }
}

fn read_error(error: impl std::fmt::Display) -> MikoError {
    MikoError::unexpected(format!("reading image library: {error}"))
}

fn manifest(path: &Path) -> Value {
    std::fs::read(path.join("manifest.json"))
        .ok()
        .and_then(|data| serde_json::from_slice(&data).ok())
        .unwrap_or(Value::Null)
}

fn manifest_api(manifest: &Value) -> Option<u64> {
    manifest["api"]
        .as_u64()
        .or_else(|| manifest.pointer("/release/sdk")?.as_u64())
}

fn image_api(path: &Path, manifest: &Value) -> Option<u64> {
    manifest_api(manifest).or_else(|| {
        let props = std::fs::read_to_string(path.join("build.prop")).ok()?;
        props.lines().find_map(|line| {
            line.strip_prefix("ro.build.version.sdk=")?
                .trim()
                .parse()
                .ok()
        })
    })
}

pub(crate) fn api(path: &Path) -> Option<u64> {
    image_api(path, &manifest(path))
}

fn summary(path: &Path) -> Value {
    let manifest = manifest(path);
    json!({
        "path": path,
        "api": image_api(path, &manifest),
        "name": path.file_name().unwrap_or_default().to_string_lossy(),
        "build": manifest.get("build").and_then(Value::as_str),
    })
}

pub(crate) fn list(
    ctx: &CallCtx,
    registered: impl IntoIterator<Item = PathBuf>,
) -> MikoResult<Value> {
    let mut images = saved(ctx)?;
    images.extend(registered);
    let local = managed_root(ctx);
    let avo = std::env::var_os("HOME")
        .map(|home| PathBuf::from(home).join("Library/Application Support/Avo/images"));
    for dir in [local, avo].into_iter().flatten() {
        if let Ok(entries) = std::fs::read_dir(dir) {
            images.extend(
                entries
                    .flatten()
                    .filter(|item| !item.file_name().to_string_lossy().starts_with('.'))
                    .map(|item| item.path()),
            );
        }
    }
    let paths: BTreeSet<_> = images
        .into_iter()
        .filter_map(|path| path.canonicalize().ok())
        .filter(|path| miko_sdk::cuttlefish::validate_image(path).is_ok())
        .collect();
    Ok(json!(
        paths.iter().map(|path| summary(path)).collect::<Vec<_>>()
    ))
}

pub(crate) fn add(ctx: &CallCtx, image_dir: &Path) -> MikoResult<Value> {
    let image = image_dir
        .canonicalize()
        .map_err(|error| MikoError::usage(error.to_string()))?;
    miko_sdk::cuttlefish::validate_image(&image)?;
    let mut images = saved(ctx)?;
    if images.insert(image.clone()) {
        let path = catalog(ctx);
        let write = || -> std::io::Result<()> {
            let directory = ctx.daemon.paths().data.join("avo");
            std::fs::create_dir_all(&directory)?;
            let mut staged = tempfile::NamedTempFile::new_in(directory)?;
            serde_json::to_writer_pretty(&mut staged, &images)?;
            staged.persist(path)?;
            Ok(())
        };
        write().map_err(|error| MikoError::unexpected(format!("saving image library: {error}")))?;
    }
    Ok(summary(&image))
}
