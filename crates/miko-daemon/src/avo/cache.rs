//! Reclaim only Miko's download cache and interrupted image downloads.
use miko_core::{MikoError, MikoPaths, MikoResult};
use serde_json::{Value, json};
use std::{
    fs, io,
    path::{Path, PathBuf},
};

fn error(e: impl std::fmt::Display) -> MikoError {
    MikoError::unexpected(format!("download cache: {e}"))
}
fn entries(dir: &Path) -> io::Result<Vec<PathBuf>> {
    match fs::symlink_metadata(dir) {
        Ok(meta) if meta.file_type().is_dir() => fs::read_dir(dir)?
            .map(|entry| entry.map(|e| e.path()))
            .collect(),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Ok(_) => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "cache directory is not a directory",
        )),
        Err(e) => Err(e),
    }
}
fn size(path: &Path) -> io::Result<u64> {
    let meta = fs::symlink_metadata(path)?;
    if meta.file_type().is_file() {
        return Ok(meta.len());
    }
    if !meta.file_type().is_dir() {
        return Ok(0);
    }
    let mut total = 0u64;
    for item in entries(path)? {
        total = total.saturating_add(size(&item)?);
    }
    Ok(total)
}
fn candidates(paths: &MikoPaths, include_stages: bool) -> io::Result<Vec<PathBuf>> {
    let mut result = Vec::new();
    // Check the cache root too, so a symlink cannot redirect deletion.
    match fs::symlink_metadata(&paths.cache) {
        Ok(meta) if meta.file_type().is_dir() => result.extend(entries(&paths.downloads())?),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Ok(_) => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "cache root is not a directory",
            ));
        }
        Err(e) => return Err(e),
    }
    if include_stages && let Some(root) = paths.data.parent() {
        for item in entries(&root.join("images"))? {
            let name = item
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or_default();
            let Some(suffix) = name.strip_prefix(".miko-image-") else {
                continue;
            };
            if suffix.len() == 6
                && suffix.bytes().all(|b| b.is_ascii_alphanumeric())
                && fs::symlink_metadata(&item)?.file_type().is_dir()
            {
                result.push(item);
            }
        }
    }
    Ok(result)
}
pub(super) fn list(paths: &MikoPaths, include_stages: bool) -> MikoResult<Value> {
    let mut result = Vec::new();
    for item in candidates(paths, include_stages).map_err(error)? {
        let bytes = size(&item).map_err(error)?;
        if bytes > 0 {
            result.push(json!({"size":bytes}));
        }
    }
    Ok(json!(result))
}
pub(super) fn prune(paths: &MikoPaths) -> MikoResult<Value> {
    let mut bytes = 0u64;
    let mut removed = 0u64;
    for item in candidates(paths, true).map_err(error)? {
        let meta = fs::symlink_metadata(&item).map_err(error)?;
        if meta.file_type().is_file() {
            bytes = bytes.saturating_add(meta.len());
            fs::remove_file(item).map_err(error)?;
            removed += 1;
        } else if meta.file_type().is_dir() {
            bytes = bytes.saturating_add(size(&item).map_err(error)?);
            fs::remove_dir_all(item).map_err(error)?;
            removed += 1;
        }
    }
    Ok(json!({"removed":removed,"bytes":bytes}))
}
