//! Same-volume Cuttlefish disk templates and device clones for avo-vmm.

use std::fs::{self, File};
use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use miko_core::{MikoError, MikoResult};
use sha2::{Digest, Sha256};

const COPY: [&str; 3] = ["super.img", "userdata.img", "vbmeta.img"];
const EMPTY: [(&str, u64); 3] = [
    ("misc.img", 1 << 20),
    ("metadata.img", 64 << 20),
    ("frp.img", 1 << 20),
];

pub fn prepare_device(
    image: &Path,
    root: &Path,
    device: &str,
    data_mib: Option<u32>,
) -> MikoResult<PathBuf> {
    let result = prepare(image, root, device, data_mib);
    result.map_err(|error| {
        MikoError::sdk(format!(
            "preparing Cuttlefish disks on the same APFS volume: {error}"
        ))
    })
}

pub fn validate_image(image: &Path) -> MikoResult<()> {
    for file in COPY
        .into_iter()
        .chain(["boot.img", "init_boot.img", "vendor_boot.img"])
    {
        if !image.join(file).is_file() {
            return Err(MikoError::usage(format!(
                "Cuttlefish image is missing {file}"
            )));
        }
    }
    Ok(())
}

/// Clones persistent disks and shared files from a stopped device.
pub fn clone_device(devices: &Path, source: &str, target: &str) -> MikoResult<()> {
    let source = devices.join(source);
    let target = devices.join(target);
    if target.exists() {
        return Err(MikoError::busy("target device disks already exist"));
    }
    if !source.exists() {
        // An unused device has only a profile and clones from the same image.
        return Ok(());
    }
    let clone = || -> MikoResult<()> {
        let io_error = |e| MikoError::sdk(format!("cloning Cuttlefish device: {e}"));
        let stage = tempfile::tempdir_in(devices).map_err(io_error)?;
        crate::cow::cow_copy(&source.join("disks"), &stage.path().join("disks"))?;
        crate::cow::cow_copy(&source.join("shared"), &stage.path().join("shared"))?;
        fs::copy(source.join("image-path"), stage.path().join("image-path")).map_err(io_error)?;
        fs::rename(stage.path(), target).map_err(io_error)?;
        Ok(())
    };
    clone()
}

/// Rebuild a stopped device's disks while keeping its profile and shared folder.
pub fn reset_device(
    image: &Path,
    root: &Path,
    device: &str,
    data_mib: Option<u32>,
) -> MikoResult<()> {
    let data = root.join("devices").join(device);
    if !data.exists() {
        return Ok(());
    }
    let reset = || -> MikoResult<()> {
        let error = |e| MikoError::sdk(format!("resetting Cuttlefish device: {e}"));
        let disk = data.join("disks");
        let mut locks = Vec::new();
        for path in [data.join("vm.lock"), disk.join("vm.lock")] {
            let file = fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(false)
                .open(path)
                .map_err(error)?;
            file.try_lock()
                .map_err(|e| MikoError::busy(format!("device is in use: {e}")))?;
            locks.push(file);
        }
        prepare_device(image, root, device, data_mib)?;
        let temporary = format!("reset-{}", uuid::Uuid::new_v4().simple());
        let fresh = prepare_device(image, root, &temporary, data_mib)?;
        let backup = fresh.join("previous-disks");
        if let Err(e) = fs::rename(&disk, &backup) {
            let _ = fs::remove_dir_all(&fresh);
            return Err(error(e));
        }
        if let Err(e) = fs::rename(fresh.join("disks"), &disk) {
            if let Err(restore) = fs::rename(&backup, &disk) {
                return Err(MikoError::sdk(format!(
                    "reset failed: {e}; restoring disks failed: {restore}; previous disks remain at {}",
                    backup.display()
                )));
            }
            let _ = fs::remove_dir_all(&fresh);
            return Err(error(e));
        }
        fs::remove_dir_all(&fresh).map_err(error)?;
        drop(locks);
        Ok(())
    };
    reset()
}

fn prepare(image: &Path, root: &Path, device: &str, data_mib: Option<u32>) -> io::Result<PathBuf> {
    let image = image.canonicalize()?;
    let marker = image.as_os_str().as_encoded_bytes();
    let devices = root.join("devices");
    fs::create_dir_all(&devices)?;
    let target = devices.join(device);
    if target.exists() {
        if fs::read(target.join("image-path"))? != marker {
            return Err(io::Error::other(
                "this device already uses another Cuttlefish image",
            ));
        }
        return Ok(target);
    }

    let templates = root.join("templates");
    fs::create_dir_all(&templates)?;
    let mut id = Sha256::new();
    id.update(marker);
    for name in COPY {
        let meta = fs::metadata(image.join(name))?;
        id.update(meta.len().to_le_bytes());
        if let Ok(time) = meta.modified()?.duration_since(std::time::UNIX_EPOCH) {
            id.update(time.as_nanos().to_le_bytes());
        }
    }
    let template = templates.join(hex::encode(id.finalize()));
    if !template.exists() {
        let staging = tempfile::tempdir_in(&templates)?;
        for name in COPY {
            let disk = staging.path().join(name);
            prepare_image(&image.join(name), &disk)?;
            fs::set_permissions(disk, fs::Permissions::from_mode(0o444))?;
        }
        for (name, bytes) in EMPTY {
            let disk = staging.path().join(name);
            File::create(&disk)?.set_len(bytes)?;
            fs::set_permissions(disk, fs::Permissions::from_mode(0o444))?;
        }
        // Concurrent first boots can finish the same immutable template together.
        match fs::rename(staging.path(), &template) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::DirectoryNotEmpty && template.is_dir() => {}
            Err(e) => return Err(e),
        }
    }

    let staging = tempfile::tempdir_in(devices)?;
    let disks = staging.path().join("disks");
    fs::create_dir(&disks)?;
    for name in COPY.into_iter().chain(EMPTY.map(|(name, _)| name)) {
        let disk = disks.join(name);
        if name == "userdata.img"
            && let Some(mib) = data_mib
        {
            File::create(&disk)?.set_len(u64::from(mib) * 1024 * 1024)?;
        } else {
            crate::cow::clone_file(&template.join(name), &disk)?;
        }
        fs::set_permissions(disk, fs::Permissions::from_mode(0o600))?;
    }
    fs::write(staging.path().join("image-path"), marker)?;
    fs::create_dir(staging.path().join("shared"))?;
    fs::rename(staging.path(), &target)?;
    Ok(target)
}

// Android sparse expansion adapted from avo-vmm's sparse.rs (BSD-3-Clause).
fn prepare_image(source: &Path, destination: &Path) -> io::Result<()> {
    let mut input = BufReader::new(File::open(source)?);
    let mut magic = [0; 4];
    input.read_exact(&mut magic)?;
    if u32::from_le_bytes(magic) != 0xed26_ff3a {
        fs::copy(source, destination)?;
        return Ok(());
    }
    let mut header = [0u8; 24];
    input.read_exact(&mut header)?;
    let half = |at: usize| u16::from_le_bytes([header[at], header[at + 1]]);
    let field = |at: usize| {
        u32::from_le_bytes([header[at], header[at + 1], header[at + 2], header[at + 3]])
    };
    let (file_header, chunk_header) = (half(4), half(6));
    let block_size = u64::from(field(8));
    let length = u64::from(field(12)) * block_size;
    if half(0) != 1
        || file_header < 28
        || chunk_header < 12
        || block_size == 0
        || block_size % 4 != 0
    {
        return Err(io::Error::other("invalid Android sparse image header"));
    }
    input.seek(SeekFrom::Start(u64::from(file_header)))?;
    let mut output = File::create(destination)?;
    let mut position = 0u64;
    let mut buffer = vec![0; 1 << 20];
    for _ in 0..field(16) {
        let mut chunk = [0u8; 12];
        input.read_exact(&mut chunk)?;
        let kind = u16::from_le_bytes([chunk[0], chunk[1]]);
        let bytes =
            u64::from(u32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]])) * block_size;
        let next = position
            .checked_add(bytes)
            .filter(|end| *end <= length)
            .ok_or_else(|| io::Error::other("Android sparse chunk exceeds disk length"))?;
        input.seek(SeekFrom::Current(i64::from(chunk_header - 12)))?;
        match kind {
            0xcac1 => {
                output.seek(SeekFrom::Start(position))?;
                let mut left = bytes;
                while left != 0 {
                    let count = left.min(buffer.len() as u64) as usize;
                    input.read_exact(&mut buffer[..count])?;
                    output.write_all(&buffer[..count])?;
                    left -= count as u64;
                }
            }
            0xcac2 => {
                let mut pattern = [0; 4];
                input.read_exact(&mut pattern)?;
                if pattern != [0; 4] {
                    for part in buffer.as_chunks_mut::<4>().0 {
                        *part = pattern;
                    }
                    output.seek(SeekFrom::Start(position))?;
                    let mut left = bytes;
                    while left != 0 {
                        let count = left.min(buffer.len() as u64) as usize;
                        output.write_all(&buffer[..count])?;
                        left -= count as u64;
                    }
                }
            }
            0xcac3 => {}
            0xcac4 => {
                input.read_exact(&mut [0; 4])?;
            }
            _ => return Err(io::Error::other("unknown Android sparse chunk")),
        }
        position = next;
    }
    if position != length {
        return Err(io::Error::other("incomplete Android sparse image"));
    }
    output.set_len(length)?;
    output.sync_all()
}
