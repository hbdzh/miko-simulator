// SPDX-License-Identifier: Apache-2.0
//! Isolate Vision in a fresh process because recognition can fail after daemon idle.
#![allow(unsafe_code)] // Vision has no direct safe Rust API in this workspace.

use miko_automation::Point;
use miko_core::{MikoError, MikoResult};

unsafe extern "C" {
    fn miko_find_text(
        png: *const u8,
        len: usize,
        text: *const u8,
        count: usize,
        point: *mut f64,
    ) -> i32;
}

pub fn run_ocr_worker() -> std::io::Result<()> {
    use std::io::{BufRead, Read};
    let mut input = std::io::stdin().lock();
    let mut line = String::new();
    input.read_line(&mut line)?;
    let text: String = serde_json::from_str(&line)?;
    let mut png = Vec::new();
    input.read_to_end(&mut png)?;
    let mut point = [0.0; 2];
    // SAFETY: both slices remain live throughout this synchronous call. The
    // Objective-C implementation copies their bytes, retains no pointers and
    // only writes the two doubles in our exclusive output buffer.
    let result = unsafe {
        miko_find_text(
            png.as_ptr(),
            png.len(),
            text.as_ptr(),
            text.len(),
            point.as_mut_ptr(),
        )
    };
    serde_json::to_writer(std::io::stdout().lock(), &(result, point))?;
    Ok(())
}

async fn recognize(png: &[u8], text: &str) -> std::io::Result<(i32, [f64; 2])> {
    use std::process::Stdio;
    use tokio::io::AsyncWriteExt;
    let mut child = tokio::process::Command::new(std::env::current_exe()?)
        .arg("--miko-ocr-worker")
        .kill_on_drop(true)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut input = child
        .stdin
        .take()
        .ok_or_else(|| std::io::Error::other("missing OCR input"))?;
    let mut header = serde_json::to_vec(text)?;
    header.push(b'\n');
    input.write_all(&header).await?;
    input.write_all(png).await?;
    drop(input);
    let output = child.wait_with_output().await?;
    if !output.status.success() {
        return Err(std::io::Error::other(format!(
            "OCR worker exited with {}",
            output.status
        )));
    }
    Ok(serde_json::from_slice(&output.stdout)?)
}

pub(super) async fn find(png: &[u8], text: &str) -> MikoResult<Option<Point>> {
    // A cold Vision request can stall or fail. Retry the same frame once,
    // never treating a recognition error as a negative match.
    // Vision took ~15 s to initialize after idle on an M4. A workflow's
    // own deadline and cancellation still take precedence over this limit.
    let attempt = || tokio::time::timeout(std::time::Duration::from_secs(30), recognize(png, text));
    let outcome = match attempt().await {
        Err(_) | Ok(Ok((-1, _))) => attempt().await,
        other => other,
    };
    let (result, point) = outcome
        .map_err(|_| MikoError::unexpected("Vision text recognition timed out"))?
        .map_err(|e| MikoError::unexpected(format!("recognizing text: {e}")))?;
    match result {
        0 => Ok(None),
        1 => Ok(Some(Point {
            x: point[0],
            y: point[1],
        })),
        2 => Err(MikoError::usage("multiple OCR lines match")),
        _ => Err(MikoError::unexpected("Vision text recognition failed")),
    }
}
