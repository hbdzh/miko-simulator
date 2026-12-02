//! Android Telecom test calls, isolated to the selected guest.

use super::*;

impl Instance {
    pub async fn phone_call(&self, action: &str, number: &str) -> MikoResult<()> {
        let adb = self.adb()?;
        if action == "incoming" {
            use sha2::{Digest, Sha256};
            let apk = include_bytes!("../../guest/phone/miko-call.apk");
            let digest = hex::encode(Sha256::digest(apk));
            let installed = adb.shell("pm path ly.miko.call 2>/dev/null; cat /data/local/tmp/miko-call.sha256 2>/dev/null || true").await?;
            if !installed.lines().any(|line| line.starts_with("package:"))
                || !installed.lines().any(|line| line == digest)
            {
                let temp = tempfile::tempdir().map_err(boot_io)?;
                let path = temp.path().join("miko-call.apk");
                std::fs::write(&path, apk).map_err(boot_io)?;
                adb.install(
                    &path,
                    miko_adb::InstallOptions {
                        replace: true,
                        ..Default::default()
                    },
                )
                .await?;
                adb.shell(&format!("echo {digest} > /data/local/tmp/miko-call.sha256"))
                    .await?;
            }
            call_command(&adb, "register", "").await?;
            let enabled = adb
                .shell("cmd telecom set-phone-account-enabled ly.miko.call/.CallService miko 0")
                .await?;
            if !enabled.contains("Success") {
                return Err(MikoError::sdk(format!(
                    "could not enable test calling account: {enabled}"
                )));
            }
        }
        let op = match action {
            "incoming" => "call",
            "accept" => "answer",
            _ => "end",
        };
        call_command(&adb, op, number).await
    }
}

async fn call_command(adb: &Adb, op: &str, number: &str) -> MikoResult<()> {
    let result = adb
        .shell(&format!(
            "am broadcast -n ly.miko.call/.Commands --es op {op} --es number {}",
            shell_quote(number)
        ))
        .await?;
    if !result.contains("data=\"ok\"") {
        return Err(MikoError::sdk(format!(
            "Android test call failed: {result}"
        )));
    }
    Ok(())
}
