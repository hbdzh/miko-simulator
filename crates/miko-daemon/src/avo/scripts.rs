//! Operation recording library and playback on the same input path as the player.

use std::path::PathBuf;
use std::time::{Duration, Instant as RecordingClock};

use miko_automation::{Action, ActionDocument, PlaybackMode, PlaybackOptions, Script, ScriptStore};
use miko_core::{MikoError, MikoResult, cancel::cancelled};
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::sync::watch;
use tokio::time::Instant;
use uuid::Uuid;

use super::{AvoProvider, CallCtx, CommandSpec, InputEvent, InputOwner, NoParams, parse_params};
use crate::flow_device::FlowDevice;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct ScriptId {
    id: Uuid,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Rename {
    id: Uuid,
    name: String,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Import {
    path: PathBuf,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Export {
    id: Uuid,
    path: PathBuf,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Edit {
    id: Uuid,
    revision: String,
    edit: ActionEdit,
}

#[derive(Deserialize, JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum ActionEdit {
    Delete {
        index: usize,
    },
    Wait {
        index: usize,
        wait_ms: u64,
    },
    Move {
        from: usize,
        to: usize,
    },
    Gesture {
        index: usize,
        x: f64,
        y: f64,
        end_x: f64,
        end_y: f64,
        duration_ms: u64,
    },
    Call {
        script: Uuid,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum RecordCommand {
    Pause,
    Resume,
    Cancel,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct RecordControl {
    boot_id: Uuid,
    command: RecordCommand,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct Play {
    boot_id: Uuid,
    /// Unique identifier supplied by the player for this run.
    play_id: Uuid,
    id: Uuid,
    /// Overrides the script's stored defaults for this run.
    options: Option<PlaybackOptions>,
    /// Optional independent app display to receive playback input.
    app_window: Option<super::AppWindowTarget>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PlaybackState {
    Playing,
    Paused,
    Stopped,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum PlayCommand {
    Pause,
    Resume,
    Stop,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct PlayControl {
    boot_id: Uuid,
    play_id: Uuid,
    command: PlayCommand,
}

pub(super) struct PlaybackControl {
    pub(super) id: Uuid,
    pub(super) owner: u64,
    state: watch::Sender<PlaybackState>,
}

pub(super) fn commands() -> Vec<CommandSpec> {
    vec![
        CommandSpec::new::<NoParams>("script.list", "List saved operation recordings"),
        CommandSpec::new::<Rename>("script.rename", "Rename an operation recording"),
        CommandSpec::new::<ScriptId>("script.delete", "Delete an operation recording")
            .destructive(),
        CommandSpec::new::<Import>(
            "script.import",
            "Import an operation recording from a local file",
        ),
        CommandSpec::new::<Export>(
            "script.export",
            "Export an operation recording to a local file",
        )
        .destructive(),
        CommandSpec::new::<ScriptId>(
            "script.actions",
            "Read the actions and revision of an operation recording",
        ),
        CommandSpec::new::<Edit>("script.edit", "Edit the actions of an operation recording"),
        CommandSpec::new::<RecordControl>(
            "avo.record_control",
            "Pause, resume or cancel the player recording",
        ),
        CommandSpec::new::<Play>(
            "script.play",
            "Play an operation recording on a running device",
        )
        .long_running(),
        CommandSpec::new::<PlayControl>(
            "script.play_control",
            "Pause, resume or stop playback on the player connection",
        ),
    ]
}

impl AvoProvider {
    pub(super) async fn with_script_store<T, F>(&self, ctx: &CallCtx, operation: F) -> MikoResult<T>
    where
        T: Send + 'static,
        F: FnOnce(ScriptStore) -> MikoResult<T> + Send + 'static,
    {
        let store = ScriptStore::new(&ctx.daemon.paths().data);
        let gate = self.scripts.clone();
        tokio::task::spawn_blocking(move || {
            let _gate = crate::state::lock(&gate);
            operation(store)
        })
        .await
        .map_err(|e| MikoError::unexpected(format!("operation recording library: {e}")))?
    }

    pub(super) async fn script_library(
        &self,
        ctx: &CallCtx,
        method: &str,
        params: Value,
    ) -> MikoResult<Value> {
        let method = method.to_owned();
        self.with_script_store(ctx, move |store| match method.as_str() {
            "script.list" => {
                let _: NoParams = parse_params(params)?;
                Ok(json!(store.list()?))
            }
            "script.rename" => {
                let p: Rename = parse_params(params)?;
                Ok(json!(store.rename(&p.id, &p.name)?.summary()))
            }
            "script.delete" => {
                let p: ScriptId = parse_params(params)?;
                store.delete(&p.id)?;
                Ok(json!({}))
            }
            "script.import" => {
                let p: Import = parse_params(params)?;
                Ok(json!(store.import(p.path)?.summary()))
            }
            "script.export" => {
                let p: Export = parse_params(params)?;
                store.export(&p.id, &p.path)?;
                Ok(json!({"path": p.path}))
            }
            "script.actions" => {
                let p: ScriptId = parse_params(params)?;
                action_rows(p.id, &store.load_actions(&p.id)?)
            }
            "script.edit" => {
                let p: Edit = parse_params(params)?;
                let current = store.load_actions(&p.id)?;
                if revision(&current)? != p.revision {
                    return Err(MikoError::usage(
                        "The script changed elsewhere; reopen it before editing",
                    ));
                }
                let updated = match p.edit {
                    ActionEdit::Delete { index } => current.delete_action(index),
                    ActionEdit::Wait { index, wait_ms } => current.set_wait_before(index, wait_ms),
                    ActionEdit::Move { from, to } => current.move_action(from, to),
                    ActionEdit::Gesture {
                        index,
                        x,
                        y,
                        end_x,
                        end_y,
                        duration_ms,
                    } => current.edit_gesture(index, x, y, end_x, end_y, duration_ms),
                    ActionEdit::Call { script } => current.append_call(script),
                }?;
                store.save_actions(&updated)?;
                action_rows(p.id, &updated)
            }
            _ => Err(MikoError::not_found(method)),
        })
        .await
    }

    pub(super) async fn record_control(
        &self,
        ctx: &CallCtx,
        params: RecordControl,
    ) -> MikoResult<Value> {
        let vm = self.by_boot(params.boot_id).await?;
        let mut slot = vm.session.lock().await;
        let session = slot
            .as_mut()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
        let recording = session
            .recording
            .as_mut()
            .filter(|r| Some(r.owner) == ctx.connection)
            .ok_or_else(|| MikoError::not_found("no active recording for this player"))?;
        if matches!(params.command, RecordCommand::Cancel) {
            let owner = recording.owner;
            let app_window = recording.app_window.is_some();
            session.recording = None;
            drop(slot);
            if app_window {
                let sync = self.sync.lock().await;
                if let Some(session) = vm.session.lock().await.as_mut() {
                    session.instance.release_app_window_touches(owner).await;
                }
                if let Some(active) = sync
                    .as_ref()
                    .filter(|active| active.leader == params.boot_id)
                {
                    self.release_followers(&active.followers).await;
                }
            } else {
                let _ = self
                    .submit(
                        params.boot_id,
                        InputOwner::Client(owner),
                        InputEvent::Release,
                    )
                    .await;
            }
            return Ok(json!({"state": "stopped"}));
        }

        let pause = matches!(params.command, RecordCommand::Pause);
        let now = RecordingClock::now();
        if pause {
            if recording.app_window.is_some() {
                recording.recorder.release_inputs(now)?;
                recording.app_points.clear();
            }
            recording.recorder.pause(now);
        } else {
            recording.recorder.resume(now);
        }
        Ok(json!({"state": if pause { "paused" } else { "recording" }}))
    }

    pub(super) async fn play_control(
        &self,
        ctx: &CallCtx,
        params: PlayControl,
    ) -> MikoResult<Value> {
        let vm = self.by_boot(params.boot_id).await?;
        let slot = vm.session.lock().await;
        let run = slot
            .as_ref()
            .and_then(|s| s.playback.as_ref())
            .filter(|run| run.id == params.play_id && Some(run.owner) == ctx.connection)
            .ok_or_else(|| MikoError::not_found("no active playback for this player"))?;
        let state = match params.command {
            PlayCommand::Pause => PlaybackState::Paused,
            PlayCommand::Resume => PlaybackState::Playing,
            PlayCommand::Stop => PlaybackState::Stopped,
        };
        run.state.send_if_modified(|current| {
            if *current == PlaybackState::Stopped || *current == state {
                return false;
            }
            *current = state;
            true
        });
        Ok(json!({}))
    }

    pub(super) async fn play_script(&self, ctx: &CallCtx, params: Play) -> MikoResult<Value> {
        let owner = ctx
            .connection
            .ok_or_else(|| MikoError::usage("playback needs a connection"))?;
        let id = params.id;
        let (script, positions) = self
            .with_script_store(ctx, move |store| store.resolve_with_positions(&id))
            .await?;
        let options = params.options.unwrap_or(script.playback);
        options.validate()?;
        let vm = self.by_boot(params.boot_id).await?;
        if params
            .app_window
            .is_some_and(|target| target.boot_id != params.boot_id)
        {
            return Err(MikoError::usage("app window belongs to a different boot"));
        }
        let input_owner = InputOwner::Flow(params.play_id);
        let (sender, requests) = watch::channel(PlaybackState::Playing);
        {
            let sync = self.sync.lock().await;
            if sync
                .as_ref()
                .is_some_and(|s| s.followers.contains(&params.boot_id))
            {
                return Err(MikoError::busy(
                    "a synchronization follower cannot start playback",
                ));
            }
            let mut slot = vm.session.lock().await;
            let session = slot
                .as_mut()
                .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
            ctx.cancel.check()?;
            if !ctx.daemon.connection_alive(owner) {
                return Err(cancelled());
            }
            if session.recording.is_some()
                || session.playback.is_some()
                || session
                    .owner
                    .is_some_and(|current| current != InputOwner::Client(owner))
            {
                return Err(MikoError::busy(
                    "an operation recording, playback or other input is active",
                ));
            }
            session.owner = Some(input_owner);
            session.playback = Some(PlaybackControl {
                id: params.play_id,
                owner,
                state: sender,
            });
        }

        let mut playback = Playback {
            ctx,
            owner,
            params: &params,
            script: &script,
            options,
            device: FlowDevice::new(
                self,
                params.boot_id,
                params.play_id,
                ctx.daemon.paths().data.clone(),
            ),
            requests,
            paused_at: None,
            duration_until: (options.mode == PlaybackMode::Duration)
                .then(|| Instant::now() + Duration::from_millis(options.duration_ms)),
            loop_number: 1,
            action: None,
        };
        playback.device.set_app_window(params.app_window, owner);
        let result = async {
            self.submit(params.boot_id, input_owner, InputEvent::Release)
                .await?;
            playback.run(&positions).await
        }
        .await;
        let release = playback.device.release().await;
        if let Some(session) = vm.session.lock().await.as_mut() {
            session.playback = None;
        }
        result.and(release)?;
        Ok(json!({}))
    }
}

fn revision(document: &ActionDocument) -> MikoResult<String> {
    let bytes = serde_json::to_vec(document).map_err(|e| MikoError::unexpected(e.to_string()))?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

fn action_rows(id: Uuid, document: &ActionDocument) -> MikoResult<Value> {
    let mut rows = Vec::with_capacity(document.actions.len());
    let mut prior_end = 0;
    let mut group_start = None;
    let mut group_end = 0;
    for (index, action) in document.actions.iter().enumerate() {
        let Some((start, end)) = action.time_bounds() else {
            continue;
        };
        if group_start != Some(start) {
            prior_end = prior_end.max(group_end);
            group_start = Some(start);
            group_end = end;
        } else {
            group_end = group_end.max(end);
        }
        let (kind, detail, point, endpoint) = match action {
            Action::Gesture { samples, .. } => {
                let point = |sample: &miko_automation::ActionSample<
                    miko_automation::ContactSample,
                >| {
                    json!({"x": sample.value.x, "y": sample.value.y})
                };
                let moved = samples.first().is_some_and(|first| {
                    samples.iter().any(|sample| {
                        sample.value.x != first.value.x || sample.value.y != first.value.y
                    })
                });
                (
                    "gesture",
                    if moved { "swipe" } else { "tap" }.into(),
                    samples.first().map(point),
                    samples.last().map(point),
                )
            }
            Action::Key { key, .. } => ("key", key.clone(), None, None),
            Action::ToolKey { key, .. } => ("tool_key", key.clone(), None, None),
            Action::Text { .. } => ("text", String::new(), None, None),
            Action::Paste { .. } => ("paste", String::new(), None, None),
            Action::ScriptCall { script, .. } => ("script_call", script.to_string(), None, None),
        };
        rows.push(json!({"index": index, "kind": kind, "detail": detail, "start_ms": start,
            "end_ms": end, "wait_ms": start.checked_sub(prior_end), "point": point, "endpoint": endpoint}));
    }
    Ok(json!({"id": id, "revision": revision(document)?, "name": document.name(), "actions": rows}))
}

struct Playback<'a> {
    ctx: &'a CallCtx,
    owner: u64,
    params: &'a Play,
    script: &'a Script,
    options: PlaybackOptions,
    device: FlowDevice<'a>,
    requests: watch::Receiver<PlaybackState>,
    paused_at: Option<Instant>,
    duration_until: Option<Instant>,
    loop_number: u64,
    action: Option<usize>,
}

impl Playback<'_> {
    async fn run(&mut self, positions: &[usize]) -> MikoResult<()> {
        loop {
            self.action = None;
            self.publish("playing");
            let mut previous = 0;
            for (index, timed) in self.script.events.iter().enumerate() {
                let delay = Duration::from_secs_f64(
                    (timed.t - previous) as f64 / (1000.0 * self.options.speed),
                );
                if !self.wait(delay).await? {
                    return Ok(());
                }
                previous = timed.t;
                let action = positions.get(index).copied();
                if self.action != action {
                    self.action = action;
                    self.publish("playing");
                }
                self.device.script_event(timed.event.clone()).await?;
            }
            if self.options.mode == PlaybackMode::Count
                && self.loop_number >= u64::from(self.options.count)
            {
                return Ok(());
            }
            if !self
                .wait(Duration::from_millis(self.options.interval_ms))
                .await?
            {
                return Ok(());
            }
            self.loop_number += 1;
            // A zero-duration script with a zero interval still yields to other jobs.
            tokio::task::yield_now().await;
        }
    }

    /// Wait on the active clock. Pausing releases held input and preserves the
    /// rest of the event delay or loop interval.
    async fn wait(&mut self, delay: Duration) -> MikoResult<bool> {
        let mut until = Instant::now() + delay;
        loop {
            self.ctx.cancel.check()?;
            if !self.ctx.daemon.connection_alive(self.owner) {
                return Err(cancelled());
            }
            let state = *self.requests.borrow_and_update();
            match state {
                PlaybackState::Stopped => return Err(cancelled()),
                PlaybackState::Paused => {
                    if self.paused_at.is_none() {
                        self.paused_at = Some(Instant::now());
                        self.device.release().await?;
                        self.publish("paused");
                    }
                }
                PlaybackState::Playing => {
                    if let Some(paused) = self.paused_at.take() {
                        let offset = paused.elapsed();
                        until += offset;
                        if let Some(deadline) = &mut self.duration_until {
                            *deadline += offset;
                        }
                        self.publish("playing");
                    }
                    let now = Instant::now();
                    if self.duration_until.is_some_and(|end| now >= end) {
                        return Ok(false);
                    }
                    if now >= until {
                        return Ok(true);
                    }
                }
            }
            let mut tick = Instant::now() + Duration::from_millis(25);
            if state == PlaybackState::Playing {
                tick = tick.min(until);
                if let Some(deadline) = self.duration_until {
                    tick = tick.min(deadline);
                }
            }
            tokio::select! {
                () = tokio::time::sleep_until(tick) => {}
                changed = self.requests.changed() => {
                    if changed.is_err() { return Err(cancelled()); }
                }
            }
        }
    }

    fn publish(&self, state: &str) {
        let mut data = json!({"op":"play", "state":state, "boot_id":self.params.boot_id,
            "play_id":self.params.play_id, "id":self.script.id, "name":self.script.name,
            "loop":self.loop_number, "action_index":self.action, "count":0});
        match self.options.mode {
            PlaybackMode::Count => data["count"] = json!(self.options.count),
            PlaybackMode::Duration => data["duration_ms"] = json!(self.options.duration_ms),
            PlaybackMode::Infinite => {}
        }
        self.ctx.daemon.emit("device.script", data);
    }
}
