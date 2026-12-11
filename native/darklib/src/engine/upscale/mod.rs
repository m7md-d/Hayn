//! Offline still-image upscaling with Fallin Soft ×2. DarkLib reads the
//! image, cuts it into the model's fixed tiles and puts the enlarged tiles
//! back; the model itself runs on the phone's accelerator (Core ML on iOS,
//! LiteRT on Android, Hayn's native side), one tile at a time, so the caller
//! sees progress and can stop between tiles. The conversion and its check
//! against ONNX Runtime are in tool/upscale/convert_fallin.py.

use std::io::Cursor;

use image::imageops::{resize, FilterType};
use image::{GrayImage, ImageEncoder};

use super::{
    codec::{self, Decoded, Target},
    format::{detect, ImageFormat},
    inspect::{inspect, Presence},
    metadata::{self, Canonical},
};

/// Largest source, in pixels (user's decision, 2026-12-09). Hayn dims the
/// tool above it (`upscaleMaxPixels` in image_upscale_task.dart); the memory
/// gate there refuses a phone that cannot hold the job.
const MAX_INPUT_PIXELS: u64 = 25_000_000;

pub const SCALE: u32 = 2;
/// Source pixels each tile owns, per side.
pub const TILE: u32 = 512;
/// Context read around a tile and thrown away after the model.
pub const HALO: u32 = 48;
/// The model's fixed input side (and output side / SCALE).
pub const SIDE: u32 = TILE + 2 * HALO;
/// The model and its working memory on the accelerator.
const ACCELERATOR_BYTES: u64 = 256 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    Unsupported,
    Animated,
    TooLarge,
    Read,
    /// An enlarged tile of the wrong size, or a tile missing at the end.
    Engine,
    Encode,
}

impl Failure {
    pub fn code(self) -> &'static str {
        match self {
            Self::Unsupported => "unsupported",
            Self::Animated => "animated",
            Self::TooLarge => "too_large",
            Self::Read => "read",
            Self::Engine => "engine",
            Self::Encode => "encode",
        }
    }
}

type Result<T> = std::result::Result<T, Failure>;

pub struct Plan {
    pub platform_decode: bool,
    pub working_bytes: u64,
    width: u32,
    height: u32,
}

pub fn plan(source: &[u8]) -> Result<Plan> {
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
    // HDR, a gain map or more than 8 bits are read by the platform as an
    // upright 8-bit SDR rendition (HDR→SDR policy, user's decision
    // 2026-09-28); the output is SDR.
    let sdr_rendition = facts.transfer.is_direct_hdr()
        || facts.gain_map == Presence::Present
        || facts.bit_depth > 8;
    let (width, height) = if (5..=8).contains(&facts.orientation) {
        (facts.height, facts.width)
    } else {
        (facts.width, facts.height)
    };
    if width == 0 || height == 0 {
        return Err(Failure::Read);
    }
    let inputs = u64::from(width) * u64::from(height);
    if inputs > MAX_INPUT_PIXELS {
        return Err(Failure::TooLarge);
    }
    let outputs = inputs * u64::from(SCALE).pow(2);
    let icc = metadata::extract(source).icc;
    let platform_decode = sdr_rendition
        || format == ImageFormat::Heic
        || icc
            .as_ref()
            .is_some_and(|profile| profile.get(16..20) != Some(b"RGB "));
    // Input/decoder buffers, RGBA output, alpha, PNG encoding and bridge
    // copies, and the model on the accelerator.
    let working_bytes = ACCELERATOR_BYTES + inputs * 16 + outputs * 13;
    Ok(Plan {
        platform_decode,
        working_bytes,
        width,
        height,
    })
}

/// One tile: the source pixels it owns and the SIDE × SIDE window read for
/// the model. Windows stay inside the image when it is at least SIDE wide,
/// so every tile has real context; a smaller axis is mirrored to SIDE.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Tile {
    x: u32,
    y: u32,
    right: u32,
    bottom: u32,
    window_x: u32,
    window_y: u32,
}

fn tiles(width: u32, height: u32) -> Vec<Tile> {
    let window = |start: u32, size: u32| start.saturating_sub(HALO).min(size.saturating_sub(SIDE));
    let mut tiles = Vec::new();
    for y in (0..height).step_by(TILE as usize) {
        for x in (0..width).step_by(TILE as usize) {
            tiles.push(Tile {
                x,
                y,
                right: (x + TILE).min(width),
                bottom: (y + TILE).min(height),
                window_x: window(x, width),
                window_y: window(y, height),
            });
        }
    }
    tiles
}

/// Symmetric reflection (edge pixel repeated) of `i` into `0..size`.
fn mirror(i: u32, size: u32) -> u32 {
    let m = i % (2 * size);
    if m < size {
        m
    } else {
        2 * size - 1 - m
    }
}

pub struct Job {
    source: Decoded,
    output: Decoded,
    tiles: Vec<Tile>,
    done: Vec<bool>,
    icc: Option<Vec<u8>>,
}

impl Job {
    /// Normalized is the platform's upright sRGB PNG when the plan requires it.
    pub fn open(source: &[u8], normalized: Option<&[u8]>) -> Result<Self> {
        let plan = plan(source)?;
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
        let output = output_with_alpha(&decoded)?;
        let tiles = tiles(decoded.width, decoded.height);
        Ok(Self {
            done: vec![false; tiles.len()],
            tiles,
            output,
            source: decoded,
            icc: metadata::extract(bytes).icc,
        })
    }

    pub fn tile_count(&self) -> u32 {
        self.tiles.len() as u32
    }

    /// The model's input for tile `index`: SIDE × SIDE RGB, 8 bits, row-major.
    pub fn tile(&self, index: u32) -> Result<Vec<u8>> {
        let tile = *self.tiles.get(index as usize).ok_or(Failure::Engine)?;
        let Decoded {
            width,
            height,
            rgba,
        } = &self.source;
        let mut rgb = Vec::with_capacity((SIDE * SIDE * 3) as usize);
        for row in 0..SIDE {
            let y = mirror(tile.window_y + row, *height);
            for column in 0..SIDE {
                let x = mirror(tile.window_x + column, *width);
                let at = ((y * width + x) * 4) as usize;
                rgb.extend_from_slice(&rgba[at..at + 3]);
            }
        }
        Ok(rgb)
    }

    /// The model's output for tile `index`: (SIDE·SCALE)² RGB, 8 bits.
    pub fn put(&mut self, index: u32, enlarged: &[u8]) -> Result<()> {
        let tile = *self.tiles.get(index as usize).ok_or(Failure::Engine)?;
        let stride = (SIDE * SCALE * 3) as usize;
        if enlarged.len() != stride * (SIDE * SCALE) as usize {
            return Err(Failure::Engine);
        }
        let width = self.output.width;
        let count = ((tile.right - tile.x) * SCALE) as usize;
        for row in tile.y * SCALE..tile.bottom * SCALE {
            let from = (row - tile.window_y * SCALE) as usize * stride
                + ((tile.x - tile.window_x) * SCALE * 3) as usize;
            let to = ((row * width + tile.x * SCALE) * 4) as usize;
            for (src, dst) in enlarged[from..from + count * 3]
                .as_chunks::<3>()
                .0
                .iter()
                .zip(self.output.rgba[to..to + count * 4].as_chunks_mut::<4>().0)
            {
                dst[..3].copy_from_slice(src);
            }
        }
        self.done[index as usize] = true;
        Ok(())
    }

    /// The enlarged PNG, with the source's colour profile.
    pub fn finish(self) -> Result<Vec<u8>> {
        if self.done.contains(&false) {
            return Err(Failure::Engine);
        }
        let png = png(self.output)?;
        let Some(icc) = self.icc else {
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
}

/// The output as PNG: RGB when every pixel is opaque, RGBA otherwise. An
/// alpha channel on an opaque image reads as transparency to every probe
/// after it, and Android's HEIC encoder refuses transparent sources, so an
/// opaque JPEG enlarged to an RGBA PNG could not be saved as HEIF there.
fn png(output: Decoded) -> Result<Vec<u8>> {
    if output
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .any(|pixel| pixel[3] != 255)
    {
        return codec::encode(&output, Target::Png).map_err(|_| Failure::Encode);
    }
    let Decoded {
        width,
        height,
        mut rgba,
    } = output;
    // Compact RGBA to RGB in place: an enlarged 12 MP photo is 48 MP, and a
    // second buffer would be another 146 MB.
    let pixels = rgba.len() / 4;
    for index in 0..pixels {
        rgba.copy_within(index * 4..index * 4 + 3, index * 3);
    }
    rgba.truncate(pixels * 3);
    let mut out = Cursor::new(Vec::new());
    image::codecs::png::PngEncoder::new(&mut out)
        .write_image(&rgba, width, height, image::ExtendedColorType::Rgb8)
        .map_err(|_| Failure::Encode)?;
    Ok(out.into_inner())
}

/// The output canvas: opaque, or the source alpha resized (the model sees
/// only RGB).
fn output_with_alpha(source: &Decoded) -> Result<Decoded> {
    let (width, height) = (source.width * SCALE, source.height * SCALE);
    let mut rgba = vec![255; (width as usize) * (height as usize) * 4];
    let pixels = source.rgba.as_chunks::<4>().0;
    if pixels.iter().any(|pixel| pixel[3] != 255) {
        let alpha = GrayImage::from_vec(
            source.width,
            source.height,
            pixels.iter().map(|pixel| pixel[3]).collect(),
        )
        .ok_or(Failure::Read)?;
        let alpha = resize(&alpha, width, height, FilterType::Triangle);
        for (pixel, alpha) in rgba.as_chunks_mut::<4>().0.iter_mut().zip(alpha.into_raw()) {
            pixel[3] = alpha;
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
