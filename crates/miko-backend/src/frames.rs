//! Read-only consumer of Avo's AVOF scanout ring.
//! Layout and frame publication adapted from Avo FrameBridge.swift (Apache-2.0).

#![allow(unsafe_code)] // POSIX shared memory and volatile reads of the VMM's ring.

use std::ffi::CString;
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};
use std::ptr::NonNull;
use std::sync::atomic::{Ordering, fence};

const HEADER: usize = 16_384;
const BUFFERS: usize = 3;

pub struct FrameRing {
    mapping: Mapping,
    width: usize,
    height: usize,
    stride: usize,
    rgba: bool,
    offset: usize,
    buffer_size: usize,
}

struct Mapping {
    pointer: NonNull<u8>,
    length: usize,
}

// SAFETY: The mapping stays read-only in this process. All reads use raw pointers,
// and its lifetime is owned by Mapping. The VMM creates a new object on layout change.
unsafe impl Send for Mapping {}
// SAFETY: Readers can copy concurrently and never mutate or expose references into it.
unsafe impl Sync for Mapping {}

impl Drop for Mapping {
    fn drop(&mut self) {
        // SAFETY: This is the original successful mapping and its full length.
        unsafe { libc::munmap(self.pointer.as_ptr().cast(), self.length) };
    }
}

impl Mapping {
    fn open(name: &str) -> io::Result<Self> {
        let name = CString::new(name)?;
        // SAFETY: The name is terminated and O_RDONLY does not create the object.
        let fd = unsafe { libc::shm_open(name.as_ptr(), libc::O_RDONLY, 0) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: shm_open returned a new owned descriptor.
        let file = unsafe { File::from_raw_fd(fd) };
        let length = usize::try_from(file.metadata()?.len()).map_err(io::Error::other)?;
        if length < HEADER {
            return Err(invalid_layout());
        }
        // SAFETY: The descriptor is live and length is the size of the object.
        // Avo replaces a layout by unlinking its name, without shrinking the object.
        let addr = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                length,
                libc::PROT_READ,
                libc::MAP_SHARED,
                file.as_raw_fd(),
                0,
            )
        };
        if addr == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        let pointer = NonNull::new(addr.cast()).ok_or_else(invalid_layout)?;
        Ok(Self { pointer, length })
    }

    fn u32(&self, offset: usize) -> u32 {
        debug_assert!(offset.is_multiple_of(4) && offset <= HEADER - 4);
        // SAFETY: All offsets are naturally aligned within the mapped header.
        u32::from_le(unsafe {
            self.pointer
                .as_ptr()
                .add(offset)
                .cast::<u32>()
                .read_volatile()
        })
    }

    fn sequence(&self) -> u64 {
        // SAFETY: Avo publishes the aligned u64 at offset 48 after writing pixels and slot.
        let sequence = unsafe { self.pointer.as_ptr().add(48).cast::<u64>().read_volatile() };
        fence(Ordering::Acquire);
        u64::from_le(sequence)
    }
}

impl FrameRing {
    pub(crate) fn open(name: &str, generation: u32) -> io::Result<Self> {
        let mapping = Mapping::open(name)?;
        let width = mapping.u32(12) as usize;
        let height = mapping.u32(16) as usize;
        let stride = mapping.u32(20) as usize;
        let format = mapping.u32(24);
        let offset = mapping.u32(32) as usize;
        let buffer_size = mapping.u32(36) as usize;
        if mapping.u32(0) != u32::from_le_bytes(*b"AVOF")
            || mapping.u32(4) != 1
            || mapping.u32(8) != generation
            || mapping.u32(28) != BUFFERS as u32
            || !(1..=8192).contains(&width)
            || !(1..=8192).contains(&height)
            || stride < width * 4
            || format > 1
            || offset < HEADER
            || buffer_size < stride * height
            || offset + BUFFERS * buffer_size > mapping.length
        {
            return Err(invalid_layout());
        }
        Ok(Self {
            mapping,
            width,
            height,
            stride,
            rgba: format == 1,
            offset,
            buffer_size,
        })
    }

    pub(crate) fn has_frame(&self) -> bool {
        self.mapping.sequence() != 0
    }

    pub(crate) fn size(&self) -> (u32, u32) {
        (self.width as u32, self.height as u32)
    }

    pub fn png(&self, rotation: u32) -> io::Result<Vec<u8>> {
        let mut pixels = vec![0_u8; self.width * self.height * 4];
        for _ in 0..3 {
            let sequence = self.mapping.sequence();
            let slot = self.mapping.u32(40) as usize;
            if sequence == 0 || slot >= BUFFERS {
                return Err(io::Error::other("no complete Avo frame"));
            }
            let offset = self.offset + slot * self.buffer_size;
            for (row, target) in pixels.chunks_exact_mut(self.width * 4).enumerate() {
                // SAFETY: The layout and slot checks bound each row to its frame
                // buffer. The destination is a separate, uniquely owned allocation.
                unsafe {
                    self.mapping
                        .pointer
                        .as_ptr()
                        .add(offset + row * self.stride)
                        .copy_to_nonoverlapping(target.as_mut_ptr(), target.len());
                }
            }
            fence(Ordering::Acquire);
            // Avo never overwrites the newest two published slots. If the VMM
            // advanced twice during a copy, take a new snapshot of the ring.
            if self.mapping.sequence() <= sequence + 1 {
                return self.encode(&pixels, rotation % 4);
            }
        }
        Err(io::Error::other("Avo frame changed during capture"))
    }

    fn encode(&self, pixels: &[u8], rotation: u32) -> io::Result<Vec<u8>> {
        let (width, height) = if rotation.is_multiple_of(2) {
            (self.width, self.height)
        } else {
            (self.height, self.width)
        };
        let mut rgb = vec![0; width * height * 3];
        for (i, pixel) in pixels.as_chunks::<4>().0.iter().enumerate() {
            let (x, y) = (i % self.width, i / self.width);
            let (x, y) = match rotation {
                1 => (y, self.width - 1 - x),
                2 => (self.width - 1 - x, self.height - 1 - y),
                3 => (self.height - 1 - y, x),
                _ => (x, y),
            };
            let i = 3 * (y * width + x);
            if self.rgba {
                rgb[i..i + 3].copy_from_slice(&pixel[..3]);
            } else {
                rgb[i..i + 3].copy_from_slice(&[pixel[2], pixel[1], pixel[0]]);
            }
        }
        let mut png = Vec::new();
        let mut encoder = png::Encoder::new(&mut png, width as u32, height as u32);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_compression(png::Compression::Fastest);
        let mut writer = encoder.write_header()?;
        writer.write_image_data(&rgb)?;
        writer.finish()?;
        Ok(png)
    }
}

fn invalid_layout() -> io::Error {
    io::Error::other("unsupported Avo frame layout")
}
