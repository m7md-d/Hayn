//! What an image holds, as far as its compressed size is concerned.

use std::io::Cursor;

use crate::engine::codec::jpeg_stream::JpegRows;
use crate::engine::codec::png_rows::PngRows;
use crate::engine::codec::shrink::Shrink;
use crate::engine::codec::{decode, header_dimensions, Decoded};
use crate::engine::error::{DarkError, Result};

/// Macroblocks (16×16 pixels) looked at in an image, at most. With 1024 the
/// estimates are as good as with all of them; with 256 they are a point worse.
pub const BLOCKS: usize = 1024;

/// The largest image decoded whole to be looked at. JPEG and PNG are read by
/// rows, whatever their size, but for progressive and interlaced ones. The app
/// asks for memory by this number (`compress_estimate_controller.dart`).
const WHOLE: u64 = 24 << 20;

/// The widest image looked at: sixteen rows of it are held, and a header may
/// say any width. No encoder here takes one as wide.
const WIDEST: u32 = 1 << 17;

/// Bins of a histogram: half octaves of energy (a coefficient squared).
pub(super) const BINS: usize = 48;

/// The energies the bins hold begin at 2^-9; what is less is in the first.
const FIRST: u32 = (127 - 9) << 1;

/// Higher frequencies are quantised more coarsely by every codec here: a
/// coefficient counts for less by this much for each step along either axis.
const FALL: f32 = 0.2;

/// Shares of coefficients by their energy, and of whole blocks by theirs, for
/// brightness and for colour at half size. The blocks tell apart detail that
/// is everywhere (leaves, noise) from as much of it in a few places (text),
/// which codecs code more cheaply.
///
/// A transparent image is seen over white, as a JPEG shows it: what its
/// transparent parts hide is dropped by the encoders. Its alpha is counted
/// apart, as brightness is; of an opaque image it is nothing.
///
/// A lossless codec keeps every pixel, so what counts for it are the pixels
/// themselves: `exact`.
#[derive(Clone, Debug, PartialEq)]
pub struct Content {
    pub(super) luma: Shares,
    pub(super) colour: Shares,
    pub(super) alpha: Shares,
    pub(super) exact: Exact,
}

/// How far pixels are from what their neighbours foretell.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Exact {
    /// Bits a channel's error takes, log₂(1 + error): of red, green and blue
    /// as PNG codes them, and of green and the others less green as WebP does.
    pub error: [f32; 2],
    /// Share of pixels that differ from the one before or the one above. The
    /// others cost next to nothing.
    pub changed: f32,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Shares {
    pub coefficients: [f32; BINS],
    pub blocks: [f32; BINS],
}

impl Shares {
    /// Of a plane with nothing in it.
    pub const NONE: Shares = {
        let mut all = [0.0; BINS];
        all[0] = 1.0;
        Shares {
            coefficients: all,
            blocks: all,
        }
    };

    /// With `by` times as much that is not nothing.
    pub fn scaled(mut self, by: f32) -> Shares {
        for shares in [&mut self.coefficients, &mut self.blocks] {
            let some: f32 = shares[1..].iter().sum();
            let by = by.min(1.0 / some.max(f32::MIN_POSITIVE));
            shares[1..].iter_mut().for_each(|v| *v *= by);
            shares[0] = 1.0 - some * by;
        }
        self
    }
}

impl Content {
    /// Looks at an image file as it is once made `scale` times its size: 1, or
    /// less when the output is smaller, since details then come closer. HEIC is
    /// the platform's to decode: give its pixels to [`Content::of_pixels`].
    pub fn of_file(bytes: &[u8], scale: f64) -> Result<Content> {
        if scale >= 1.0 {
            if let Some(content) = super::jpeg::look(bytes) {
                return Ok(content);
            }
        }
        Self::of_file_pixels(bytes, scale)
    }

    /// [`Content::of_file`] by its pixels, whatever the format.
    pub(super) fn of_file_pixels(bytes: &[u8], scale: f64) -> Result<Content> {
        if JpegRows::takes(bytes) {
            let mut rows = JpegRows::open(bytes.to_vec())?;
            return look(rows.width, rows.height, 3, scale, |band| rows.read(band));
        }
        if let Ok(mut rows) = PngRows::open(Cursor::new(bytes)) {
            if rows.may_be_transparent() {
                return look(rows.width, rows.height, 4, scale, |band| {
                    rows.read_rgba(band)
                });
            }
            return look(rows.width, rows.height, 3, scale, |band| rows.read(band));
        }
        let (w, h) = header_dimensions(bytes).ok_or(DarkError::UnsupportedFormat)?;
        if w as u64 * h as u64 > WHOLE {
            return Err(DarkError::TooLarge);
        }
        Self::of_pixels(&decode(bytes, None)?, scale)
    }

    pub fn of_pixels(image: &Decoded, scale: f64) -> Result<Content> {
        let (pixels, over) = image.rgba.as_chunks::<4>();
        if pixels.len() as u64 != image.width as u64 * image.height as u64 || !over.is_empty() {
            return Err(DarkError::Malformed("rgba buffer size mismatch"));
        }
        let mut rest = &image.rgba[..];
        look(image.width, image.height, 4, scale, |band| {
            let (now, later) = rest
                .split_at_checked(band.len())
                .ok_or(DarkError::Malformed("rgba buffer size mismatch"))?;
            band.copy_from_slice(now);
            rest = later;
            Ok(())
        })
    }
}

/// [`tally`], over the rows as they are or resampled as DarkLib resizes them.
fn look(
    width: u32,
    height: u32,
    channels: usize,
    scale: f64,
    next: impl FnMut(&mut [u8]) -> Result<()>,
) -> Result<Content> {
    if width > WIDEST {
        return Err(DarkError::TooLarge);
    }
    let from = (width as usize, height as usize);
    if scale >= 1.0 {
        return tally(from, channels, next);
    }
    let side = |v: usize| ((v as f64 * scale).round() as usize).max(1);
    let to = (side(from.0), side(from.1));
    let mut small = Shrink::new(from, channels, to, next)?;
    tally(to, channels, |band| small.read(band))
}

pub(super) type Block = [[f32; 8]; 8];

/// Reads the image 16 rows at a time and transforms the macroblocks picked:
/// evenly spaced along the raster, so they fall on every part of the image.
fn tally(
    (width, height): (usize, usize),
    channels: usize,
    mut next: impl FnMut(&mut [u8]) -> Result<()>,
) -> Result<Content> {
    if width == 0 || height == 0 {
        return Err(DarkError::Malformed("estimate: empty image"));
    }
    let across = width.div_ceil(16);
    let total = across * height.div_ceil(16);
    let picks = total.min(BLOCKS);
    let mut picked = (0..picks).map(|i| i * total / picks).peekable();

    let basis = basis();
    let mut luma = Tally::default();
    let mut colour = Tally::default();
    let mut alpha = Tally::default();
    let mut errors = Errors::default();
    let mut band = vec![0u8; width * channels * 16];
    for top in (0..height).step_by(16) {
        let rows = (height - top).min(16);
        let band = &mut band[..rows * width * channels];
        next(band)?;
        let end = (top / 16 + 1) * across;
        while let Some(at) = picked.next_if(|&at| at < end) {
            let left = at % across * 16;
            let mut y = [[[0f32; 8]; 8]; 4];
            let mut chroma = [[[0f32; 8]; 8]; 2];
            // How much is seen through each pixel.
            let mut through = [[[0f32; 8]; 8]; 4];
            let mut opaque = true;
            let mut raw = [[[0u8; 3]; 16]; 16];
            for py in 0..16 {
                let row = &band[py.min(rows - 1) * width * channels..];
                for px in 0..16 {
                    let p = &row[(left + px).min(width - 1) * channels..][..channels];
                    raw[py][px] = [p[0], p[1], p[2]];
                    let mut rgb = raw[py][px].map(f32::from);
                    if channels == 4 && p[3] != 255 {
                        let behind = 255.0 - p[3] as f32;
                        rgb = rgb.map(|v| v + (255.0 - v) * behind / 255.0);
                        through[py / 8 * 2 + px / 8][py % 8][px % 8] = behind;
                        opaque = false;
                    }
                    let [r, g, b] = rgb;
                    let light = 0.299 * r + 0.587 * g + 0.114 * b;
                    y[py / 8 * 2 + px / 8][py % 8][px % 8] = light;
                    chroma[0][py / 2][px / 2] += (b - light) * (0.564 / 4.0);
                    chroma[1][py / 2][px / 2] += (r - light) * (0.713 / 4.0);
                }
            }
            errors.add(&raw, (width - left).min(16), rows);
            for block in y.iter_mut().chain(&mut chroma) {
                transform(block, &basis);
            }
            predict(&mut y);
            y.iter().for_each(|b| luma.add(b));
            if !opaque {
                through.iter_mut().for_each(|b| transform(b, &basis));
                predict(&mut through);
            }
            through.iter().for_each(|b| alpha.add(b));
            for block in &mut chroma {
                block[0][0] = 0.0;
                colour.add(block);
            }
        }
    }
    Ok(Content {
        luma: luma.shares(),
        colour: colour.shares(),
        alpha: alpha.shares(),
        exact: errors.exact(),
    })
}

/// Counts of the errors of a prediction from the neighbours, for [`Exact`].
pub(super) struct Errors {
    of: [[u32; 512]; 2],
    pixels: u32,
    changed: u32,
}

impl Default for Errors {
    fn default() -> Self {
        Errors {
            of: [[0; 512]; 2],
            pixels: 0,
            changed: 0,
        }
    }
}

impl Errors {
    /// Of the first `width`×`height` pixels of a macroblock, those with
    /// neighbours in it.
    pub fn add(&mut self, rgb: &[[[u8; 3]; 16]; 16], width: usize, height: usize) {
        let less_green = |[r, g, b]: [i32; 3]| [r - g, g, b - g];
        // A third of the rows says as much.
        for y in (1..height).step_by(3) {
            for x in 1..width {
                let [now, left, above, corner] =
                    [(y, x), (y, x - 1), (y - 1, x), (y - 1, x - 1)].map(|(y, x)| rgb[y][x]);
                self.pixels += 1;
                if now == left && now == above {
                    self.of[0][0] += 3;
                    self.of[1][0] += 3;
                    continue;
                }
                self.changed += 1;
                let plain = [now, left, above, corner].map(|p| p.map(i32::from));
                for (of, p) in self.of.iter_mut().zip([plain, plain.map(less_green)]) {
                    for c in 0..3 {
                        let [now, left, above, corner] = p.map(|p| p[c]);
                        // The best of a PNG's filters, or a WebP's predictors.
                        let guesses = [left, above, left + above - corner];
                        let error = guesses.map(|g| now.abs_diff(g)).into_iter().min();
                        of[error.unwrap_or(0) as usize] += 1;
                    }
                }
            }
        }
    }

    pub fn exact(&self) -> Exact {
        let pixels = self.pixels.max(1) as f32;
        let bits = |of: &[u32; 512]| {
            let sum: f32 = (of.iter().enumerate())
                .map(|(e, &n)| n as f32 * (1.0 + e as f32).log2())
                .sum();
            sum / (3.0 * pixels)
        };
        Exact {
            error: [bits(&self.of[0]), bits(&self.of[1])],
            changed: self.changed as f32 / pixels,
        }
    }
}

/// Codecs predict a block's level from its neighbour's, and pay for the
/// difference. The first of a macroblock's four has no neighbour here.
fn predict(blocks: &mut [Block; 4]) {
    let level = [0, 1, 2, 3].map(|i| blocks[i][0][0]);
    blocks[0][0][0] = 0.0;
    blocks[1][0][0] = level[1] - level[0];
    blocks[2][0][0] = level[2] - level[0];
    blocks[3][0][0] = level[3] - level[2];
}

/// The 8-point DCT-II, orthonormal: row `u` holds frequency `u`.
pub(super) fn basis() -> Block {
    std::array::from_fn(|u| {
        std::array::from_fn(|x| {
            let scale = if u == 0 { 0.125f32.sqrt() } else { 0.5 };
            scale * ((2 * x + 1) as f32 * u as f32 * std::f32::consts::PI / 16.0).cos()
        })
    })
}

/// `block` in both directions: basis × block × basis transposed.
pub(super) fn transform(block: &mut Block, basis: &Block) {
    let mut half = [[0f32; 8]; 8];
    for (out, freq) in half.iter_mut().zip(basis) {
        for (row, k) in block.iter().zip(freq) {
            for (o, v) in out.iter_mut().zip(row) {
                *o += k * v;
            }
        }
    }
    for (out, row) in block.iter_mut().zip(&half) {
        *out = std::array::from_fn(|u| row.iter().zip(&basis[u]).map(|(v, k)| v * k).sum());
    }
}

pub(super) struct Tally {
    coefficients: [u32; BINS],
    blocks: [u32; BINS],
}

impl Default for Tally {
    fn default() -> Self {
        Tally {
            coefficients: [0; BINS],
            blocks: [0; BINS],
        }
    }
}

/// The half octave of a non-negative number: its exponent and first mantissa
/// bit, as it is stored.
fn bin(energy: f32) -> usize {
    (energy.to_bits() >> 22)
        .saturating_sub(FIRST)
        .min(BINS as u32 - 1) as usize
}

/// The middle of each bin; the first is as good as nothing.
pub(super) fn energies() -> [f64; BINS] {
    std::array::from_fn(|i| {
        let from = |i: usize| f32::from_bits((FIRST + i as u32) << 22) as f64;
        if i == 0 {
            0.0
        } else {
            (from(i) * from(i + 1)).sqrt()
        }
    })
}

impl Tally {
    pub fn add(&mut self, block: &Block) {
        let mut whole = 0.0;
        for (y, row) in block.iter().enumerate() {
            for (x, v) in row.iter().enumerate() {
                let weighted = v / (1.0 + FALL * (x + y) as f32);
                let energy = weighted * weighted;
                whole += energy;
                self.coefficients[bin(energy)] += 1;
            }
        }
        self.blocks[bin(whole)] += 1;
    }

    pub fn shares(&self) -> Shares {
        let share = |counts: &[u32; BINS]| {
            let all = counts.iter().sum::<u32>().max(1) as f32;
            counts.map(|n| n as f32 / all)
        };
        Shares {
            coefficients: share(&self.coefficients),
            blocks: share(&self.blocks),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image(width: u32, height: u32, f: impl Fn(u32, u32) -> u8) -> Decoded {
        let rgba = (0..width * height)
            .flat_map(|i| {
                let v = f(i % width, i / width);
                [v, v, v, 255]
            })
            .collect();
        Decoded {
            width,
            height,
            rgba,
        }
    }

    #[test]
    fn a_transform_keeps_energy_and_finds_the_frequency() {
        let basis = basis();
        let mut b: Block = std::array::from_fn(|_| basis[3].map(|v| v * 100.0));
        transform(&mut b, &basis);
        assert!((b[0][3] - 100.0 * 8f32.sqrt()).abs() < 0.01);
        b[0][3] = 0.0;
        assert!(b.iter().flatten().all(|v| v.abs() < 0.01));
    }

    #[test]
    fn a_bin_holds_the_energies_it_says() {
        for (i, e) in energies().into_iter().enumerate().skip(1) {
            assert_eq!(bin(e as f32), i);
        }
        assert_eq!(bin(0.0), 0);
        assert_eq!(bin(f32::MAX), BINS - 1);
    }

    #[test]
    fn a_flat_image_has_no_detail_and_noise_has_it_everywhere() {
        let flat = Content::of_pixels(&image(100, 70, |_, _| 90), 1.0).unwrap();
        assert!(flat.luma.blocks[0] > 0.999 && flat.colour.blocks[0] > 0.999);
        let noise = Content::of_pixels(&image(100, 70, |x, y| (x * 7919 + y * 104729) as u8), 1.0);
        assert!(noise.unwrap().luma.blocks[0] < 0.01);
    }

    /// Read by rows or decoded whole, a file gives the same answer.
    #[test]
    fn a_png_by_rows_is_the_picture() {
        let img = image(333, 129, |x, y| (x * x / 9 + y * 3) as u8);
        let png = crate::engine::codec::encode(&img, crate::engine::codec::Target::Png).unwrap();
        assert_eq!(
            Content::of_file(&png, 1.0).unwrap(),
            Content::of_pixels(&img, 1.0).unwrap()
        );
    }

    /// What is hidden counts for nothing, and an alpha channel that hides
    /// nothing is no alpha.
    #[test]
    fn a_transparent_image_is_what_shows_and_its_alpha() {
        let look = |hidden: u8, alpha: u8| {
            let mut img = image(160, 160, |x, y| (x * 7919 + y * 104729) as u8);
            for (i, p) in img.rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                if i % 160 < 75 {
                    *p = [hidden.wrapping_mul(i as u8), hidden, 0, alpha];
                }
            }
            Content::of_pixels(&img, 1.0).unwrap()
        };
        let clear = look(0, 0);
        assert_eq!(clear.luma, look(91, 0).luma);
        assert_eq!(clear.colour, look(91, 0).colour);
        assert!(clear.alpha.blocks[0] < 1.0);
        assert_eq!(look(0, 255).alpha, Shares::NONE);
    }

    /// A smaller output is looked at as the file DarkLib would make of it.
    #[test]
    fn a_smaller_image_is_what_resizing_makes() {
        let img = image(400, 200, |x, y| (x * x / 9 + y * 3) as u8);
        let png = crate::engine::codec::encode(&img, crate::engine::codec::Target::Png).unwrap();
        let small = crate::engine::codec::shrink::resize_to_png(&png, 100, 50, true).unwrap();
        assert_eq!(
            Content::of_file(&png, 0.25).unwrap(),
            Content::of_file(&small, 1.0).unwrap()
        );
    }

    #[test]
    fn what_is_not_an_image_is_an_error() {
        // As wide as a header can say, with no pixels behind it.
        let mut png =
            crate::engine::codec::encode(image(8, 8, |_, _| 0), crate::engine::codec::Target::Png)
                .unwrap();
        png[16..20].copy_from_slice(&0x7FFF_FFFFu32.to_be_bytes());
        assert!(Content::of_file(&png, 1.0).is_err());
        assert!(Content::of_file(b"", 1.0).is_err());
        assert!(Content::of_file(&[0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0], 1.0).is_err());
        let short = Decoded {
            width: 64,
            height: 64,
            rgba: vec![0; 100],
        };
        assert!(Content::of_pixels(&short, 1.0).is_err());
    }
}
