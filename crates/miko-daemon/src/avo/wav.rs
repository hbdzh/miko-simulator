//! WAV and raw PCM clips for Android microphone injection.
//!
//! WAV samples are decoded to unsigned 8-bit or signed 16-bit PCM; wider
//! integer and floating-point formats are converted to signed 16-bit.
//! Input is mono or stereo at 8–48 kHz; Miko does not resample.
//!
//! The parser follows the RIFF/WAVE layout (chunks of a four-byte id, a
//! little-endian `u32` size and the data padded to an even length; `fmt `
//! holds `WAVEFORMATEX`, `WAVE_FORMAT_EXTENSIBLE` carries the real format
//! code in the first two bytes of its sub-format GUID).

use std::time::Duration;

use miko_core::{MikoError, MikoResult};

/// Lowest sample rate accepted, in Hz.
pub const MIN_RATE: u32 = 8_000;
/// Highest sample rate accepted, in Hz.
pub const MAX_RATE: u32 = 48_000;
/// Largest clip read into memory (about 23 minutes of 48 kHz 16-bit stereo).
pub const MAX_BYTES: u64 = 256 * 1024 * 1024;

const PCM: u16 = 1;
const FLOAT: u16 = 3;
const EXTENSIBLE: u16 = 0xFFFE;

/// The sample formats `injectAudio` accepts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SampleFormat {
    /// Unsigned 8-bit.
    U8,
    /// Signed 16-bit, little-endian.
    S16,
}

impl SampleFormat {
    pub fn bytes(self) -> usize {
        match self {
            Self::U8 => 1,
            Self::S16 => 2,
        }
    }
}

/// Audio ready to inject: interleaved samples in a format the emulator takes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Clip {
    /// Samples per second, per channel.
    pub rate: u32,
    /// 1 (mono) or 2 (stereo).
    pub channels: u16,
    pub format: SampleFormat,
    /// Whole frames only.
    pub data: Vec<u8>,
    /// The file's own format when it was converted to 16-bit, e.g. `"pcm24"`.
    pub converted_from: Option<&'static str>,
}

impl Clip {
    /// Bytes per frame (one sample for every channel).
    pub fn frame_bytes(&self) -> usize {
        self.format.bytes() * usize::from(self.channels)
    }

    pub fn frames(&self) -> u64 {
        (self.data.len() / self.frame_bytes().max(1)) as u64
    }

    pub fn duration(&self) -> Duration {
        frames_duration(self.frames(), self.rate)
    }
}

/// How long `frames` frames last at `rate` Hz.
pub fn frames_duration(frames: u64, rate: u32) -> Duration {
    if rate == 0 {
        return Duration::ZERO;
    }
    let rate = u64::from(rate);
    Duration::from_secs(frames / rate)
        + Duration::from_nanos((frames % rate) * 1_000_000_000 / rate)
}

fn check_layout(rate: u32, channels: u16) -> MikoResult<()> {
    if !(MIN_RATE..=MAX_RATE).contains(&rate) {
        return Err(MikoError::usage(format!(
            "the sample rate is {rate} Hz; the emulator's microphone takes {MIN_RATE}–{MAX_RATE} Hz (convert it first, e.g. `afconvert -d LEI16@44100 in.wav out.wav`)"
        )));
    }
    if !(1..=2).contains(&channels) {
        return Err(MikoError::usage(format!(
            "the audio has {channels} channels; the emulator's microphone takes mono or stereo"
        )));
    }
    Ok(())
}

/// True when `bytes` start like a RIFF/WAVE file.
pub fn is_wav(bytes: &[u8]) -> bool {
    bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WAVE"
}

fn u16_at(b: &[u8], at: usize) -> Option<u16> {
    let s = b.get(at..at + 2)?;
    Some(u16::from_le_bytes([s[0], s[1]]))
}

fn u32_at(b: &[u8], at: usize) -> Option<u32> {
    let s = b.get(at..at + 4)?;
    Some(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

#[derive(Debug, Clone, Copy)]
struct Fmt {
    code: u16,
    channels: u16,
    rate: u32,
    block_align: u16,
    bits: u16,
}

fn parse_fmt(c: &[u8]) -> MikoResult<Fmt> {
    let bad = || MikoError::usage("the WAV file's fmt chunk is too short");
    let mut code = u16_at(c, 0).ok_or_else(bad)?;
    let channels = u16_at(c, 2).ok_or_else(bad)?;
    let rate = u32_at(c, 4).ok_or_else(bad)?;
    let block_align = u16_at(c, 12).ok_or_else(bad)?;
    let bits = u16_at(c, 14).ok_or_else(bad)?;
    if code == EXTENSIBLE {
        // cbSize, valid bits, channel mask, then the sub-format GUID whose
        // first two bytes are the format code.
        code = u16_at(c, 24)
            .ok_or_else(|| MikoError::usage("the WAV file's extensible fmt chunk is too short"))?;
    }
    Ok(Fmt {
        code,
        channels,
        rate,
        block_align,
        bits,
    })
}

/// Parses a RIFF/WAVE file.
pub fn parse_wav(bytes: &[u8]) -> MikoResult<Clip> {
    if !is_wav(bytes) {
        return Err(MikoError::usage("not a WAV file (no RIFF/WAVE header)"));
    }
    let mut fmt: Option<Fmt> = None;
    let mut at = 12usize;
    while at + 8 <= bytes.len() {
        let id = &bytes[at..at + 4];
        let size = u32_at(bytes, at + 4).unwrap_or(0) as usize;
        let body = at + 8;
        // Streams written without knowing their length leave the size at
        // 0 or 0xFFFFFFFF; the data runs to the end of the file.
        let end = body.saturating_add(size).min(bytes.len());
        match id {
            b"fmt " => fmt = Some(parse_fmt(&bytes[body..end])?),
            b"data" => {
                let f = fmt.ok_or_else(|| {
                    MikoError::usage("the WAV file has no fmt chunk before its data")
                })?;
                let end = if size == 0 { bytes.len() } else { end };
                return convert(f, &bytes[body..end]);
            }
            _ => {}
        }
        at = end.saturating_add(size & 1);
        if end >= bytes.len() {
            break;
        }
    }
    Err(MikoError::usage("the WAV file has no data chunk"))
}

fn unsupported(f: Fmt) -> MikoError {
    let what = match f.code {
        PCM => format!("{}-bit PCM", f.bits),
        FLOAT => format!("{}-bit float", f.bits),
        2 => "ADPCM".into(),
        6 => "A-law".into(),
        7 => "µ-law".into(),
        0x55 => "MP3".into(),
        c => format!("format 0x{c:04x}"),
    };
    MikoError::usage(format!(
        "the WAV file is {what}; Miko injects 8-, 16-, 24- or 32-bit PCM and 32- or 64-bit float WAVs (convert it first, e.g. `afconvert -f WAVE -d LEI16 in out.wav`)"
    ))
    .with_data(serde_json::json!({ "format_code": f.code, "bits": f.bits }))
}

fn convert(f: Fmt, data: &[u8]) -> MikoResult<Clip> {
    check_layout(f.rate, f.channels)?;
    let bytes_per_sample = usize::from(f.bits.div_ceil(8));
    let (format, converted_from, out) = match (f.code, f.bits) {
        (PCM, 8) => (SampleFormat::U8, None, data.to_vec()),
        (PCM, 16) => (SampleFormat::S16, None, data.to_vec()),
        (PCM, 24 | 32) => (
            SampleFormat::S16,
            Some(if f.bits == 24 { "pcm24" } else { "pcm32" }),
            // Little-endian: the top two bytes of each sample are its high 16 bits.
            data.chunks_exact(bytes_per_sample)
                .flat_map(|s| [s[bytes_per_sample - 2], s[bytes_per_sample - 1]])
                .collect(),
        ),
        (FLOAT, 32) => (
            SampleFormat::S16,
            Some("float32"),
            data.as_chunks::<4>()
                .0
                .iter()
                .flat_map(|s| float_to_s16(f64::from(f32::from_le_bytes(*s))))
                .collect(),
        ),
        (FLOAT, 64) => (
            SampleFormat::S16,
            Some("float64"),
            data.as_chunks::<8>()
                .0
                .iter()
                .flat_map(|s| float_to_s16(f64::from_le_bytes(*s)))
                .collect(),
        ),
        _ => return Err(unsupported(f)),
    };
    if usize::from(f.block_align) != bytes_per_sample * usize::from(f.channels) {
        return Err(MikoError::usage(format!(
            "the WAV file's block align ({}) doesn't match {} channel(s) of {}-bit samples",
            f.block_align, f.channels, f.bits
        )));
    }
    finish(f.rate, f.channels, format, out, converted_from)
}

fn float_to_s16(v: f64) -> [u8; 2] {
    let v = if v.is_nan() { 0.0 } else { v.clamp(-1.0, 1.0) };
    ((v * 32767.0).round() as i16).to_le_bytes()
}

fn finish(
    rate: u32,
    channels: u16,
    format: SampleFormat,
    mut data: Vec<u8>,
    converted_from: Option<&'static str>,
) -> MikoResult<Clip> {
    let frame = format.bytes() * usize::from(channels);
    data.truncate(data.len() - data.len() % frame);
    if data.is_empty() {
        return Err(MikoError::usage("the audio file holds no samples"));
    }
    Ok(Clip {
        rate,
        channels,
        format,
        data,
        converted_from,
    })
}

/// Headerless signed 16-bit little-endian PCM at `rate` Hz.
pub fn raw_s16(data: Vec<u8>, rate: u32, channels: u16) -> MikoResult<Clip> {
    check_layout(rate, channels)?;
    finish(rate, channels, SampleFormat::S16, data, None)
}

/// Reads a clip: a WAV file, or raw 16-bit PCM when `raw` gives its
/// `(sample_rate, channels)`.
pub fn load(path: &std::path::Path, raw: Option<(u32, u16)>) -> MikoResult<Clip> {
    let cannot =
        |e: std::io::Error| MikoError::usage(format!("cannot read {}: {e}", path.display()));
    let len = std::fs::metadata(path).map_err(cannot)?.len();
    if len > MAX_BYTES {
        return Err(MikoError::usage(format!(
            "{} is {} MB; Miko injects files up to {} MB",
            path.display(),
            len / (1024 * 1024),
            MAX_BYTES / (1024 * 1024)
        )));
    }
    let bytes = std::fs::read(path).map_err(cannot)?;
    match raw {
        None if is_wav(&bytes) => parse_wav(&bytes),
        None => Err(MikoError::usage(format!(
            "{} isn't a WAV file; for headerless 16-bit PCM pass its sample rate (and channels)",
            path.display()
        ))),
        Some(_) if is_wav(&bytes) => Err(MikoError::usage(format!(
            "{} is a WAV file; its header gives the format, so don't pass a sample rate or channels",
            path.display()
        ))),
        Some((rate, channels)) => raw_s16(bytes, rate, channels),
    }
}
