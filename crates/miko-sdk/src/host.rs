//! Facts about the host machine: ABI, hypervisor, free disk space, memory.

use std::path::Path;
use std::process::Command;

use miko_core::{ErrorCode, MikoError, MikoResult, ResultExt};

/// Bytes available to this user on the volume holding `path` (or its nearest
/// existing ancestor).
pub fn free_space(path: &Path) -> MikoResult<u64> {
    let existing = path.ancestors().find(|p| p.exists()).ok_or_else(|| {
        MikoError::unexpected(format!("no existing ancestor of {}", path.display()))
    })?;
    fs4::available_space(existing).ctx(
        ErrorCode::Sdk,
        format!("free space of {}", existing.display()),
    )
}

/// Fails with `sdk` if fewer than `needed` bytes are free at `path`.
pub fn ensure_free_space(path: &Path, needed: u64) -> MikoResult<()> {
    let free = free_space(path)?;
    if free < needed {
        return Err(MikoError::sdk(format!(
            "not enough disk space at {}: need {:.1} GB, {:.1} GB free",
            path.display(),
            needed as f64 / 1e9,
            free as f64 / 1e9
        ))
        .with_data(serde_json::json!({"needed": needed, "free": free})));
    }
    Ok(())
}

/// Host RAM in MB (D42 budget).
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize, schemars::JsonSchema,
)]
pub struct HostMemory {
    pub total_mb: u64,
    /// What the OS could hand out now without swapping (free + reclaimable).
    pub available_mb: u64,
}

const MB: u64 = 1024 * 1024;

/// Read physical and available host memory using macOS system tools.
pub fn memory() -> MikoResult<HostMemory> {
    let total = command_out("sysctl", &["-n", "hw.memsize"])?;
    let vm = command_out("vm_stat", &[])?;
    parse_macos(&total, &vm)
}

fn command_out(program: &str, args: &[&str]) -> MikoResult<String> {
    let out = Command::new(program)
        .args(args)
        .output()
        .ctx(ErrorCode::Unexpected, format!("running {program}"))?;
    if !out.status.success() {
        return Err(MikoError::unexpected(format!(
            "{program} failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        )));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn bad(what: &str) -> MikoError {
    MikoError::unexpected(format!("unreadable {what}"))
}

/// `sysctl -n hw.memsize` (bytes) and `vm_stat` (pages). Available is free +
/// inactive + speculative + purgeable pages, as Activity Monitor counts it.
pub fn parse_macos(memsize: &str, vm_stat: &str) -> MikoResult<HostMemory> {
    let total: u64 = memsize.trim().parse().map_err(|_| bad("hw.memsize"))?;
    let page: u64 = vm_stat
        .lines()
        .next()
        .and_then(|l| l.split("page size of ").nth(1))
        .and_then(|r| r.split_whitespace().next())
        .and_then(|n| n.parse().ok())
        .ok_or_else(|| bad("vm_stat page size"))?;
    let pages = |key: &str| -> u64 {
        vm_stat
            .lines()
            .find_map(|l| l.strip_prefix(key))
            .and_then(|r| r.trim().trim_end_matches('.').parse().ok())
            .unwrap_or(0)
    };
    let free = [
        "Pages free:",
        "Pages inactive:",
        "Pages speculative:",
        "Pages purgeable:",
    ]
    .iter()
    .map(|k| pages(k))
    .sum::<u64>();
    Ok(HostMemory {
        total_mb: total / MB,
        available_mb: (free * page / MB).min(total / MB),
    })
}

/// Physical footprint of the VMM process and its direct children, in MiB.
pub fn process_footprint_mb(pid: u32) -> Option<u64> {
    footprint_of(&process_tree(pid))
}

/// Sample the emulator launcher and its direct children. 100% is one core.
pub fn process_cpu_percent(pid: u32) -> Option<u32> {
    let pids = process_tree(pid)
        .iter()
        .map(u32::to_string)
        .collect::<Vec<_>>()
        .join(",");
    let output = Command::new("ps")
        .args(["-p", &pids, "-o", "%cpu="])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let output = String::from_utf8(output.stdout).ok()?;
    parse_ps_cpu(&output)
}

fn parse_ps_cpu(output: &str) -> Option<u32> {
    let mut values = output.split_whitespace().map(str::parse::<f64>);
    let first = values.next()?.ok()?;
    let sum = values.try_fold(first, |sum, value| Some(sum + value.ok()?))?;
    if !sum.is_finite() || sum < 0.0 {
        return None;
    }
    Some(sum.round() as u32)
}

/// Collect the VMM process and its direct children.
pub fn process_tree(pid: u32) -> Vec<u32> {
    let mut pids = vec![pid];
    if let Ok(out) = Command::new("pgrep")
        .args(["-P", &pid.to_string()])
        .output()
    {
        pids.extend(
            String::from_utf8_lossy(&out.stdout)
                .split_whitespace()
                .filter_map(|p| p.parse::<u32>().ok()),
        );
    }
    pids
}

fn footprint_of(pids: &[u32]) -> Option<u64> {
    let mut args = vec![
        "-l".to_string(),
        "1".into(),
        "-stats".into(),
        "pid,mem".into(),
    ];
    for p in pids {
        args.extend(["-pid".into(), p.to_string()]);
    }
    let out = Command::new("top").args(&args).output().ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let sum: u64 = text
        .lines()
        .filter_map(|l| {
            let mut cols = l.split_whitespace();
            let pid: u32 = cols.next()?.parse().ok()?;
            pids.contains(&pid).then(|| parse_top_mem(cols.next()?))?
        })
        .sum();
    (sum > 0).then_some(sum)
}

/// `top`'s MEM column (`4643M`, `812K+`, `2G-`) in MB.
pub fn parse_top_mem(v: &str) -> Option<u64> {
    let v = v.trim_end_matches(['+', '-']);
    let (num, unit) = v.split_at(v.find(|c: char| !c.is_ascii_digit() && c != '.')?);
    let n: f64 = num.parse().ok()?;
    let mb = match unit {
        "B" => n / (1024.0 * 1024.0),
        "K" => n / 1024.0,
        "M" => n,
        "G" => n * 1024.0,
        "T" => n * 1024.0 * 1024.0,
        _ => return None,
    };
    Some(mb.round() as u64)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cpu_sample_sums_processes() {
        assert_eq!(parse_ps_cpu(" 0.5\n 124.7\n"), Some(125));
        assert_eq!(parse_ps_cpu(""), None);
        assert_eq!(parse_ps_cpu("not-a-number"), None);
    }

    const VM_STAT: &str = "\
Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                                     4495.
Pages active:                                 167909.
Pages inactive:                               152642.
Pages speculative:                             13916.
Pages throttled:                                   0.
Pages wired down:                             233989.
Pages purgeable:                                   8.
\"Translation faults\":                     2844410524.
";

    #[test]
    fn host_memory_parsers() {
        let m = parse_macos("17179869184\n", VM_STAT).unwrap();
        assert_eq!(m.total_mb, 16384);
        // (4495 + 152642 + 13916 + 8) pages × 16 KiB.
        assert_eq!(m.available_mb, 2672);
        assert!(parse_macos("x", VM_STAT).is_err());
        assert!(parse_macos("1", "no header").is_err());
    }

    #[test]
    fn top_mem_units() {
        assert_eq!(parse_top_mem("4643M"), Some(4643));
        assert_eq!(parse_top_mem("812K+"), Some(1));
        assert_eq!(parse_top_mem("2G-"), Some(2048));
        assert_eq!(parse_top_mem("1.5G"), Some(1536));
        assert_eq!(parse_top_mem("-"), None);
        assert_eq!(parse_top_mem("12"), None);
    }

    #[test]
    fn host_memory_probe_works_here() {
        let m = memory().unwrap();
        assert!(m.total_mb >= 1024, "{m:?}");
        assert!(m.available_mb <= m.total_mb, "{m:?}");
        assert!(
            process_footprint_mb(std::process::id()).is_some(),
            "our own footprint"
        );
    }

    #[test]
    fn free_space_uses_existing_ancestor() {
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("a/b/c");
        assert!(free_space(&missing).unwrap() > 0);
        let err = ensure_free_space(&missing, u64::MAX).unwrap_err();
        assert_eq!(err.code, ErrorCode::Sdk);
    }
}
