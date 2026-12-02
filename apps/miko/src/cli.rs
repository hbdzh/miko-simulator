//! Command-line definition (hand-written clap; every command is a thin call
//! over the daemon protocol).

use std::path::PathBuf;

use clap::{Parser, Subcommand};

#[derive(Debug, Parser)]
#[command(
    name = "miko",
    version,
    about = "Manage Cuttlefish arm64 Android devices on Apple Silicon",
    after_help = "Exit codes: 0 ok · 1 unexpected · 2 usage · 3 not found · 4 busy · 5 boot timeout · 6 sdk · 7 root failed · 8 daemon stale · 9 resource exhausted"
)]
pub struct Cli {
    /// Machine-readable output: {"miko_json": 2, "ok": …, "result"|"error": …}.
    #[arg(long, global = true)]
    pub json: bool,
    /// Only print results and errors (no progress).
    #[arg(long, short, global = true)]
    pub quiet: bool,
    /// Replace a running daemon of another version without asking.
    #[arg(long, global = true, env = "MIKO_RESTART_STALE")]
    pub restart_stale: bool,
    #[command(subcommand)]
    pub cmd: Cmd,
}

#[derive(Debug, Subcommand)]
pub enum Cmd {
    /// Run or control the miko simulator daemon (started automatically when needed).
    Daemon {
        #[command(subcommand)]
        action: Option<DaemonCmd>,
    },
    /// Create, start, stop and manage devices.
    Device {
        #[command(subcommand)]
        cmd: DeviceCmd,
    },
    /// Install an APK on a running device.
    Install {
        device: String,
        apk: PathBuf,
        /// Fail if the app is already installed (default: replace it).
        #[arg(long)]
        no_replace: bool,
        /// Grant all runtime permissions.
        #[arg(long)]
        grant: bool,
        /// Allow a version downgrade.
        #[arg(long)]
        downgrade: bool,
    },
    /// Copy a file to a device (default destination /sdcard/Download/).
    Push {
        device: String,
        local: PathBuf,
        remote: Option<String>,
    },
    /// Copy a file from a device.
    Pull {
        device: String,
        remote: String,
        local: PathBuf,
    },
    /// Record a running Android display to a silent MP4 without a player window.
    Record {
        device: String,
        output: PathBuf,
        #[arg(long, default_value_t = 10, value_parser = clap::value_parser!(u32).range(1..))]
        seconds: u32,
    },
    /// Show, follow or clear the device log.
    Logcat {
        device: String,
        /// Only the last N lines.
        #[arg(long, short = 'n')]
        lines: Option<u32>,
        /// Filter spec, e.g. `ActivityManager:I` (repeatable).
        #[arg(long = "filter")]
        filter: Vec<String>,
        /// Keep streaming new lines.
        #[arg(long, short)]
        follow: bool,
        /// Clear the log instead of showing it.
        #[arg(long, conflicts_with_all = ["follow", "lines"])]
        clear: bool,
    },
    /// Mirror input between Avo devices.
    InputSync {
        #[command(subcommand)]
        cmd: InputSyncCmd,
    },
    /// Control UI workflows.
    Flow {
        #[command(subcommand)]
        cmd: FlowCmd,
    },
    /// Inspect and cancel daemon jobs.
    Jobs {
        #[command(subcommand)]
        cmd: JobsCmd,
    },
    /// Remove Miko caches and MCP entries.
    Uninstall {
        #[arg(long)]
        purge: bool,
        #[arg(long, short)]
        yes: bool,
    },
    /// Serve the Miko MCP tools over stdio.
    Mcp {
        /// Allow destructive commands (reset, delete…) on devices the agent didn't create (D5).
        #[arg(long)]
        allow_destructive: bool,
    },
    /// List every protocol command (the same list the GUI and MCP see).
    Commands,
    /// Call any protocol command directly: `miko call device.list` or
    /// `miko call device.start '{"device":"Phone"}'`.
    Call {
        method: String,
        /// Params as a JSON object.
        params: Option<String>,
    },
    /// Interactive shell: run `miko` commands without the `miko` prefix,
    /// with `use <device>`, tab completion and history. With a file (or
    /// piped input) it runs each line in order and stops at the first failure.
    Shell {
        /// A script of shell lines (`#` starts a comment).
        script: Option<PathBuf>,
    },
    /// Print shell completions.
    Completions { shell: clap_complete::Shell },
}

#[derive(Debug, Subcommand)]
pub enum DaemonCmd {
    /// Run the daemon in the foreground (what auto-start runs).
    Run,
    /// Stop the daemon and its Avo devices.
    Stop,
    /// Daemon version, uptime and device counts.
    Status,
}

#[derive(Debug, Subcommand)]
pub enum DeviceCmd {
    /// Register an unpacked Cuttlefish arm64 image.
    Create {
        name: String,
        #[arg(long)]
        image_dir: PathBuf,
        #[arg(long)]
        runtime_app: Option<PathBuf>,
        #[arg(long)]
        adb_path: Option<PathBuf>,
        #[arg(long)]
        agent_owned: bool,
    },
    List,
    Details {
        device: String,
    },
    Start {
        device: String,
    },
    Stop {
        device: String,
    },
    Restart {
        device: String,
    },
    ConnectInfo {
        device: String,
    },
}

#[derive(Debug, Subcommand)]
pub enum InputSyncCmd {
    /// Start forwarding input from the leader to the followers.
    Start {
        leader: String,
        #[arg(required = true)]
        followers: Vec<String>,
    },
    Stop,
    Status,
}

#[derive(Debug, Subcommand)]
pub enum JobsCmd {
    /// Running jobs.
    List {
        /// Include finished jobs.
        #[arg(long)]
        all: bool,
    },
    /// Wait for a job and print its result.
    Wait { job: String },
    /// Cancel a job.
    Cancel { job: String },
}

#[derive(Debug, Subcommand)]
pub enum FlowCmd {
    /// Run a workflow JSON file independently on each device.
    Run {
        file: PathBuf,
        #[arg(long, required = true)]
        device: Vec<String>,
        #[arg(long)]
        paused: bool,
        #[arg(long)]
        screenshots: bool,
    },
    /// Show the current workflow node.
    Status { device: String },
    /// Pause, resume, step, or stop a device's workflow.
    Control { device: String, command: String },
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::CommandFactory;

    /// Regression: `-f` was claimed by both `--filter` and `--follow`; clap
    /// panics on that at runtime in debug builds. Checks every subcommand.
    #[test]
    fn cli_definition_is_valid() {
        Cli::command().debug_assert();
    }
}
