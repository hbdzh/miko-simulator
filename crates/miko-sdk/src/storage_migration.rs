//! Offline migration for Avo storage. Source data is never removed.
use crate::{
    legacy_barrier::LegacySocketBarrier,
    offline_copy::{copy_quiescent_tree, rewrite_avo_paths_mapped},
};
use miko_core::{
    MikoPaths,
    paths::{PortableLocation, read_location_file, write_location_file},
    storage_lease::StorageLease,
};
use serde::Serialize;
use std::{
    fs, io,
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Serialize)]
pub struct Estimate {
    pub source_data: PathBuf,
    pub destination: PathBuf,
    pub source_bytes: u64,
    pub required_bytes: u64,
    pub available_bytes: u64,
}
#[derive(Serialize)]
pub struct ResultInfo {
    pub root: PathBuf,
    pub data: PathBuf,
    pub cache: PathBuf,
    pub logs: PathBuf,
    pub previous_data: PathBuf,
    pub files: u64,
    pub bytes: u64,
    pub qcow_disks: u32,
    pub source_cleaned: bool,
}
fn err(message: impl std::fmt::Display) -> io::Error {
    io::Error::other(message.to_string())
}
fn portable(paths: &MikoPaths) -> Option<PathBuf> {
    let root = paths.data.parent()?;
    (paths.data == root.join("data")
        && paths.cache == root.join("cache")
        && paths.logs == root.join("logs"))
    .then(|| root.to_path_buf())
}
fn size(path: &Path) -> io::Result<u64> {
    use std::os::unix::fs::FileTypeExt;
    let mut bytes = 0u64;
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        let meta = fs::symlink_metadata(entry.path())?;
        let kind = meta.file_type();
        let part = if kind.is_dir() {
            size(&entry.path())?
        } else if kind.is_file() {
            meta.len()
        } else if kind.is_socket() {
            0
        } else {
            return Err(err(format!("unsupported file: {}", entry.path().display())));
        };
        bytes = bytes
            .checked_add(part)
            .ok_or_else(|| err("storage size overflow"))?;
    }
    Ok(bytes)
}
fn sources(paths: &MikoPaths) -> io::Result<Vec<(PathBuf, &'static str)>> {
    if let Some(root) = portable(paths) {
        return Ok(vec![(root, "")]);
    }
    let mut sources = vec![(paths.data.clone(), "data")];
    for (path, name) in [(&paths.cache, "cache"), (&paths.logs, "logs")] {
        if path.is_dir() {
            sources.push((path.clone(), name));
        }
    }
    if let Some(images) = paths.data.parent().map(|p| p.join("images"))
        && images.is_dir()
    {
        sources.push((images, "images"));
    }
    Ok(sources)
}
pub fn estimate(paths: &MikoPaths, destination: &Path) -> io::Result<Estimate> {
    if !destination.is_absolute()
        || destination
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return Err(err("destination must be an absolute path"));
    }
    if fs::symlink_metadata(destination).is_ok() {
        return Err(err("destination already exists"));
    }
    let parent = destination
        .parent()
        .ok_or_else(|| err("destination parent missing"))?
        .canonicalize()?;
    let target = parent.join(
        destination
            .file_name()
            .ok_or_else(|| err("destination name missing"))?,
    );
    if target
        .join("data/daemon.sock")
        .as_os_str()
        .as_encoded_bytes()
        .len()
        > 100
    {
        return Err(err("destination path is too long"));
    }
    let mut bytes = 0u64;
    for (path, _) in sources(paths)? {
        let path = path.canonicalize()?;
        if target.starts_with(&path) || path.starts_with(&target) {
            return Err(err("source and destination overlap"));
        }
        bytes = bytes
            .checked_add(size(&path)?)
            .ok_or_else(|| err("storage size overflow"))?;
    }
    let required = bytes
        .checked_add(bytes / 20)
        .and_then(|n| n.checked_add(256 * 1024 * 1024))
        .ok_or_else(|| err("storage size overflow"))?;
    let available = crate::host::free_space(&parent).map_err(err)?;
    if required > available {
        return Err(err(format!(
            "insufficient destination space: need {required} bytes, have {available} bytes"
        )));
    }
    Ok(Estimate {
        source_data: paths.data.clone(),
        destination: target,
        source_bytes: bytes,
        required_bytes: required,
        available_bytes: available,
    })
}
fn no_open_disks(paths: &MikoPaths) -> io::Result<()> {
    let devices = paths.data.join("avo/devices");
    if !devices.exists() {
        return Ok(());
    }
    let output = Command::new("/usr/sbin/lsof")
        .args(["-n", "-P", "+D"])
        .arg(&devices)
        .output()?;
    if !output.status.success() && output.status.code() != Some(1) {
        return Err(err("could not check open device files"));
    }
    if !output.stderr.is_empty() {
        return Err(err(format!(
            "could not check open device files: {}",
            String::from_utf8_lossy(&output.stderr)
        )));
    }
    if !output.stdout.is_empty() {
        return Err(err("device files are still open"));
    }
    Ok(())
}
pub fn migrate(
    paths: &MikoPaths,
    destination: &Path,
    pointer: &Path,
    lease: &StorageLease,
    barrier: &LegacySocketBarrier,
) -> io::Result<ResultInfo> {
    let estimate = estimate(paths, destination)?;
    let destination = estimate.destination;
    if !lease.covers(&paths.data)? || !barrier.covers(&paths.socket()) {
        return Err(err("source storage is not protected"));
    }
    no_open_disks(paths)?;
    let parent = destination
        .parent()
        .ok_or_else(|| err("destination parent missing"))?;
    let stage = parent.join(format!(".miko-stage-{}", uuid::Uuid::new_v4()));
    let result = (|| -> io::Result<ResultInfo> {
        let all = sources(paths)?;
        let mut files = 0;
        let mut bytes = 0;
        if portable(paths).is_some() {
            let report = copy_quiescent_tree(paths, &all[0].0, &stage, lease, barrier)?;
            files += report.files;
            bytes += report.bytes;
        } else {
            fs::create_dir(&stage)?;
            for (source, name) in &all {
                let report = copy_quiescent_tree(paths, source, &stage.join(name), lease, barrier)?;
                files += report.files;
                bytes += report.bytes;
            }
            for name in ["cache", "logs"] {
                fs::create_dir_all(stage.join(name))?;
            }
        }
        let mut owned_mappings: Vec<(PathBuf, PathBuf)> = Vec::new();
        if let Some(root) = portable(paths) {
            owned_mappings.push((root, destination.clone()));
        } else {
            for (source, name) in &all {
                owned_mappings.push((source.clone(), destination.join(name)));
            }
        }
        let mappings: Vec<(&Path, &Path)> = owned_mappings
            .iter()
            .map(|(a, b)| (a.as_path(), b.as_path()))
            .collect();
        rewrite_avo_paths_mapped(&stage, &destination, &mappings, paths, lease, barrier)?;
        let marker = stage.join(PortableLocation::MARKER_FILE);
        if marker.exists() {
            fs::remove_file(&marker)?;
        }
        let location = PortableLocation {
            root: stage.clone(),
            marker: uuid::Uuid::new_v4(),
        };
        location.write_marker()?;
        location.resolve().map_err(err)?;
        no_open_disks(paths)?;
        if !lease.covers(&paths.data)? || !barrier.covers(&paths.socket()) {
            return Err(err("source storage protection was lost"));
        }
        rustix::fs::renameat_with(
            rustix::fs::CWD,
            &stage,
            rustix::fs::CWD,
            &destination,
            rustix::fs::RenameFlags::NOREPLACE,
        )
        .map_err(io::Error::from)?;
        fs::File::open(parent)?.sync_all()?;
        let final_location = PortableLocation {
            root: destination.clone(),
            marker: location.marker,
        };
        if let Err(error) = write_location_file(pointer, &final_location)
            && read_location_file(pointer).ok().flatten() != Some(final_location.clone())
        {
            return Err(err(error));
        }
        let final_paths = final_location.resolve().map_err(err)?;
        Ok(ResultInfo {
            root: destination.clone(),
            data: final_paths.data,
            cache: final_paths.cache,
            logs: final_paths.logs,
            previous_data: paths.data.clone(),
            files,
            bytes,
            qcow_disks: 0,
            source_cleaned: false,
        })
    })();
    result.map_err(|error| {
        err(format!(
            "{error}; staging: {}; destination: {}",
            stage.display(),
            destination.display()
        ))
    })
}
