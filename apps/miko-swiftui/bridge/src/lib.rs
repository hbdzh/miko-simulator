//! Synchronous, allocation-free player input math. The only exported symbols
//! are the miko-prefixed C entry points in include/miko_input.h.
#![allow(unsafe_code)] // C exports and a call-scoped, immutable Swift buffer.
#![deny(unsafe_op_in_unsafe_fn)]

#[repr(C)]
#[derive(Clone, Copy)]
pub struct XY {
    x: f64,
    y: f64,
}

#[repr(C)]
pub struct TimedPoint {
    position: XY,
    time_ms: f64,
}

#[repr(C)]
pub struct Sample {
    position: XY,
    finished: bool,
}

#[repr(C)]
pub struct ContactStep {
    down: bool,
    release: bool,
}

impl XY {
    fn clipped(self) -> Self {
        Self {
            x: self.x.clamp(0., 1.),
            y: self.y.clamp(0., 1.),
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_pad_axis(value: f64, threshold: f64, gain: f64, inverted: bool) -> f64 {
    let range = 1. - threshold;
    let amplitude = ((value.abs() - threshold) / range * gain).clamp(0., 1.);
    amplitude.copysign(if inverted { -value } else { value })
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_pad_report_axis(value: f64, trigger: bool) -> i32 {
    (value * if trigger { 1023. } else { 32767. }).round() as i32
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_pad_hat(value: f64) -> i32 {
    i32::from(value > 0.5) - i32::from(value < -0.5)
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_stick_target(origin: XY, direction: XY, radius: f64, aspect: f64) -> XY {
    if aspect <= 0. || !aspect.is_finite() || !direction.x.is_finite() || !direction.y.is_finite() {
        return origin;
    }
    let scale = radius / direction.x.hypot(direction.y).max(1.);
    XY {
        x: origin.x + direction.x * scale / aspect.max(1.),
        y: origin.y + direction.y * scale * aspect.min(1.),
    }
    .clipped()
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_aim_move(
    origin: XY,
    current: XY,
    delta: XY,
    size: XY,
    sensitivity: f64,
    radius: f64,
) -> XY {
    if size.x <= 0. || size.y <= 0. {
        return current;
    }
    let dx = (current.x - origin.x) * size.x + sensitivity * delta.x;
    let dy = (current.y - origin.y) * size.y + sensitivity * delta.y;
    let distance = dx.hypot(dy);
    if distance == 0. {
        return origin;
    }
    let scale = (radius * size.x.min(size.y) / distance).min(1.);
    XY {
        x: origin.x + dx * scale / size.x,
        y: origin.y + dy * scale / size.y,
    }
    .clipped()
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_aim_limit(origin: XY, current: XY, size: XY, radius: f64) -> bool {
    size.x > 0.
        && size.y > 0.
        && ((current.x - origin.x) * size.x).hypot((current.y - origin.y) * size.y)
            >= 0.98 * radius * size.x.min(size.y)
}

/// # Safety
/// The Swift caller borrows a nonempty aligned array of initialized TimedPoint
/// values for this call, with no concurrent writes. No pointer is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn miko_path_sample(
    points: *const TimedPoint,
    count: usize,
    elapsed_ms: f64,
) -> Sample {
    // SAFETY: the buffer and its byte extent are guaranteed by the caller.
    let points = unsafe { std::slice::from_raw_parts(points, count) };
    let last = &points[count - 1];
    if elapsed_ms >= last.time_ms {
        return Sample {
            position: last.position,
            finished: true,
        };
    }
    // At a shared timestamp the incoming segment reaches its first endpoint.
    // Immediately afterwards interpolation resumes from the last co-timed point.
    let elapsed = elapsed_ms.max(points[0].time_ms);
    let next = points.partition_point(|p| p.time_ms == points[0].time_ms || p.time_ms < elapsed);
    if next == count {
        return Sample {
            position: last.position,
            finished: false,
        };
    }
    let start = &points[next - 1];
    let end = &points[next];
    let t = (elapsed - start.time_ms) / (end.time_ms - start.time_ms);
    Sample {
        position: XY {
            x: start.position.x * (1. - t) + end.position.x * t,
            y: start.position.y * (1. - t) + end.position.y * t,
        },
        finished: false,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_mapping_press(path: bool, active: bool, held: bool, repeated: bool) -> i32 {
    match (held || repeated, active, path) {
        (true, _, _) | (false, true, true) => 0,
        (false, false, _) => 1,
        (false, true, false) => 2,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn miko_repeat_step(down: bool, stop: bool) -> ContactStep {
    ContactStep {
        down: !stop && !down,
        release: down,
    }
}
