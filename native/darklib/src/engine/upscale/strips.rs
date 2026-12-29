//! Upscaling with memory that does not follow the image (Hayn IMG-75), for the
//! photos above [`super::MAX_INPUT_PIXELS`] when the user turned the limit
//! off: the source is read a row of tiles at a time, and each enlarged row
//! goes to a PNG file as soon as its last tile is in. The tiles and their
//! context are those of [`super::Job`], so the pixels are too.
//!
//! Opaque sources only: a transparent one needs its colour spread over the
//! whole image first, and stays under the limit.

use std::fs::File;
use std::io::{Cursor, Write};
use std::os::unix::fs::FileExt;
use std::path::Path;

use png::{BitDepth, ColorType, Compression, Encoder, StreamWriter};

use super::{mirror, plan, tiles, Failure, Result, Tile, SCALE, SIDE};
use crate::engine::codec::{self, jpeg_stream::JpegRows, png_rows::PngRows, Decoded};
use crate::engine::format::{detect, ImageFormat};
use crate::engine::metadata;

/// Bytes of a PNG chunk written at once.
const CHUNK: usize = 1 << 20;

pub struct Job {
    source: Rows,
    width: u32,
    height: u32,
    tiles: Vec<Tile>,
    /// The next tile [`Job::put`] takes: they go in order.
    next: usize,
    /// RGB rows of the source from `top` on: the context of the current tiles.
    window: Vec<u8>,
    top: u32,
    /// The enlarged RGB rows of the current tiles.
    strip: Vec<u8>,
    output: StreamWriter<'static, File>,
}

impl Job {
    /// As [`super::Job::open`], writing the enlarged PNG to `output`.
    pub fn open(source: &[u8], normalized: Option<&[u8]>, output: &Path) -> Result<Self> {
        let plan = plan(source, true)?;
        let bytes = if plan.platform_decode {
            let png = normalized.ok_or(Failure::Unsupported)?;
            if detect(png) != ImageFormat::Png {
                return Err(Failure::Read);
            }
            png
        } else {
            source
        };
        let rows = Rows::open(bytes, output.parent().unwrap_or(Path::new(".")))?;
        let (width, height) = (plan.width, plan.height);
        if rows.size() != (width, height) {
            return Err(Failure::Read);
        }
        let mut encoder = Encoder::new(
            File::create(output).map_err(|_| Failure::Encode)?,
            width * SCALE,
            height * SCALE,
        );
        encoder.set_color(ColorType::Rgb);
        encoder.set_depth(BitDepth::Eight);
        encoder.set_compression(Compression::Fast);
        let mut writer = encoder.write_header().map_err(|_| Failure::Encode)?;
        if let Some(icc) = metadata::extract(bytes).icc {
            writer
                .write_chunk(png::chunk::iCCP, &iccp(&icc))
                .map_err(|_| Failure::Encode)?;
        }
        Ok(Job {
            source: rows,
            width,
            height,
            tiles: tiles(width, height),
            next: 0,
            window: Vec::new(),
            top: 0,
            strip: Vec::new(),
            output: writer
                .into_stream_writer_with_size(CHUNK)
                .map_err(|_| Failure::Encode)?,
        })
    }

    pub fn tile_count(&self) -> u32 {
        self.tiles.len() as u32
    }

    /// As [`super::Job::tile`], for the next tile only.
    pub fn tile(&mut self, index: u32) -> Result<Vec<u8>> {
        let tile = self.current(index)?;
        let stride = self.width as usize * 3;
        let bottom = (tile.window_y + SIDE).min(self.height);
        let have = self.top + (self.window.len() / stride) as u32;
        if bottom > have {
            // Rows above this window are done with.
            let old = ((tile.window_y - self.top) as usize * stride).min(self.window.len());
            self.window.drain(..old);
            self.top = tile.window_y;
            let kept = self.window.len();
            self.window.resize((bottom - self.top) as usize * stride, 0);
            self.source.read(&mut self.window[kept..])?;
        }
        let mut rgb = Vec::with_capacity((SIDE * SIDE * 3) as usize);
        for row in 0..SIDE {
            let y = mirror(tile.window_y + row, self.height) - self.top;
            let line = &self.window[y as usize * stride..][..stride];
            for column in 0..SIDE {
                let x = mirror(tile.window_x + column, self.width) as usize * 3;
                rgb.extend_from_slice(&line[x..x + 3]);
            }
        }
        Ok(rgb)
    }

    /// As [`super::Job::put`], for the next tile only.
    pub fn put(&mut self, index: u32, enlarged: &[u8]) -> Result<()> {
        let tile = self.current(index)?;
        let from_stride = (SIDE * SCALE * 3) as usize;
        if enlarged.len() != from_stride * (SIDE * SCALE) as usize {
            return Err(Failure::Engine);
        }
        let stride = (self.width * SCALE * 3) as usize;
        let rows = ((tile.bottom - tile.y) * SCALE) as usize;
        self.strip.resize(rows * stride, 0);
        let count = ((tile.right - tile.x) * SCALE * 3) as usize;
        let left = ((tile.x - tile.window_x) * SCALE * 3) as usize;
        let above = ((tile.y - tile.window_y) * SCALE) as usize;
        let to = (tile.x * SCALE * 3) as usize;
        for row in 0..rows {
            self.strip[row * stride + to..][..count]
                .copy_from_slice(&enlarged[(above + row) * from_stride + left..][..count]);
        }
        if tile.right == self.width {
            self.output
                .write_all(&self.strip)
                .map_err(|_| Failure::Encode)?;
        }
        self.next += 1;
        Ok(())
    }

    /// Ends the PNG file; one that did not fit the storage is an error.
    pub fn finish(self) -> Result<()> {
        if self.next != self.tiles.len() {
            return Err(Failure::Engine);
        }
        self.output.finish().map_err(|_| Failure::Encode)
    }

    fn current(&self, index: u32) -> Result<Tile> {
        if index as usize != self.next {
            return Err(Failure::Engine);
        }
        self.tiles.get(self.next).copied().ok_or(Failure::Engine)
    }
}

/// The body of an iCCP chunk.
fn iccp(icc: &[u8]) -> Vec<u8> {
    let mut body = b"ICC Profile\0\0".to_vec();
    body.extend(miniz_oxide::deflate::compress_to_vec_zlib(icc, 6));
    body
}

/// The source upright, as RGB rows from the top.
enum Rows {
    Jpeg(Box<JpegRows>),
    Png(Box<PngRows<Cursor<Vec<u8>>>>),
    Turned(Turned),
    /// The formats and codings that only decode whole.
    Whole {
        image: Decoded,
        at: usize,
    },
}

impl Rows {
    fn open(bytes: &[u8], scratch: &Path) -> Result<Self> {
        let format = detect(bytes);
        let rows = match format {
            ImageFormat::Jpeg => JpegRows::open(bytes.to_vec())
                .ok()
                .map(|rows| Rows::Jpeg(Box::new(rows))),
            ImageFormat::Png => match PngRows::open(Cursor::new(bytes.to_vec())) {
                Ok(rows) => {
                    if rows.may_be_transparent() && !opaque(bytes)? {
                        return Err(Failure::TooLarge);
                    }
                    Some(Rows::Png(Box::new(rows)))
                }
                Err(_) => None,
            },
            _ => None,
        };
        let Some(rows) = rows else {
            let image = codec::decode(bytes, None).map_err(|_| Failure::Read)?;
            if image.rgba.as_chunks::<4>().0.iter().any(|p| p[3] != 255) {
                return Err(Failure::TooLarge);
            }
            return Ok(Rows::Whole { image, at: 0 });
        };
        match metadata::extract(bytes).orientation {
            orientation @ 2..=8 => Turned::new(rows, orientation, scratch).map(Rows::Turned),
            _ => Ok(rows),
        }
    }

    fn size(&self) -> (u32, u32) {
        match self {
            Rows::Jpeg(rows) => (rows.width, rows.height),
            Rows::Png(rows) => (rows.width, rows.height),
            Rows::Turned(rows) => (rows.width, rows.height),
            Rows::Whole { image, .. } => (image.width, image.height),
        }
    }

    fn read(&mut self, rows: &mut [u8]) -> Result<()> {
        match self {
            Rows::Jpeg(source) => source.read(rows).map_err(|_| Failure::Read),
            Rows::Png(source) => source.read(rows).map_err(|_| Failure::Read),
            Rows::Turned(source) => source.read(rows),
            Rows::Whole { image, at } => {
                let pixels = rows.as_chunks_mut::<3>().0;
                let end = *at + pixels.len() * 4;
                let from = image.rgba.get(*at..end).ok_or(Failure::Read)?;
                for (rgb, rgba) in pixels.iter_mut().zip(from.as_chunks::<4>().0) {
                    rgb.copy_from_slice(&rgba[..3]);
                }
                *at = end;
                Ok(())
            }
        }
    }
}

/// Whether every pixel of a PNG with an alpha channel is opaque.
fn opaque(png: &[u8]) -> Result<bool> {
    let mut rows = PngRows::open(Cursor::new(png)).map_err(|_| Failure::Read)?;
    let mut row = vec![0; rows.width as usize * 3];
    for _ in 0..rows.height {
        rows.read(&mut row).map_err(|_| Failure::Read)?;
        if !rows.opaque {
            return Ok(false);
        }
    }
    Ok(true)
}

/// A source stored turned or mirrored (EXIF 2 to 8), as most photos held
/// upright are. Its rows are the upright image's columns, so they go to a
/// file first and each upright strip is picked from it.
struct Turned {
    /// The stored rows; without a name already, so it goes with this struct.
    file: File,
    stored_width: u32,
    stored_height: u32,
    orientation: u16,
    width: u32,
    height: u32,
    at: u32,
}

impl Turned {
    fn new(mut rows: Rows, orientation: u16, scratch: &Path) -> Result<Self> {
        let (stored_width, stored_height) = rows.size();
        let path = scratch.join(format!("darklib-rows-{}", unique()));
        let mut file = File::options()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .map_err(|_| Failure::Read)?;
        std::fs::remove_file(&path).map_err(|_| Failure::Read)?;
        let stride = stored_width as usize * 3;
        let mut band = vec![0; stride * 64];
        for y in (0..stored_height).step_by(64) {
            let band = &mut band[..stride * (stored_height - y).min(64) as usize];
            rows.read(band)?;
            file.write_all(band).map_err(|_| Failure::Read)?;
        }
        let (width, height) = if orientation >= 5 {
            (stored_height, stored_width)
        } else {
            (stored_width, stored_height)
        };
        Ok(Turned {
            file,
            stored_width,
            stored_height,
            orientation,
            width,
            height,
            at: 0,
        })
    }

    fn read(&mut self, rows: &mut [u8]) -> Result<()> {
        let stride = self.width as usize * 3;
        let count = (rows.len() / stride) as u32;
        let (w, h) = (self.stored_width, self.stored_height);
        // Upright (x, y) is stored at (x or w-1-x, y or h-1-y), or for a
        // quarter turn at (y or w-1-y, x or h-1-x).
        let quarter = self.orientation >= 5;
        let flip_x = matches!(self.orientation, 2 | 3 | 7 | 8);
        let flip_y = matches!(self.orientation, 3 | 4 | 6 | 7);
        let (first, last) = (self.at, self.at + count);
        // The stored columns and rows that hold these upright rows.
        let (columns, lines) = match (quarter, flip_x, flip_y) {
            (true, false, _) => (first..last, 0..h),
            (true, true, _) => (w - last..w - first, 0..h),
            (false, _, false) => (0..w, first..last),
            (false, _, true) => (0..w, h - last..h - first),
        };
        let mut part = vec![0; columns.len() * 3];
        for line in lines {
            let offset = (u64::from(line) * u64::from(w) + u64::from(columns.start)) * 3;
            self.file
                .read_exact_at(&mut part, offset)
                .map_err(|_| Failure::Read)?;
            for (column, pixel) in columns.clone().zip(part.as_chunks::<3>().0) {
                let across = if flip_x { w - 1 - column } else { column };
                let down = if flip_y { h - 1 - line } else { line };
                let (x, y) = if quarter {
                    (down, across)
                } else {
                    (across, down)
                };
                let to = (y - first) as usize * stride + x as usize * 3;
                rows[to..to + 3].copy_from_slice(pixel);
            }
        }
        self.at = last;
        Ok(())
    }
}

/// A name no other job of this process or one before it has.
fn unique() -> String {
    use std::sync::atomic::{AtomicU32, Ordering};
    static COUNT: AtomicU32 = AtomicU32::new(0);
    let time = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |t| t.as_nanos());
    format!("{time}-{}", COUNT.fetch_add(1, Ordering::Relaxed))
}
