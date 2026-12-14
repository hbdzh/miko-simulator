//! `miko`: the Miko CLI, daemon and MCP server.

mod cli;
mod output;
mod shell;
mod uninstall;

use std::io::{BufRead, IsTerminal, Write};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use clap::{CommandFactory, Parser};
use cli::{Cli, Cmd, DaemonCmd, DeviceCmd, FlowCmd, InputSyncCmd, JobsCmd};
use miko_client::{Client, SpawnOptions};
use miko_core::{ErrorCode, Job, JobState, MikoError, MikoPaths, MikoResult};
use output::Out;
use serde_json::{Value, json};
use uuid::Uuid;

fn main() -> ExitCode {
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--miko-ocr-worker")) {
        return match miko_daemon::run_ocr_worker() {
            Ok(()) => ExitCode::SUCCESS,
            Err(_) => ExitCode::FAILURE,
        };
    }
    let cli = Cli::parse();
    let out = Out {
        json: cli.json,
        quiet: cli.quiet,
    };
    let code = match &cli.cmd {
        Cmd::Completions { shell } => {
            clap_complete::generate(*shell, &mut Cli::command(), "miko", &mut std::io::stdout());
            0
        }
        Cmd::Daemon {
            action: None | Some(DaemonCmd::Run),
        } => run_daemon(out),
        Cmd::Shell { script } => shell::main(&cli, script.as_deref(), out),
        _ => match tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => match rt.block_on(run(cli, out)) {
                Ok(()) => 0,
                Err(e) => out.err(&e),
            },
            Err(e) => out.err(&MikoError::unexpected(format!("tokio runtime: {e}"))),
        },
    };
    ExitCode::from(code)
}

fn interactive(out: Out) -> bool {
    !out.json && std::io::stdin().is_terminal() && std::io::stderr().is_terminal()
}

/// Asks a yes/no question on the terminal.
fn ask(question: &str, default_yes: bool) -> bool {
    eprint!(
        "{question} {} ",
        if default_yes { "[Y/n]" } else { "[y/N]" }
    );
    let _ = std::io::stderr().flush();
    let mut answer = String::new();
    if std::io::stdin().lock().read_line(&mut answer).is_err() {
        return false;
    }
    match answer.trim().to_ascii_lowercase().as_str() {
        "" => default_yes,
        a => a == "y" || a == "yes",
    }
}

fn confirm(out: Out, yes: bool, what: &str) -> MikoResult<()> {
    if yes {
        return Ok(());
    }
    if interactive(out) {
        return if ask(&format!("{what}?"), false) {
            Ok(())
        } else {
            Err(MikoError::usage("cancelled"))
        };
    }
    Err(MikoError::usage(format!("{what}: pass --yes to confirm")))
}

async fn connect(paths: &MikoPaths, restart_stale: bool, out: Out) -> MikoResult<Client> {
    let mut opts = SpawnOptions {
        program: std::env::current_exe().ok(),
        restart_stale,
        timeout: None,
    };
    match Client::connect_or_spawn(paths, "cli", &opts).await {
        Err(e) if e.code == ErrorCode::DaemonStale && interactive(out) => {
            eprintln!("{}", e.message);
            if !ask("Restart the daemon and stop its running devices?", true) {
                return Err(e);
            }
            opts.restart_stale = true;
            Client::connect_or_spawn(paths, "cli", &opts).await
        }
        other => other,
    }
}

/// Follows a `{job, pending}` answer to its end, with an optional deadline
/// after which the job is cancelled.
async fn follow(
    client: &Client,
    out: Out,
    v: Value,
    timeout: Option<Duration>,
) -> MikoResult<Value> {
    let Some(job) = miko_client::pending_job(&v) else {
        return Ok(v);
    };
    let deadline = timeout.map(|t| tokio::time::Instant::now() + t);
    let mut last: Option<(Option<f32>, String)> = None;
    loop {
        let j: Job = client.wait_job(job, Some(Duration::from_secs(1))).await?;
        if last.as_ref() != Some(&(j.progress, j.message.clone())) {
            out.progress(&j);
            last = Some((j.progress, j.message.clone()));
        }
        match j.state {
            JobState::Succeeded => {
                out.progress_done();
                return Ok(j.result.unwrap_or(Value::Null));
            }
            JobState::Failed => {
                out.progress_done();
                return Err(j
                    .error
                    .unwrap_or_else(|| MikoError::unexpected(format!("{} failed", j.kind))));
            }
            JobState::Cancelled => {
                out.progress_done();
                return Err(miko_core::cancel::cancelled());
            }
            JobState::Pending | JobState::Running => {}
        }
        if let Some(d) = deadline
            && tokio::time::Instant::now() >= d
        {
            out.progress_done();
            let _ = client.cancel_job(job).await;
            let _ = client.wait_job(job, Some(Duration::from_secs(30))).await;
            let secs = timeout.map(|t| t.as_secs()).unwrap_or(0);
            return Err(if j.kind == "device.start" {
                MikoError::boot_timeout(format!(
                    "the device did not boot within {secs} s; the boot was cancelled"
                ))
            } else {
                MikoError::unexpected(format!(
                    "{} did not finish within {secs} s; it was cancelled",
                    j.kind
                ))
            }
            .with_data(json!({ "job": job })));
        }
    }
}

async fn exec(client: &Client, out: Out, method: &str, params: Value) -> MikoResult<Value> {
    follow(client, out, client.call(method, params).await?, None).await
}

fn job_id(value: &str) -> MikoResult<Uuid> {
    value
        .parse()
        .map_err(|_| MikoError::usage(format!("invalid job ID: {value}")))
}

async fn run(cli: Cli, out: Out) -> MikoResult<()> {
    let paths = MikoPaths::discover()?;
    if before_connect(&paths, &cli.cmd, out).await? {
        return Ok(());
    }
    let client = connect(&paths, cli.restart_stale, out).await?;
    if let Cmd::Mcp { allow_destructive } = cli.cmd {
        // MCP owns stdout from here on.
        let opts = miko_mcp::McpOptions { allow_destructive };
        return miko_mcp::serve_stdio(client, opts).await;
    }
    dispatch(&client, cli.cmd, out).await
}

/// Commands that run without a daemon connection (`daemon stop`,
/// `uninstall`, `flash`); returns whether `cmd` was one of them.
async fn before_connect(paths: &MikoPaths, cmd: &Cmd, out: Out) -> MikoResult<bool> {
    if let Cmd::Daemon {
        action: Some(DaemonCmd::Stop),
    } = cmd
    {
        let socket = paths.socket();
        if !socket.exists() {
            out.ok(&json!({ "stopped": false }), |_| {
                "The daemon isn't running.".into()
            });
            return Ok(true);
        }
        miko_client::shutdown_daemon(&socket).await?;
        out.ok(&json!({ "stopped": true }), |_| "Daemon stopped.".into());
        return Ok(true);
    }
    if let Cmd::Uninstall { purge, yes } = cmd {
        let what = if *purge {
            "Remove the miko daemon, MCP entries, caches, logs AND all miko device data"
        } else {
            "Remove the miko daemon, MCP entries, caches and logs (devices are kept)"
        };
        confirm(out, *yes, what)?;
        let home = std::env::var_os("HOME")
            .map(std::path::PathBuf::from)
            .ok_or_else(|| MikoError::usage("HOME is missing"))?;
        let report = uninstall::run(paths, &home, *purge).await?;
        let v = serde_json::to_value(&report).unwrap_or(Value::Null);
        out.ok(&v, |_| {
            let mut lines = Vec::new();
            if !report.stopped_devices.is_empty() {
                lines.push(format!("Stopped {}.", report.stopped_devices.join(", ")));
            }
            for m in &report.mcp {
                lines.push(format!("Removed MCP entries {:?} from {} (backup: {}).", m.removed, m.file.display(), m.backup.display()));
            }
            for p in &report.removed {
                lines.push(format!("Deleted {}.", p.display()));
            }
            for p in &report.kept {
                lines.push(format!("Kept {} (use --purge to delete device data).", p.display()));
            }
            lines.push("Android Studio's SDK and devices were not touched. Remove the app itself by moving miko simulator.app to the Trash.".into());
            lines.join("\n")
        });
        return Ok(true);
    }
    Ok(false)
}

/// Runs a command that needs the daemon over an open connection (the CLI's
/// one-shot path and every line of `miko shell`).
async fn dispatch(client: &Client, cmd: Cmd, out: Out) -> MikoResult<()> {
    let (method, parameters) = match cmd {
        Cmd::Daemon {
            action: Some(DaemonCmd::Status),
        } => ("daemon.status", json!({})),
        Cmd::Device { cmd } => match cmd {
            DeviceCmd::Create {
                name,
                image_dir,
                runtime_app,
                adb_path,
                agent_owned,
            } => (
                "device.create",
                json!({"device":name,"image_dir":image_dir,"runtime_app":runtime_app,"adb_path":adb_path,"agent_owned":agent_owned}),
            ),
            DeviceCmd::List => ("device.list", json!({})),
            DeviceCmd::Details { device } => ("device.details", json!({"device":device})),
            DeviceCmd::Start { device } => ("device.start", json!({"device":device})),
            DeviceCmd::Stop { device } => ("device.stop", json!({"device":device})),
            DeviceCmd::Restart { device } => {
                exec(client, out, "device.stop", json!({"device":device})).await?;
                ("device.start", json!({"device":device}))
            }
            DeviceCmd::ConnectInfo { device } => ("device.connect_info", json!({"device":device})),
        },
        Cmd::Install {
            device,
            apk,
            no_replace,
            grant,
            downgrade,
        } => (
            "file.install",
            json!({"device":device,"apk":apk,"replace":!no_replace,"grant_permissions":grant,"downgrade":downgrade}),
        ),
        Cmd::Push {
            device,
            local,
            remote,
        } => (
            "file.push",
            json!({"device":device,"local":local,"remote":remote}),
        ),
        Cmd::Pull {
            device,
            remote,
            local,
        } => (
            "file.pull",
            json!({"device":device,"local":local,"remote":remote}),
        ),
        Cmd::Record {
            device,
            output,
            seconds,
        } => (
            "media.record",
            json!({"device":device,"path":std::path::absolute(output)
                .map_err(|e| MikoError::usage(format!("invalid recording output: {e}")))?,"seconds":seconds}),
        ),
        Cmd::Logcat {
            device,
            lines,
            filter,
            follow: false,
            clear: false,
        } => (
            "logcat.dump",
            json!({"device":device,"lines":lines,"filter":filter}),
        ),
        Cmd::Logcat {
            device,
            clear: true,
            ..
        } => ("logcat.clear", json!({"device":device})),
        Cmd::Logcat { device, filter, .. } => {
            let mut events = client.events();
            client
                .call("logcat.follow", json!({"device":device,"filter":filter}))
                .await?;
            while let Ok(event) = events.recv().await {
                if event.topic == "logcat" {
                    out.ok(&event.data, |v| {
                        v["line"].as_str().unwrap_or_default().to_owned()
                    });
                }
            }
            return Ok(());
        }
        Cmd::InputSync { cmd } => match cmd {
            InputSyncCmd::Start { leader, followers } => {
                let leader = device_boot(client, &leader).await?;
                let mut boots = Vec::with_capacity(followers.len());
                for follower in followers {
                    boots.push(device_boot(client, &follower).await?);
                }
                ("avo.sync", json!({"leader":leader,"followers":boots}))
            }
            InputSyncCmd::Stop => ("avo.sync", json!({})),
            InputSyncCmd::Status => ("avo.sync_status", json!({})),
        },
        Cmd::Jobs { cmd } => match cmd {
            JobsCmd::List { all } => ("jobs.list", json!({"all":all})),
            JobsCmd::Cancel { job } => ("jobs.cancel", json!({"job":job_id(&job)?})),
            JobsCmd::Wait { job } => {
                let result = follow(
                    client,
                    out,
                    json!({"job":job_id(&job)?,"pending":true}),
                    None,
                )
                .await?;
                out.ok(&result, pretty);
                return Ok(());
            }
        },
        Cmd::Flow { cmd } => match cmd {
            FlowCmd::Run {
                file,
                device,
                paused,
                screenshots,
            } => {
                let raw = tokio::fs::read(&file)
                    .await
                    .map_err(|e| MikoError::usage(format!("{}: {e}", file.display())))?;
                let flow: Value = serde_json::from_slice(&raw)
                    .map_err(|e| MikoError::usage(format!("invalid workflow: {e}")))?;
                let mut result = Vec::new();
                for device in device {
                    let created = client.call("flow.run", json!({"device":device,"flow":flow,"start_paused":paused,"screenshots":screenshots})).await?;
                    result.push(created);
                }
                let mut reports = Vec::with_capacity(result.len());
                for started in result {
                    reports.push(follow(client, out, started, None).await?);
                }
                let response = if reports.len() == 1 {
                    reports.remove(0)
                } else {
                    json!(reports)
                };
                out.ok(&response, pretty);
                return Ok(());
            }
            FlowCmd::Status { device } => ("flow.status", json!({"device":device})),
            FlowCmd::Control { device, command } => {
                ("flow.control", json!({"device":device,"command":command}))
            }
        },
        Cmd::Commands => ("commands.list", json!({})),
        Cmd::Call { method, params } => {
            let params = params
                .as_deref()
                .map(serde_json::from_str)
                .transpose()
                .map_err(|error| MikoError::usage(format!("invalid JSON params: {error}")))?
                .unwrap_or_else(|| json!({}));
            let result = exec(client, out, &method, params).await?;
            out.ok(&result, pretty);
            return Ok(());
        }
        _ => return Err(MikoError::usage("command cannot run on this connection")),
    };
    let result = exec(client, out, method, parameters).await?;
    match method {
        "device.list" => out.ok(&result, output::devices),
        "logcat.dump" => out.ok(&result, |v| {
            v["text"].as_str().unwrap_or_default().to_owned()
        }),
        _ => out.ok(&result, pretty),
    }
    Ok(())
}

fn pretty(value: &Value) -> String {
    serde_json::to_string_pretty(value).unwrap_or_else(|_| value.to_string())
}

async fn device_boot(client: &Client, device: &str) -> MikoResult<Uuid> {
    let info: miko_core::ConnectInfo = client
        .call_as("device.connect_info", json!({"device":device}))
        .await?;
    Ok(info.boot_id)
}

/// `miko daemon` (run in the foreground; what auto-start spawns).
fn run_daemon(out: Out) -> u8 {
    use tracing_subscriber::EnvFilter;
    let filter = EnvFilter::try_from_env("MIKO_LOG").unwrap_or_else(|_| EnvFilter::new("info"));
    let _ = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr)
        .try_init();
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => return out.err(&MikoError::unexpected(format!("tokio runtime: {e}"))),
    };
    let result: MikoResult<()> = rt.block_on(async {
        let daemon = build_daemon(MikoPaths::discover()?)?;
        daemon.serve(shutdown_signal()).await
    });
    match result {
        Ok(()) => 0,
        Err(e) => out.err(&e),
    }
}

fn build_daemon(paths: MikoPaths) -> MikoResult<Arc<miko_daemon::Daemon>> {
    miko_daemon::Daemon::builder(miko_daemon::DaemonConfig::new(paths))
        .provider(miko_widgets::provider())
        .build()
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        match signal(SignalKind::terminate()) {
            Ok(mut term) => {
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => {}
                    _ = term.recv() => {}
                }
            }
            Err(_) => {
                let _ = tokio::signal::ctrl_c().await;
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn protocol_doc_matches_commands_list() {
        use miko_daemon::protocol_doc::{render, splice};
        let tmp = tempfile::tempdir().unwrap();
        let daemon = build_daemon(MikoPaths::under(tmp.path())).unwrap();
        let generated = render(&daemon.registry().list());
        assert!(generated.contains("device.connect_info") && generated.contains("flow.run"));
        let path =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/control-protocol.md");
        let doc = std::fs::read_to_string(&path).unwrap();
        let updated =
            splice(&doc, &generated).expect("docs/control-protocol.md lost its commands markers");
        if std::env::var_os("MIKO_UPDATE_DOCS").is_some() {
            std::fs::write(&path, &updated).unwrap();
            return;
        }
        assert!(
            updated == doc,
            "docs/control-protocol.md is out of date with commands.list; run\n  MIKO_UPDATE_DOCS=1 cargo nextest run -p miko protocol_doc"
        );
    }
}
