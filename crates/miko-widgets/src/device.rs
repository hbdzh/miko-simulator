//! A running Avo device and its adb transport.

use miko_adb::Adb;
use miko_core::provider::CallCtx;
use miko_core::{ConnectInfo, MikoResult};

pub struct Target {
    pub name: String,
    pub info: ConnectInfo,
}

pub async fn target(ctx: &CallCtx, name: &str) -> MikoResult<Target> {
    let info = ctx.daemon.connect_info(name).await?;
    Ok(Target {
        name: name.to_owned(),
        info,
    })
}

impl Target {
    pub fn adb(&self) -> Adb {
        Adb::new(&self.info.adb_path).device(&self.info.adb_serial)
    }
}
