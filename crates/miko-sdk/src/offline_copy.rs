//! Building blocks for an offline storage migration.
//!
//! A staged copy is deliberately not activated here: callers must first stop
//! all emulators and the daemon, verify references and only then switch the
//! durable location. No function in this module removes or edits the source.
use sha2::{Digest, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::Path;
use std::path::PathBuf;

#[derive(Debug, Default, PartialEq, Eq)]
pub struct CopyReport {
    pub files: u64,
    pub bytes: u64,
    pub skipped_sockets: u64,
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

/// Rewrite only the path fields owned by the current Cuttlefish backend.
/// External image and runtime locations remain external. The destination is
/// the final location; validation reads the corresponding staged image.
pub fn rewrite_avo_paths(
    stage: &Path,
    old_root: &Path,
    new_root: &Path,
    paths: &miko_core::MikoPaths,
    lease: &miko_core::storage_lease::StorageLease,
    barrier: &crate::legacy_barrier::LegacySocketBarrier,
) -> io::Result<()> {
    rewrite_avo_paths_mapped(
        stage,
        new_root,
        &[(old_root, new_root)],
        paths,
        lease,
        barrier,
    )
}

/// Rewrite references for a staged portable root, including a default-layout
/// source whose data and managed images move to different subdirectories.
pub fn rewrite_avo_paths_mapped(
    stage: &Path,
    final_root: &Path,
    mappings: &[(&Path, &Path)],
    paths: &miko_core::MikoPaths,
    lease: &miko_core::storage_lease::StorageLease,
    barrier: &crate::legacy_barrier::LegacySocketBarrier,
) -> io::Result<()> {
    let old_root = mappings
        .first()
        .ok_or_else(|| invalid("missing storage mapping"))?
        .0;
    let new_root = mappings[0].1;
    if !old_root.is_absolute()
        || !new_root.is_absolute()
        || old_root == new_root
        || !paths.data.starts_with(old_root)
        || !lease.covers(&paths.data)?
        || !barrier.covers(&paths.socket())
    {
        return Err(invalid("invalid storage roots"));
    }
    let stage = stage.canonicalize()?;
    let canonical_old_root = old_root.canonicalize()?;
    if stage.starts_with(&canonical_old_root) || canonical_old_root.starts_with(&stage) {
        return Err(invalid("staging and source must not overlap"));
    }
    let profiles = stage.join("data/avo/profiles");
    if profiles.exists() {
        for entry in fs::read_dir(profiles)? {
            let path = entry?.path();
            if path.extension().and_then(|s| s.to_str()) != Some("json") {
                continue;
            }
            let mut value: serde_json::Value = serde_json::from_slice(&fs::read(&path)?)?;
            let object = value
                .as_object_mut()
                .ok_or_else(|| invalid("invalid device profile"))?;
            let device = object
                .get("device")
                .and_then(|v| v.as_str())
                .ok_or_else(|| invalid("invalid device id"))?;
            if Path::new(device).components().count() != 1
                || !matches!(
                    Path::new(device).components().next(),
                    Some(std::path::Component::Normal(_))
                )
            {
                return Err(invalid("invalid device id"));
            }
            let marker = stage
                .join("data/avo/devices")
                .join(device)
                .join("image-path");
            if marker.exists() {
                let image = object
                    .get("image_dir")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| invalid("invalid device image"))?;
                if fs::read(&marker)? != image.as_bytes() {
                    return Err(invalid("device image does not match its disk marker"));
                }
            }
            for key in ["image_dir", "runtime_app", "adb_path"] {
                let original = object
                    .get(key)
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| invalid("invalid device path"))?;
                let relocated = relocate_mapped(original, mappings)?;
                if key == "image_dir" {
                    let image = relocated
                        .strip_prefix(final_root)
                        .map(|p| stage.join(p))
                        .unwrap_or_else(|_| relocated.clone());
                    crate::cuttlefish::validate_image(&image)
                        .map_err(|e| io::Error::other(e.to_string()))?;
                }
                object.insert(
                    key.into(),
                    serde_json::Value::String(relocated.to_string_lossy().into_owned()),
                );
            }
            write_synced(&path, &serde_json::to_vec_pretty(&value)?)?;
        }
    }
    let devices = stage.join("data/avo/devices");
    if devices.exists() {
        for entry in fs::read_dir(devices)? {
            let marker = entry?.path().join("image-path");
            if marker.exists() {
                let original = fs::read_to_string(&marker)?;
                write_synced(
                    &marker,
                    relocate_mapped(&original, mappings)?
                        .as_os_str()
                        .as_encoded_bytes(),
                )?;
            }
        }
    }
    let catalog = stage.join("data/avo/images.json");
    if catalog.exists() {
        let original: Vec<String> = serde_json::from_slice(&fs::read(&catalog)?)?;
        let entries: Vec<PathBuf> = original
            .iter()
            .map(|path| relocate_mapped(path, mappings))
            .collect::<io::Result<_>>()?;
        write_synced(&catalog, &serde_json::to_vec_pretty(&entries)?)?;
    }
    if !barrier.covers(&paths.socket()) {
        return Err(invalid("source storage protection was lost"));
    }
    Ok(())
}

fn write_synced(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = OpenOptions::new().write(true).truncate(true).open(path)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    if let Some(parent) = path.parent() {
        File::open(parent)?.sync_all()?;
    }
    Ok(())
}

fn relocate_mapped(path: &str, mappings: &[(&Path, &Path)]) -> io::Result<PathBuf> {
    for (old, new) in mappings {
        let mapped = relocate(path, old, new)?;
        if mapped != Path::new(path) {
            return Ok(mapped);
        }
    }
    Ok(PathBuf::from(path))
}

fn relocate(path: &str, old_root: &Path, new_root: &Path) -> io::Result<PathBuf> {
    let path = Path::new(path);
    if !path.is_absolute()
        || path
            .components()
            .any(|part| matches!(part, std::path::Component::ParentDir))
    {
        return Err(invalid("invalid stored path"));
    }
    if let Ok(suffix) = path.strip_prefix(old_root) {
        return Ok(new_root.join(suffix));
    }
    if let (Ok(canonical_path), Ok(canonical_root)) = (path.canonicalize(), old_root.canonicalize())
        && let Ok(suffix) = canonical_path.strip_prefix(canonical_root)
    {
        return Ok(new_root.join(suffix));
    }
    Ok(path.to_path_buf())
}

/// Copy one stopped storage tree to an unused staging path.  The lease and
/// socket barrier must remain held until the caller has finished validation.
/// This operation never publishes or activates the copy.
pub fn copy_quiescent_tree(
    paths: &miko_core::MikoPaths,
    source: &Path,
    destination: &Path,
    lease: &miko_core::storage_lease::StorageLease,
    barrier: &crate::legacy_barrier::LegacySocketBarrier,
) -> io::Result<CopyReport> {
    if !lease.covers(&paths.data)? || !barrier.covers(&paths.socket()) {
        return Err(invalid("source storage is not protected"));
    }
    let report = copy_tree(source, destination)?;
    verify_tree(source, destination)?;
    if !lease.covers(&paths.data)? || !barrier.covers(&paths.socket()) {
        return Err(invalid("source storage protection was lost"));
    }
    Ok(report)
}

fn copy_tree(source: &Path, destination: &Path) -> io::Result<CopyReport> {
    let source = source.canonicalize()?;
    if !source.is_dir() {
        return Err(invalid("source must be a directory"));
    }
    let parent = destination
        .parent()
        .ok_or_else(|| invalid("destination must have a parent"))?
        .canonicalize()?;
    let name = destination
        .file_name()
        .ok_or_else(|| invalid("destination must have a name"))?;
    let destination = parent.join(name);
    if destination.starts_with(&source) || source.starts_with(&destination) {
        return Err(invalid("source and destination must not overlap"));
    }
    fs::create_dir(&destination)?;
    let mut report = CopyReport::default();
    copy_dir(&source, &destination, &mut report)?;
    File::open(&destination)?.sync_all()?;
    Ok(report)
}

fn copy_dir(source: &Path, destination: &Path, report: &mut CopyReport) -> io::Result<()> {
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let src = entry.path();
        let dst = destination.join(entry.file_name());
        let metadata = fs::symlink_metadata(&src)?;
        let ty = metadata.file_type();
        if ty.is_symlink() {
            return Err(invalid("symbolic links require manual review"));
        }
        if ty.is_dir() {
            fs::create_dir(&dst)?;
            copy_dir(&src, &dst, report)?;
            fs::set_permissions(&dst, metadata.permissions())?;
            preserve_times(&dst, &metadata)?;
        } else if ty.is_file() {
            copy_file(&src, &dst, &metadata, report)?;
            fs::set_permissions(&dst, metadata.permissions())?;
        } else {
            #[cfg(unix)]
            {
                use std::os::unix::fs::FileTypeExt;
                if ty.is_socket() {
                    report.skipped_sockets += 1;
                    continue;
                }
            }
            return Err(invalid("unsupported special file in source"));
        }
    }
    Ok(())
}

/// Check the whole copied tree again after copying completes. Per-file checks
/// alone cannot detect a file changed after its initial copy. This still does
/// not replace stopping all writers or holding the storage lease.
fn verify_tree(source: &Path, destination: &Path) -> io::Result<()> {
    let mut source_names = Vec::new();
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let metadata = fs::symlink_metadata(entry.path())?;
        let kind = metadata.file_type();
        #[cfg(unix)]
        {
            use std::os::unix::fs::FileTypeExt;
            if kind.is_socket() {
                continue;
            }
        }
        let dst = destination.join(entry.file_name());
        let dst_metadata = fs::symlink_metadata(&dst)?;
        if kind.is_dir() && dst_metadata.file_type().is_dir() {
            verify_tree(&entry.path(), &dst)?;
        } else if kind.is_file() && dst_metadata.file_type().is_file() {
            if metadata.len() != dst_metadata.len()
                || metadata.modified()? != dst_metadata.modified()?
                || hash(&entry.path())? != hash(&dst)?
            {
                return Err(io::Error::other(format!(
                    "source changed after copying: {}",
                    entry.path().display()
                )));
            }
        } else {
            return Err(invalid("source or copy contains an unsupported file"));
        }
        source_names.push(entry.file_name());
    }
    let mut destination_names = fs::read_dir(destination)?
        .map(|entry| entry.map(|entry| entry.file_name()))
        .collect::<io::Result<Vec<_>>>()?;
    source_names.sort_unstable();
    destination_names.sort_unstable();
    if source_names != destination_names {
        return Err(io::Error::other("source tree changed after copying"));
    }
    Ok(())
}

fn hash(path: &Path) -> io::Result<([u8; 32], u64)> {
    let mut input = File::open(path)?;
    let mut digest = Sha256::new();
    let mut buf = vec![0u8; 1024 * 1024];
    let mut total = 0u64;
    loop {
        let n = input.read(&mut buf)?;
        if n == 0 {
            break;
        }
        digest.update(&buf[..n]);
        total += n as u64;
    }
    Ok((digest.finalize().into(), total))
}

fn preserve_times(path: &Path, metadata: &fs::Metadata) -> io::Result<()> {
    let mut times = fs::FileTimes::new();
    if let Ok(modified) = metadata.modified() {
        times = times.set_modified(modified);
    }
    if let Ok(accessed) = metadata.accessed() {
        times = times.set_accessed(accessed);
    }
    let file = File::open(path)?;
    file.set_times(times)?;
    file.sync_all()
}

fn copy_file(
    source: &Path,
    destination: &Path,
    metadata: &fs::Metadata,
    report: &mut CopyReport,
) -> io::Result<()> {
    let mut input = File::open(source)?;
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(destination)?;
    let mut digest = Sha256::new();
    let mut buf = vec![0u8; 1024 * 1024];
    let mut total = 0u64;
    loop {
        let n = input.read(&mut buf)?;
        if n == 0 {
            break;
        }
        output.write_all(&buf[..n])?;
        digest.update(&buf[..n]);
        total += n as u64;
    }
    output.sync_all()?;
    let expected: [u8; 32] = digest.finalize().into();
    let copied = hash(destination)?;
    // Re-read the source too: detecting concurrent writes is a prerequisite,
    // although only stopping its writers can guarantee a consistent snapshot.
    let source_hash_after_copy = hash(source)?;
    let final_metadata = fs::metadata(source)?;
    if copied != (expected, total)
        || source_hash_after_copy != (expected, total)
        || metadata.len() != final_metadata.len()
        || metadata.modified()? != final_metadata.modified()?
    {
        return Err(io::Error::other(format!(
            "verification failed: {}",
            source.display()
        )));
    }
    preserve_times(destination, metadata)?;
    report.files += 1;
    report.bytes += total;
    Ok(())
}
