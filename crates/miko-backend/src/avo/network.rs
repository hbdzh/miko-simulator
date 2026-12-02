//! Network conditions unavailable in avo-vmm's native speed control.

use super::root_command;
use miko_adb::Adb;
use miko_core::{MikoError, MikoResult};

/// The Wi-Fi link is eth2 under Android's virt_wifi, which renames it when
/// wlan0 is created. The Avo virtual modem brings up eth0 (buried_eth0).
pub async fn shaping_interfaces(adb: &Adb) -> MikoResult<Vec<String>> {
    let links = adb.shell("ip -o link show").await?;
    Ok(links
        .lines()
        .filter_map(|line| line.split(": ").nth(1))
        .filter(|name| matches!(*name, "eth0" | "buried_eth0" | "eth2" | "buried_eth2"))
        .map(str::to_owned)
        .collect())
}

/// Apply egress loss and classify standard DNS on ports 53 and 853 into a
/// separate netem band. Only this VM's virtual links are touched.
pub async fn apply_shaping(adb: &Adb, loss: f64, dns_loss: f64, dns_delay: u32) -> MikoResult<()> {
    let interfaces = shaping_interfaces(adb).await?;
    if interfaces.is_empty() {
        return Err(MikoError::sdk(
            "the Avo guest has no virtual network interfaces",
        ));
    }
    let mut script = String::from("set -e; test \"$(id -u)\" = 0; ");
    for interface in interfaces {
        script.push_str(&format!(
            "if tc qdisc show dev {interface} | grep -q '^qdisc prio 7b00: root'; then tc qdisc del dev {interface} root handle 7b00:; fi; "
        ));
        if loss == 0.0 && dns_loss == 0.0 && dns_delay == 0 {
            continue;
        }
        script.push_str(&format!(
            "tc qdisc replace dev {interface} root handle 7b00: prio bands 2 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0; "
        ));
        script.push_str(&format!(
            "tc qdisc replace dev {interface} parent 7b00:1 netem loss {loss}%; "
        ));
        script.push_str(&format!("tc qdisc replace dev {interface} parent 7b00:2 netem delay {dns_delay}ms loss {dns_loss}%; "));
        if dns_delay != 0 || dns_loss != loss {
            for (network, expression, priority) in [("ip", "ip", 1), ("ipv6", "ip6", 2)] {
                for (protocol, port) in [(17, 53), (6, 53), (6, 853)] {
                    script.push_str(&format!(
                        "tc filter add dev {interface} parent 7b00: protocol {network} prio {priority} u32 match {expression} protocol {protocol} 0xff match {expression} dport {port} 0xffff flowid 7b00:2; "
                    ));
                }
            }
        }
    }
    adb.shell(&root_command(&script)).await.map_err(|error| {
        MikoError::sdk(format!(
            "network loss and DNS need guest root and tc/netem: {error}"
        ))
    })?;
    Ok(())
}
