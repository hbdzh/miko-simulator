//! Typed device tools: screenshot, touch, keys, UI dump. They reach the
//! device through the connections advertised by the daemon.

use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};
use uuid::Uuid;

use base64::Engine as _;
use miko_client::Client;
use miko_core::{ConnectInfo, DisplaySize, MAX_GUEST_TEXT_BYTES, MikoError, MikoResult};
/// Screenshots are fitted in a box of this size (plan: PNG ≤ 1024 px).
pub const SHOT_BOX: u32 = 1024;

pub struct DeviceIo {
    boot: Uuid,
    client: Arc<Client>,
}

#[derive(Clone, Copy, serde::Deserialize)]
struct Geometry {
    width: u32,
    height: u32,
    rotation: u32,
    logical_screen: Option<DisplaySize>,
}

impl DeviceIo {
    pub(crate) fn new(info: ConnectInfo, client: Arc<Client>) -> Self {
        Self {
            boot: info.boot_id,
            client,
        }
    }

    pub(crate) fn boot_id(&self) -> Uuid {
        self.boot
    }

    async fn input_client(&self) -> MikoResult<Client> {
        Client::connect(self.client.socket(), "miko-mcp-input").await
    }

    async fn avo_input(client: &Client, boot: Uuid, event: Value) -> MikoResult<()> {
        client
            .call("avo.input", json!({"boot_id":boot, "event":event}))
            .await
            .map(|_| ())
    }

    async fn avo_geometry(&self, logical: bool) -> MikoResult<Geometry> {
        let mut params = json!({"boot_id": self.boot});
        if logical {
            params["include_logical"] = json!(true);
        }
        let mut geometry: Geometry = self.client.call_as("avo.geometry", params).await?;
        if !geometry.rotation.is_multiple_of(2) {
            std::mem::swap(&mut geometry.width, &mut geometry.height);
        }
        Ok(geometry)
    }

    fn avo_touch(point: (u32, u32), geometry: Geometry, down: bool) -> Value {
        let scanout = DisplaySize {
            width: geometry.width,
            height: geometry.height,
        };
        let coordinates = geometry.logical_screen.unwrap_or(scanout);
        let normalize = |value: u32, dimension: u32| {
            let last = dimension.saturating_sub(1).max(1);
            f64::from(value.min(last)) / f64::from(last)
        };
        let point = (
            normalize(point.0, coordinates.width),
            normalize(point.1, coordinates.height),
        );
        let (x, y) = if let Some(logical) = geometry.logical_screen {
            logical.project(point, scanout)
        } else {
            point
        };
        let (x, y) = ((x * 32767.0).round() as u16, (y * 32767.0).round() as u16);
        let (x, y) = match geometry.rotation {
            1 => (32767 - y, x),
            2 => (32767 - x, 32767 - y),
            3 => (y, 32767 - x),
            _ => (x, y),
        };
        json!({"type":"touch","id":1,"x":x,"y":y,"down":down})
    }

    /// Current PNG and dimensions, in screenshot pixels.
    pub async fn screenshot(&self) -> MikoResult<(Vec<u8>, u32, u32)> {
        let value = self
            .client
            .call("avo.screenshot", json!({"boot_id":self.boot}))
            .await?;
        let encoded = value["png"]
            .as_str()
            .ok_or_else(|| MikoError::unexpected("Avo screenshot is missing"))?;
        let png = base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .map_err(|e| MikoError::unexpected(format!("invalid Avo screenshot: {e}")))?;
        let (w, h) = png_size(&png)
            .ok_or_else(|| MikoError::unexpected("invalid Avo screenshot dimensions"))?;
        Ok((png, w, h))
    }

    pub async fn tap(&self, x: u32, y: u32, logical: bool) -> MikoResult<()> {
        let client = self.input_client().await?;
        let geometry = self.avo_geometry(logical).await?;
        Self::avo_input(&client, self.boot, Self::avo_touch((x, y), geometry, true)).await?;
        Self::avo_input(&client, self.boot, Self::avo_touch((x, y), geometry, false)).await
    }

    pub async fn swipe(
        &self,
        from: (u32, u32),
        to: (u32, u32),
        ms: u32,
        logical: bool,
        cancel: tokio::sync::watch::Receiver<bool>,
    ) -> MikoResult<()> {
        let client = self.input_client().await?;
        let geometry = self.avo_geometry(logical).await?;
        swipe_events(from, to, ms, cancel, |action, point| {
            Self::avo_input(
                &client,
                self.boot,
                Self::avo_touch(point, geometry, action != "UP"),
            )
        })
        .await
    }

    pub async fn type_text(&self, text: &str) -> MikoResult<()> {
        if text.is_empty() {
            return Ok(());
        }
        validate_input_text(text)?;
        let client = self.input_client().await?;
        Self::avo_input(&client, self.boot, json!({"type":"text","text":text})).await
    }

    pub async fn press_key(&self, key: &str) -> MikoResult<()> {
        let client = self.input_client().await?;
        for down in [true, false] {
            Self::avo_input(
                &client,
                self.boot,
                json!({"type":"named_key","key":key,"down":down}),
            )
            .await?;
        }
        Ok(())
    }

    /// The UI hierarchy as guest JSON or fallback uiautomator XML.
    pub async fn ui_dump(&self) -> MikoResult<Value> {
        self.client
            .call("avo.ui_dump", json!({"boot_id": self.boot}))
            .await
    }
}

#[cfg(test)]
use miko_adb::display_orientation;

async fn swipe_events<F, Fut>(
    from: (u32, u32),
    to: (u32, u32),
    ms: u32,
    mut cancel: tokio::sync::watch::Receiver<bool>,
    mut send: F,
) -> MikoResult<()>
where
    F: FnMut(&'static str, (u32, u32)) -> Fut,
    Fut: std::future::Future<Output = MikoResult<()>>,
{
    if *cancel.borrow() {
        return Ok(());
    }
    let mut point = from;
    // A failed DOWN may still have reached Android, so always attempt UP.
    let mut result = send("DOWN", point).await;
    let started = tokio::time::Instant::now();
    while result.is_ok() && !*cancel.borrow() {
        if started.elapsed() >= Duration::from_millis(u64::from(ms)) {
            break;
        }
        tokio::select! {
            _ = tokio::time::sleep(Duration::from_millis(16)) => {},
            changed = cancel.changed() => { if changed.is_err() || *cancel.borrow() { break; } }
        }
        if *cancel.borrow() {
            break;
        }
        let fraction = (started.elapsed().as_secs_f64() / (f64::from(ms) / 1000.0)).min(1.0);
        point = (
            (f64::from(from.0) + (f64::from(to.0) - f64::from(from.0)) * fraction).round() as u32,
            (f64::from(from.1) + (f64::from(to.1) - f64::from(from.1)) * fraction).round() as u32,
        );
        result = send("MOVE", point).await;
    }
    if result.is_ok() && !*cancel.borrow() && point != to {
        point = to;
        result = send("MOVE", point).await;
    }
    let up = send("UP", point).await;
    result.and(up)
}

pub fn validate_input_text(text: &str) -> MikoResult<()> {
    if text.len() > MAX_GUEST_TEXT_BYTES {
        return Err(MikoError::usage("text exceeds 256 KiB"));
    }
    Ok(())
}

/// `input text '<text>'` for the device shell: spaces become `%s` (how
/// `input text` spells them) and the argument is single-quoted.
pub fn input_text_command(text: &str) -> String {
    let arg = text.replace(' ', "%s").replace('\'', "'\\''");
    format!("input text '{arg}'")
}

pub use miko_adb::parse_wm_size;

/// Width and height from a PNG's IHDR chunk.
pub fn png_size(png: &[u8]) -> Option<(u32, u32)> {
    if png.get(..8)? != b"\x89PNG\r\n\x1a\n" || png.get(12..16)? != b"IHDR" {
        return None;
    }
    let w = u32::from_be_bytes(png.get(16..20)?.try_into().ok()?);
    let h = u32::from_be_bytes(png.get(20..24)?.try_into().ok()?);
    Some((w, h))
}

/// Scale from screenshot space to device pixels for a screen of `w`×`h`
/// fitted in `SHOT_BOX`.
pub fn shot_scale(w: u32, h: u32) -> f64 {
    let fit = (f64::from(SHOT_BOX) / f64::from(w.max(1)))
        .min(f64::from(SHOT_BOX) / f64::from(h.max(1)))
        .min(1.0);
    1.0 / fit
}

/// Maps a point given in screenshot space to device pixels, clamped.
pub fn to_device(p: (f64, f64), screen: (u32, u32)) -> (u32, u32) {
    let s = shot_scale(screen.0, screen.1);
    let clamp =
        |v: f64, max: u32| (v * s).round().clamp(0.0, f64::from(max.saturating_sub(1))) as u32;
    (clamp(p.0, screen.0), clamp(p.1, screen.1))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_logical_display_orientation() {
        assert_eq!(display_orientation("  mCurrentOrientation=1\n"), Some(1));
        assert_eq!(display_orientation("mCurrentOrientation=4"), None);
    }

    #[tokio::test]
    async fn cancelled_swipe_releases_before_returning_and_reports_failed_up() {
        for fail_up in [false, true] {
            let (cancel, receiver) = tokio::sync::watch::channel(false);
            let events = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
            let captured = events.clone();
            let result = swipe_events(
                (10, 20),
                (100, 200),
                1000,
                receiver,
                move |action, point| {
                    captured.lock().unwrap().push((action, point));
                    if action == "DOWN" {
                        cancel.send(true).unwrap();
                    }
                    async move {
                        if action == "UP" && fail_up {
                            Err(MikoError::unexpected("up failed"))
                        } else {
                            Ok(())
                        }
                    }
                },
            )
            .await;
            assert_eq!(result.is_err(), fail_up);
            assert_eq!(
                *events.lock().unwrap(),
                vec![("DOWN", (10, 20)), ("UP", (10, 20))]
            );
        }
    }

    #[test]
    fn input_text_is_shell_safe() {
        assert_eq!(input_text_command("battery"), "input text 'battery'");
        assert_eq!(input_text_command("hi there"), "input text 'hi%sthere'");
        assert_eq!(
            input_text_command("it's; rm -rf / & $(x)"),
            "input text 'it'\\''s;%srm%s-rf%s/%s&%s$(x)'"
        );
    }

    #[test]
    fn wm_size() {
        assert_eq!(
            parse_wm_size("Physical size: 1080x2400\n"),
            Some((1080, 2400))
        );
        assert_eq!(
            parse_wm_size("Physical size: 1080x2400\nOverride size: 720x1600"),
            Some((720, 1600))
        );
        assert_eq!(parse_wm_size("nope"), None);
    }

    #[test]
    fn png_header() {
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
        png.extend(461u32.to_be_bytes());
        png.extend(1024u32.to_be_bytes());
        assert_eq!(png_size(&png), Some((461, 1024)));
        assert_eq!(png_size(b"GIF89a"), None);
    }

    #[test]
    fn screenshot_space_maps_to_device_pixels() {
        // 1080×2400 fits 1024 tall: 460.8 wide, scale 2.34375.
        assert!((shot_scale(1080, 2400) - 2.34375).abs() < 1e-9);
        assert_eq!(to_device((230.0, 512.0), (1080, 2400)), (539, 1200));
        assert_eq!(
            to_device((5000.0, -3.0), (1080, 2400)),
            (1079, 0),
            "clamped"
        );
        // Small screens aren't upscaled.
        assert_eq!(shot_scale(720, 1000), 1.0);
    }

    #[tokio::test]
    async fn completed_swipe_reaches_requested_endpoint() {
        let (_sender, receiver) = tokio::sync::watch::channel(false);
        let events = std::sync::Mutex::new(Vec::new());
        swipe_events((10, 20), (80, 90), 1, receiver, |action, point| {
            events.lock().unwrap().push((action, point));
            async { Ok(()) }
        })
        .await
        .unwrap();
        let events = events.into_inner().unwrap();
        assert_eq!(events.last(), Some(&("UP", (80, 90))));
        assert!(events.contains(&("MOVE", (80, 90))));
    }
}
