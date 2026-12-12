//! Secondary scanouts use Avo HostAgent's hotplug, display lookup and touch binding.

use serde::Serialize;

use super::*;

pub(super) struct Display {
    id: Uuid,
    package: String,
    android: Option<u32>,
    unique_id: Option<String>,
    rotation: u32,
    touch_owner: Option<u64>,
    keys: std::collections::BTreeMap<u16, u64>,
    width: u32,
    height: u32,
}

#[derive(Serialize)]
pub struct AppWindow {
    boot_id: Uuid,
    pub window_id: Uuid,
    pub scanout: u8,
    pub width: u32,
    pub height: u32,
    rotation: u32,
    frame: FrameLayout,
}

impl Instance {
    async fn ensure_widgets(&self) -> MikoResult<Adb> {
        use sha2::{Digest, Sha256};
        let adb = self.adb()?;
        let apk = include_bytes!("../../guest/widgets/miko-widgets.apk");
        let digest = hex::encode(Sha256::digest(apk));
        let installed = adb.shell("pm path ly.miko.widgets 2>/dev/null; cat /data/local/tmp/miko-widgets.sha256 2>/dev/null || true").await?;
        if !installed.lines().any(|line| line.starts_with("package:"))
            || !installed.lines().any(|line| line == digest)
        {
            let temp = tempfile::tempdir().map_err(boot_io)?;
            let path = temp.path().join("miko-widgets.apk");
            std::fs::write(&path, apk).map_err(boot_io)?;
            adb.install(
                &path,
                miko_adb::InstallOptions {
                    replace: true,
                    ..Default::default()
                },
            )
            .await?;
            adb.shell(&format!(
                "echo {digest} > /data/local/tmp/miko-widgets.sha256"
            ))
            .await?;
        }
        adb.shell("appwidget grantbind --package ly.miko.widgets --user 0")
            .await?;
        Ok(adb)
    }

    pub async fn widget_providers(&self) -> MikoResult<serde_json::Value> {
        let adb = self.ensure_widgets().await?;
        let output = adb
            .shell("content read --uri content://ly.miko.widgets/providers")
            .await?;
        let start = output
            .find('[')
            .ok_or_else(|| MikoError::sdk("Android widget host did not return its providers"))?;
        serde_json::from_str(&output[start..])
            .map_err(|e| MikoError::sdk(format!("invalid widget providers: {e}")))
    }

    pub async fn open_widget(
        &mut self,
        provider: &str,
        width: u32,
        height: u32,
        slot: Option<Uuid>,
    ) -> MikoResult<(AppWindow, Uuid)> {
        if !provider.contains('/')
            || !provider
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "._$/".contains(c))
        {
            return Err(MikoError::usage("invalid Android widget provider"));
        }
        let adb = self.ensure_widgets().await?;
        adb.shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
            .await?;
        let scanout = (1..16)
            .find(|index| !self.app_windows.contains_key(index))
            .ok_or_else(|| MikoError::busy("no free Avo app displays"))?;
        let id = Uuid::new_v4();
        let slot = slot.unwrap_or_else(Uuid::new_v4);
        if self
            .app_windows
            .values()
            .any(|display| display.package == format!("widget:{slot}"))
        {
            return Err(MikoError::busy("this widget is already open"));
        }
        self.app_windows.insert(
            scanout,
            Display {
                id,
                package: format!("widget:{slot}"),
                android: None,
                unique_id: None,
                rotation: 0,
                touch_owner: None,
                keys: Default::default(),
                width: width.clamp(96, 720) / 8 * 8,
                height: height.clamp(96, 1280),
            },
        );
        let data = format!("miko-widget://{slot}?provider={provider}");
        let result = self
            .launch_on_scanout(
                scanout,
                id,
                "ly.miko.widgets/.WidgetActivity",
                Some(&data),
                &adb,
            )
            .await;
        match result {
            Ok(window) => Ok((window, slot)),
            Err(error) => {
                let _ = self.close_app_window(scanout, id).await;
                Err(error)
            }
        }
    }

    pub async fn delete_widget(&self, slot: Uuid) -> MikoResult<()> {
        self.adb()?
            .shell(&format!(
                "content call --uri content://ly.miko.widgets --method delete --arg {slot}"
            ))
            .await?;
        Ok(())
    }

    pub async fn open_app_window(&mut self, package: &str) -> MikoResult<AppWindow> {
        let adb = self.adb()?;
        // Wake the display and dismiss Android's swipe-only keyguard. Android
        // continues to enforce any configured PIN, pattern, or password.
        adb.shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
            .await?;
        if let Some((&scanout, display)) = self
            .app_windows
            .iter()
            .find(|(_, display)| display.package == package && display.android.is_some())
        {
            return self.app_window_info(scanout, display.id);
        }
        let scanout = (1..16)
            .find(|index| !self.app_windows.contains_key(index))
            .ok_or_else(|| MikoError::busy("no free Avo app displays"))?;
        let resolved = adb
            .shell(&format!(
                "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER {}",
                shell_quote(package)
            ))
            .await?;
        let component = resolved
            .trim()
            .lines()
            .last()
            .filter(|line| {
                line.split_once('/')
                    .is_some_and(|(owner, class)| owner == package && !class.is_empty())
            })
            .ok_or_else(|| MikoError::not_found(format!("{package} has no launcher activity")))?;
        let id = Uuid::new_v4();
        self.app_windows.insert(
            scanout,
            Display {
                id,
                package: package.into(),
                android: None,
                unique_id: None,
                rotation: 0,
                touch_owner: None,
                keys: Default::default(),
                width: self.display.0 / 8 * 8,
                height: self.display.1,
            },
        );
        let result = self
            .launch_on_scanout(scanout, id, component, None, &adb)
            .await;
        if result.is_err() {
            let _ = self.release_app_display(scanout, id, false).await;
        }
        result
    }

    async fn launch_on_scanout(
        &mut self,
        scanout: u8,
        id: Uuid,
        component: &str,
        data: Option<&str>,
        adb: &Adb,
    ) -> MikoResult<AppWindow> {
        let display = self.app_window(scanout, id)?;
        let (width, height) = (display.width, display.height);
        self.send(format!("display {scanout} {width} {height} 60"))
            .await?;
        let (android, unique_id) = wait_for_display(adb, scanout).await?;
        if let Some(display) = self.app_windows.get_mut(&scanout) {
            display.android = Some(android);
            display.unique_id = Some(unique_id.clone());
        }
        adb.shell(&format!(
            "wm density {} -d {android} || exit $?; \
             settings put secure show_ime_with_hard_keyboard 0; \
             cmd window set-display-ime-policy {android} hide >/dev/null 2>&1 || true",
            self.density
        ))
        .await?;
        associate_touchscreen(adb, scanout, &unique_id).await?;
        let command = if let Some(data) = data {
            format!(
                "am start --display {android} -f 0x18010000 -n {} -d {}",
                shell_quote(component),
                shell_quote(data)
            )
        } else {
            format!(
                "am start --display {android} -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -f 0x10200000 -n {}",
                shell_quote(component)
            )
        };
        let output = adb.shell(&command).await?;
        if output
            .lines()
            .any(|line| line.starts_with("Error") || line.contains("Exception"))
        {
            return Err(MikoError::sdk(output.trim()));
        }
        let Some((frames, _)) = &self.frames else {
            return Err(MikoError::not_found("the Avo boot has stopped"));
        };
        let mut frames = frames.clone();
        timeout(
            Duration::from_secs(8),
            frames.wait_for(|state| state.app_windows.contains_key(&scanout)),
        )
        .await
        .map_err(|_| MikoError::sdk("Android did not render the app display"))?
        .map_err(|_| MikoError::not_found("the Avo boot has stopped"))?;
        self.refresh_app_window_info(scanout, id).await
    }

    pub async fn refresh_app_window_info(
        &mut self,
        scanout: u8,
        id: Uuid,
    ) -> MikoResult<AppWindow> {
        if let Some((adb, android)) = self.app_rotation_source(scanout, id).await? {
            let rotation = adb.viewport_rotation(android).await;
            self.update_app_rotation(scanout, id, android, rotation);
        }
        self.app_window_info(scanout, id)
    }

    /// Capture the target so the daemon can poll Android outside the input lock.
    pub async fn app_rotation_source(
        &self,
        scanout: u8,
        id: Uuid,
    ) -> MikoResult<Option<(Adb, u32)>> {
        let display = self.app_window(scanout, id)?;
        if !display.package.starts_with("widget:")
            && let Some(android) = display.android
            && !self.paused().await
        {
            return Ok(Some((self.adb()?, android)));
        }
        Ok(None)
    }

    pub fn update_app_rotation(
        &mut self,
        scanout: u8,
        id: Uuid,
        android: u32,
        rotation: Option<u32>,
    ) {
        // A resize keeps the window UUID but replaces its Android display.
        if let Some(rotation) = rotation
            && let Some(display) = self.app_windows.get_mut(&scanout)
            && display.id == id
            && display.android == Some(android)
        {
            display.rotation = rotation;
        }
    }

    pub fn app_window_info(&self, scanout: u8, id: Uuid) -> MikoResult<AppWindow> {
        let display = self.app_window(scanout, id)?;
        let frame = self
            .frames
            .as_ref()
            .and_then(|(frames, _)| frames.borrow().app_windows.get(&scanout).cloned())
            .ok_or_else(|| MikoError::not_found("the Avo app display has no frame"))?;
        Ok(AppWindow {
            boot_id: self.boot_id,
            window_id: id,
            scanout,
            width: display.width,
            height: display.height,
            rotation: display.rotation,
            frame,
        })
    }

    pub async fn rotate_app_window(&mut self, scanout: u8, id: Uuid) -> MikoResult<AppWindow> {
        let display = self.app_window(scanout, id)?;
        let (width, height) = ((display.height / 8 * 8).max(320), display.width.max(320));
        self.replug_app_window(
            scanout,
            id,
            width,
            height,
            "Android did not render the rotated app display",
        )
        .await
    }

    pub async fn resize_app_window(
        &mut self,
        scanout: u8,
        id: Uuid,
        width: u32,
        height: u32,
    ) -> MikoResult<AppWindow> {
        let width = (width.clamp(320, 2560) / 8 * 8).max(320);
        let height = (height.clamp(320, 2560) / 2 * 2).max(320);
        let display = self.app_window(scanout, id)?;
        if display.width == width && display.height == height {
            return self.app_window_info(scanout, id);
        }
        self.replug_app_window(
            scanout,
            id,
            width,
            height,
            "Android did not render the resized app display",
        )
        .await
    }

    async fn replug_app_window(
        &mut self,
        scanout: u8,
        id: Uuid,
        width: u32,
        height: u32,
        failure_message: &str,
    ) -> MikoResult<AppWindow> {
        let display = self.app_window(scanout, id)?;
        let package = display.package.clone();
        let old_frame = self.app_window_info(scanout, id)?.frame;
        let adb = self.adb()?;
        let resolved = adb.shell(&format!(
            "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER {}",
            shell_quote(&package)
        )).await?;
        let component = resolved
            .trim()
            .lines()
            .last()
            .filter(|line| {
                line.split_once('/')
                    .is_some_and(|(owner, class)| owner == package && !class.is_empty())
            })
            .ok_or_else(|| MikoError::not_found(format!("{package} has no launcher activity")))?;
        self.release_app_display(scanout, id, false).await?;
        self.app_windows.insert(
            scanout,
            Display {
                id,
                package,
                android: None,
                unique_id: None,
                rotation: 0,
                touch_owner: None,
                keys: Default::default(),
                width,
                height,
            },
        );
        if let Err(error) = self
            .launch_on_scanout(scanout, id, component, None, &adb)
            .await
        {
            let _ = self.release_app_display(scanout, id, false).await;
            return Err(error);
        }
        if let Some((frames, _)) = &self.frames {
            let mut frames = frames.clone();
            timeout(
                Duration::from_secs(8),
                frames.wait_for(|state| {
                    state
                        .app_windows
                        .get(&scanout)
                        .is_some_and(|frame| *frame != old_frame)
                }),
            )
            .await
            .map_err(|_| MikoError::sdk(failure_message))?
            .map_err(|_| MikoError::not_found("the Avo boot has stopped"))?;
        }
        self.app_window_info(scanout, id)
    }

    fn app_window(&self, scanout: u8, id: Uuid) -> MikoResult<&Display> {
        self.app_windows
            .get(&scanout)
            .filter(|display| display.id == id)
            .ok_or_else(|| MikoError::not_found("the Avo app window has closed"))
    }

    pub fn app_window_package(&self, scanout: u8, id: Uuid) -> MikoResult<String> {
        Ok(self.app_window(scanout, id)?.package.clone())
    }

    pub fn app_window_geometry(&self, scanout: u8, id: Uuid) -> MikoResult<(u32, u32, u32)> {
        let display = self.app_window(scanout, id)?;
        Ok((display.width, display.height, display.rotation))
    }

    pub fn app_window_for_package(&self, package: &str) -> Option<(u8, Uuid)> {
        self.app_windows.iter().find_map(|(&scanout, display)| {
            (display.package == package && display.android.is_some())
                .then_some((scanout, display.id))
        })
    }

    pub async fn touch_app_window(
        &mut self,
        scanout: u8,
        id: Uuid,
        connection: u64,
        position: Option<[u16; 2]>,
    ) -> MikoResult<()> {
        let points = position.map(|[x, y]| vec![(1, x, y)]).unwrap_or_default();
        self.touch_app_window_points(scanout, id, connection, &points)
            .await
    }

    pub fn app_window_input_busy(&self, scanout: u8, id: Uuid, owner: u64) -> MikoResult<bool> {
        let display = self.app_window(scanout, id)?;
        Ok(display.touch_owner.is_some_and(|held| held != owner)
            || display.keys.values().any(|&held| held != owner))
    }

    pub async fn touch_app_window_points(
        &mut self,
        scanout: u8,
        id: Uuid,
        connection: u64,
        points: &[(u32, u16, u16)],
    ) -> MikoResult<()> {
        self.app_window(scanout, id)?;
        self.touch_scanout(scanout, points).await?;
        if let Some(display) = self.app_windows.get_mut(&scanout) {
            display.touch_owner = (!points.is_empty()).then_some(connection);
        }
        Ok(())
    }

    pub async fn release_app_window_touches(&mut self, connection: u64) -> bool {
        self.release_app_inputs(None, Some(connection)).await
    }

    pub async fn release_all_app_window_touches(&mut self) {
        self.release_app_inputs(None, None).await;
    }

    pub async fn release_app_window_input(&mut self, scanout: u8, id: Uuid, owner: u64) {
        self.release_app_inputs(Some((scanout, id)), Some(owner))
            .await;
    }

    // One client (including the synchronizer) can own inputs on several displays.
    // Only disconnect or session-wide cleanup should release all of them.
    async fn release_app_inputs(&mut self, target: Option<(u8, Uuid)>, owner: Option<u64>) -> bool {
        let mut keys = Vec::new();
        let mut touched = Vec::new();
        for (&scanout, display) in &mut self.app_windows {
            if target.is_some_and(|window| window != (scanout, display.id)) {
                continue;
            }
            display.keys.retain(|&key, held| {
                if owner.is_some_and(|id| id != *held) {
                    return true;
                }
                if let Some(android) = display.android {
                    keys.push((android, key));
                }
                false
            });
            if display.touch_owner.is_some() && (owner.is_none() || display.touch_owner == owner) {
                display.touch_owner = None;
                touched.push(scanout);
            }
        }
        let had_input = !touched.is_empty() || !keys.is_empty();
        if !keys.is_empty()
            && let Ok(guest) = self.guest()
        {
            for (display, key) in keys {
                let _ = guest.display_key(display, key, false, 0).await;
            }
        }
        for scanout in touched {
            let _ = self.touch_scanout(scanout, &[]).await;
        }
        had_input
    }

    pub async fn key_app_window(&mut self, scanout: u8, id: Uuid, code: u16) -> MikoResult<()> {
        let android = self
            .app_window(scanout, id)?
            .android
            .ok_or_else(|| MikoError::not_found("the Android app display has closed"))?;
        self.adb()?
            .shell(&format!("input -d {android} keyevent {code}"))
            .await?;
        Ok(())
    }

    pub async fn key_app_window_event(
        &mut self,
        scanout: u8,
        id: Uuid,
        owner: u64,
        code: u16,
        down: bool,
        meta: u32,
    ) -> MikoResult<()> {
        let android = self
            .app_window(scanout, id)?
            .android
            .ok_or_else(|| MikoError::not_found("the Android app display has closed"))?;
        self.guest()?.display_key(android, code, down, meta).await?;
        if let Some(display) = self.app_windows.get_mut(&scanout) {
            if down {
                display.keys.insert(code, owner);
            } else {
                display.keys.remove(&code);
            }
        }
        Ok(())
    }

    pub async fn text_app_window(&self, scanout: u8, id: Uuid, text: &str) -> MikoResult<()> {
        let android = self
            .app_window(scanout, id)?
            .android
            .ok_or_else(|| MikoError::not_found("the Android app display has closed"))?;
        self.guest()?.input_text_on_display(android, text).await
    }

    pub async fn paste_app_window(&self, scanout: u8, id: Uuid, text: &str) -> MikoResult<()> {
        let android = self
            .app_window(scanout, id)?
            .android
            .ok_or_else(|| MikoError::not_found("the Android app display has closed"))?;
        self.guest()?.paste_on_display(android, text).await
    }

    pub async fn close_app_window(&mut self, scanout: u8, id: Uuid) -> MikoResult<()> {
        self.release_app_display(scanout, id, true).await
    }

    async fn release_app_display(
        &mut self,
        scanout: u8,
        id: Uuid,
        stop_app: bool,
    ) -> MikoResult<()> {
        let display = self.app_window(scanout, id)?;
        let package = display.package.clone();
        let unique_id = display.unique_id.clone();
        let should_stop = stop_app
            && !package.starts_with("widget:")
            && self
                .app_windows
                .iter()
                .filter(|&(&slot, _)| slot != scanout)
                .all(|(_, other)| other.package != package);
        self.release_app_inputs(Some((scanout, id)), None).await;
        let adb = self.adb()?;
        if should_stop {
            let _ = adb
                .shell(&format!("am force-stop {}", shell_quote(&package)))
                .await;
        }
        self.send(format!("display {scanout} off")).await?;
        // Avo waits for both SurfaceFlinger and DisplayManager before reusing a slot.
        timeout(Duration::from_secs(5), async {
            loop {
                let physical = adb.shell("dumpsys SurfaceFlinger --display-id").await?;
                let displays = adb.shell("cmd display get-displays").await?;
                if !physical
                    .lines()
                    .any(|line| line.contains(&format!("(HWC display {scanout})")))
                    && physical_id(&physical, scanout).is_none()
                    && unique_id
                        .as_deref()
                        .is_none_or(|id| logical_id(&displays, id).is_none())
                {
                    break Ok::<_, MikoError>(());
                }
                sleep(Duration::from_millis(100)).await;
            }
        })
        .await
        .map_err(|_| MikoError::sdk("Android did not release the app display"))??;
        self.app_windows.remove(&scanout);
        Ok(())
    }
}

fn physical_id(output: &str, scanout: u8) -> Option<&str> {
    output.lines().find_map(|line| {
        let mut words = line.split_whitespace();
        if words.next()? != "Display" {
            return None;
        }
        let id = words.next()?;
        let port = format!("port={scanout}");
        (id.bytes().all(|byte| byte.is_ascii_digit()) && words.any(|word| word == port))
            .then_some(id)
    })
}

fn logical_id(output: &str, unique_id: &str) -> Option<u32> {
    let marker = format!("uniqueId \"{unique_id}\"");
    output.lines().find_map(|line| {
        let (id, info) = line.trim().strip_prefix("Display id ")?.split_once(':')?;
        info.contains(&marker).then(|| id.parse().ok()).flatten()
    })
}

async fn wait_for_display(adb: &Adb, scanout: u8) -> MikoResult<(u32, String)> {
    timeout(Duration::from_secs(15), async {
        loop {
            let physical = adb.shell("dumpsys SurfaceFlinger --display-id").await?;
            if let Some(id) = physical_id(&physical, scanout) {
                let unique_id = format!("local:{id}");
                let displays = adb.shell("cmd display get-displays").await?;
                if let Some(android) = logical_id(&displays, &unique_id) {
                    return Ok((android, unique_id));
                }
            }
            sleep(Duration::from_millis(250)).await;
        }
    })
    .await
    .map_err(|_| MikoError::sdk("Android did not add the app display"))?
}

async fn associate_touchscreen(adb: &Adb, scanout: u8, unique_id: &str) -> MikoResult<()> {
    let file = format!(
        "/data/system/devices/idc/Vendor_1af4_Product_{:04x}.idc",
        0x0100 + u16::from(scanout)
    );
    let wanted = shell_quote(&format!(
        "touch.deviceType = touchScreen\ntouch.displayId = {unique_id}\n"
    ));
    let name = shell_quote(&format!("Avo Touch Screen {scanout}"));
    let script = format!(
        "mkdir -p /data/system/devices/idc && printf '%s' {wanted} > {file} && \
        chown system:system {file} && chmod 644 {file} && \
        for d in /sys/class/input/input*; do \
            if [ \"$(cat \"$d/name\")\" = {name} ]; then \
                v=$(basename \"$(readlink -f \"$d/device\")\"); \
                echo \"$v\" > /sys/bus/virtio/drivers/virtio_input/unbind && \
                echo \"$v\" > /sys/bus/virtio/drivers/virtio_input/bind; \
                exit $?; \
            fi; \
        done; exit 1"
    );
    adb.shell(&root_command(&script)).await?;
    Ok(())
}
