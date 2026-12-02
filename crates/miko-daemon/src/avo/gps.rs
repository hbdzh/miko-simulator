//! Per-boot route playback over the Avo GNSS control socket.

use super::{AvoProvider, Session};
use miko_core::provider::{CallCtx, CommandSpec, DeviceParams, parse_params};
use miko_core::{MikoError, MikoResult};
use roxmltree::Node;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::time::{Instant, MissedTickBehavior};
use uuid::Uuid;

const TICK: Duration = Duration::from_millis(250);
const WALK_SPEED: f64 = 1.4;

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Play {
    device: String,
    /// Path to a local GPX or KML file.
    path: PathBuf,
    /// Multiplier of the recorded pace, or walking pace for untimed files.
    speed: Option<f64>,
    #[serde(default, rename = "loop")]
    repeat: bool,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Pause {
    device: String,
    paused: bool,
}

pub(super) fn commands() -> Vec<CommandSpec> {
    vec![
        CommandSpec::new::<Play>("gps.route", "Play a GPX or KML route through Avo GNSS")
            .long_running(),
        CommandSpec::new::<DeviceParams>("gps.route_status", "Read route playback and progress"),
        CommandSpec::new::<Pause>("gps.route_control", "Pause or resume the current route"),
        CommandSpec::new::<DeviceParams>("gps.route_stop", "Stop a route at its current position"),
    ]
}

#[derive(Clone, Copy)]
struct Point {
    latitude: f64,
    longitude: f64,
    altitude: f64,
    time: Option<f64>,
}

impl Point {
    fn new(
        latitude: &str,
        longitude: &str,
        altitude: Option<&str>,
        time: Option<&str>,
    ) -> Option<Self> {
        let latitude = latitude.trim().parse::<f64>().ok()?;
        let longitude = longitude.trim().parse::<f64>().ok()?;
        if !(-90.0..=90.0).contains(&latitude) || !(-180.0..=180.0).contains(&longitude) {
            return None;
        }
        Some(Self {
            latitude,
            longitude,
            altitude: altitude
                .and_then(|text| text.trim().parse::<f64>().ok())
                .filter(|height| height.is_finite())
                .unwrap_or(0.0),
            time: time
                .and_then(|text| chrono::DateTime::parse_from_rfc3339(text.trim()).ok())
                .map(|time| time.timestamp_millis() as f64 / 1000.0),
        })
    }

    fn distance_and_bearing(self, next: Self) -> (f64, f64) {
        let a = self.latitude.to_radians();
        let b = next.latitude.to_radians();
        let lon = (next.longitude - self.longitude).to_radians();
        let h = ((b - a) / 2.0).sin().powi(2) + a.cos() * b.cos() * (lon / 2.0).sin().powi(2);
        let metres = 12_742_000.0 * h.clamp(0.0, 1.0).sqrt().asin();
        let y = lon.sin() * b.cos();
        let x = a.cos() * b.sin() - a.sin() * b.cos() * lon.cos();
        (metres, y.atan2(x).to_degrees().rem_euclid(360.0))
    }
}

fn child_text<'a, 'input>(node: Node<'a, 'input>, name: &str) -> Option<&'a str> {
    node.children()
        .find(|child| child.has_tag_name(name))?
        .text()
}

fn gpx(root: Node<'_, '_>) -> Vec<Point> {
    for tag in ["trkpt", "rtept", "wpt"] {
        let points: Vec<_> = root
            .descendants()
            .filter(|node| node.has_tag_name(tag))
            .filter_map(|node| {
                Point::new(
                    node.attribute("lat")?,
                    node.attribute("lon")?,
                    child_text(node, "ele"),
                    child_text(node, "time"),
                )
            })
            .collect();
        if !points.is_empty() {
            return points;
        }
    }
    Vec::new()
}

fn kml(root: Node<'_, '_>) -> Vec<Point> {
    let mut track = Vec::new();
    for node in root.descendants().filter(|node| node.has_tag_name("Track")) {
        let times: Vec<_> = node
            .children()
            .filter(|child| child.has_tag_name("when"))
            .map(|child| child.text())
            .collect();
        for (index, coordinates) in node
            .children()
            .filter(|child| child.has_tag_name("coord"))
            .enumerate()
        {
            let mut parts = coordinates.text().unwrap_or_default().split_whitespace();
            if let (Some(lon), Some(lat)) = (parts.next(), parts.next())
                && let Some(point) =
                    Point::new(lat, lon, parts.next(), times.get(index).copied().flatten())
            {
                track.push(point);
            }
        }
    }
    if !track.is_empty() {
        return track;
    }
    for tag in ["LineString", "Point"] {
        let points: Vec<_> = root
            .descendants()
            .filter(|node| node.has_tag_name(tag))
            .filter_map(|node| child_text(node, "coordinates"))
            .flat_map(str::split_whitespace)
            .filter_map(|coordinate| {
                let mut parts = coordinate.split(',');
                let longitude = parts.next()?;
                Point::new(parts.next()?, longitude, parts.next(), None)
            })
            .collect();
        if !points.is_empty() {
            return points;
        }
    }
    Vec::new()
}

#[derive(Clone, Copy)]
struct Fix {
    coordinates: (f64, f64),
    altitude: f64,
    speed: f64,
    bearing: f64,
}

struct Route {
    points: Vec<Point>,
    times: Vec<f64>,
    distances: Vec<f64>,
    duration: f64,
    distance: f64,
}

impl Route {
    fn read(path: &Path) -> MikoResult<Self> {
        let xml = std::fs::read_to_string(path)
            .map_err(|error| MikoError::usage(format!("cannot read the route: {error}")))?;
        let doc = roxmltree::Document::parse(xml.trim_start_matches('\u{feff}'))
            .map_err(|error| MikoError::usage(format!("invalid GPX or KML route: {error}")))?;
        let root = doc.root_element();
        let mut points = match root.tag_name().name() {
            "gpx" => gpx(root),
            "kml" => kml(root),
            _ => return Err(MikoError::usage("the file must be a GPX or KML route")),
        };
        if points.len() < 2 {
            return Err(MikoError::usage("a route needs at least two valid points"));
        }
        let recorded = points
            .windows(2)
            .all(|pair| matches!((pair[0].time, pair[1].time), (Some(a), Some(b)) if a < b));
        if !recorded {
            points.dedup_by(|a, b| a.latitude == b.latitude && a.longitude == b.longitude);
        }
        let start = points[0].time.unwrap_or_default();
        let mut times = vec![0.0];
        let mut distances = vec![0.0];
        let mut distance = 0.0;
        for pair in points.windows(2) {
            distance += pair[0].distance_and_bearing(pair[1]).0;
            distances.push(distance);
            times.push(if recorded {
                pair[1].time.unwrap_or(start) - start
            } else {
                distance / WALK_SPEED
            });
        }
        let duration = times.last().copied().unwrap_or_default();
        if duration <= 0.0 {
            return Err(MikoError::usage(
                "the route has no distance or recorded duration",
            ));
        }
        Ok(Self {
            points,
            times,
            distances,
            duration,
            distance,
        })
    }

    fn sample(&self, elapsed: f64, multiplier: f64) -> (Fix, f64) {
        let segment = self
            .times
            .partition_point(|time| *time <= elapsed)
            .saturating_sub(1)
            .min(self.points.len() - 2);
        let a = self.points[segment];
        let b = self.points[segment + 1];
        let duration = self.times[segment + 1] - self.times[segment];
        let fraction = ((elapsed - self.times[segment]) / duration).clamp(0.0, 1.0);
        let length = self.distances[segment + 1] - self.distances[segment];
        let longitude_delta = (b.longitude - a.longitude + 180.0).rem_euclid(360.0) - 180.0;
        let bearing = a.distance_and_bearing(b).1;
        let progress = if self.distance > 0.0 {
            (self.distances[segment] + length * fraction) / self.distance
        } else {
            elapsed / self.duration
        };
        (
            Fix {
                coordinates: (
                    a.latitude + (b.latitude - a.latitude) * fraction,
                    (a.longitude + longitude_delta * fraction + 180.0).rem_euclid(360.0) - 180.0,
                ),
                altitude: a.altitude + (b.altitude - a.altitude) * fraction,
                speed: if elapsed >= self.duration {
                    0.0
                } else {
                    length / duration * multiplier
                },
                bearing,
            },
            progress.clamp(0.0, 1.0),
        )
    }
}

#[derive(Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum State {
    Playing,
    Paused,
    Finished,
    Stopped,
}

pub(super) struct Playback {
    id: Uuid,
    state: State,
    fix: Fix,
    progress: f64,
    elapsed: f64,
    duration: f64,
    last_tick: Instant,
}

impl Playback {
    pub(super) fn active(&self) -> bool {
        matches!(self.state, State::Playing | State::Paused)
    }

    fn status(&self) -> Value {
        json!({
            "state": self.state, "progress": self.progress,
            "elapsed_s": self.elapsed, "duration_s": self.duration,
        })
    }
}

impl Session {
    async fn route_fix(&mut self, fix: Fix) -> MikoResult<()> {
        let location = super::Location {
            latitude: fix.coordinates.0,
            longitude: fix.coordinates.1,
            altitude: fix.altitude,
            accuracy: 10.0,
            speed: fix.speed,
            bearing: fix.bearing,
        };
        self.instance.set_location(Some(location)).await?;
        self.location = Some(location);
        Ok(())
    }

    async fn route_state(&mut self, state: State) -> MikoResult<Value> {
        let Some(route) = &self.route else {
            return Ok(json!({"state": "idle", "progress": 0}));
        };
        if route.active() && route.state != state {
            if state != State::Playing {
                self.route_fix(Fix {
                    speed: 0.0,
                    ..route.fix
                })
                .await?;
            }
            if let Some(route) = &mut self.route {
                route.state = state;
                route.last_tick = Instant::now();
            }
        }
        Ok(route_status(self))
    }
}

fn route_status(session: &Session) -> Value {
    session
        .route
        .as_ref()
        .map_or_else(|| json!({"state": "idle", "progress": 0}), Playback::status)
}

impl AvoProvider {
    pub(super) async fn gps_route_command(
        &self,
        ctx: &CallCtx,
        method: &str,
        params: Value,
    ) -> MikoResult<Value> {
        if method == "gps.route" {
            return self.play_gps_route(ctx, parse_params(params)?).await;
        }
        let (device, state) = match method {
            "gps.route_control" => {
                let params: Pause = parse_params(params)?;
                (
                    params.device,
                    Some(if params.paused {
                        State::Paused
                    } else {
                        State::Playing
                    }),
                )
            }
            _ => {
                let params: DeviceParams = parse_params(params)?;
                (
                    params.device,
                    (method == "gps.route_stop").then_some(State::Stopped),
                )
            }
        };
        let vm = self.named_running(&device).await?;
        let mut slot = vm.session.lock().await;
        let session = slot
            .as_mut()
            .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
        if let Some(state) = state {
            session.route_state(state).await
        } else {
            Ok(route_status(session))
        }
    }

    async fn play_gps_route(&self, ctx: &CallCtx, params: Play) -> MikoResult<Value> {
        let multiplier = params.speed.unwrap_or(1.0);
        if !(multiplier > 0.0 && multiplier <= 64.0) {
            return Err(MikoError::usage(
                "route speed must be greater than 0 and no greater than 64",
            ));
        }
        let vm = self.named_running(&params.device).await?;
        let route = tokio::task::spawn_blocking(move || Route::read(&params.path))
            .await
            .map_err(|error| MikoError::unexpected(format!("reading the GPS route: {error}")))??;
        ctx.cancel.check()?;
        let id = Uuid::new_v4();
        let (fix, _) = route.sample(0.0, multiplier);
        {
            let mut slot = vm.session.lock().await;
            let session = slot
                .as_mut()
                .ok_or_else(|| MikoError::not_found("the Avo boot has stopped"))?;
            if session.route.as_ref().is_some_and(Playback::active) {
                return Err(MikoError::busy("a GPS route is already playing"));
            }
            session.route_fix(fix).await?;
            session.route = Some(Playback {
                id,
                state: State::Playing,
                fix,
                progress: 0.0,
                elapsed: 0.0,
                duration: route.duration,
                last_tick: Instant::now(),
            });
        }
        ctx.report(Some(0.0), "Playing GPS route");
        let mut clock = tokio::time::interval(TICK);
        clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut pause_reported = false;
        loop {
            clock.tick().await;
            let mut slot = vm.session.lock().await;
            let Some(session) = slot.as_mut() else {
                return Ok(json!({"state": "stopped"}));
            };
            let Some(playback) = session.route.as_mut().filter(|playback| playback.id == id) else {
                return Ok(json!({"state": "stopped"}));
            };
            if let Err(cancelled) = ctx.cancel.check() {
                session.route_state(State::Stopped).await?;
                return Err(cancelled);
            }
            match playback.state {
                State::Paused => {
                    if !pause_reported {
                        ctx.report(Some(playback.progress as f32), "GPS route paused");
                        pause_reported = true;
                    }
                    continue;
                }
                State::Stopped | State::Finished => return Ok(playback.status()),
                State::Playing => {}
            }
            pause_reported = false;
            let now = Instant::now();
            let elapsed = playback.elapsed
                + now
                    .duration_since(playback.last_tick)
                    .min(Duration::from_secs(2))
                    .as_secs_f64()
                    * multiplier;
            let finished = !params.repeat && elapsed >= route.duration;
            let elapsed = if params.repeat {
                elapsed % route.duration
            } else {
                elapsed.min(route.duration)
            };
            let (fix, progress) = route.sample(elapsed, multiplier);
            playback.last_tick = now;
            playback.elapsed = elapsed;
            playback.fix = fix;
            playback.progress = progress;
            if finished {
                playback.state = State::Finished;
            }
            if let Err(error) = session.route_fix(fix).await {
                session.route = None;
                return Err(error);
            }
            drop(slot);
            ctx.report(Some(progress as f32), "Playing GPS route");
        }
    }
}
