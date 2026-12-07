//! Offline still-image upscaling. Backends consume packed RGB tiles, independent
//! of container decoding, alpha, output encoding and gallery integration.

mod fallin;

use std::io::Cursor;
use std::sync::atomic::{AtomicBool, Ordering};

use image::imageops::{resize, FilterType};
use image::GrayImage;

use super::{
    codec::{self, Decoded, Target},
    format::{detect, ImageFormat},
    inspect::{inspect, Presence},
    metadata::{self, Canonical},
};

const MAX_OUTPUT_PIXELS: u64 = 16 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    Unsupported,
    Animated,
    Hdr,
    TooLarge,
    Read,
    Engine,
    Encode,
    Cancelled,
}

impl Failure {
    pub fn code(self) -> &'static str {
        match self {
            Self::Unsupported => "unsupported",
            Self::Animated => "animated",
            Self::Hdr => "hdr",
            Self::TooLarge => "too_large",
            Self::Read => "read",
            Self::Engine => "engine",
            Self::Encode => "encode",
            Self::Cancelled => "cancelled",
        }
    }
}

type Result<T> = std::result::Result<T, Failure>;

#[derive(Clone, Copy)]
struct Geometry {
    scale: u32,
    tile: u32,
    overlap: u32,
    workspace_bytes: u64,
}

trait Backend: Sync {
    fn geometry(&self) -> Geometry;
    fn upscale_rgb(&self, width: u32, height: u32, rgb: &[u8]) -> Result<Vec<u8>>;
}

fn backend() -> &'static dyn Backend {
    &fallin::FallinSoft
}

pub struct Plan {
    pub platform_decode: bool,
    pub working_bytes: u64,
    width: u32,
    height: u32,
}

pub fn plan(source: &[u8]) -> Result<Plan> {
    plan_with(source, backend().geometry())
}

fn plan_with(source: &[u8], geometry: Geometry) -> Result<Plan> {
    let format = detect(source);
    match format {
        ImageFormat::Gif => return Err(Failure::Animated),
        ImageFormat::Webp => {
            let features = webp::BitstreamFeatures::new(source).ok_or(Failure::Read)?;
            if features.has_animation() {
                return Err(Failure::Animated);
            }
        }
        ImageFormat::Png => {
            let decoder = image::codecs::png::PngDecoder::new(Cursor::new(source))
                .map_err(|_| Failure::Read)?;
            if decoder.is_apng().map_err(|_| Failure::Read)? {
                return Err(Failure::Animated);
            }
        }
        ImageFormat::Heic | ImageFormat::Avif => {
            let box_size = u32::from_be_bytes(source[..4].try_into().unwrap()) as usize;
            let brands = &source[8..box_size.clamp(12, source.len())];
            let is_sequence = |brand: &[u8]| matches!(brand, b"avis" | b"msf1" | b"hevc" | b"hevx");
            if is_sequence(&brands[..4])
                || brands[8.min(brands.len())..]
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .any(|brand| is_sequence(brand))
            {
                return Err(Failure::Animated);
            }
        }
        ImageFormat::Jpeg => {}
        _ => return Err(Failure::Unsupported),
    }
    let facts = inspect(source);
    if facts.transfer.is_direct_hdr() || facts.gain_map == Presence::Present || facts.bit_depth > 8
    {
        return Err(Failure::Hdr);
    }
    let (width, height) = if (5..=8).contains(&facts.orientation) {
        (facts.height, facts.width)
    } else {
        (facts.width, facts.height)
    };
    if width == 0 || height == 0 {
        return Err(Failure::Read);
    }
    let inputs = u64::from(width) * u64::from(height);
    let outputs = inputs
        .checked_mul(u64::from(geometry.scale).pow(2))
        .filter(|&pixels| pixels <= MAX_OUTPUT_PIXELS)
        .ok_or(Failure::TooLarge)?;
    let icc = metadata::extract(source).icc;
    let platform_decode = format == ImageFormat::Heic
        || icc
            .as_ref()
            .is_some_and(|profile| profile.get(16..20) != Some(b"RGB "));
    // Input/decoder buffers, RGBA output, alpha, PNG encoding and bridge copies.
    let working_bytes = geometry.workspace_bytes + inputs * 16 + outputs * 13;
    Ok(Plan {
        platform_decode,
        working_bytes,
        width,
        height,
    })
}

/// Normalized is the platform's upright sRGB PNG when the plan requires it.
pub fn run(source: &[u8], normalized: Option<&[u8]>, cancelled: &AtomicBool) -> Result<Vec<u8>> {
    run_with(source, normalized, cancelled, backend())
}

fn run_with(
    source: &[u8],
    normalized: Option<&[u8]>,
    cancelled: &AtomicBool,
    backend: &dyn Backend,
) -> Result<Vec<u8>> {
    check_cancelled(cancelled)?;
    let geometry = backend.geometry();
    let plan = plan_with(source, geometry)?;
    let bytes = if plan.platform_decode {
        let png = normalized.ok_or(Failure::Unsupported)?;
        if detect(png) != ImageFormat::Png
            || codec::header_dimensions(png) != Some((plan.width, plan.height))
        {
            return Err(Failure::Read);
        }
        png
    } else {
        source
    };
    let decoded = codec::decode(bytes, None).map_err(|_| Failure::Read)?;
    if (decoded.width, decoded.height) != (plan.width, plan.height) {
        return Err(Failure::Read);
    }
    let out = process(decoded, backend, geometry, cancelled)?;
    check_cancelled(cancelled)?;
    let png = codec::encode(&out, Target::Png).map_err(|_| Failure::Encode)?;
    check_cancelled(cancelled)?;
    let Some(icc) = metadata::extract(bytes).icc else {
        return Ok(png);
    };
    let carried = metadata::inject_reporting(
        &png,
        &Canonical {
            icc: Some(icc),
            ..Canonical::default()
        },
    );
    if !carried.dropped.is_empty() {
        return Err(Failure::Encode);
    }
    Ok(carried.bytes)
}

fn check_cancelled(cancelled: &AtomicBool) -> Result<()> {
    if cancelled.load(Ordering::Relaxed) {
        Err(Failure::Cancelled)
    } else {
        Ok(())
    }
}

fn process(
    source: Decoded,
    backend: &dyn Backend,
    geometry: Geometry,
    cancelled: &AtomicBool,
) -> Result<Decoded> {
    let Geometry {
        scale,
        tile,
        overlap,
        ..
    } = geometry;
    let (width, height) = (source.width * scale, source.height * scale);
    let mut rgba = vec![255; (width as usize) * (height as usize) * 4];
    if source
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .any(|pixel| pixel[3] != 255)
    {
        let alpha = GrayImage::from_vec(
            source.width,
            source.height,
            source
                .rgba
                .as_chunks::<4>()
                .0
                .iter()
                .map(|pixel| pixel[3])
                .collect(),
        )
        .ok_or(Failure::Read)?;
        let alpha = resize(&alpha, width, height, FilterType::Triangle);
        for (pixel, alpha) in rgba.as_chunks_mut::<4>().0.iter_mut().zip(alpha.into_raw()) {
            pixel[3] = alpha;
        }
    }

    for y in (0..source.height).step_by(tile as usize) {
        for x in (0..source.width).step_by(tile as usize) {
            check_cancelled(cancelled)?;
            let right = (x + tile).min(source.width);
            let bottom = (y + tile).min(source.height);
            let left_with_halo = x.saturating_sub(overlap);
            let top_with_halo = y.saturating_sub(overlap);
            let patch_width = (right + overlap).min(source.width) - left_with_halo;
            let patch_height = (bottom + overlap).min(source.height) - top_with_halo;
            let mut rgb = Vec::with_capacity((patch_width * patch_height * 3) as usize);
            for row in top_with_halo..top_with_halo + patch_height {
                let first = ((row * source.width + left_with_halo) * 4) as usize;
                for pixel in source.rgba[first..first + (patch_width * 4) as usize]
                    .as_chunks::<4>()
                    .0
                {
                    rgb.extend_from_slice(&pixel[..3]);
                }
            }
            let enlarged = backend.upscale_rgb(patch_width, patch_height, &rgb)?;
            let stride = (patch_width * scale * 3) as usize;
            if enlarged.len() != stride * (patch_height * scale) as usize {
                return Err(Failure::Engine);
            }
            for row in y * scale..bottom * scale {
                let from = (row - top_with_halo * scale) as usize * stride
                    + ((x - left_with_halo) * scale * 3) as usize;
                let to = ((row * width + x * scale) * 4) as usize;
                let count = ((right - x) * scale) as usize;
                for (src, dst) in enlarged[from..from + count * 3]
                    .as_chunks::<3>()
                    .0
                    .iter()
                    .zip(rgba[to..to + count * 4].as_chunks_mut::<4>().0.iter_mut())
                {
                    dst[..3].copy_from_slice(src);
                }
            }
        }
    }
    Ok(Decoded {
        width,
        height,
        rgba,
    })
}

#[cfg(test)]
mod tests;
