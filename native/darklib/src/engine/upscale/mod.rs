//! Offline still-image upscaling with Fallin Soft ×2. DarkLib reads the
//! image, cuts it into the model's fixed tiles and puts the enlarged tiles
//! back; the model itself runs on the phone's accelerator (Core ML on iOS,
//! LiteRT on Android, Hayn's native side), one tile at a time, so the caller
//! sees progress and can stop between tiles. The conversion and its check
//! against ONNX Runtime are in tool/upscale/convert_fallin.py.

pub mod strips;

use std::io::Cursor;
use std::ops::Range;

use image::ImageEncoder;

use super::{
    codec::{self, jpeg_stream::JpegRows, png_rows::PngRows, Decoded, Target},
    format::{detect, ImageFormat},
    inspect::{inspect, Presence},
    metadata::{self, Canonical},
};

/// Largest source, in pixels (user's decision, 2026-12-09). Hayn dims the
/// tool above it (`upscaleMaxPixels` in image_upscale_task.dart), unless the
/// user turned the limit off: those photos go through [`strips`].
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
    /// Above the limit: [`strips::Job`] takes it, not [`Job`].
    pub large: bool,
    pub working_bytes: u64,
    width: u32,
    height: u32,
}

/// `allow_large`: the user turned the limit off.
pub fn plan(source: &[u8], allow_large: bool) -> Result<Plan> {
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
    let large = inputs > MAX_INPUT_PIXELS;
    if large && (!allow_large || inputs > codec::MAX_DECODE_PIXELS) {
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
    let pixels = if !large {
        inputs * 16 + outputs * 13
    } else {
        // The context and the enlarged rows of one row of tiles, and the
        // source with a copy of it where only a whole decode reads it.
        let rows = !platform_decode
            && match format {
                ImageFormat::Jpeg => JpegRows::takes(source),
                // As the strips open it: an interlaced one decodes whole.
                ImageFormat::Png => PngRows::open(Cursor::new(source)).is_ok(),
                _ => false,
            };
        let strip = u64::from(width * 3) * u64::from(SIDE + TILE * SCALE * SCALE);
        strip + if rows { 0 } else { inputs * 8 }
    };
    let working_bytes = ACCELERATOR_BYTES + pixels;
    Ok(Plan {
        platform_decode,
        large,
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
    /// The colour tiles, without the fully transparent ones, then one more
    /// for each tile holding an alpha edge.
    tiles: Vec<Tile>,
    colour_tiles: usize,
    done: Vec<bool>,
    icc: Option<Vec<u8>>,
}

impl Job {
    /// Normalized is the platform's upright sRGB PNG when the plan requires it.
    pub fn open(source: &[u8], normalized: Option<&[u8]>) -> Result<Self> {
        let plan = plan(source, false)?;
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
        let mut decoded = codec::decode(bytes, None).map_err(|_| Failure::Read)?;
        if (decoded.width, decoded.height) != (plan.width, plan.height) {
            return Err(Failure::Read);
        }
        let mut tiles = tiles(decoded.width, decoded.height);
        let mut edges = Vec::new();
        let transparent = decoded.rgba.as_chunks::<4>().0.iter().any(|p| p[3] != 255);
        if transparent {
            // One pixel around each tile counts too, as it does in `put`.
            tiles.retain(|tile| {
                let (low, high) = alpha_range(
                    &decoded,
                    tile.x.saturating_sub(1)..tile.right + 1,
                    tile.y.saturating_sub(1)..tile.bottom + 1,
                );
                if low != high {
                    edges.push(*tile);
                }
                high != 0
            });
            spread_colour(&mut decoded);
        }
        let colour_tiles = tiles.len();
        tiles.extend(edges);
        let output = canvas(&decoded, transparent);
        Ok(Self {
            done: vec![false; tiles.len()],
            tiles,
            colour_tiles,
            output,
            source: decoded,
            icc: metadata::extract(bytes).icc,
        })
    }

    pub fn tile_count(&self) -> u32 {
        self.tiles.len() as u32
    }

    /// The model's input for tile `index`: SIDE × SIDE RGB, 8 bits, row-major.
    /// An alpha tile is the transparency as a grey image.
    pub fn tile(&self, index: u32) -> Result<Vec<u8>> {
        let tile = *self.tiles.get(index as usize).ok_or(Failure::Engine)?;
        let Decoded {
            width,
            height,
            rgba,
        } = &self.source;
        let alpha = index as usize >= self.colour_tiles;
        let mut rgb = Vec::with_capacity((SIDE * SIDE * 3) as usize);
        for row in 0..SIDE {
            let y = mirror(tile.window_y + row, *height);
            for column in 0..SIDE {
                let x = mirror(tile.window_x + column, *width);
                let at = ((y * width + x) * 4) as usize;
                if alpha {
                    rgb.extend_from_slice(&[rgba[at + 3]; 3]);
                } else {
                    rgb.extend_from_slice(&rgba[at..at + 3]);
                }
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
        let alpha = index as usize >= self.colour_tiles;
        let width = self.output.width;
        let count = ((tile.right - tile.x) * SCALE) as usize;
        for row in tile.y * SCALE..tile.bottom * SCALE {
            let from = (row - tile.window_y * SCALE) as usize * stride
                + ((tile.x - tile.window_x) * SCALE * 3) as usize;
            let to = ((row * width + tile.x * SCALE) * 4) as usize;
            let pixels = enlarged[from..from + count * 3].as_chunks::<3>().0.iter();
            let output = self.output.rgba[to..to + count * 4].as_chunks_mut::<4>().0;
            for ((column, src), dst) in (tile.x * SCALE..).zip(pixels).zip(output) {
                if alpha {
                    let grey = src.iter().map(|&c| u16::from(c)).sum::<u16>() / 3;
                    // Kept inside the source's alpha around this pixel, so
                    // flat areas stay exactly flat: no dust on a transparent
                    // background, no pinholes in an opaque shape.
                    let (x, y) = (column / SCALE, row / SCALE);
                    let (low, high) = alpha_range(
                        &self.source,
                        x.saturating_sub(1)..x + 2,
                        y.saturating_sub(1)..y + 2,
                    );
                    dst[3] = (grey as u8).clamp(low, high);
                } else {
                    dst[..3].copy_from_slice(src);
                }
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

/// Interleaved 8-bit RGB as the model's planes, 0..=1. False when the sizes
/// differ.
pub fn to_planes(rgb: &[u8], planes: &mut [f32]) -> bool {
    if rgb.len() != planes.len() || !rgb.len().is_multiple_of(3) || rgb.is_empty() {
        return false;
    }
    let plane = rgb.len() / 3;
    for (channel, values) in planes.chunks_exact_mut(plane).enumerate() {
        for (value, pixel) in values.iter_mut().zip(rgb.as_chunks::<3>().0) {
            *value = f32::from(pixel[channel]) / 255.0;
        }
    }
    true
}

/// The model's planes as interleaved 8-bit RGB. False when the sizes differ.
pub fn from_planes(planes: &[f32], rgb: &mut [u8]) -> bool {
    if rgb.len() != planes.len() || !rgb.len().is_multiple_of(3) || rgb.is_empty() {
        return false;
    }
    let byte = |value: f32| (value.clamp(0.0, 1.0) * 255.0 + 0.5) as i32 as u8;
    let (red, rest) = planes.split_at(rgb.len() / 3);
    let (green, blue) = rest.split_at(red.len());
    for (((pixel, &r), &g), &b) in rgb
        .as_chunks_mut::<3>()
        .0
        .iter_mut()
        .zip(red)
        .zip(green)
        .zip(blue)
    {
        *pixel = [byte(r), byte(g), byte(b)];
    }
    true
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

/// The output canvas: opaque, or the source repeated. That is already right
/// where the transparency is flat, and for the hidden colour of the tiles
/// left out; the model's tiles redraw the rest.
fn canvas(source: &Decoded, transparent: bool) -> Decoded {
    let (width, height) = (source.width * SCALE, source.height * SCALE);
    let mut rgba = vec![255; (width as usize) * (height as usize) * 4];
    if transparent {
        for (i, pixel) in rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            let (x, y) = (i % width as usize, i / width as usize);
            let scale = SCALE as usize;
            let from = y / scale * source.width as usize + x / scale;
            pixel.copy_from_slice(&source.rgba[from * 4..from * 4 + 4]);
        }
    }
    Decoded {
        width,
        height,
        rgba,
    }
}

/// The least and greatest alpha in a part of the source, cut to the image.
fn alpha_range(source: &Decoded, columns: Range<u32>, rows: Range<u32>) -> (u8, u8) {
    let (mut low, mut high) = (255, 0);
    for y in rows.start..rows.end.min(source.height) {
        for x in columns.start..columns.end.min(source.width) {
            let alpha = source.rgba[((y * source.width + x) * 4 + 3) as usize];
            low = low.min(alpha);
            high = high.max(alpha);
        }
    }
    (low, high)
}

/// Carries the visible colour HALO pixels into full transparency. Editors
/// leave black there, and the model would mix it into the visible edge.
fn spread_colour(image: &mut Decoded) {
    let (width, height) = (image.width as usize, image.height as usize);
    let pixels = image.rgba.as_chunks_mut::<4>().0;
    let mut coloured: Vec<bool> = pixels.iter().map(|pixel| pixel[3] != 0).collect();
    let neighbours = |i: usize| {
        let (x, y) = (i % width, i / width);
        [
            (x > 0).then(|| i - 1),
            (x + 1 < width).then(|| i + 1),
            (y > 0).then(|| i - width),
            (y + 1 < height).then(|| i + width),
        ]
        .into_iter()
        .flatten()
    };
    let mut edge: Vec<u32> = (0..pixels.len())
        .filter(|&i| coloured[i] && neighbours(i).any(|n| !coloured[n]))
        .map(|i| i as u32)
        .collect();
    for _ in 0..HALO {
        let mut next = Vec::new();
        for from in edge {
            let colour = pixels[from as usize];
            for to in neighbours(from as usize) {
                if !coloured[to] {
                    coloured[to] = true;
                    pixels[to][..3].copy_from_slice(&colour[..3]);
                    next.push(to as u32);
                }
            }
        }
        edge = next;
    }
}

#[cfg(test)]
mod tests;
