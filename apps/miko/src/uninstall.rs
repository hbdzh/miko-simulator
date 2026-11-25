//! `miko uninstall [--purge]` (D31): stop everything, remove Miko's MCP
//! entries, caches and logs, and with `--purge` all Miko data. Android
//! Studio's SDK and `~/.android` are never touched.

use std::path::{Path, PathBuf};

use miko_core::{ErrorCode, MikoError, MikoPaths, MikoResult, ResultExt};
use serde::Serialize;
use serde_json::Value;

/// MCP client configs Miko may have added itself to.
pub fn mcp_config_paths(home: &Path) -> Vec<PathBuf> {
    let mut v = vec![
        home.join(".claude.json"),
        home.join(".cursor/mcp.json"),
        home.join(".workbuddy/mcp.json"),
    ];
    if cfg!(target_os = "macos") {
        v.push(home.join("Library/Application Support/Claude/claude_desktop_config.json"));
    } else {
        v.push(home.join(".config/Claude/claude_desktop_config.json"));
    }
    v
}

/// An entry is Miko's if it's named `miko` or runs `miko mcp`.
pub fn is_miko_server(name: &str, server: &Value) -> bool {
    if name == "miko" {
        return true;
    }
    let runs_miko = server
        .get("command")
        .and_then(Value::as_str)
        .and_then(|c| {
            Path::new(c)
                .file_name()
                .and_then(|n| n.to_str())
                .map(|n| n == "miko")
        })
        .unwrap_or(false);
    let mcp_arg = server
        .get("args")
        .and_then(Value::as_array)
        .is_some_and(|a| a.first().and_then(Value::as_str) == Some("mcp"));
    runs_miko && mcp_arg
}

fn strip(servers: Option<&mut Value>, prefix: &str, removed: &mut Vec<String>) {
    let Some(map) = servers.and_then(Value::as_object_mut) else {
        return;
    };
    let names: Vec<String> = map
        .iter()
        .filter(|(n, v)| is_miko_server(n, v))
        .map(|(n, _)| n.clone())
        .collect();
    for n in names {
        map.shift_remove(&n);
        removed.push(format!("{prefix}{n}"));
    }
}

/// Removes Miko's servers from `mcpServers` and (Claude Code) from every
/// `projects.<dir>.mcpServers`. Returns what was removed.
pub fn remove_miko_entries(doc: &mut Value) -> Vec<String> {
    let mut removed = Vec::new();
    strip(doc.get_mut("mcpServers"), "", &mut removed);
    if let Some(projects) = doc.get_mut("projects").and_then(Value::as_object_mut) {
        for (dir, project) in projects.iter_mut() {
            strip(
                project.get_mut("mcpServers"),
                &format!("{dir}: "),
                &mut removed,
            );
        }
    }
    removed
}

#[derive(Debug, Clone, Serialize)]
pub struct McpCleanup {
    pub file: PathBuf,
    pub removed: Vec<String>,
    pub backup: PathBuf,
}

/// Cleans every known MCP config under `home`, backing each changed file
/// up to `<file>.miko-backup` first. Unparseable files are left alone.
pub fn clean_mcp_configs(home: &Path) -> Vec<McpCleanup> {
    let mut out = Vec::new();
    for file in mcp_config_paths(home) {
        let Ok(text) = std::fs::read_to_string(&file) else {
            continue;
        };
        let Ok(mut doc) = serde_json::from_str::<Value>(&text) else {
            tracing::warn!(file = %file.display(), "not JSON; left alone");
            continue;
        };
        let removed = remove_miko_entries(&mut doc);
        if removed.is_empty() {
            continue;
        }
        let backup = PathBuf::from(format!("{}.miko-backup", file.display()));
        let Ok(pretty) = serde_json::to_string_pretty(&doc) else {
            continue;
        };
        if std::fs::write(&backup, &text).is_ok() && std::fs::write(&file, pretty + "\n").is_ok() {
            out.push(McpCleanup {
                file,
                removed,
                backup,
            });
        }
    }
    // Codex uses TOML; edit only the entry installed by the settings UI.
    let file = home.join(".codex/config.toml");
    if let Ok(text) = std::fs::read_to_string(&file)
        && let Ok(mut doc) = text.parse::<toml_edit::DocumentMut>()
        && let Some(servers) = doc
            .get_mut("mcp_servers")
            .and_then(toml_edit::Item::as_table_like_mut)
        && servers.remove("miko").is_some()
    {
        let backup = PathBuf::from(format!("{}.miko-backup", file.display()));
        if std::fs::write(&backup, &text).is_ok() && std::fs::write(&file, doc.to_string()).is_ok()
        {
            out.push(McpCleanup {
                file,
                removed: vec!["miko".into()],
                backup,
            });
        }
    }
    out
}

/// Refuses to delete anything that isn't plainly a Miko directory.
pub fn safe_to_remove(p: &Path, home: &Path) -> bool {
    let protected = [
        PathBuf::from("/"),
        home.to_path_buf(),
        home.join("Library"),
        home.join("Library/Android"),
        home.join(".android"),
    ];
    let android = [
        home.join("Library/Android"),
        home.join(".android"),
        home.join("Android"),
    ];
    p.is_absolute()
        && p.components().count() > 2
        && !protected.iter().any(|x| x == p)
        && !android.iter().any(|a| p.starts_with(a) || a.starts_with(p))
}

fn remove(p: &Path, home: &Path, removed: &mut Vec<PathBuf>) -> MikoResult<()> {
    if !p.exists() {
        return Ok(());
    }
    if !safe_to_remove(p, home) {
        return Err(MikoError::unexpected(format!(
            "refusing to delete {}",
            p.display()
        )));
    }
    std::fs::remove_dir_all(p).ctx(ErrorCode::Unexpected, format!("deleting {}", p.display()))?;
    removed.push(p.to_path_buf());
    Ok(())
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct Report {
    pub stopped_devices: Vec<String>,
    pub daemon_stopped: bool,
    pub mcp: Vec<McpCleanup>,
    pub removed: Vec<PathBuf>,
    pub kept: Vec<PathBuf>,
    pub purged: bool,
}

pub async fn run(paths: &MikoPaths, home: &Path, purge: bool) -> MikoResult<Report> {
    let mut report = Report {
        purged: purge,
        ..Default::default()
    };
    let socket = paths.socket();

    if socket.exists() {
        let client = miko_client::Client::connect(&socket, "cli").await?;
        let list = client.call("avo.list", serde_json::json!({})).await?;
        client.call("daemon.quit", serde_json::json!({})).await?;
        report.stopped_devices = list
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|device| device["device"].as_str().map(str::to_owned))
            .collect();
        report.daemon_stopped = true;
    }

    report.mcp = clean_mcp_configs(home);

    remove(&paths.cache, home, &mut report.removed)?;
    remove(&paths.logs, home, &mut report.removed)?;
    if purge {
        remove(&paths.data, home, &mut report.removed)?;
    } else if paths.data.exists() {
        report.kept.push(paths.data.clone());
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn strips_only_miko_servers_keeping_order() {
        let mut doc = json!({
            "theme": "dark",
            "mcpServers": {
                "github": { "command": "gh-mcp" },
                "miko": { "command": "miko", "args": ["mcp"] },
                "phone": { "command": "/opt/homebrew/bin/miko", "args": ["mcp", "--allow-destructive"] },
                "other-miko-ish": { "command": "miko", "args": ["device", "list"] }
            },
            "projects": {
                "/src/app": { "mcpServers": { "miko": { "command": "miko", "args": ["mcp"] } }, "x": 1 }
            }
        });
        let removed = remove_miko_entries(&mut doc);
        assert_eq!(removed, vec!["miko", "phone", "/src/app: miko"]);
        let keys: Vec<&String> = doc["mcpServers"].as_object().unwrap().keys().collect();
        assert_eq!(
            keys,
            ["github", "other-miko-ish"],
            "others kept, order preserved"
        );
        assert_eq!(doc["projects"]["/src/app"]["x"], 1);
        let top: Vec<&String> = doc.as_object().unwrap().keys().collect();
        assert_eq!(top, ["theme", "mcpServers", "projects"]);
    }

    #[test]
    fn cleans_files_with_backup() {
        let home = tempfile::tempdir().unwrap();
        let cfg = home.path().join(".cursor/mcp.json");
        std::fs::create_dir_all(cfg.parent().unwrap()).unwrap();
        let original =
            r#"{"mcpServers":{"miko":{"command":"miko","args":["mcp"]},"keep":{"command":"x"}}}"#;
        std::fs::write(&cfg, original).unwrap();
        std::fs::write(home.path().join(".claude.json"), "not json").unwrap();
        let done = clean_mcp_configs(home.path());
        assert_eq!(done.len(), 1);
        assert_eq!(std::fs::read_to_string(&done[0].backup).unwrap(), original);
        let now: Value = serde_json::from_str(&std::fs::read_to_string(&cfg).unwrap()).unwrap();
        assert!(now["mcpServers"].get("miko").is_none());
        assert!(now["mcpServers"].get("keep").is_some());
        assert_eq!(
            std::fs::read_to_string(home.path().join(".claude.json")).unwrap(),
            "not json"
        );
        assert!(clean_mcp_configs(home.path()).is_empty(), "idempotent");
    }

    #[test]
    fn cleans_workbuddy_server_preserving_other_entries() {
        let home = tempfile::tempdir().unwrap();
        let cfg = home.path().join(".workbuddy/mcp.json");
        std::fs::create_dir_all(cfg.parent().unwrap()).unwrap();
        let original = r#"{"mcpServers":{"miko":{"command":"miko","args":["mcp"]},"other":{"command":"keep"}}}"#;
        std::fs::write(&cfg, original).unwrap();
        let done = clean_mcp_configs(home.path());
        assert_eq!(done.len(), 1);
        assert_eq!(std::fs::read_to_string(&done[0].backup).unwrap(), original);
        let result: Value = serde_json::from_str(&std::fs::read_to_string(&cfg).unwrap()).unwrap();
        assert!(result["mcpServers"].get("miko").is_none());
        assert!(result["mcpServers"].get("other").is_some());
        assert!(clean_mcp_configs(home.path()).is_empty());
    }

    #[test]
    fn cleans_codex_toml_preserving_other_configuration() {
        let home = tempfile::tempdir().unwrap();
        let cfg = home.path().join(".codex/config.toml");
        std::fs::create_dir_all(cfg.parent().unwrap()).unwrap();
        let original = "# retained comment\nmodel = \"example\"\n\n[mcp_servers.miko]\ncommand = \"/app/miko\"\nargs = [\"mcp\"]\n\n[mcp_servers.other]\ncommand = \"keep\"\n";
        std::fs::write(&cfg, original).unwrap();
        let done = clean_mcp_configs(home.path());
        assert_eq!(done.len(), 1);
        assert_eq!(std::fs::read_to_string(&done[0].backup).unwrap(), original);
        let result = std::fs::read_to_string(&cfg).unwrap();
        assert!(result.contains("# retained comment"));
        assert!(result.contains("[mcp_servers.other]"));
        assert!(!result.contains("[mcp_servers.miko]"));
        assert!(clean_mcp_configs(home.path()).is_empty());
    }

    #[test]
    fn never_removes_android_or_home_dirs() {
        let home = Path::new("/Users/me");
        for bad in [
            "/",
            "/Users/me",
            "/Users/me/Library",
            "/Users/me/Library/Android/sdk",
            "/Users/me/.android/avd",
            "relative/dir",
            "/tmp",
        ] {
            assert!(!safe_to_remove(Path::new(bad), home), "{bad}");
        }
        assert!(safe_to_remove(
            Path::new("/Users/me/Library/Application Support/Miko"),
            home
        ));
        assert!(safe_to_remove(Path::new("/tmp/miko-e2e.x/data"), home));
    }
}
