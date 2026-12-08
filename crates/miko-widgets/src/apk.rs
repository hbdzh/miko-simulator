//! Reads APK metadata from its binary `AndroidManifest.xml` and resource table
//! (Android's documented binary XML chunk format: a string pool, then
//! start-element chunks with typed attributes). No tools from the SDK.

use std::fs::File;
use std::io::Read;
use std::path::Path;

use miko_core::{MikoError, MikoResult};

const RES_STRING_POOL: u16 = 0x0001;
const RES_XML: u16 = 0x0003;
const RES_XML_START_ELEMENT: u16 = 0x0102;
const UTF8_FLAG: u32 = 0x100;
/// `Res_value::TYPE_STRING`.
const TYPE_STRING: u8 = 0x03;
const TYPE_REFERENCE: u8 = 0x01;
const RES_TABLE: u16 = 0x0002;
const RES_TABLE_PACKAGE: u16 = 0x0200;
const RES_TABLE_TYPE: u16 = 0x0201;
const RESOURCE_LIMIT: u64 = 32 * 1024 * 1024;

fn u16_at(b: &[u8], i: usize) -> Option<u16> {
    b.get(i..i + 2).map(|s| u16::from_le_bytes([s[0], s[1]]))
}

fn u32_at(b: &[u8], i: usize) -> Option<u32> {
    b.get(i..i + 4)
        .map(|s| u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

fn bad(what: &str) -> MikoError {
    MikoError::usage(format!("not a valid APK manifest: {what}"))
}

/// The string pool's strings.
fn strings(b: &[u8], at: usize) -> MikoResult<Vec<String>> {
    let header = u16_at(b, at + 2).ok_or_else(|| bad("string pool header"))? as usize;
    let count = u32_at(b, at + 8).ok_or_else(|| bad("string count"))? as usize;
    let flags = u32_at(b, at + 16).ok_or_else(|| bad("string flags"))?;
    let start = u32_at(b, at + 20).ok_or_else(|| bad("strings start"))? as usize;
    let utf8 = flags & UTF8_FLAG != 0;
    let mut out = Vec::with_capacity(count.min(4096));
    for i in 0..count {
        let off = u32_at(b, at + header + i * 4).ok_or_else(|| bad("string offset"))? as usize;
        let p = at + start + off;
        let s = if utf8 {
            // u8/u16 char count, then u8/u16 byte count, then bytes.
            let mut p = p;
            let skip_len = |p: &mut usize| -> Option<usize> {
                let first = *b.get(*p)? as usize;
                if first & 0x80 != 0 {
                    let second = *b.get(*p + 1)? as usize;
                    *p += 2;
                    Some(((first & 0x7f) << 8) | second)
                } else {
                    *p += 1;
                    Some(first)
                }
            };
            skip_len(&mut p).ok_or_else(|| bad("utf8 length"))?;
            let n = skip_len(&mut p).ok_or_else(|| bad("utf8 length"))?;
            String::from_utf8_lossy(b.get(p..p + n).ok_or_else(|| bad("utf8 string"))?).into_owned()
        } else {
            let mut n = u16_at(b, p).ok_or_else(|| bad("utf16 length"))? as usize;
            let mut p = p + 2;
            if n & 0x8000 != 0 {
                let low = u16_at(b, p).ok_or_else(|| bad("utf16 length"))? as usize;
                n = ((n & 0x7fff) << 16) | low;
                p += 2;
            }
            let units: Vec<u16> = (0..n)
                .map(|k| u16_at(b, p + k * 2).ok_or_else(|| bad("utf16 string")))
                .collect::<MikoResult<_>>()?;
            String::from_utf16_lossy(&units)
        };
        out.push(s);
    }
    Ok(out)
}

/// The `package` attribute of `<manifest>` in a binary manifest.
pub fn manifest_package(b: &[u8]) -> MikoResult<String> {
    Ok(manifest_info(b)?.package)
}

pub(crate) struct Manifest {
    pub(crate) package: String,
    pub(crate) split: Option<String>,
    pub(crate) min_sdk: Option<u32>,
    label: Option<Label>,
}

enum Label {
    Text(String),
    Resource(u32),
}

fn manifest_info(b: &[u8]) -> MikoResult<Manifest> {
    if u16_at(b, 0) != Some(RES_XML) {
        return Err(bad("missing XML header"));
    }
    let mut at = u16_at(b, 2).ok_or_else(|| bad("header size"))? as usize;
    let mut pool: Vec<String> = Vec::new();
    let mut package = None;
    let mut split = None;
    let mut min_sdk = None;
    let mut label = None;
    while at + 8 <= b.len() {
        let kind = u16_at(b, at).ok_or_else(|| bad("chunk type"))?;
        let size = u32_at(b, at + 4).ok_or_else(|| bad("chunk size"))? as usize;
        if size < 8 {
            return Err(bad("chunk size"));
        }
        match kind {
            RES_STRING_POOL => pool = strings(b, at)?,
            RES_XML_START_ELEMENT => {
                let header = u16_at(b, at + 2).ok_or_else(|| bad("element header"))? as usize;
                let name = u32_at(b, at + 20).ok_or_else(|| bad("element name"))? as usize;
                if pool.get(name).map(String::as_str) == Some("manifest") {
                    let attr_start = u16_at(b, at + 24).ok_or_else(|| bad("attributes"))? as usize;
                    let attr_size = u16_at(b, at + 26).ok_or_else(|| bad("attributes"))? as usize;
                    let count = u16_at(b, at + 28).ok_or_else(|| bad("attributes"))? as usize;
                    let base = at + header.min(16) + attr_start;
                    for k in 0..count {
                        let a = base + k * attr_size.max(20);
                        if u32_at(b, a) != Some(u32::MAX) {
                            continue;
                        }
                        let aname = u32_at(b, a + 4).ok_or_else(|| bad("attribute"))? as usize;
                        let dest = match pool.get(aname).map(String::as_str) {
                            Some("package") => &mut package,
                            Some("split") => &mut split,
                            _ => continue,
                        };
                        let raw = u32_at(b, a + 8).ok_or_else(|| bad("attribute"))?;
                        let dtype = *b.get(a + 15).ok_or_else(|| bad("attribute"))?;
                        let data = u32_at(b, a + 16).ok_or_else(|| bad("attribute"))?;
                        let idx = if raw != u32::MAX {
                            raw
                        } else if dtype == TYPE_STRING {
                            data
                        } else {
                            return Err(bad("manifest attribute isn't a string"));
                        };
                        *dest = Some(
                            pool.get(idx as usize)
                                .ok_or_else(|| bad("attribute string"))?
                                .clone(),
                        );
                    }
                } else if pool.get(name).map(String::as_str) == Some("application") {
                    let attr_start = u16_at(b, at + 24).ok_or_else(|| bad("attributes"))? as usize;
                    let attr_size = u16_at(b, at + 26).ok_or_else(|| bad("attributes"))? as usize;
                    let count = u16_at(b, at + 28).ok_or_else(|| bad("attributes"))? as usize;
                    let base = at + header.min(16) + attr_start;
                    for k in 0..count {
                        let a = base + k * attr_size.max(20);
                        let name = u32_at(b, a + 4).and_then(|index| pool.get(index as usize));
                        if name.map(String::as_str) != Some("label") {
                            continue;
                        }
                        let data = u32_at(b, a + 16).ok_or_else(|| bad("application label"))?;
                        label = match b.get(a + 15).copied() {
                            Some(TYPE_STRING) => pool.get(data as usize).cloned().map(Label::Text),
                            Some(TYPE_REFERENCE) => Some(Label::Resource(data)),
                            _ => None,
                        };
                        break;
                    }
                } else if pool.get(name).map(String::as_str) == Some("uses-sdk") {
                    let attr_start = u16_at(b, at + 24).ok_or_else(|| bad("attributes"))? as usize;
                    let attr_size = u16_at(b, at + 26).ok_or_else(|| bad("attributes"))? as usize;
                    let count = u16_at(b, at + 28).ok_or_else(|| bad("attributes"))? as usize;
                    let base = at + header.min(16) + attr_start;
                    for k in 0..count {
                        let a = base + k * attr_size.max(20);
                        let aname = u32_at(b, a + 4).ok_or_else(|| bad("attribute"))? as usize;
                        if pool.get(aname).map(String::as_str) == Some("minSdkVersion") {
                            let dtype = *b.get(a + 15).ok_or_else(|| bad("attribute"))?;
                            let value = u32_at(b, a + 16).ok_or_else(|| bad("attribute"))?;
                            if (0x10..=0x1f).contains(&dtype) {
                                min_sdk = Some(value);
                            }
                        }
                    }
                }
            }
            _ => {}
        }
        at += size;
    }
    Ok(Manifest {
        package: package.ok_or_else(|| bad("<manifest> has no package"))?,
        split: split.filter(|value: &String| !value.is_empty()),
        min_sdk,
        label,
    })
}

pub(crate) fn native_abis(apk: &Path) -> MikoResult<std::collections::BTreeSet<String>> {
    let file = std::fs::File::open(apk)
        .map_err(|e| MikoError::usage(format!("cannot open {}: {e}", apk.display())))?;
    let zip = zip::ZipArchive::new(file)
        .map_err(|e| MikoError::usage(format!("{} isn't an APK: {e}", apk.display())))?;
    Ok(zip
        .file_names()
        .filter_map(|path| {
            let path = path.ok()?;
            let mut parts = path.split('/');
            if parts.next()? != "lib" {
                return None;
            }
            let abi = parts.next()?;
            parts.next().map(|_| abi.to_owned())
        })
        .collect())
}

pub(crate) fn check_compatibility(
    min_sdk: Option<u32>,
    abis: &std::collections::BTreeSet<String>,
    sdk: u32,
) -> MikoResult<()> {
    if min_sdk.is_some_and(|minimum| minimum > sdk) {
        return Err(MikoError::usage(format!(
            "this app requires Android API {}, but the device provides API {sdk}",
            min_sdk.unwrap_or_default()
        )));
    }
    if !abis.is_empty() && !abis.contains("arm64-v8a") {
        return Err(MikoError::usage(format!(
            "this app has native code for {} but no arm64-v8a code",
            abis.iter().cloned().collect::<Vec<_>>().join(", ")
        )));
    }
    Ok(())
}

/// Package name of an APK file.
pub fn package_name(apk: &Path) -> MikoResult<String> {
    Ok(read_manifest(apk)?.package)
}

fn archive(apk: &Path) -> MikoResult<zip::ZipArchive<File>> {
    let file = File::open(apk)
        .map_err(|e| MikoError::usage(format!("cannot open {}: {e}", apk.display())))?;
    zip::ZipArchive::new(file)
        .map_err(|e| MikoError::usage(format!("{} isn't an APK: {e}", apk.display())))
}

pub(crate) fn read_manifest(apk: &Path) -> MikoResult<Manifest> {
    manifest_from_archive(&mut archive(apk)?, apk)
}

fn manifest_from_archive(zip: &mut zip::ZipArchive<File>, apk: &Path) -> MikoResult<Manifest> {
    let mut entry = zip
        .by_name("AndroidManifest.xml")
        .map_err(|_| MikoError::usage(format!("{} has no AndroidManifest.xml", apk.display())))?;
    let mut bytes = Vec::new();
    entry
        .read_to_end(&mut bytes)
        .map_err(|e| MikoError::usage(format!("reading the manifest: {e}")))?;
    manifest_info(&bytes)
}

pub(crate) fn inspect(apk: &Path, language: Option<&str>) -> MikoResult<(String, Option<String>)> {
    let mut zip = archive(apk)?;
    let manifest = manifest_from_archive(&mut zip, apk)?;
    let name = match manifest.label {
        Some(Label::Text(text)) => Some(text),
        Some(Label::Resource(id)) => zip.by_name("resources.arsc").ok().and_then(|entry| {
            if entry.size() > RESOURCE_LIMIT {
                return None;
            }
            let mut bytes = Vec::new();
            entry.take(RESOURCE_LIMIT).read_to_end(&mut bytes).ok()?;
            resource_label(&bytes, id, language)
        }),
        None => None,
    };
    Ok((
        manifest.package,
        name.filter(|value| !value.trim().is_empty()),
    ))
}

// Android resource chunks are framed by a type, header size and total size.
fn resource_chunks(data: &[u8]) -> impl Iterator<Item = (u16, &[u8])> {
    let mut remaining = data;
    std::iter::from_fn(move || {
        let kind = u16_at(remaining, 0)?;
        let size = u32_at(remaining, 4)? as usize;
        if size < 8 {
            return None;
        }
        let (chunk, rest) = remaining.split_at_checked(size)?;
        remaining = rest;
        Some((kind, chunk))
    })
}

fn resource_children(chunk: &[u8]) -> Option<&[u8]> {
    chunk.get((u16_at(chunk, 2)? as usize)..)
}

fn resource_label(data: &[u8], mut id: u32, language: Option<&str>) -> Option<String> {
    let (RES_TABLE, table) = resource_chunks(data).next()? else {
        return None;
    };
    let children = resource_children(table)?;
    let (_, pool) = resource_chunks(children).find(|(kind, _)| *kind == RES_STRING_POOL)?;
    for _ in 0..8 {
        let (_, package) = resource_chunks(children).find(|(kind, chunk)| {
            *kind == RES_TABLE_PACKAGE && u32_at(chunk, 8) == Some(id >> 24)
        })?;
        let (_, _, kind, value) = resource_chunks(resource_children(package)?)
            .filter(|(kind, chunk)| {
                *kind == RES_TABLE_TYPE && chunk.get(8).copied() == Some((id >> 16) as u8)
            })
            .filter_map(|(_, chunk)| {
                let (kind, value) = resource_entry(chunk, (id & 0xffff) as usize)?;
                let locale = chunk.get(28..30)?;
                let language_priority = if language.is_some_and(|value| value.as_bytes() == locale)
                {
                    0
                } else if locale == [0, 0] {
                    1
                } else if locale == b"en" {
                    2
                } else {
                    3
                };
                let region_priority = usize::from(chunk.get(30..32)? != [0, 0]);
                Some((language_priority, region_priority, kind, value))
            })
            .min_by_key(|(language, region, _, _)| (*language, *region))?;
        match kind {
            TYPE_STRING => return strings(pool, 0).ok()?.into_iter().nth(value as usize),
            TYPE_REFERENCE if value != id => id = value,
            _ => return None,
        }
    }
    None
}

fn resource_entry(chunk: &[u8], index: usize) -> Option<(u8, u32)> {
    let header = u16_at(chunk, 2)? as usize;
    let flags = *chunk.get(9)?;
    let count = u32_at(chunk, 12)? as usize;
    let entries = u32_at(chunk, 16)? as usize;
    let offsets = chunk.get(header..entries)?;
    let offset = if flags & 1 != 0 {
        // Sparse entries store a resource index and an offset divided by four.
        offsets
            .as_chunks::<4>()
            .0
            .iter()
            .take(count)
            .find_map(|pair| {
                (u16_at(pair, 0)? as usize == index).then_some(u16_at(pair, 2)? as usize * 4)
            })?
    } else {
        if index >= count {
            return None;
        }
        if flags & 2 != 0 {
            let offset = u16_at(offsets, index * 2)?;
            (offset != u16::MAX).then_some(offset as usize * 4)?
        } else {
            let offset = u32_at(offsets, index * 4)?;
            (offset != u32::MAX).then_some(offset as usize)?
        }
    };
    let entry = chunk.get((entries + offset)..)?;
    let flags = u16_at(entry, 2)?;
    if flags & 8 != 0 {
        return Some(((flags >> 8) as u8, u32_at(entry, 4)?));
    }
    if flags & 1 != 0 {
        return None;
    }
    let value = entry.get((u16_at(entry, 0)? as usize)..)?;
    Some((*value.get(3)?, u32_at(value, 4)?))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// Builds a minimal binary manifest: `<manifest package="…">`.
    pub(crate) fn tiny_manifest(package: &str, utf8: bool) -> Vec<u8> {
        let strs = ["manifest", "package", package];
        // String pool.
        let mut data = Vec::new();
        let mut offsets = Vec::new();
        for s in strs {
            offsets.push(data.len() as u32);
            if utf8 {
                data.push(s.chars().count() as u8);
                data.push(s.len() as u8);
                data.extend_from_slice(s.as_bytes());
                data.push(0);
            } else {
                let units: Vec<u16> = s.encode_utf16().collect();
                data.extend_from_slice(&(units.len() as u16).to_le_bytes());
                for u in units {
                    data.extend_from_slice(&u.to_le_bytes());
                }
                data.extend_from_slice(&0u16.to_le_bytes());
            }
        }
        while data.len() % 4 != 0 {
            data.push(0);
        }
        let header = 28u32;
        let start = header + 4 * strs.len() as u32;
        let mut pool = Vec::new();
        pool.extend_from_slice(&RES_STRING_POOL.to_le_bytes());
        pool.extend_from_slice(&(header as u16).to_le_bytes());
        pool.extend_from_slice(&(start + data.len() as u32).to_le_bytes());
        pool.extend_from_slice(&(strs.len() as u32).to_le_bytes());
        pool.extend_from_slice(&0u32.to_le_bytes());
        pool.extend_from_slice(&(if utf8 { UTF8_FLAG } else { 0 }).to_le_bytes());
        pool.extend_from_slice(&start.to_le_bytes());
        pool.extend_from_slice(&0u32.to_le_bytes());
        for o in offsets {
            pool.extend_from_slice(&o.to_le_bytes());
        }
        pool.extend_from_slice(&data);
        // <manifest> start element with one attribute (raw value = string 2).
        let mut el = Vec::new();
        el.extend_from_slice(&RES_XML_START_ELEMENT.to_le_bytes());
        el.extend_from_slice(&16u16.to_le_bytes());
        el.extend_from_slice(&(36u32 + 20).to_le_bytes());
        el.extend_from_slice(&1u32.to_le_bytes()); // line
        el.extend_from_slice(&u32::MAX.to_le_bytes()); // comment
        el.extend_from_slice(&u32::MAX.to_le_bytes()); // ns
        el.extend_from_slice(&0u32.to_le_bytes()); // name = "manifest"
        el.extend_from_slice(&20u16.to_le_bytes()); // attributeStart
        el.extend_from_slice(&20u16.to_le_bytes()); // attributeSize
        el.extend_from_slice(&1u16.to_le_bytes()); // count
        el.extend_from_slice(&[0; 6]); // id/class/style
        el.extend_from_slice(&u32::MAX.to_le_bytes()); // attr ns
        el.extend_from_slice(&1u32.to_le_bytes()); // attr name = "package"
        el.extend_from_slice(&2u32.to_le_bytes()); // raw value
        el.extend_from_slice(&8u16.to_le_bytes());
        el.push(0);
        el.push(TYPE_STRING);
        el.extend_from_slice(&2u32.to_le_bytes());
        let mut out = Vec::new();
        out.extend_from_slice(&RES_XML.to_le_bytes());
        out.extend_from_slice(&8u16.to_le_bytes());
        out.extend_from_slice(&((8 + pool.len() + el.len()) as u32).to_le_bytes());
        out.extend_from_slice(&pool);
        out.extend_from_slice(&el);
        out
    }

    #[test]
    fn reads_package_from_utf16_and_utf8_pools() {
        assert_eq!(
            manifest_package(&tiny_manifest("com.example.shop", false)).unwrap(),
            "com.example.shop"
        );
        assert_eq!(
            manifest_package(&tiny_manifest("ly.miko.hello", true)).unwrap(),
            "ly.miko.hello"
        );
    }

    #[test]
    fn rejects_garbage_without_panicking() {
        assert!(manifest_package(b"").is_err());
        assert!(manifest_package(&[3, 0, 8, 0, 255, 255, 255, 255]).is_err());
        let mut m = tiny_manifest("a.b", false);
        m.truncate(m.len() - 10);
        assert!(manifest_package(&m).is_err());
    }
}
