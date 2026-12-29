//! An image at a smaller size the user chose (Hayn IMG-78): Lanczos-3 over the
//! rows of the source as they are read, so what it holds follows the output's
//! width, not the source. Values are resampled as they are stored, as the
//! platforms do; transparent colours count by their alpha.

use std::collections::VecDeque;
use std::io::Cursor;

use image::codecs::png::{CompressionType, FilterType, PngEncoder};
use image::{DynamicImage, ExtendedColorType, ImageEncoder};

use super::{decode, jpeg_stream::JpegRows};
use crate::engine::error::{DarkError, Result};
use crate::engine::metadata::{self, Canonical};

/// Source rows read and resampled across together, shared by the threads.
const BATCH: usize = 64;

/// The source samples one output sample is made of.
struct Taps {
    from: usize,
    weights: Vec<f32>,
}

fn taps(src: usize, dst: usize) -> Vec<Taps> {
    let ratio = src as f64 / dst as f64;
    let stretch = ratio.max(1.0);
    let lanczos = |x: f64| {
        let sinc = |x: f64| {
            let x = x * std::f64::consts::PI;
            if x == 0.0 {
                1.0
            } else {
                x.sin() / x
            }
        };
        if x.abs() < 3.0 {
            sinc(x) * sinc(x / 3.0)
        } else {
            0.0
        }
    };
    (0..dst)
        .map(|i| {
            let centre = (i as f64 + 0.5) * ratio;
            let from = (centre - 3.0 * stretch).floor().max(0.0) as usize;
            let to = ((centre + 3.0 * stretch).ceil() as usize).min(src);
            let raw: Vec<f64> = (from..to)
                .map(|s| lanczos((s as f64 + 0.5 - centre) / stretch))
                .collect();
            let sum: f64 = raw.iter().sum();
            Taps {
                from,
                weights: raw.iter().map(|w| (w / sum) as f32).collect(),
            }
        })
        .collect()
}

/// One row resampled across. Four channels are RGBA, its colours multiplied by
/// their alpha here and divided by it again in [`Shrink::read`].
fn across<const N: usize>(row: &[u8], taps: &[Taps], out: &mut [f32]) {
    let row = row.as_chunks::<N>().0;
    for (t, out) in taps.iter().zip(out.as_chunks_mut::<N>().0) {
        let mut sum = [0f32; N];
        for (px, w) in row[t.from..].iter().zip(&t.weights) {
            let w = if N == 4 {
                sum[3] += px[3] as f32 * w;
                px[3] as f32 / 255.0 * w
            } else {
                *w
            };
            for c in 0..3 {
                sum[c] += px[c] as f32 * w;
            }
        }
        *out = sum;
    }
}

/// `channels` 3 (RGB) or 4 (RGBA) rows from `next`, read at another size.
pub(crate) struct Shrink<F> {
    next: F,
    channels: usize,
    stride: usize,
    /// Source rows not read yet.
    left: usize,
    columns: Vec<Taps>,
    rows: Vec<Taps>,
    /// The next output row.
    at: usize,
    /// Resampled source rows, the first of them source row `first`.
    held: VecDeque<Vec<f32>>,
    first: usize,
    threads: usize,
}

impl<F: FnMut(&mut [u8]) -> Result<()>> Shrink<F> {
    pub(crate) fn new(
        (width, height): (usize, usize),
        channels: usize,
        (to_width, to_height): (usize, usize),
        next: F,
    ) -> Result<Self> {
        if width == 0 || height == 0 || to_width == 0 || to_height == 0 {
            return Err(DarkError::Malformed("resize: empty size"));
        }
        Ok(Shrink {
            next,
            channels,
            stride: width * channels,
            left: height,
            columns: taps(width, to_width),
            rows: taps(height, to_height),
            at: 0,
            held: VecDeque::new(),
            first: 0,
            threads: std::thread::available_parallelism().map_or(1, |n| n.get().min(8)),
        })
    }

    fn fill(&mut self) -> Result<()> {
        let count = BATCH.min(self.left);
        if count == 0 {
            return Err(DarkError::Malformed("resize: rows ran out"));
        }
        let mut batch = vec![0u8; count * self.stride];
        (self.next)(&mut batch)?;
        self.left -= count;
        let (stride, channels, columns) = (self.stride, self.channels, &self.columns);
        let mut done = vec![vec![0f32; columns.len() * channels]; count];
        let share = count.div_ceil(self.threads);
        std::thread::scope(|scope| {
            for (rows, outs) in batch.chunks(share * stride).zip(done.chunks_mut(share)) {
                scope.spawn(move || {
                    for (row, out) in rows.chunks_exact(stride).zip(outs) {
                        match channels {
                            4 => across::<4>(row, columns, out),
                            _ => across::<3>(row, columns, out),
                        }
                    }
                });
            }
        });
        self.held.extend(done);
        Ok(())
    }

    /// Fills `out` (whole output rows) with the next ones.
    pub(crate) fn read(&mut self, out: &mut [u8]) -> Result<()> {
        let width = self.columns.len() * self.channels;
        let mut sum = vec![0f32; width];
        for row in out.chunks_exact_mut(width) {
            let (from, count) = match self.rows.get(self.at) {
                Some(t) => (t.from, t.weights.len()),
                None => return Err(DarkError::Malformed("resize: read past the end")),
            };
            while self.first < from && !self.held.is_empty() {
                self.held.pop_front();
                self.first += 1;
            }
            while self.first + self.held.len() < from + count {
                self.fill()?;
                while self.first < from && !self.held.is_empty() {
                    self.held.pop_front();
                    self.first += 1;
                }
            }
            sum.fill(0.0);
            let weights = &self.rows[self.at].weights;
            for (line, w) in self.held.range(from - self.first..).zip(weights) {
                for (s, v) in sum.iter_mut().zip(line) {
                    *s += v * w;
                }
            }
            let byte = |v: f32| (v + 0.5).clamp(0.0, 255.0) as u8;
            if self.channels == 4 {
                for (px, s) in row
                    .as_chunks_mut::<4>()
                    .0
                    .iter_mut()
                    .zip(sum.as_chunks::<4>().0)
                {
                    let alpha = byte(s[3]);
                    let back = if alpha == 0 { 0.0 } else { 255.0 / s[3] };
                    *px = [
                        byte(s[0] * back),
                        byte(s[1] * back),
                        byte(s[2] * back),
                        alpha,
                    ];
                }
            } else {
                for (b, s) in row.iter_mut().zip(&sum) {
                    *b = byte(*s);
                }
            }
            self.at += 1;
        }
        Ok(())
    }
}

/// `bytes` upright at `width`×`height`, as a PNG with the source's metadata and
/// colour profile: the intermediate every encoder takes. 8 bits a channel. A
/// JPEG goes by rows; whatever is decoded whole is refused unless `whole`
/// (`unsupported:whole_decode`), so the caller can make room for it first. Not
/// for PQ/HLG, whose samples have no meaning in 8-bit SDR, nor for a profile
/// that is not RGB, which the platform converts.
pub fn resize_to_png(bytes: &[u8], width: u32, height: u32, whole: bool) -> Result<Vec<u8>> {
    if crate::engine::inspect::inspect(bytes)
        .transfer
        .is_direct_hdr()
    {
        return Err(DarkError::PreservationRequired("hdr_transfer_unsupported"));
    }
    let meta = metadata::extract(bytes);
    let not_rgb = |p: &Vec<u8>| p.get(36..40) == Some(b"acsp") && p.get(16..20) != Some(b"RGB ");
    if meta.icc.as_ref().is_some_and(not_rgb) {
        return Err(DarkError::Unsupported("profile_not_rgb"));
    }
    let (channels, pixels) = if JpegRows::takes(bytes) {
        let to = if (5..=8).contains(&meta.orientation) {
            (height, width)
        } else {
            (width, height)
        };
        let mut rows = JpegRows::open(bytes.to_vec())?;
        let from = (rows.width as usize, rows.height as usize);
        let mut pixels = vec![0; to.0 as usize * to.1 as usize * 3];
        Shrink::new(from, 3, (to.0 as usize, to.1 as usize), |out| {
            rows.read(out)
        })?
        .read(&mut pixels)?;
        let mut img = DynamicImage::ImageRgb8(
            image::RgbImage::from_raw(to.0, to.1, pixels)
                .ok_or(DarkError::Malformed("resize: rows"))?,
        );
        if let Some(o) = image::metadata::Orientation::from_exif(meta.orientation as u8) {
            img.apply_orientation(o);
        }
        (3, img.into_bytes())
    } else if whole {
        let img = decode(bytes, None)?;
        let opaque = img.rgba.as_chunks::<4>().0.iter().all(|p| p[3] == 255);
        let mut at = 0;
        let mut pixels = vec![0; width as usize * height as usize * 4];
        Shrink::new(
            (img.width as usize, img.height as usize),
            4,
            (width as usize, height as usize),
            |out| {
                let end = at + out.len();
                out.copy_from_slice(&img.rgba[at..end]);
                at = end;
                Ok(())
            },
        )?
        .read(&mut pixels)?;
        if opaque {
            let rgb = pixels.as_chunks::<4>().0.iter();
            (3, rgb.flat_map(|p| [p[0], p[1], p[2]]).collect())
        } else {
            (4, pixels)
        }
    } else {
        return Err(DarkError::Unsupported("whole_decode"));
    };
    let mut out = Cursor::new(Vec::new());
    PngEncoder::new_with_quality(&mut out, CompressionType::Fast, FilterType::Sub)
        .write_image(
            &pixels,
            width,
            height,
            if channels == 4 {
                ExtendedColorType::Rgba8
            } else {
                ExtendedColorType::Rgb8
            },
        )
        .map_err(|_| DarkError::Malformed("png encode failed"))?;
    let png = out.into_inner();
    Ok(metadata::inject(
        &png,
        &Canonical {
            orientation: 1,
            ..meta
        },
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn picture(w: u32, h: u32) -> image::RgbImage {
        image::RgbImage::from_fn(w, h, |x, y| {
            let (fx, fy) = (x as f32 / w as f32, y as f32 / h as f32);
            let wave = ((fx * 40.0).sin() * (fy * 30.0).cos() * 60.0) as i32;
            image::Rgb([
                (fx * 200.0) as u8 + 20,
                (120 + wave) as u8,
                (fy * 200.0) as u8 + 20,
            ])
        })
    }

    fn shrunk(src: &[u8], channels: usize, from: (usize, usize), to: (usize, usize)) -> Vec<u8> {
        let mut at = 0;
        let mut out = vec![0; to.0 * to.1 * channels];
        let mut shrink = Shrink::new(from, channels, to, |rows| {
            let end = at + rows.len();
            rows.copy_from_slice(&src[at..end]);
            at = end;
            Ok(())
        })
        .unwrap();
        // In pieces, as the encoder asks for them.
        for rows in out.chunks_mut(to.0 * channels * 16) {
            shrink.read(rows).unwrap();
        }
        out
    }

    /// Against the `image` crate's Lanczos-3, an independent implementation,
    /// at sizes that do not divide and down to a single pixel's height.
    #[test]
    fn it_is_the_lanczos_of_another_implementation() {
        let src = picture(501, 333);
        for (w, h) in [(500, 332), (334, 222), (120, 80), (50, 33), (5, 3), (2, 1)] {
            let ours = shrunk(&src, 3, (501, 333), (w as usize, h as usize));
            let theirs = image::imageops::resize(&src, w, h, image::imageops::FilterType::Lanczos3);
            let worst = ours
                .iter()
                .zip(theirs.as_raw())
                .map(|(a, b)| a.abs_diff(*b))
                .max();
            assert!(worst <= Some(2), "{w}x{h}: {worst:?}");
        }
    }

    #[test]
    fn one_colour_stays_that_colour_at_its_own_and_any_size() {
        let src = [80u8, 120, 160].repeat(200 * 90);
        for to in [(200, 90), (199, 89), (17, 8), (1, 1)] {
            let out = shrunk(&src, 3, (200, 90), to);
            assert!(out.as_chunks::<3>().0.iter().all(|p| *p == [80, 120, 160]));
        }
    }

    /// What a transparent pixel hides (red here) must not bleed into the edge.
    #[test]
    fn hidden_colours_do_not_bleed() {
        let src: Vec<u8> = (0..64 * 64)
            .flat_map(|i| {
                if i % 64 < 32 {
                    [255, 0, 0, 0]
                } else {
                    [0, 0, 255, 255]
                }
            })
            .collect();
        let out = shrunk(&src, 4, (64, 64), (21, 21));
        assert!(out.as_chunks::<4>().0.iter().all(|p| p[0] == 0));
        assert_eq!((out[3], out[20 * 4 + 3]), (0, 255));
    }

    /// Every turned EXIF orientation gives the upright image at the size asked.
    #[test]
    fn a_jpeg_comes_out_upright_with_its_metadata() {
        let stored = picture(300, 200);
        for orientation in 2..=8u16 {
            let mut jpeg = Cursor::new(Vec::new());
            image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 95)
                .encode_image(&stored)
                .unwrap();
            let exif = metadata::exif::orientation_only(orientation).unwrap();
            let mut app1 = b"Exif\0\0".to_vec();
            app1.extend_from_slice(&exif);
            let mut src = jpeg.into_inner();
            let mut segment = vec![0xFF, 0xE1];
            segment.extend_from_slice(&(app1.len() as u16 + 2).to_be_bytes());
            segment.extend_from_slice(&app1);
            src.splice(2..2, segment);

            let (w, h) = if orientation > 4 {
                (100, 150)
            } else {
                (150, 100)
            };
            let png = resize_to_png(&src, w, h, false).unwrap();
            assert_eq!(metadata::extract(&png).orientation, 1);
            let ours = decode(&png, None).unwrap();
            assert_eq!((ours.width, ours.height), (w, h), "{orientation}");
            let reference = decode(&src, Some(150)).unwrap();
            let mean = ours
                .rgba
                .iter()
                .zip(&reference.rgba)
                .map(|(a, b)| a.abs_diff(*b) as f64)
                .sum::<f64>()
                / ours.rgba.len() as f64;
            assert!(mean < 1.5, "{orientation}: {mean}");
        }
    }

    #[test]
    fn what_needs_a_whole_decode_says_so_first() {
        let mut png = Cursor::new(Vec::new());
        picture(40, 30)
            .write_to(&mut png, image::ImageFormat::Png)
            .unwrap();
        let png = png.into_inner();
        assert_eq!(
            resize_to_png(&png, 20, 15, false),
            Err(DarkError::Unsupported("whole_decode"))
        );
        let out = decode(&resize_to_png(&png, 20, 15, true).unwrap(), None).unwrap();
        assert_eq!((out.width, out.height), (20, 15));
    }
}
