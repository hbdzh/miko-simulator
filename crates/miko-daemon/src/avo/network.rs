//! Avo link controls and network settings inside the corresponding Android guest.

use super::{AvoProvider, Running, name, profiles, read_profile, write_profile};
use miko_adb::{Adb, shell_quote};
use miko_backend::avo::{Instance, apply_shaping, shaping_interfaces};
use miko_core::provider::{CallCtx, CommandSpec, DeviceParams, parse_params};
use miko_core::{MikoError, MikoResult};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum Speed {
    #[default]
    Full,
    Nr,
    Lte,
    #[serde(alias = "hsdpa")]
    Hspa,
    Umts,
    Edge,
    Gprs,
}

impl Speed {
    // AvoKit NetworkSpeed: kbit/s down and up, added round trip in ms.
    fn limits(self) -> (u32, u32, u32) {
        match self {
            Self::Full => (0, 0, 0),
            Self::Nr => (200_000, 50_000, 20),
            Self::Lte => (30_000, 10_000, 50),
            Self::Hspa => (7_200, 2_000, 80),
            Self::Umts => (1_920, 384, 150),
            Self::Edge => (237, 118, 300),
            Self::Gprs => (80, 40, 500),
        }
    }
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, JsonSchema, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Dns {
    #[default]
    Normal,
    Slow,
    Fail,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize)]
#[serde(default)]
struct Shaping {
    loss_pct: f64,
    dns: Dns,
    dns_delay_ms: u32,
}

impl Default for Shaping {
    fn default() -> Self {
        Self {
            loss_pct: 0.0,
            dns: Dns::Normal,
            dns_delay_ms: 3_000,
        }
    }
}

impl Shaping {
    async fn apply(self, adb: &Adb) -> MikoResult<()> {
        let loss = if self.dns == Dns::Fail {
            100.0
        } else {
            self.loss_pct
        };
        let delay = if self.dns == Dns::Slow {
            self.dns_delay_ms
        } else {
            0
        };
        apply_shaping(adb, self.loss_pct, loss, delay).await
    }

    async fn status(self, adb: &Adb) -> MikoResult<Value> {
        let interfaces: Vec<_> = shaping_interfaces(adb)
            .await?
            .into_iter()
            .map(|name| json!({ "name": name, "loss_pct": self.loss_pct }))
            .collect();
        Ok(json!({
            "loss_pct": self.loss_pct,
            "dns": self.dns,
            "dns_delay_ms": self.dns_delay_ms,
            "interfaces": interfaces,
        }))
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(default)]
pub(super) struct Settings {
    wifi: Option<bool>,
    mobile: Option<bool>,
    sim: Option<bool>,
    signal: Option<u8>,
    profile: Speed,
    shaping: Shaping,
    proxy: Option<HttpProxy>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
struct HttpProxy {
    host: String,
    port: u16,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Set {
    device: String,
    wifi: Option<bool>,
    mobile: Option<bool>,
    profile: Option<Speed>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Signal {
    device: String,
    #[schemars(range(min = 0, max = 4))]
    signal: u8,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct SetShaping {
    device: String,
    #[schemars(range(min = 0, max = 100))]
    loss_pct: Option<f64>,
    dns: Option<Dns>,
    #[schemars(range(min = 1, max = 30000))]
    dns_delay_ms: Option<u32>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Proxy {
    device: String,
    host: String,
    #[schemars(range(min = 1, max = 65535))]
    port: u16,
}

pub(super) fn commands() -> Vec<CommandSpec> {
    vec![
        CommandSpec::new::<DeviceParams>("network.get", "Read Avo connectivity and speed"),
        CommandSpec::new::<Signal>("phone.gsm", "Set the test SIM signal strength"),
        CommandSpec::new::<Set>("network.set", "Set Avo Wi-Fi, cellular data or link speed"),
        CommandSpec::new::<DeviceParams>(
            "network.shaping.get",
            "Read Avo link loss and DNS settings",
        ),
        CommandSpec::new::<SetShaping>(
            "network.shaping.set",
            "Configure loss and DNS on the Avo guest link",
        ),
        CommandSpec::new::<DeviceParams>("network.proxy.get", "Read the guest's HTTP proxy"),
        CommandSpec::new::<Proxy>("network.proxy.set", "Set the guest's HTTP proxy"),
        CommandSpec::new::<DeviceParams>("network.proxy.clear", "Clear the guest's HTTP proxy"),
    ]
}

async fn set_wifi(adb: &Adb, enabled: bool) -> MikoResult<()> {
    adb.shell(if enabled {
        "cmd wifi set-wifi-enabled enabled && cmd wifi connect-network VirtWifi open"
    } else {
        "cmd wifi set-wifi-enabled disabled"
    })
    .await?;
    Ok(())
}

async fn set_mobile_data(adb: &Adb, enabled: bool) -> MikoResult<()> {
    adb.shell(if enabled {
        "svc data enable"
    } else {
        "svc data disable"
    })
    .await?;
    Ok(())
}

async fn connectivity(adb: &Adb, profile: Speed) -> MikoResult<Value> {
    let wifi = adb
        .shell("cmd wifi status")
        .await?
        .contains("Wifi is enabled");
    let sim = adb.getprop("gsm.sim.state").await?;
    let data = adb.shell("settings get global mobile_data").await?;
    Ok(json!({
        "wifi": wifi, "mobile": data.trim() == "1" && sim.split(',').any(|state| matches!(state, "LOADED" | "READY")),
        "profile": profile,
    }))
}

async fn proxy_status(adb: &Adb) -> MikoResult<Value> {
    let value = adb.shell("settings get global http_proxy").await?;
    let proxy = value
        .trim()
        .rsplit_once(':')
        .and_then(|(host, port)| Some((host, port.parse::<u16>().ok()?)))
        .filter(|(host, port)| !host.is_empty() && *port != 0);
    Ok(proxy.map_or_else(
        || json!({"host": null, "port": null}),
        |(host, port)| json!({"host": host, "port": port}),
    ))
}

async fn apply_proxy(adb: &Adb, proxy: Option<&HttpProxy>) -> MikoResult<Value> {
    let address = proxy.map_or_else(
        || ":0".into(),
        |proxy| format!("{}:{}", proxy.host, proxy.port),
    );
    adb.shell(&format!(
        "settings put global http_proxy {}",
        shell_quote(&address)
    ))
    .await?;
    proxy_status(adb).await
}

async fn adb(vm: &Running) -> MikoResult<Adb> {
    vm.session
        .lock()
        .await
        .as_ref()
        .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?
        .instance
        .adb()
}

pub(super) async fn restore(instance: &mut Instance, settings: &Settings) {
    let result = async {
        let adb = instance.adb()?;
        if !matches!(settings.profile, Speed::Full) {
            instance
                .set_network_speed(settings.profile.limits())
                .await?;
        }
        set_wifi(&adb, settings.wifi.unwrap_or(true)).await?;
        if let Some(sim) = settings.sim.or(settings.mobile) {
            instance
                .set_cellular(sim, settings.signal.unwrap_or(4))
                .await?;
        }
        if let Some(mobile) = settings.mobile {
            set_mobile_data(&adb, mobile).await?;
        }
        if settings.shaping.loss_pct != 0.0 || settings.shaping.dns != Dns::Normal {
            settings.shaping.apply(&adb).await?;
        }
        if let Some(proxy) = &settings.proxy {
            apply_proxy(&adb, Some(proxy)).await?;
        }
        Ok::<_, MikoError>(())
    }
    .await;
    if let Err(error) = result {
        tracing::warn!(%error, "could not restore Avo network settings");
    }
}

impl AvoProvider {
    pub(super) async fn network_command(
        &self,
        ctx: &CallCtx,
        method: &str,
        params: Value,
    ) -> MikoResult<Value> {
        if method == "phone.gsm" {
            let request: Signal = parse_params(params)?;
            if request.signal > 4 {
                return Err(MikoError::usage("signal must be between 0 and 4"));
            }
            let device = name(&request.device)?;
            let vm = self.named_running(&device).await?;
            let _network = vm.network.lock().await;
            let mut settings = read_profile(&profiles(ctx), &device)?.network;
            {
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                session.instance.set_cellular(true, request.signal).await?;
            }
            settings.sim = Some(true);
            settings.signal = Some(request.signal);
            self.save_network(ctx, &device, &vm, settings).await?;
            return Ok(json!({"signal": request.signal}));
        }
        if method == "network.set" {
            return self.set_network(ctx, parse_params(params)?).await;
        }
        if method == "network.shaping.set" {
            return self.set_shaping(ctx, parse_params(params)?).await;
        }
        if method == "network.proxy.set" {
            let params: Proxy = parse_params(params)?;
            let host = params.host.trim();
            if host.is_empty()
                || !host
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || b".-".contains(&byte))
                || params.port == 0
            {
                return Err(MikoError::usage(
                    "proxy needs a hostname or IPv4 address and a port from 1 to 65535",
                ));
            }
            let proxy = HttpProxy {
                host: host.to_owned(),
                port: params.port,
            };
            return self.set_proxy(ctx, &params.device, Some(proxy)).await;
        }
        let params: DeviceParams = parse_params(params)?;
        if method == "network.proxy.clear" {
            return self.set_proxy(ctx, &params.device, None).await;
        }
        let device = name(&params.device)?;
        let vm = self.named_running(&device).await?;
        let _network = vm.network.lock().await;
        let adb = adb(&vm).await?;
        match method {
            "network.get" => {
                connectivity(&adb, read_profile(&profiles(ctx), &device)?.network.profile).await
            }
            "network.shaping.get" => {
                read_profile(&profiles(ctx), &device)?
                    .network
                    .shaping
                    .status(&adb)
                    .await
            }
            "network.proxy.get" => proxy_status(&adb).await,
            _ => Err(MikoError::unexpected("unknown Avo network command")),
        }
    }

    async fn set_proxy(
        &self,
        ctx: &CallCtx,
        device: &str,
        proxy: Option<HttpProxy>,
    ) -> MikoResult<Value> {
        let device = name(device)?;
        let vm = self.named_running(&device).await?;
        let _network = vm.network.lock().await;
        let adb = adb(&vm).await?;
        let mut settings = read_profile(&profiles(ctx), &device)?.network;
        let status = apply_proxy(&adb, proxy.as_ref()).await?;
        settings.proxy = proxy;
        self.save_network(ctx, &device, &vm, settings).await?;
        Ok(status)
    }

    async fn save_network(
        &self,
        ctx: &CallCtx,
        device: &str,
        vm: &Running,
        network: Settings,
    ) -> MikoResult<()> {
        let _profiles = self.profiles.lock().await;
        let slot = vm.session.lock().await;
        if slot.is_none() {
            return Err(MikoError::not_found("the Avo boot has stopped"));
        }
        let mut profile = read_profile(&profiles(ctx), device)?;
        profile.network = network;
        write_profile(ctx, &profile, true)
    }

    async fn set_network(&self, ctx: &CallCtx, request: Set) -> MikoResult<Value> {
        let device = name(&request.device)?;
        let vm = self.named_running(&device).await?;
        let _network = vm.network.lock().await;
        let adb = adb(&vm).await?;
        let mut settings = read_profile(&profiles(ctx), &device)?.network;
        if let Some(speed) = request.profile {
            let mut slot = vm.session.lock().await;
            let session = slot
                .as_mut()
                .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
            session.instance.set_network_speed(speed.limits()).await?;
            settings.profile = speed;
        }
        if let Some(wifi) = request.wifi {
            set_wifi(&adb, wifi).await?;
            settings.wifi = Some(wifi);
        }
        if let Some(mobile) = request.mobile {
            {
                let mut slot = vm.session.lock().await;
                let session = slot
                    .as_mut()
                    .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
                session
                    .instance
                    .set_cellular(mobile, settings.signal.unwrap_or(4))
                    .await?;
            }
            set_mobile_data(&adb, mobile).await?;
            settings.mobile = Some(mobile);
            settings.sim = Some(mobile);
        }
        let speed = settings.profile;
        self.save_network(ctx, &device, &vm, settings).await?;
        // Android applies its switches asynchronously. Wait briefly and return
        // the observed state, including when a switch takes longer to change.
        let mut status = connectivity(&adb, speed).await?;
        for _ in 0..20 {
            let wifi_ready = request.wifi.is_none_or(|value| status["wifi"] == value);
            let mobile_ready = request.mobile.is_none_or(|value| status["mobile"] == value);
            if wifi_ready && mobile_ready {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(250)).await;
            status = connectivity(&adb, speed).await?;
        }
        Ok(status)
    }

    async fn set_shaping(&self, ctx: &CallCtx, request: SetShaping) -> MikoResult<Value> {
        let device = name(&request.device)?;
        let vm = self.named_running(&device).await?;
        let _network = vm.network.lock().await;
        let adb = adb(&vm).await?;
        let mut settings = read_profile(&profiles(ctx), &device)?.network;
        let old = settings.shaping;
        let new = Shaping {
            loss_pct: request.loss_pct.unwrap_or(old.loss_pct),
            dns: request.dns.unwrap_or(old.dns),
            dns_delay_ms: request.dns_delay_ms.unwrap_or(old.dns_delay_ms),
        };
        if !(0.0..=100.0).contains(&new.loss_pct) || !(1..=30_000).contains(&new.dns_delay_ms) {
            return Err(MikoError::usage(
                "loss must be 0–100% and DNS delay must be 1–30000 ms",
            ));
        }
        if let Err(error) = new.apply(&adb).await {
            let _ = old.apply(&adb).await;
            return Err(error);
        }
        settings.shaping = new;
        if let Err(error) = self.save_network(ctx, &device, &vm, settings).await {
            let _ = old.apply(&adb).await;
            return Err(error);
        }
        new.status(&adb).await
    }
}
