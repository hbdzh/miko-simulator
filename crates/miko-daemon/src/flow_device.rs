//! Device I/O for workflow jobs. All injected downs are tracked for release.
use crate::avo::{AppWindowTarget, AvoProvider, EditingShortcut, InputEvent, InputOwner, UiDump};
#[cfg(test)]
use miko_adb::display_orientation;
use miko_automation::{
    Event, FlowAction, Image, Locator, Point, ScriptStore, find_template_cancellable, find_ui,
    find_ui_json,
};
use miko_core::{Cancel, DisplaySize, MikoError, MikoResult};
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::time::Instant;

struct MatchCancellation(Arc<AtomicBool>);
impl Drop for MatchCancellation {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}
fn fatal_input(mut error: MikoError) -> MikoError {
    let mut data = error.data.take().unwrap_or_else(|| serde_json::json!({}));
    if let Some(map) = data.as_object_mut() {
        map.insert("flow_fatal".into(), serde_json::json!(true));
    }
    error.data = Some(data);
    error
}

fn finish_action(
    result: MikoResult<()>,
    release: MikoResult<()>,
    attempted: bool,
) -> MikoResult<()> {
    let result = if attempted {
        result.map_err(fatal_input)
    } else {
        result
    };
    release.map_err(fatal_input).and(result)
}
pub struct FlowDevice<'a> {
    provider: &'a AvoProvider,
    boot: uuid::Uuid,
    run: uuid::Uuid,
    data: PathBuf,
    touches: std::collections::BTreeSet<i32>,
    keys: std::collections::BTreeSet<String>,
    panel: Option<(u32, u32, u32)>,
    input_attempted: bool,
    app_window: Option<(AppWindowTarget, u64)>,
    app_points: std::collections::BTreeMap<u32, (u16, u16)>,
}

impl<'a> FlowDevice<'a> {
    pub(crate) fn new(
        provider: &'a AvoProvider,
        boot: uuid::Uuid,
        run: uuid::Uuid,
        data: PathBuf,
    ) -> Self {
        Self {
            provider,
            boot,
            run,
            data,
            touches: Default::default(),
            keys: Default::default(),
            panel: None,
            input_attempted: false,
            app_window: None,
            app_points: Default::default(),
        }
    }

    pub(crate) fn set_app_window(&mut self, target: Option<AppWindowTarget>, owner: u64) {
        self.app_window = target.map(|target| (target, owner));
    }

    async fn input(&mut self, event: InputEvent) -> MikoResult<()> {
        if let Some((target, owner)) = self.app_window {
            let meta = self.keys.iter().fold(0, |meta, key| {
                meta | match key.to_ascii_lowercase().as_str() {
                    "shift" => 1,
                    "alt" => 2,
                    "control" | "ctrl" => 0x1000,
                    _ => 0,
                }
            });
            return self
                .provider
                .submit_app_flow(target, owner, self.run, event, &mut self.app_points, meta)
                .await;
        }
        self.provider
            .submit(self.boot, InputOwner::Flow(self.run), event)
            .await
            .map(|_| ())
    }

    pub(crate) async fn reconnect(&mut self) -> MikoResult<()> {
        self.provider.geometry(self.boot).await?;
        self.panel = None;
        Ok(())
    }

    async fn dimensions(&self) -> MikoResult<(u32, u32, u32)> {
        self.provider.geometry(self.boot).await
    }
    fn position(p: Point, (w, h, r): (u32, u32, u32)) -> MikoResult<(i32, i32)> {
        if w == 0 || h == 0 {
            return Err(MikoError::unexpected("empty display"));
        }
        let (sw, sh) = if r.is_multiple_of(2) { (w, h) } else { (h, w) };
        let x = (p.x * f64::from(sw)).min(f64::from(sw - 1)) as i32;
        let y = (p.y * f64::from(sh)).min(f64::from(sh - 1)) as i32;
        let (right, bottom) = (w as i32 - 1, h as i32 - 1);
        Ok(match r {
            1 => (right - y, x),
            2 => (right - x, bottom - y),
            3 => (y, bottom - x),
            _ => (x, y),
        })
    }
    async fn touch(&mut self, id: i32, p: Point, down: bool) -> MikoResult<()> {
        if down && self.touches.is_empty() {
            self.panel = Some(self.dimensions().await?);
        }
        let (x, y) = if down {
            let panel = self
                .panel
                .ok_or_else(|| MikoError::unexpected("missing touch geometry"))?;
            let (x, y) = Self::position(p, panel)?;
            let scale = |value: i32, size: u32| {
                (i64::from(value) * 32767 / i64::from(size.saturating_sub(1).max(1))) as u16
            };
            self.touches.insert(id);
            (scale(x, panel.0), scale(y, panel.1))
        } else {
            // Avo releases a contact by its ID; the lift needs no coordinates.
            (0, 0)
        };
        self.input_attempted = true;
        self.input(InputEvent::Touch {
            id: id as u32,
            x,
            y,
            down,
        })
        .await?;
        if !down {
            self.touches.remove(&id);
        }
        Ok(())
    }

    async fn key(&mut self, key: String, down: bool) -> MikoResult<()> {
        if down {
            self.keys.insert(key.clone());
        }
        self.input_attempted = true;
        self.input(InputEvent::NamedKey {
            key: key.clone(),
            down,
        })
        .await?;
        if !down {
            self.keys.remove(&key);
        }
        Ok(())
    }

    pub async fn release(&mut self) -> MikoResult<()> {
        if self.touches.is_empty() && self.keys.is_empty() {
            return Ok(());
        }
        self.input(InputEvent::Release).await?;
        self.touches.clear();
        self.keys.clear();
        Ok(())
    }

    async fn text(&mut self, text: &str) -> MikoResult<()> {
        self.input_attempted = true;
        self.input(InputEvent::Text { text: text.into() }).await
    }

    async fn keypress(&mut self, key: &str) -> MikoResult<()> {
        self.key(key.to_owned(), true).await?;
        self.key(key.to_owned(), false).await
    }
    async fn sleep(ms: u64, cancel: &Cancel) -> MikoResult<()> {
        let until = Instant::now() + Duration::from_millis(ms);
        while Instant::now() < until {
            cancel.check()?;
            tokio::time::sleep_until(until.min(Instant::now() + Duration::from_millis(20))).await;
        }
        cancel.check()
    }
    async fn script(&mut self, id: uuid::Uuid, cancel: &Cancel) -> MikoResult<()> {
        let script = ScriptStore::new(&self.data).resolve_playback(&id)?;
        let mut previous = 0;
        for item in script.events {
            wait_script_interval(&mut previous, item.t, cancel).await?;
            self.script_event(item.event).await?;
        }
        Ok(())
    }

    pub(crate) async fn script_event(&mut self, event: Event) -> MikoResult<()> {
        match event {
            Event::Touch { x, y, down } => self.touch(1, Point { x, y }, down).await,
            Event::MappedTouch { id, x, y, down } => self.touch(id, Point { x, y }, down).await,
            Event::Key { key, down } => self.key(key, down).await,
            Event::Text { text } => self.text(&text).await,
            Event::Paste { text } => {
                self.input_attempted = true;
                self.input(InputEvent::EditingShortcut {
                    key: EditingShortcut::V,
                    text: Some(text),
                })
                .await
            }
            Event::ToolKey { key } => self.keypress(&key).await,
            Event::ScriptCall { .. } => Err(MikoError::unexpected("unresolved script call")),
        }
    }
    pub async fn action(&mut self, action: &FlowAction, cancel: &Cancel) -> MikoResult<()> {
        self.input_attempted = false;
        let result = {
            let task = self.action_inner(action, cancel);
            tokio::pin!(task);
            loop {
                tokio::select! {
                    result = &mut task => break result,
                    () = tokio::time::sleep(Duration::from_millis(20)) => {
                        if cancel.is_cancelled() { break Err(miko_core::cancel::cancelled()); }
                    }
                }
            }
        };
        let attempted = self.input_attempted;
        let release = self.release().await;
        finish_action(result, release, attempted)
    }

    async fn action_inner(&mut self, action: &FlowAction, cancel: &Cancel) -> MikoResult<()> {
        cancel.check()?;
        match action {
            FlowAction::Tap { point } => {
                self.touch(1, *point, true).await?;
                self.touch(1, *point, false).await
            }
            FlowAction::Swipe {
                from,
                to,
                duration_ms,
            } => {
                self.touch(1, *from, true).await?;
                let start = Instant::now();
                loop {
                    cancel.check()?;
                    let fraction =
                        (start.elapsed().as_secs_f64() / (*duration_ms as f64 / 1000.0)).min(1.0);
                    let p = Point {
                        x: from.x + (to.x - from.x) * fraction,
                        y: from.y + (to.y - from.y) * fraction,
                    };
                    self.touch(1, p, true).await?;
                    if fraction >= 1.0 {
                        break;
                    }
                    Self::sleep(16, cancel).await?;
                }
                self.touch(1, *to, false).await
            }
            FlowAction::Text { text } => self.text(text).await,
            FlowAction::Key { key } => self.keypress(key).await,
            FlowAction::Script { id } => self.script(*id, cancel).await,
            FlowAction::TapElement { .. } => {
                Err(MikoError::usage("element must be resolved before tapping"))
            }
        }
    }
    pub async fn screenshot_png(&self) -> MikoResult<Vec<u8>> {
        self.provider.screenshot(self.boot).await
    }
    pub async fn find(&mut self, locator: &Locator) -> MikoResult<Option<Point>> {
        match locator {
            Locator::Ui { text, resource_id } => {
                let (screen, found) = match self.provider.ui_dump(self.boot).await? {
                    UiDump::Json { tree, screen } => (
                        screen,
                        find_ui_json(
                            &tree,
                            text.as_deref(),
                            resource_id.as_deref(),
                            screen.width,
                            screen.height,
                        )?,
                    ),
                    UiDump::Xml { xml, screen } => (
                        screen,
                        find_ui(
                            &xml,
                            text.as_deref(),
                            resource_id.as_deref(),
                            screen.width,
                            screen.height,
                        )?,
                    ),
                };
                let Some(point) = found else { return Ok(None) };
                let (width, height, rotation) = self.dimensions().await?;
                let (width, height) = if rotation.is_multiple_of(2) {
                    (width, height)
                } else {
                    (height, width)
                };
                let (x, y) = screen.project((point.x, point.y), DisplaySize { width, height });
                Ok(Some(Point { x, y }))
            }
            Locator::Ocr { text } => crate::ocr::find(&self.screenshot_png().await?, text).await,
            Locator::Color {
                point,
                rgb,
                tolerance,
            } => {
                let screen = decode_png(&self.screenshot_png().await?)?;
                let x = ((point.x * f64::from(screen.width)) as u32).min(screen.width - 1);
                let y = ((point.y * f64::from(screen.height)) as u32).min(screen.height - 1);
                let start = (y as usize * screen.width as usize + x as usize) * 4;
                let matches = screen.pixels[start..start + 3]
                    .iter()
                    .zip(rgb)
                    .all(|(actual, expected)| actual.abs_diff(*expected) <= *tolerance);
                Ok(matches.then_some(*point))
            }
            Locator::Template { path, threshold } => {
                let screen = decode_png(&self.screenshot_png().await?)?;
                let data = tokio::fs::read(path)
                    .await
                    .map_err(|e| MikoError::usage(format!("reading template: {e}")))?;
                let template = decode_png(&data)?;
                let threshold = *threshold;
                let cancelled = Arc::new(AtomicBool::new(false));
                let _guard = MatchCancellation(cancelled.clone());
                tokio::task::spawn_blocking(move || {
                    find_template_cancellable(&screen, &template, threshold, || {
                        cancelled.load(Ordering::Relaxed)
                    })
                })
                .await
                .map_err(|e| MikoError::unexpected(format!("template matching: {e}")))?
            }
        }
    }
}

async fn wait_script_interval(
    previous: &mut u64,
    timestamp: u64,
    cancel: &Cancel,
) -> MikoResult<()> {
    let interval = timestamp.saturating_sub(*previous);
    *previous = timestamp;
    FlowDevice::sleep(interval, cancel).await
}

fn decode_png(bytes: &[u8]) -> MikoResult<Image> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder
        .read_info()
        .map_err(|e| MikoError::usage(format!("invalid template PNG: {e}")))?;
    let size = reader
        .output_buffer_size()
        .ok_or_else(|| MikoError::usage("template PNG is too large"))?;
    let mut buf = vec![0; size];
    let info = reader
        .next_frame(&mut buf)
        .map_err(|e| MikoError::usage(format!("invalid template PNG: {e}")))?;
    let bytes = &buf[..info.buffer_size()];
    let pixels = match info.color_type {
        png::ColorType::Rgba => bytes.to_vec(),
        png::ColorType::Rgb => bytes
            .as_chunks::<3>()
            .0
            .iter()
            .flat_map(|p| [p[0], p[1], p[2], 255])
            .collect(),
        png::ColorType::Grayscale => bytes.iter().flat_map(|v| [*v, *v, *v, 255]).collect(),
        png::ColorType::GrayscaleAlpha => bytes
            .as_chunks::<2>()
            .0
            .iter()
            .flat_map(|p| [p[0], p[0], p[0], p[1]])
            .collect(),
        _ => return Err(MikoError::usage("unsupported template PNG")),
    };
    Ok(Image {
        width: info.width,
        height: info.height,
        pixels,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn script_interval_is_not_shortened_by_slow_input() {
        let mut previous = 0;
        let cancel = Cancel::new();
        wait_script_interval(&mut previous, 0, &cancel)
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await; // first input was slow
        let delivered = Instant::now();
        wait_script_interval(&mut previous, 80, &cancel)
            .await
            .unwrap();
        assert!(delivered.elapsed() >= Duration::from_millis(75));
    }

    #[test]
    fn reads_logical_display_orientation() {
        assert_eq!(
            display_orientation("Display:\n  mCurrentOrientation=1\n"),
            Some(1)
        );
        assert_eq!(display_orientation("mCurrentOrientation=4"), None);
        assert_eq!(display_orientation("unrelated=0"), None);
    }

    #[test]
    fn action_errors_remain_retryable_but_input_and_release_errors_stop() {
        let script_error =
            finish_action(Err(MikoError::not_found("script missing")), Ok(()), false).unwrap_err();
        assert_ne!(
            script_error.data.as_ref().and_then(|d| d.get("flow_fatal")),
            Some(&serde_json::json!(true))
        );
        let injection = finish_action(
            Err(fatal_input(MikoError::unexpected("touch failed"))),
            Ok(()),
            true,
        )
        .unwrap_err();
        assert_eq!(
            injection.data.as_ref().and_then(|d| d.get("flow_fatal")),
            Some(&serde_json::json!(true))
        );
        let release = finish_action(
            Err(MikoError::not_found("script missing")),
            Err(MikoError::unexpected("release failed")),
            false,
        )
        .unwrap_err();
        assert_eq!(release.message, "release failed");
        assert_eq!(
            release.data.as_ref().and_then(|d| d.get("flow_fatal")),
            Some(&serde_json::json!(true))
        );
        let partial =
            finish_action(Err(MikoError::sdk("device offline")), Ok(()), true).unwrap_err();
        assert_eq!(
            partial.data.as_ref().and_then(|d| d.get("flow_fatal")),
            Some(&serde_json::json!(true))
        );
    }
}
