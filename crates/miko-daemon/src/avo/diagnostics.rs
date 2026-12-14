//! Local diagnostic reports. Redaction categories and archive layout follow
//! AvoKit DiagnosticsReport (see NOTICE). Only the named log files are read.
use super::*;
use regex::Regex;
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
};

const LIMIT: usize = 2 * 1024 * 1024;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Export {
    destination: PathBuf,
    #[serde(default)]
    include_android_log: bool,
    #[serde(default)]
    overwrite: bool,
}

struct DeviceLog {
    id: String,
    facts: Value,
    android: Option<String>,
}

struct Redactor {
    literals: Vec<(String, &'static str)>,
    patterns: Vec<(Regex, &'static str)>,
}

impl Redactor {
    fn new() -> MikoResult<Self> {
        let mut literals = Vec::new();
        if let Some(home) = std::env::home_dir() {
            literals.push((home.to_string_lossy().into_owned(), "~"));
        }
        if let Ok(user) = std::env::var("USER")
            && user.chars().count() >= 3
        {
            literals.push((user, "<user>"));
        }
        let patterns = [
            // An HTTP credential can contain spaces or multiple semicolon-separated cookies.
            (r#"(?i)(\b(?:authorization|(?:set-)?cookie)[ \t]*[:=][ \t]*)[^\r\n]+"#, "${1}<redacted>"),
            (r#"(?i)(\b(?:authorization|(?:set-)?cookie)["'][ \t]*[:=][ \t]*)(?:"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*')"#, "${1}<redacted>"),
            (r"(?i)(account\s*\{name=)[^,}]+", "${1}<account>"),
            (r"(?i)[\w.%+-]+@[\w.-]+\.[a-z]{2,}", "<email>"),
            (r"(?i)\b(bearer|oauth2?:?)\s+[\w.~+/=-]+", "${1} <redacted>"),
            (r#"(?i)(\b\w*(?:token|password|passwd|secret|cookie|authorization|api[_-]?key|android[_ ]?id|imei|imsi)\w*["']?\s*[:=]\s*)(?:"[^"\n]*"|'[^'\n]*'|[^\s,;&}]+)"#, "${1}<redacted>"),
            (r"(?i)(location(?:\[\w+)?\s+)-?\d+\.\d+[ ,]+-?\d+\.\d+[^\n]*", "${1}<redacted>"),
            (r#"(?i)(https?://[^?\s"']+)\?[^\s"']+"#, "${1}?<redacted>"),
        ].into_iter().map(|(p,r)| Regex::new(p).map(|re|(re,r))).collect::<Result<_,_>>()
         .map_err(|e|MikoError::unexpected(e.to_string()))?;
        Ok(Self { literals, patterns })
    }
    fn text(&self, mut value: String) -> String {
        for (s, r) in &self.literals {
            value = value.replace(s, r);
        }
        for (p, r) in &self.patterns {
            value = p.replace_all(&value, *r).into_owned();
        }
        value
    }
}

fn io_error(error: impl std::fmt::Display) -> MikoError {
    MikoError::unexpected(format!("saving diagnostics: {error}"))
}

fn tail(path: &Path) -> MikoResult<Option<String>> {
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(io_error(e)),
    };
    let offset = file
        .metadata()
        .map_err(io_error)?
        .len()
        .saturating_sub(LIMIT as u64);
    file.seek(SeekFrom::Start(offset)).map_err(io_error)?;
    let mut bytes = Vec::new();
    file.take(LIMIT as u64)
        .read_to_end(&mut bytes)
        .map_err(io_error)?;
    Ok(Some(String::from_utf8_lossy(&bytes).into_owned()))
}

fn write_archive(
    ctx: &CallCtx,
    options: Export,
    devices: Vec<DeviceLog>,
    redactor: Redactor,
) -> MikoResult<Value> {
    let paths = ctx.daemon.paths();
    let dir = options
        .destination
        .parent()
        .ok_or_else(|| MikoError::usage("select a ZIP file"))?;
    let mut temp = tempfile::NamedTempFile::new_in(dir).map_err(io_error)?;
    let mut zip = zip::ZipWriter::new(temp.as_file_mut());
    let mut append = |name: &str, text: &str| -> MikoResult<()> {
        zip.start_file(
            format!("miko-diagnostics/{name}"),
            zip::write::SimpleFileOptions::default(),
        )
        .map_err(io_error)?;
        zip.write_all(text.as_bytes()).map_err(io_error)
    };
    if let Some(log) = tail(&paths.logs.join("daemon.log"))? {
        append("daemon.log", &redactor.text(log))?;
    }
    let mut unavailable = false;
    let mut facts = Vec::new();
    for (index, device) in devices.into_iter().enumerate() {
        ctx.cancel.check()?;
        let root = paths.data.join("avo/devices").join(&device.id);
        let number = index + 1;
        for file in ["kernel.log", "vmm.log"] {
            if let Some(log) = tail(&root.join(file))? {
                append(&format!("device-{number}-{file}"), &redactor.text(log))?;
            }
        }
        if let Some(log) = device.android {
            append(&format!("device-{number}-logcat.log"), &redactor.text(log))?;
        }
        unavailable |= device.facts["android_log"] == "unavailable";
        facts.push(device.facts);
    }
    let mac = std::process::Command::new("/usr/bin/sw_vers")
        .arg("-productVersion")
        .output()
        .map_err(io_error)?;
    let report = json!({"version":crate::VERSION,"macOS":String::from_utf8_lossy(&mac.stdout).trim(),"devices":facts});
    append(
        "report.json",
        &serde_json::to_string_pretty(&report).map_err(io_error)?,
    )?;
    zip.finish().map_err(io_error)?;
    ctx.cancel.check()?;
    if options.overwrite {
        temp.persist(&options.destination)
    } else {
        temp.persist_noclobber(&options.destination)
    }
    .map_err(io_error)?;
    Ok(json!({"destination":options.destination,"partial":unavailable}))
}

async fn android_log(vm: Option<&Running>) -> (&'static str, Option<String>) {
    let Some(vm) = vm else {
        return ("stopped", None);
    };
    let adb = {
        let slot = vm.session.lock().await;
        let Some(session) = slot.as_ref() else {
            return ("stopped", None);
        };
        if session.instance.paused().await {
            return ("paused", None);
        }
        session.instance.adb()
    };
    let Ok(adb) = adb else {
        return ("unavailable", None);
    };
    let Ok(log) = adb.logcat_dump(&["-t", "2000"]).await else {
        return ("unavailable", None);
    };
    let start = log.ceil_char_boundary(log.len().saturating_sub(LIMIT));
    ("collected", Some(log[start..].to_owned()))
}

impl AvoProvider {
    pub(super) async fn export_diagnostics(
        &self,
        ctx: &CallCtx,
        options: Export,
    ) -> MikoResult<Value> {
        if !options.destination.is_absolute()
            || !options
                .destination
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("zip"))
        {
            return Err(MikoError::usage("destination must be an absolute ZIP path"));
        }
        let redactor = Redactor::new()?;
        let running = self.running.lock().await.clone();
        let starting = self.starting.lock().await.clone();
        let samples = Instance::resource_usage(running.values().filter_map(|vm| vm.pid)).await;
        let mut devices = Vec::new();
        for profile in registered_profiles(ctx)? {
            ctx.cancel.check()?;
            let id = profile.device;
            let vm = running.get(&id);
            let usage = vm.and_then(|vm| vm.pid).and_then(|pid| samples.get(&pid));
            let mut facts = json!({"name":redactor.text(profile.display_name.unwrap_or_else(||id.clone())),
                "state":if vm.is_some() {"running"} else if starting.contains(&id) {"starting"} else {"stopped"},
                "cpus":profile.hardware.cpus, "memory_mib":profile.hardware.memory_mib,
                "width":profile.hardware.width, "height":profile.hardware.height,
                "vmm_cpu_percent":usage.map(|sample| sample.0),
                "vmm_rss_mib":usage.map(|sample| sample.1),
                "android_api":avo_images::api(&profile.image_dir).unwrap_or(0)});
            let android = if options.include_android_log {
                let (status, log) = android_log(vm).await;
                facts["android_log"] = json!(status);
                log
            } else {
                None
            };
            devices.push(DeviceLog { id, facts, android });
        }
        let ctx = ctx.clone();
        tokio::task::spawn_blocking(move || write_archive(&ctx, options, devices, redactor))
            .await
            .map_err(io_error)?
    }
}
