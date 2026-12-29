//! FFI surface for how large images will be once compressed, without
//! compressing them (`engine::estimate`). For one image, a batch of one.

use std::sync::{Mutex, MutexGuard};

use crate::engine::codec::Decoded;
use crate::engine::estimate::{Batch, Content, Estimate, Look, Model, Output, Size};

/// The dimensions of an image and of its output. Its format and its size on
/// disk say nothing of the output, and are not asked.
pub struct SizeSource {
    pub width: u32,
    pub height: u32,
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
    sizes: Vec<Size>,
}

impl SizeBatch {
    #[flutter_rust_bridge::frb(sync)]
    pub fn new(images: Vec<SizeSource>) -> SizeBatch {
        // Not above 1, and not nothing: also for a NaN.
        let scale = |s: f64| if s > 0.0 { s.min(1.0) } else { 1.0 };
        let scales: Vec<f64> = images.iter().map(|i| scale(i.scale)).collect();
        let sizes = images.into_iter().zip(&scales).map(|(i, s)| {
            let side = |v: u32| ((v as f64 * s).round() as u32).max(1);
            Size {
                width: side(i.width),
                height: side(i.height),
            }
        });
        let sizes: Vec<Size> = sizes.collect();
        SizeBatch {
            batch: Mutex::new(Batch::new(Model::SHIPPED, sizes.clone())),
            scales,
            sizes,
        }
    }

    /// A batch of `images` that knows what `before` saw of them, so a
    /// selection that grows by one photo has one to look at: image `i` was
    /// image `from[i]` of `before`. A look is of the output's size, so one at
    /// another scale is not taken.
    pub fn after(before: &SizeBatch, images: Vec<SizeSource>, from: Vec<Option<u32>>) -> SizeBatch {
        let next = SizeBatch::new(images);
        {
            let (mut batch, seen) = (next.lock(), before.lock());
            for (at, from) in from.into_iter().enumerate() {
                let Some(from) = from.map(|i| i as usize) else {
                    continue;
                };
                if next.scales.get(at) == before.scales.get(from) {
                    batch.take(at, &seen, from);
                }
            }
        }
        next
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
        self.note(index, Content::of_file(&bytes, scale).map(whole))
    }

    /// Looks at image `index` by a thumbnail of it in `bytes`, whole and not
    /// cut: much faster than its file, and less sure. Nothing once it was seen
    /// whole.
    pub fn look_thumbnail(&self, index: u32, bytes: Vec<u8>) -> Result<(), String> {
        let size = self.sizes.get(index as usize).ok_or("no such image")?;
        self.note(index, Look::of_thumbnail(&bytes, size))
    }

    /// Looks at image `index` by its pixels at the source's size, 8-bit RGBA
    /// and not premultiplied.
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
        self.note(index, Content::of_pixels(&image, scale).map(whole))
    }

    fn scale(&self, index: u32) -> Result<f64, String> {
        let scale = self.scales.get(index as usize).copied();
        scale.ok_or_else(|| "no such image".to_owned())
    }

    fn note(&self, index: u32, look: crate::engine::error::Result<Look>) -> Result<(), String> {
        let look = look.map_err(|e| e.to_string())?;
        self.lock().look(index as usize, look);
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

/// All of an image was seen, at the output's size.
fn whole(content: Content) -> Look {
    Look {
        content,
        scale: 1.0,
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

    /// A thumbnail says less than the image, and more than its dimensions.
    #[test]
    fn a_thumbnail_tells_the_picture() {
        let batch = SizeBatch::new(sources(1.0));
        let width = |e: SizeEstimate| e.high as f64 / e.low as f64;
        let of = |i| batch.image(i, Output::Webp, 80).unwrap();
        let blind = width(of(0));
        let image = crate::engine::codec::decode(&file(), Some(200)).unwrap();
        let small = crate::engine::codec::encode(&image, crate::engine::codec::Target::Png);
        batch.look_thumbnail(0, small.unwrap()).unwrap();
        batch.look_file(1, file()).unwrap();
        assert!(width(of(0)) < blind && width(of(1)) < width(of(0)));
        let off = of(0).expected as f64 / codec_size(PHOTO) as f64;
        assert!((0.6..1.7).contains(&off), "{off}");
        assert!(batch.look_thumbnail(0, vec![1, 2, 3]).is_err());
        assert!(batch.look_thumbnail(9, file()).is_err());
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

    #[test]
    fn a_batch_after_another_has_its_looks() {
        let first = SizeBatch::new(sources(1.0));
        first.look_file(1, file()).unwrap();
        let of = |b: &SizeBatch, i| b.image(i, Output::Avif8, 80).unwrap().expected;
        let from = vec![Some(1), Some(0), None];
        let next = SizeBatch::after(&first, sources(1.0), from.clone());
        assert_eq!(of(&next, 0), of(&first, 1));
        assert_eq!(of(&next, 1), of(&first, 0));
        assert_ne!(of(&next, 0), of(&next, 1));
        // At another scale, or from no image, it knows nothing.
        let half = SizeBatch::after(&first, sources(0.5), from);
        assert_eq!(of(&half, 0), of(&half, 1));
        let none = SizeBatch::after(&first, sources(1.0), vec![Some(9); 5]);
        assert_eq!(of(&none, 0), of(&first, 0));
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
