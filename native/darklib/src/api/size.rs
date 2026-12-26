//! FFI surface for how large images will be once compressed, without
//! compressing them (`engine::estimate`). For one image, a batch of one.

use std::sync::{Mutex, MutexGuard};

use crate::engine::codec::Decoded;
use crate::engine::estimate::{Batch, Content, Estimate, Model, Output, SourceFacts};
use crate::engine::format::ImageFormat;

/// What the library's index knows of an image, without opening it.
pub struct SizeSource {
    pub width: u32,
    pub height: u32,
    pub bytes: i64,
    pub format: ImageFormat,
    /// Sides of the output over the source's: 1, or less when made smaller.
    pub scale: f64,
}

/// Bytes, and the range that should hold the true size 8 times in 10. The
/// image alone: no metadata, no gain map.
pub struct SizeEstimate {
    pub low: i64,
    pub expected: i64,
    pub high: i64,
}

impl From<Estimate> for SizeEstimate {
    fn from(e: Estimate) -> Self {
        let whole = |v: u64| i64::try_from(v).unwrap_or(i64::MAX);
        SizeEstimate {
            low: whole(e.low),
            expected: whole(e.expected),
            high: whole(e.high),
        }
    }
}

/// Images whose sizes are known at once, roughly, and better as some of them
/// are looked at. An output or a quality asks for no new look; another scale
/// takes a new batch.
#[flutter_rust_bridge::frb(opaque)]
pub struct SizeBatch {
    batch: Mutex<Batch<'static>>,
    scales: Vec<f64>,
}

impl SizeBatch {
    #[flutter_rust_bridge::frb(sync)]
    pub fn new(images: Vec<SizeSource>) -> SizeBatch {
        // Not above 1, and not nothing: also for a NaN.
        let scale = |s: f64| if s > 0.0 { s.min(1.0) } else { 1.0 };
        let scales: Vec<f64> = images.iter().map(|i| scale(i.scale)).collect();
        let facts = images.into_iter().zip(&scales).map(|(i, s)| {
            let side = |v: u32| ((v as f64 * s).round() as u32).max(1);
            SourceFacts {
                width: side(i.width),
                height: side(i.height),
                bytes: (i.bytes.max(0) as f64 * s * s) as u64,
                format: i.format,
            }
        });
        SizeBatch {
            batch: Mutex::new(Batch::new(Model::SHIPPED, facts.collect())),
            scales,
        }
    }

    /// Nothing panics while it holds the lock, and a batch is whole after any
    /// step: one that was poisoned is as good.
    fn lock(&self) -> MutexGuard<'_, Batch<'static>> {
        self.batch.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The images to look at first, `count` of them; the total may be asked
    /// after any number.
    pub fn order(&self, count: u32) -> Vec<u32> {
        let order = self.lock().order(count as usize);
        order.into_iter().map(|i| i as u32).collect()
    }

    /// Looks at image `index` in its file's `bytes`. Several may run at once.
    /// Throws for a file DarkLib does not read, HEIC first of all: hand its
    /// pixels to [`SizeBatch::look_pixels`]. The estimate then stays as it was.
    pub fn look_file(&self, index: u32, bytes: Vec<u8>) -> Result<(), String> {
        let scale = self.scale(index)?;
        self.note(index, Content::of_file(&bytes, scale))
    }

    /// Looks at image `index` by its pixels at the source's size, 8-bit RGBA
    /// and not premultiplied. A thumbnail will not do: its details are others.
    pub fn look_pixels(
        &self,
        index: u32,
        width: u32,
        height: u32,
        rgba: Vec<u8>,
    ) -> Result<(), String> {
        let scale = self.scale(index)?;
        let image = Decoded {
            width,
            height,
            rgba,
        };
        self.note(index, Content::of_pixels(&image, scale))
    }

    fn scale(&self, index: u32) -> Result<f64, String> {
        let scale = self.scales.get(index as usize).copied();
        scale.ok_or_else(|| "no such image".to_owned())
    }

    fn note(
        &self,
        index: u32,
        content: crate::engine::error::Result<Content>,
    ) -> Result<(), String> {
        let content = content.map_err(|e| e.to_string())?;
        self.lock().look(index as usize, content);
        Ok(())
    }

    /// The size of all of them at `quality` (1..=100), each as its own of
    /// `outputs`: one for each image, in their order, `None` for one that is
    /// not to be counted.
    pub fn total(
        &self,
        outputs: Vec<Option<Output>>,
        quality: u32,
    ) -> Result<SizeEstimate, String> {
        if outputs.len() != self.scales.len() {
            return Err("an output for each image".to_owned());
        }
        Ok(self.lock().total(|i| outputs[i], percent(quality)).into())
    }

    /// The size of image `index`; `None` past the last.
    #[flutter_rust_bridge::frb(sync)]
    pub fn image(&self, index: u32, output: Output, quality: u32) -> Option<SizeEstimate> {
        let batch = self.lock();
        let e = batch.image(index as usize, output, percent(quality));
        e.map(SizeEstimate::from)
    }
}

fn percent(quality: u32) -> u8 {
    quality.clamp(1, 100) as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    const PHOTO: &str = "tests/fixtures/paris_icc_exif_xmp.png";

    fn file() -> Vec<u8> {
        std::fs::read(PHOTO).unwrap()
    }

    fn total(batch: &SizeBatch, to: Output, quality: u32) -> SizeEstimate {
        let outputs = vec![Some(to); batch.scales.len()];
        batch.total(outputs, quality).unwrap()
    }

    fn sources(scale: f64) -> Vec<SizeSource> {
        let image = || SizeSource {
            width: 403,
            height: 302,
            bytes: 150_000,
            format: ImageFormat::Png,
            scale,
        };
        vec![image(), image(), image()]
    }

    #[test]
    fn a_look_narrows_the_image_and_moves_the_total() {
        let batch = SizeBatch::new(sources(1.0));
        let width = |e: SizeEstimate| e.high as f64 / e.low as f64;
        let before = total(&batch, Output::Webp, 80);
        let first = batch.order(1)[0];
        batch.look_file(first, file()).unwrap();
        let after = total(&batch, Output::Webp, 80);
        assert_ne!(before.expected, after.expected);
        assert!(width(after) < width(before));
        let real = codec_size(PHOTO) as f64;
        let e = batch.image(first, Output::Webp, 80).unwrap();
        assert!((e.expected as f64 / real - 1.0).abs() < 0.3, "{real}");
    }

    fn codec_size(path: &str) -> usize {
        use crate::engine::codec::{decode, encode, Target};
        let image = decode(&std::fs::read(path).unwrap(), None).unwrap();
        let target = Target::Webp {
            quality: 80,
            lossless: false,
        };
        encode(image, target).unwrap().len()
    }

    #[test]
    fn a_smaller_output_is_smaller_by_file_and_by_pixels() {
        let whole = SizeBatch::new(sources(1.0));
        let half = SizeBatch::new(sources(0.5));
        whole.look_file(0, file()).unwrap();
        half.look_file(0, file()).unwrap();
        let of = |b: &SizeBatch, i| b.image(i, Output::Avif8, 80).unwrap().expected;
        assert!(of(&half, 0) < of(&whole, 0));
        let image = crate::engine::codec::decode(&std::fs::read(PHOTO).unwrap(), None).unwrap();
        half.look_pixels(1, image.width, image.height, image.rgba)
            .unwrap();
        assert_eq!(of(&half, 0), of(&half, 1));
    }

    /// What cannot be looked at is an error, and changes nothing.
    #[test]
    fn a_bad_look_leaves_the_estimate() {
        let batch = SizeBatch::new(sources(f64::NAN));
        let before = total(&batch, Output::Jpeg, 0).expected;
        assert!(batch.look_file(0, vec![1, 2, 3]).is_err());
        assert!(batch.look_file(9, file()).is_err());
        assert!(batch.look_pixels(0, 40, 40, vec![0; 7]).is_err());
        assert!(batch.look_pixels(0, u32::MAX, u32::MAX, vec![]).is_err());
        assert_eq!(total(&batch, Output::Jpeg, 1).expected, before);
        assert!(batch.total(vec![Some(Output::Jpeg)], 80).is_err());
        assert!(batch.image(3, Output::Jpeg, 80).is_none());
        assert_eq!(total(&SizeBatch::new(vec![]), Output::Png, 80).high, 0);
    }
}
