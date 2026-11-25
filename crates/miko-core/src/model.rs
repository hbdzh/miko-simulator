//! Runtime connections and daemon jobs.

use chrono::{DateTime, Utc};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use uuid::Uuid;

/// The shared-memory layout currently exported by scanout 0.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct FrameLayout {
    pub generation: u32,
    pub shm_name: String,
}

/// The virtio-snd playback ring exported by one Avo boot.
#[derive(Debug, Clone, Serialize)]
pub struct AudioTap {
    pub epoch: u64,
    pub shm_name: String,
}

/// The host endpoints for one boot of an Avo device.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ConnectInfo {
    pub boot_id: Uuid,
    pub adb_serial: String,
    pub adb_path: PathBuf,
    pub frame: Option<FrameLayout>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum JobState {
    Pending,
    Running,
    Succeeded,
    Failed,
    Cancelled,
}

impl JobState {
    pub fn is_terminal(self) -> bool {
        matches!(self, Self::Succeeded | Self::Failed | Self::Cancelled)
    }
}

/// Bytes done and expected of a job's current download.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct JobBytes {
    pub done: u64,
    pub total: u64,
}

/// A long-running operation (image download, boot, Magisk patch).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Job {
    pub id: Uuid,
    /// The command that started it, e.g. `device.start`.
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<Uuid>,
    /// 0.0 ..= 1.0, or `None` when indeterminate.
    pub progress: Option<f32>,
    /// Human-readable current step.
    #[serde(default)]
    pub message: String,
    /// Bytes done of the current download, while there is one (gap B5).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<JobBytes>,
    pub state: JobState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<crate::MikoError>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<serde_json::Value>,
    pub created_at: DateTime<Utc>,
}
/// An Android display size in the current orientation.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
pub struct DisplaySize {
    pub width: u32,
    pub height: u32,
}

impl DisplaySize {
    pub fn is_valid(self) -> bool {
        self.width != 0 && self.height != 0
    }

    /// Map a normalized logical display point to the scanout, including the
    /// centered viewport Android uses when the aspect ratios differ.
    pub fn project(self, (x, y): (f64, f64), scanout: Self) -> (f64, f64) {
        let (w, h) = (u64::from(self.width), u64::from(self.height));
        let (sw, sh) = (u64::from(scanout.width), u64::from(scanout.height));
        let (vw, vh) = if sw * h < sh * w {
            (sw, h * sw / w)
        } else {
            (w * sh / h, sh)
        };
        (
            (((sw - vw) / 2) as f64 + x * vw as f64) / sw as f64,
            (((sh - vh) / 2) as f64 + y * vh as f64) / sh as f64,
        )
    }
}

pub const MAX_GUEST_TEXT_BYTES: usize = 256 * 1024;
