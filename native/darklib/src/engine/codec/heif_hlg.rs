//! Container side of the Android HLG fallback. FFmpeg decodes and tone maps
//! the HEVC frames to sRGB. DarkLib lays them out in HEIF item order.

use std::io::Read;

use image::{
    codecs::png::{CompressionType, FilterType, PngEncoder},
    ExtendedColorType, ImageEncoder, RgbImage,
};

use super::{avif_dav1d::apply_orientation, heif_alpha::extract_hevc_frames, MAX_DECODE_PIXELS};
use crate::engine::{
    color,
    error::{DarkError, Result},
    metadata::isobmff::{self, PrimaryAlpha},
};

pub struct HlgStream {
    pub hevc: Vec<u8>,
    pub frames: u32,
    pub frame_pixels: u32,
}

struct Layout {
    primary: u32,
    tiles: Vec<u32>,
    columns: usize,
    tile: (usize, usize),
    canvas: (usize, usize),
}

impl Layout {
    fn read(source: &[u8]) -> Result<Self> {
        let unsupported = || DarkError::Unsupported("HLG HEIF software layout or colour");
        let primary = isobmff::primary_item_id(source).ok_or_else(unsupported)?;
        if isobmff::primary_nclx(source) != Some(Some((9, 18)))
            || !matches!(isobmff::primary_alpha(source), Some(PrimaryAlpha::None))
        {
            return Err(unsupported());
        }
        let props = isobmff::item_properties(source, primary).ok_or_else(unsupported)?;
        if props.iter().any(|p| p.get(4..8) == Some(b"clap")) || !compatible_colour(&props) {
            return Err(unsupported());
        }
        let extent = isobmff::primary_extent(source).ok_or_else(unsupported)?;
        let (tiles, columns, rows) = match isobmff::read_grid(source, primary) {
            Some(grid) if (grid.width, grid.height) == extent => {
                (grid.tiles, grid.cols as usize, grid.rows as usize)
            }
            Some(_) => return Err(unsupported()),
            None => (vec![primary], 1, 1),
        };
        let first = *tiles.first().ok_or_else(unsupported)?;
        let (tw, th) = isobmff::item_extent(source, first).ok_or_else(unsupported)?;
        if tiles.iter().any(|&id| {
            isobmff::item_type(source, id) != Some(*b"hvc1")
                || isobmff::item_extent(source, id) != Some((tw, th))
                || !isobmff::item_properties(source, id).is_some_and(|p| compatible_colour(&p))
        }) {
            return Err(unsupported());
        }
        let (w, h) = (extent.0 as usize, extent.1 as usize);
        let (tw, th) = (tw as usize, th as usize);
        if w == 0
            || h == 0
            || tw == 0
            || th == 0
            || columns != w.div_ceil(tw)
            || rows != h.div_ceil(th)
            || columns * rows != tiles.len()
        {
            return Err(unsupported());
        }
        let pixels = (tw as u64 * th as u64).checked_mul(tiles.len() as u64);
        if pixels.is_none_or(|n| n > MAX_DECODE_PIXELS || n > 2 * w as u64 * h as u64) {
            return Err(DarkError::TooLarge);
        }
        Ok(Self {
            primary,
            tiles,
            columns,
            tile: (tw, th),
            canvas: (w, h),
        })
    }

    fn ppm_header(&self) -> String {
        format!("P6\n{} {}\n255\n", self.tile.0, self.tile.1)
    }
}

fn compatible_colour(properties: &[Vec<u8>]) -> bool {
    properties
        .iter()
        .filter(|p| p.get(4..8) == Some(b"colr"))
        .all(|p| p.get(8..16) == Some(b"nclx\x00\x09\x00\x12"))
}

pub fn stream(source: &[u8]) -> Result<HlgStream> {
    let l = Layout::read(source)?;
    Ok(HlgStream {
        hevc: extract_hevc_frames(source, &l.tiles, (l.tile.0 as u32, l.tile.1 as u32))?,
        frames: l.tiles.len() as u32,
        frame_pixels: (l.tile.0 * l.tile.1) as u32,
    })
}

pub fn assemble(source: &[u8], mut ppm: impl Read, max_edge: Option<u32>) -> Result<Vec<u8>> {
    let l = Layout::read(source)?;
    let header = l.ppm_header();
    let (w, h) = l.canvas;
    let (tw, th) = l.tile;
    let mut canvas = vec![0; w * h * 3];
    let mut observed = vec![0; header.len()];
    let mut row = vec![0; tw * 3];
    for i in 0..l.tiles.len() {
        ppm.read_exact(&mut observed)
            .map_err(|_| DarkError::Malformed("HLG HEIF: missing frame"))?;
        if observed != header.as_bytes() {
            return Err(DarkError::Malformed("HLG HEIF: decoded frame dimensions"));
        }
        let (x0, y0) = (i % l.columns * tw, i / l.columns * th);
        let row_bytes = (w - x0).min(tw) * 3;
        for y in y0..y0 + th {
            ppm.read_exact(&mut row)
                .map_err(|_| DarkError::Malformed("HLG HEIF: truncated frame"))?;
            if y < h {
                let dst = (y * w + x0) * 3;
                canvas[dst..dst + row_bytes].copy_from_slice(&row[..row_bytes]);
            }
        }
    }
    if !matches!(ppm.read(&mut [0]), Ok(0)) {
        return Err(DarkError::Malformed("HLG HEIF: unexpected trailing data"));
    }
    let (w, h, canvas) = match isobmff::item_orientation(source, l.primary) {
        Some((angle, mirror)) => apply_orientation(w, h, canvas, angle, mirror, 3),
        None => (w as u32, h as u32, canvas),
    };
    let mut image = RgbImage::from_raw(w, h, canvas)
        .ok_or(DarkError::Malformed("HLG HEIF: canvas dimensions"))?;
    if let Some(edge) = max_edge.filter(|edge| *edge > 0 && *edge < w.max(h)) {
        let long = u64::from(w.max(h));
        let scale = |n| ((u64::from(n) * u64::from(edge) / long) as u32).max(1);
        image = image::imageops::resize(
            &image,
            scale(w),
            scale(h),
            image::imageops::FilterType::Triangle,
        );
    }
    let mut out = Vec::new();
    let mut encoder =
        PngEncoder::new_with_quality(&mut out, CompressionType::Fast, FilterType::Sub);
    let srgb =
        color::synthesize_from_cicp(1, 13).ok_or(DarkError::Malformed("missing sRGB profile"))?;
    encoder
        .set_icc_profile(srgb)
        .map_err(|_| DarkError::Malformed("PNG profile writing failed"))?;
    encoder
        .write_image(
            &image,
            image.width(),
            image.height(),
            ExtendedColorType::Rgb8,
        )
        .map_err(|_| DarkError::Malformed("PNG encode failed"))?;
    Ok(out)
}
