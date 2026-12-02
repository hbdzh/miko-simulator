//! The pure part of `file.sync` (#27): which host paths a sync skips, the
//! adb batches of a mirror with its file-count guard, the debouncer that
//! coalesces watcher events, and the plan that turns changed paths into
//! device operations. No adb and no watcher here, so it's unit-tested on
//! temp folders.
//!
//! Paths are relative to the synced host folder; the empty path is the
//! folder itself.

use std::collections::BTreeSet;
use std::ffi::OsStr;
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

use miko_core::{MikoError, MikoResult};
use serde_json::json;

/// Skipped at any depth unless a sync opts out: version control and
/// dependency folders are big, rarely wanted on a device, and the cause of
/// most accidental huge syncs. `.DS_Store` is Finder's clutter.
pub const DEFAULT_IGNORE: [&str; 3] = [".git", "node_modules", ".DS_Store"];

/// A folder with more files than this (after skips) is refused unless the
/// caller raises `max_files`.
pub const DEFAULT_MAX_FILES: u64 = 10_000;

/// How long the folder must be quiet before a batch of changes goes out.
pub const QUIET: Duration = Duration::from_millis(300);

/// The longest a change waits while the folder keeps changing (a build
/// writing for minutes still reaches the device every 2 s).
pub const MAX_WAIT: Duration = Duration::from_secs(2);

/// Source paths per `adb push`, so a command line stays well under the
/// host's argument limit.
pub const PUSH_CHUNK: usize = 200;

/// Bytes per device shell script; old adb shell protocols cap a command at
/// 4 KiB.
pub const SCRIPT_LIMIT: usize = 4000;

/// File and folder names a sync skips.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ignore {
    names: BTreeSet<String>,
}

impl Ignore {
    /// `defaults` adds [`DEFAULT_IGNORE`]; `extra` are more exact names.
    pub fn new(defaults: bool, extra: &[String]) -> Self {
        let mut names: BTreeSet<String> = extra
            .iter()
            .map(|n| n.trim().to_string())
            .filter(|n| !n.is_empty())
            .collect();
        if defaults {
            names.extend(DEFAULT_IGNORE.iter().map(|n| n.to_string()));
        }
        Self { names }
    }

    pub fn names(&self) -> Vec<String> {
        self.names.iter().cloned().collect()
    }

    pub fn skips_name(&self, name: &OsStr) -> bool {
        name.to_str().is_some_and(|n| self.names.contains(n))
    }

    /// True when any part of `rel` is a skipped name.
    pub fn skips(&self, rel: &Path) -> bool {
        rel.components()
            .any(|c| matches!(c, Component::Normal(n) if self.skips_name(n)))
    }
}

/// One `adb push` (in [`PUSH_CHUNK`]s): `sources` (absolute host paths,
/// files or whole folders) into the device folder `dir`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Batch {
    /// Relative to the synced folder.
    pub dir: PathBuf,
    pub sources: Vec<PathBuf>,
    /// Files the sources hold, for progress.
    pub files: u64,
    /// `adb push --sync`: skip files the device already has at least as new.
    pub newer_only: bool,
}

/// How to copy a host folder to the device: create `mkdirs`, then run the
/// batches. A folder without anything skipped inside goes as one source of
/// its parent's batch, so a clean tree costs one `adb push`; only folders
/// holding something skipped are walked into.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Mirror {
    pub files: u64,
    pub bytes: u64,
    /// Regular files included in this scan, relative to the root.
    pub paths: BTreeSet<PathBuf>,
    pub mkdirs: Vec<PathBuf>,
    pub batches: Vec<Batch>,
}

/// Plans copying `sub` (relative to `root`, empty for all of it). Fails
/// with `usage` past `max_files` files, without walking further.
pub fn scan(root: &Path, sub: &Path, ignore: &Ignore, max_files: u64) -> MikoResult<Mirror> {
    let abs = root.join(sub);
    let mut walk = Walk {
        root,
        ignore,
        max_files,
        files: 0,
        bytes: 0,
        paths: BTreeSet::new(),
    };
    let dir = walk.dir(&abs, sub, true)?;
    Ok(Mirror {
        files: walk.files,
        bytes: walk.bytes,
        paths: walk.paths,
        mkdirs: dir.mkdirs,
        batches: dir.batches,
    })
}

struct Walk<'a> {
    root: &'a Path,
    ignore: &'a Ignore,
    max_files: u64,
    files: u64,
    bytes: u64,
    paths: BTreeSet<PathBuf>,
}

/// A walked folder: `clean` when nothing inside was skipped.
struct Walked {
    clean: bool,
    files: u64,
    mkdirs: Vec<PathBuf>,
    batches: Vec<Batch>,
}

impl Walk<'_> {
    fn count(&mut self, len: u64) -> MikoResult<()> {
        self.files += 1;
        self.bytes += len;
        if self.files > self.max_files {
            return Err(MikoError::usage(format!(
                "{} has more than {} files (not counting {}); pick a smaller folder, skip more names, or raise max_files",
                self.root.display(),
                self.max_files,
                self.ignore.names().join(", ")
            ))
            .with_data(json!({ "max_files": self.max_files })));
        }
        Ok(())
    }

    fn dir(&mut self, abs: &Path, rel: &Path, _top: bool) -> MikoResult<Walked> {
        let entries = match std::fs::read_dir(abs) {
            Ok(rd) => rd,
            Err(e) => {
                return Err(MikoError::usage(format!(
                    "can't read {}: {e}",
                    abs.display()
                )));
            }
        };
        let mut entries: Vec<_> = entries
            .collect::<Result<_, _>>()
            .map_err(|e| MikoError::sdk(format!("reading {}: {e}", abs.display())))?;
        entries.sort_by_key(|e| e.file_name());
        let mut clean = true;
        let mut files = 0;
        let mut sources = Vec::new();
        let mut in_sources = 0;
        let mut mkdirs = vec![rel.to_path_buf()];
        let mut nested = Vec::new();
        for e in entries {
            let name = e.file_name();
            if self.ignore.skips_name(&name) {
                clean = false;
                continue;
            }
            let path = e.path();
            // Not followed: a link could leave the folder or loop.
            let meta = std::fs::symlink_metadata(&path)
                .map_err(|e| MikoError::sdk(format!("reading {}: {e}", path.display())))?;
            if meta.is_dir() {
                let d = self.dir(&path, &rel.join(&name), false)?;
                files += d.files;
                if d.clean {
                    sources.push(path);
                    in_sources += d.files;
                } else {
                    clean = false;
                    mkdirs.extend(d.mkdirs);
                    nested.extend(d.batches);
                }
            } else if meta.is_file() {
                self.count(meta.len())?;
                self.paths.insert(rel.join(&name));
                files += 1;
                sources.push(path);
                in_sources += 1;
            } else {
                clean = false;
            }
        }
        let mut batches = Vec::new();
        if !sources.is_empty() {
            batches.push(Batch {
                dir: rel.to_path_buf(),
                sources,
                files: in_sources,
                newer_only: false,
            });
        }
        batches.extend(nested);
        Ok(Walked {
            clean,
            files,
            mkdirs,
            batches,
        })
    }
}

/// Coalesces watcher events: a batch is due once the folder has been quiet
/// for [`QUIET`], or [`MAX_WAIT`] after its first change.
#[derive(Debug, Default)]
pub struct Debouncer {
    paths: BTreeSet<PathBuf>,
    first: Option<Instant>,
    last: Option<Instant>,
}

impl Debouncer {
    pub fn add(&mut self, rel: PathBuf, now: Instant) {
        self.paths.insert(rel);
        self.first.get_or_insert(now);
        self.last = Some(now);
    }

    /// When the pending batch is due; `None` when nothing is pending.
    pub fn deadline(&self) -> Option<Instant> {
        Some((self.last? + QUIET).min(self.first? + MAX_WAIT))
    }

    /// The pending paths, if they are due at `now`.
    pub fn take(&mut self, now: Instant) -> Option<BTreeSet<PathBuf>> {
        if self.deadline()? > now {
            return None;
        }
        self.first = None;
        self.last = None;
        Some(std::mem::take(&mut self.paths))
    }
}

/// What a changed path is on the host now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Now {
    Gone,
    File,
    Dir,
    /// A symlink, socket or pipe: not synced.
    Other,
    /// Metadata could not be read; this is not evidence of deletion.
    Unavailable,
}

/// What [`plan`] asks the device to do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Op {
    Remove(PathBuf),
    PushFile(PathBuf),
    PushDir(PathBuf),
}

/// Turns changed paths into device operations by what each one is now (the
/// event kinds aren't trusted: FSEvents merges them, and a rename arrives as
/// its two paths). Gone → `Remove`, a file → `PushFile`, a folder →
/// `PushDir`. Paths inside a folder that is removed or pushed whole are
/// dropped, as are skipped names. The folder itself is never removed: a
/// sync whose folder is gone stops instead.
pub fn plan(changed: &BTreeSet<PathBuf>, ignore: &Ignore, now: impl Fn(&Path) -> Now) -> Vec<Op> {
    let mut ops = Vec::new();
    // Ancestors sort before their descendants (Path orders by component).
    let mut whole: Vec<&Path> = Vec::new();
    for rel in changed {
        if ignore.skips(rel) || whole.iter().any(|w| rel.starts_with(w)) {
            continue;
        }
        match now(rel) {
            Now::Gone if rel.as_os_str().is_empty() => {}
            Now::Gone => {
                whole.push(rel);
                ops.push(Op::Remove(rel.clone()));
            }
            Now::Dir => {
                whole.push(rel);
                ops.push(Op::PushDir(rel.clone()));
            }
            Now::File => ops.push(Op::PushFile(rel.clone())),
            Now::Other => {}
            Now::Unavailable => {}
        }
    }
    ops
}

/// What `rel` under `root` is now, without following a symlink.
pub fn probe(root: &Path, rel: &Path) -> Now {
    classify_metadata(std::fs::symlink_metadata(root.join(rel)))
}

fn classify_metadata(result: std::io::Result<std::fs::Metadata>) -> Now {
    match result {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Now::Gone,
        Err(_) => Now::Unavailable,
        Ok(m) if m.is_dir() => Now::Dir,
        Ok(m) if m.is_file() => Now::File,
        Ok(_) => Now::Other,
    }
}

/// `base` on the device joined with `rel` (always `/`-separated).
pub fn remote_path(base: &str, rel: &Path) -> String {
    let mut out = base.trim_end_matches('/').to_string();
    for c in rel.components() {
        if let Component::Normal(n) = c {
            out.push('/');
            out.push_str(&n.to_string_lossy());
        }
    }
    if out.is_empty() { "/".into() } else { out }
}

/// `cmd 'a' 'b' …` as few commands as fit in `limit` bytes each.
pub fn pack(cmd: &str, args: &[String], limit: usize) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for a in args {
        let q = miko_adb::shell_quote(a);
        if !cur.is_empty() && cur.len() + 1 + q.len() > limit {
            out.push(std::mem::take(&mut cur));
        }
        if cur.is_empty() {
            cur.push_str(cmd);
        }
        cur.push(' ');
        cur.push_str(&q);
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// Joins commands into `set -e` scripts of at most `limit` bytes (a longer
/// single command gets a script of its own).
pub fn scripts(commands: &[String], limit: usize) -> Vec<String> {
    const HEAD: &str = "set -e";
    let mut out = Vec::new();
    let mut cur = String::new();
    for c in commands {
        if !cur.is_empty() && cur.len() + 2 + c.len() > limit {
            out.push(std::mem::take(&mut cur));
        }
        if cur.is_empty() {
            cur.push_str(HEAD);
        }
        cur.push_str("; ");
        cur.push_str(c);
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// The device commands that prepare `ops`: removals, a file where a folder
/// was (and the reverse), and the folders pushes land in. `mkdirs` are the
/// folders of the `PushDir` scans.
pub fn prepare(remote: &str, ops: &[Op], mkdirs: &[PathBuf]) -> Vec<String> {
    let mut commands = Vec::new();
    let removes: Vec<String> = ops
        .iter()
        .filter_map(|o| match o {
            Op::Remove(r) => Some(remote_path(remote, r)),
            _ => None,
        })
        .collect();
    commands.extend(pack("rm -f", &removes, SCRIPT_LIMIT / 2));
    let mut dirs = BTreeSet::new();
    for o in ops {
        match o {
            Op::PushFile(r) => {
                let q = miko_adb::shell_quote(&remote_path(remote, r));
                commands.push(format!("[ ! -d {q} ]"));
                dirs.insert(remote_path(remote, r.parent().unwrap_or(Path::new(""))));
            }
            Op::PushDir(r) => {
                let q = miko_adb::shell_quote(&remote_path(remote, r));
                commands.push(format!("{{ [ ! -e {q} ] || [ -d {q} ]; }}"));
            }
            Op::Remove(_) => {}
        }
    }
    dirs.extend(mkdirs.iter().map(|d| remote_path(remote, d)));
    let dirs: Vec<String> = dirs.into_iter().collect();
    commands.extend(pack("mkdir -p", &dirs, SCRIPT_LIMIT / 2));
    commands
}

/// The batches that push `ops`' files, grouped by device folder.
pub fn file_batches(root: &Path, ops: &[Op]) -> Vec<Batch> {
    let mut batches: Vec<Batch> = Vec::new();
    for o in ops {
        let Op::PushFile(r) = o else { continue };
        let dir = r.parent().unwrap_or(Path::new("")).to_path_buf();
        match batches.iter_mut().find(|b| b.dir == dir) {
            Some(b) => {
                b.sources.push(root.join(r));
                b.files += 1;
            }
            None => batches.push(Batch {
                dir,
                sources: vec![root.join(r)],
                files: 1,
                newer_only: false,
            }),
        }
    }
    batches
}
