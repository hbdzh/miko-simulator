//! Per-device system CA certificates using a Magisk module.

use base64::Engine;
use miko_adb::{Adb, shell_quote};
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{io::Write, path::Path, process::Command};

const MODULE: &str = "/data/adb/modules/miko_cacerts";
const CERTS: &str = "/data/adb/modules/miko_cacerts/system/etc/security/cacerts";
const MODULE_PROP: &str = "id=miko_cacerts\nname=miko CA certificates\nversion=1\nversionCode=1\nauthor=miko\ndescription=Device-specific system CA certificates managed by miko\n";
const POST_FS: &str = r##"#!/system/bin/sh
MODDIR=${0%/*}
APEX=/apex/com.android.conscrypt/cacerts
[ -d "$APEX" ] || exit 0
STORE=/dev/miko_cacerts
rm -rf "$STORE"
mkdir -p "$STORE"
cp -p "$APEX"/* "$STORE"/
cp "$MODDIR"/system/etc/security/cacerts/* "$STORE"/
chown -R 0:0 "$STORE"
chmod 755 "$STORE"
chmod 644 "$STORE"/*
chcon -R u:object_r:system_security_cacerts_file:s0 "$STORE"
mount --bind "$STORE" "$APEX"
"##;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Install {
    pub device: String,
    pub path: std::path::PathBuf,
}
#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Remove {
    pub device: String,
    pub cert: String,
}

struct Certificate {
    pem: String,
    hash: String,
    subject: String,
    fingerprint: String,
}

fn parse(bytes: &[u8]) -> MikoResult<Certificate> {
    if bytes.len() > 64 * 1024 {
        return Err(MikoError::usage("certificate file exceeds 64 KiB"));
    }
    let mut file =
        tempfile::NamedTempFile::new().map_err(|e| MikoError::unexpected(e.to_string()))?;
    file.write_all(bytes)
        .map_err(|e| MikoError::unexpected(e.to_string()))?;
    let format = if bytes.starts_with(b"-----BEGIN") {
        "PEM"
    } else {
        "DER"
    };
    if format == "PEM"
        && String::from_utf8_lossy(bytes)
            .matches("-----BEGIN CERTIFICATE-----")
            .count()
            != 1
    {
        return Err(MikoError::usage("choose a file containing one certificate"));
    }
    let run = |args: &[&str]| -> MikoResult<String> {
        let out = Command::new("/usr/bin/openssl")
            .args(["x509", "-inform", format, "-in"])
            .arg(file.path())
            .args(args)
            .output()
            .map_err(|e| MikoError::sdk(format!("running openssl: {e}")))?;
        if !out.status.success() {
            return Err(MikoError::usage("invalid PEM or DER X.509 certificate"));
        }
        String::from_utf8(out.stdout)
            .map_err(|e| MikoError::usage(format!("invalid certificate output: {e}")))
    };
    let details = run(&["-noout", "-text"])?;
    if !details.contains("CA:TRUE") {
        return Err(MikoError::usage("the certificate is not a CA certificate"));
    }
    let info = run(&["-subject_hash_old", "-subject", "-noout"])?;
    let mut lines = info.lines();
    let hash = lines
        .next()
        .ok_or_else(|| MikoError::usage("certificate has no subject hash"))?
        .trim()
        .to_string();
    if hash.len() != 8 || !hash.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Err(MikoError::usage("invalid certificate subject hash"));
    }
    let subject = lines
        .next()
        .unwrap_or("subject")
        .trim_start_matches("subject=")
        .trim()
        .to_string();
    let pem = run(&["-outform", "PEM"])?;
    let encoded: String = pem
        .lines()
        .filter(|line| !line.starts_with("-----"))
        .collect();
    let der = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .map_err(|e| MikoError::usage(format!("invalid certificate: {e}")))?;
    let fingerprint = hex::encode(Sha256::digest(der));
    Ok(Certificate {
        pem,
        hash,
        subject,
        fingerprint,
    })
}

async fn root(adb: &Adb, script: &str) -> MikoResult<String> {
    adb.shell(&format!("su 0 sh -c {}", shell_quote(script)))
        .await
}

pub(super) async fn list(adb: &Adb) -> MikoResult<Value> {
    let script = format!(
        r#"if [ -d /apex/com.android.conscrypt/cacerts ]; then S=/apex/com.android.conscrypt/cacerts; else S=/system/etc/security/cacerts; fi
printf 'store %s\n' "$S"
Z=$(pidof zygote64); [ -n "$Z" ] || Z=$(pidof zygote); Z=${{Z%% *}}
[ -n "$Z" ] || exit 1
[ -d {CERTS} ] || exit 0
for f in {CERTS}/*; do
 [ -f "$f" ] || continue
 n=${{f##*/}}
 if nsenter -t "$Z" -m -- cmp -s "$S/$n" "$f"; then t=1; else t=0; fi
 printf 'cert %s %s\n' "$n" "$t"
 cat "$f"
done"#
    );
    let output = root(adb, &script).await?;
    let mut store = String::new();
    let mut records = Vec::new();
    let mut file = String::new();
    let mut trusted = false;
    let mut pem = String::new();
    let finish = |file: &str,
                  trusted: bool,
                  pem: &str,
                  records: &mut Vec<Value>|
     -> MikoResult<()> {
        if !file.is_empty() {
            let cert = parse(pem.as_bytes())?;
            records.push(json!({"file":file,"subject":cert.subject,"sha256":cert.fingerprint,"trusted":trusted}));
        }
        Ok(())
    };
    for line in output.lines() {
        if let Some(value) = line.strip_prefix("store ") {
            store = value.to_owned();
        } else if let Some(value) = line.strip_prefix("cert ") {
            finish(&file, trusted, &pem, &mut records)?;
            let mut fields = value.split_whitespace();
            file = fields.next().unwrap_or_default().to_owned();
            trusted = fields.next() == Some("1");
            pem.clear();
        } else if !file.is_empty() {
            pem.push_str(line);
            pem.push('\n');
        }
    }
    finish(&file, trusted, &pem, &mut records)?;
    Ok(json!({"store":store,"certs":records}))
}

pub(super) async fn install(adb: &Adb, path: &Path) -> MikoResult<Value> {
    let bytes =
        std::fs::read(path).map_err(|e| MikoError::usage(format!("reading certificate: {e}")))?;
    let cert = parse(&bytes)?;
    let existing = list(adb).await?;
    if let Some(row) = existing["certs"]
        .as_array()
        .and_then(|rows| rows.iter().find(|row| row["sha256"] == cert.fingerprint))
    {
        return Ok(
            json!({"file":row["file"], "subject":cert.subject, "changed":false, "restart_required":row["trusted"] != true, "store":existing["store"]}),
        );
    }
    let mut suffix = 0u32;
    let filename = loop {
        let name = format!("{}.{suffix}", cert.hash);
        let check = format!(
            "if [ -e {CERTS}/{name} ] || [ -e /apex/com.android.conscrypt/cacerts/{name} ] || [ -e /system/etc/security/cacerts/{name} ]; then echo used; fi"
        );
        if root(adb, &check).await?.trim() != "used" {
            break name;
        }
        suffix += 1;
        if suffix > 100 {
            return Err(MikoError::usage("too many certificates with this subject"));
        }
    };
    let script = format!(
        "set -e; mkdir -p {CERTS}; printf %s {} > {MODULE}/module.prop; printf %s {} > {MODULE}/post-fs-data.sh; printf %s {} > {CERTS}/{filename}; chmod 755 {MODULE}/post-fs-data.sh; chmod 644 {CERTS}/*; chown -R 0:0 {MODULE}; chcon -R u:object_r:system_file:s0 {MODULE}/system; rm -f {MODULE}/disable {MODULE}/remove",
        shell_quote(MODULE_PROP),
        shell_quote(POST_FS),
        shell_quote(&cert.pem)
    );
    root(adb, &script).await?;
    adb.sync().await?;
    Ok(
        json!({"file":filename,"subject":cert.subject,"changed":true,"restart_required":true,"store":existing["store"]}),
    )
}

pub(super) async fn remove(adb: &Adb, file: &str) -> MikoResult<Value> {
    let (hash, suffix) = file
        .split_once('.')
        .ok_or_else(|| MikoError::usage("invalid certificate filename"))?;
    if hash.len() != 8
        || !hash.bytes().all(|c| c.is_ascii_hexdigit())
        || suffix.is_empty()
        || !suffix.bytes().all(|c| c.is_ascii_digit())
    {
        return Err(MikoError::usage("invalid certificate filename"));
    }
    let script = format!(
        "set -e; test -f {CERTS}/{file}; rm -f {CERTS}/{file}; if [ -z \"$(ls -A {CERTS})\" ]; then rm -rf {MODULE}; fi"
    );
    root(adb, &script).await?;
    adb.sync().await?;
    Ok(json!({"removed":file,"restart_required":true}))
}
