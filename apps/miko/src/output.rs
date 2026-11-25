//! Printing results: human text, or a versioned JSON envelope (D10).

use std::io::{IsTerminal, Write};

use miko_core::{Job, MikoError};
use serde_json::{Value, json};

/// Version of the `--json` envelope. Bump on breaking changes (docs/cli.md).
pub const JSON_VERSION: u32 = 2;

#[derive(Debug, Clone, Copy)]
pub struct Out {
    pub json: bool,
    pub quiet: bool,
}

impl Out {
    /// Prints a successful result.
    pub fn ok(&self, result: &Value, human: impl FnOnce(&Value) -> String) {
        if self.json {
            println!(
                "{}",
                json!({ "miko_json": JSON_VERSION, "ok": true, "result": result })
            );
        } else {
            let text = human(result);
            if !text.is_empty() {
                println!("{}", text.trim_end());
            }
        }
    }

    /// Prints an error (to stdout as JSON, else stderr) and returns its exit code.
    pub fn err(&self, e: &MikoError) -> u8 {
        if self.json {
            println!(
                "{}",
                json!({ "miko_json": JSON_VERSION, "ok": false, "error": { "code": e.code, "exit_code": e.code.exit_code(), "message": e.message, "data": e.data } })
            );
        } else {
            let mut stderr = std::io::stderr().lock();
            let _ = writeln!(stderr, "error: {}", e.message);
            if let Some(hint) = hint(e) {
                let _ = writeln!(stderr, "hint: {hint}");
            }
        }
        e.code.exit_code()
    }

    /// Progress of a job, on stderr.
    pub fn progress(&self, job: &Job) {
        if self.json || self.quiet {
            return;
        }
        let pct = job
            .progress
            .map(|p| format!("{:>3.0}%", p * 100.0))
            .unwrap_or_else(|| "  …".into());
        let mut stderr = std::io::stderr().lock();
        if std::io::stderr().is_terminal() {
            let _ = write!(stderr, "\r\x1b[2K[{pct}] {} {}", job.kind, job.message);
        } else {
            let _ = writeln!(stderr, "[{pct}] {} {}", job.kind, job.message);
        }
        let _ = stderr.flush();
    }

    /// Ends a progress line.
    pub fn progress_done(&self) {
        if !self.json && !self.quiet && std::io::stderr().is_terminal() {
            eprintln!();
        }
    }

    /// Informational line on stderr.
    pub fn info(&self, text: &str) {
        if !self.json && !self.quiet {
            eprintln!("{text}");
        }
    }
}

fn hint(e: &MikoError) -> Option<&'static str> {
    use miko_core::ErrorCode::*;
    match e.code {
        DaemonStale => Some("run again with --restart-stale to replace the running daemon"),
        Busy => Some("wait for the running operation, or cancel it with `miko jobs cancel <job>`"),
        BootTimeout => Some("see the avo-vmm log path in the error"),
        ResourceExhausted => Some("stop an unused Avo device and try again"),
        _ => None,
    }
}

fn s(v: &Value, key: &str) -> String {
    match v.get(key) {
        Some(Value::String(x)) => x.clone(),
        Some(Value::Null) | None => String::new(),
        Some(other) => other.to_string(),
    }
}

/// Left-aligned columns.
pub fn table(headers: &[&str], rows: Vec<Vec<String>>) -> String {
    let mut widths: Vec<usize> = headers.iter().map(|h| h.chars().count()).collect();
    for r in &rows {
        for (i, c) in r.iter().enumerate() {
            if let Some(w) = widths.get_mut(i) {
                *w = (*w).max(c.chars().count());
            }
        }
    }
    let line = |cells: Vec<String>| {
        cells
            .iter()
            .enumerate()
            .map(|(i, c)| format!("{c:<w$}", w = widths.get(i).copied().unwrap_or(0)))
            .collect::<Vec<_>>()
            .join("  ")
            .trim_end()
            .to_string()
    };
    let mut out = vec![line(headers.iter().map(|h| h.to_string()).collect())];
    out.extend(rows.into_iter().map(line));
    out.join("\n")
}

pub fn devices(value: &Value) -> String {
    let rows = value
        .as_array()
        .into_iter()
        .flatten()
        .map(|device| {
            let state = if device["running"] == true {
                "running"
            } else {
                "stopped"
            };
            vec![s(device, "device"), state.into(), s(device, "image_dir")]
        })
        .collect();
    table(&["Device", "State", "Cuttlefish image"], rows)
}
