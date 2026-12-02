//! Per-device build properties applied by a Magisk module on the next boot.

use miko_adb::{Adb, shell_quote};
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

const MODULE: &str = "/data/adb/modules/miko_build_props";

#[derive(Clone, Default, Deserialize, Serialize, JsonSchema)]
#[serde(default, deny_unknown_fields)]
pub(super) struct BuildProps {
    pub model: Option<String>,
    pub brand: Option<String>,
    pub manufacturer: Option<String>,
    pub device: Option<String>,
    pub fingerprint: Option<String>,
    pub security_patch: Option<String>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct SetProps {
    pub device: String,
    pub props: BuildProps,
}

impl BuildProps {
    fn normalize(&mut self) -> MikoResult<()> {
        for value in [
            &mut self.model,
            &mut self.brand,
            &mut self.manufacturer,
            &mut self.device,
            &mut self.fingerprint,
            &mut self.security_patch,
        ] {
            *value = value
                .take()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            if value
                .as_ref()
                .is_some_and(|s| s.chars().count() > 256 || s.chars().any(char::is_control))
            {
                return Err(MikoError::usage(
                    "property values must be at most 256 characters without control characters",
                ));
            }
        }
        if let Some(date) = &self.security_patch {
            let b = date.as_bytes();
            if b.len() != 10
                || b[4] != b'-'
                || b[7] != b'-'
                || !b[..4].iter().all(u8::is_ascii_digit)
                || !b[5..7].iter().all(u8::is_ascii_digit)
                || !b[8..].iter().all(u8::is_ascii_digit)
                || !(1..=12).contains(&((b[5] - b'0') * 10 + b[6] - b'0'))
                || !(1..=31).contains(&((b[8] - b'0') * 10 + b[9] - b'0'))
            {
                return Err(MikoError::usage(
                    "security patch must be a date in YYYY-MM-DD format",
                ));
            }
        }
        Ok(())
    }

    fn system_properties(&self) -> String {
        let mut lines = String::new();
        for (name, value) in [
            ("model", &self.model),
            ("brand", &self.brand),
            ("manufacturer", &self.manufacturer),
            ("device", &self.device),
        ] {
            if let Some(value) = value {
                for partition in ["", "system.", "vendor.", "product.", "odm.", "system_ext."] {
                    lines.push_str(&format!("ro.product.{partition}{name}={value}\n"));
                }
            }
        }
        if let Some(value) = &self.fingerprint {
            lines.push_str(&format!("ro.build.fingerprint={value}\n"));
            for partition in [
                "system",
                "vendor",
                "product",
                "odm",
                "system_ext",
                "bootimage",
            ] {
                lines.push_str(&format!("ro.{partition}.build.fingerprint={value}\n"));
            }
        }
        if let Some(value) = &self.security_patch {
            lines.push_str(&format!(
                "ro.build.version.security_patch={value}\nro.vendor.build.security_patch={value}\n"
            ));
        }
        lines
    }
}

async fn root(adb: &Adb, command: &str) -> MikoResult<String> {
    adb.shell(&format!("su 0 sh -c {}", shell_quote(command)))
        .await
}

pub(super) async fn get(adb: &Adb) -> MikoResult<BuildProps> {
    let output = root(
        adb,
        &format!(
            "if [ -f {MODULE}/props.json ]; then cat {MODULE}/props.json; else echo '{{}}'; fi"
        ),
    )
    .await?;
    serde_json::from_str(output.trim())
        .map_err(|e| MikoError::sdk(format!("reading build properties: {e}")))
}

pub(super) async fn set(adb: &Adb, mut props: BuildProps) -> MikoResult<BuildProps> {
    props.normalize()?;
    let lines = props.system_properties();
    let command = if lines.is_empty() {
        format!("rm -rf {MODULE} && rm -rf /data/adb/modules_update/miko_build_props")
    } else {
        let json =
            serde_json::to_string(&props).map_err(|e| MikoError::unexpected(e.to_string()))?;
        let module = "id=miko_build_props\nname=miko build properties\nversion=1\nversionCode=1\nauthor=miko\ndescription=Device-specific build properties\n";
        format!(
            "set -e; mkdir -p {MODULE}; printf %s {} > {MODULE}/module.prop; printf %s {} > {MODULE}/system.prop; printf %s {} > {MODULE}/props.json; rm -f {MODULE}/disable {MODULE}/remove",
            shell_quote(module),
            shell_quote(&lines),
            shell_quote(&json)
        )
    };
    root(adb, &command).await?;
    adb.sync().await?;
    Ok(props)
}
