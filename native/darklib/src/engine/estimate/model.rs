//! From what is known of an image to the size it will have.
//!
//! What counts is the file that will be written: its codec and quality, its
//! dimensions, and what the picture holds. Never the source's format or its
//! size on disk: they tell how it was saved before, and a flat page saved at
//! the highest quality weighs as much as a busy photo.
//!
//! **From its content.** With `c` a coefficient and `s` the codec's step, a
//! coefficient costs about ½·log₂(1 + (c/s)²) bits: nothing when it is far
//! below the step, one bit more for each doubling above it. Its mean over the
//! image is `rate(s)`. The same mean over whole blocks, `spread(s)`, is large
//! when the detail is everywhere and small when a few blocks hold it. Then
//!
//! ```text
//! ln(bits per pixel) = w0 + w1·ln(rate(s) + 0.03) + w2·ln(spread(s) + 0.05) + w3·ln(megapixels)
//!                    + w4·ln(rate(s/2) + 0.03) + w5·ln(error + 0.01) + w6·ln(some + 0.02)
//!                    + w7·ln(scale)
//! ```
//!
//! `rate(s/2)` tells how much lies just under the step, `error`, of the
//! pixels' [`Exact`], fine noise from detail of the same energy, and `some`,
//! the share of coefficients that are not next to nothing, a page with a few
//! sharp marks from a picture with a little detail everywhere.
//!
//! The two constants stand for what a codec writes for an empty block. Each
//! output and quality has its own `s` and `w`, fitted on real encodes.
//!
//! Lossless outputs are asked the [`Exact`] alone: `ln(error + 0.01)` and
//! `ln(changed + 0.005)`.
//!
//! **From its thumbnail.** The same, with weights of their own. A thumbnail
//! tells a page from a face from foliage, but not the fine noise that was
//! averaged out of it. `scale` is its side over the output's.
//!
//! Alpha adds `see·rate` of its own plane: encoders write it at a quality of
//! its own, near lossless, whatever the image's.
//!
//! **From its dimensions alone**, for an image not looked at yet:
//! `ln(bits per pixel) = level + slope·ln(megapixels)`, a middling picture.

#[cfg(doc)]
use super::content::Exact;
use super::content::{energies, Content, BINS};
use super::table;
use crate::engine::codec::header_dimensions;
use crate::engine::error::{DarkError, Result};

/// What writes the file. An encoder of its own has numbers of its own: iOS's
/// JPEG and HEIC are ImageIO's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Output {
    /// libjpeg-turbo, 4:2:0, optimal tables: DarkLib's, and Android's.
    Jpeg,
    JpegImageIo,
    Webp,
    WebpLossless,
    /// 8 or 10 bits: the sizes differ by 1% at quality 80, 15% at 95.
    Avif8,
    Avif10,
    HeicImageIo,
    /// The phone's own encoder at the fixed QPs of `HeicTiles.kt`, measured
    /// on Qualcomm's (Galaxy S25 Edge).
    HeicAndroid,
    Png,
}

impl Output {
    pub const ALL: [Output; 9] = [
        Output::Jpeg,
        Output::JpegImageIo,
        Output::Webp,
        Output::WebpLossless,
        Output::Avif8,
        Output::Avif10,
        Output::HeicImageIo,
        Output::HeicAndroid,
        Output::Png,
    ];

    /// Whether the quality changes nothing.
    pub fn lossless(self) -> bool {
        matches!(self, Output::WebpLossless | Output::Png)
    }
}

/// Of the image that will be written.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Size {
    pub width: u32,
    pub height: u32,
}

impl Size {
    pub(super) fn pixels(&self) -> f64 {
        (self.width as f64 * self.height as f64).max(1.0)
    }

    pub fn megapixels(&self) -> f64 {
        self.pixels() / 1e6
    }
}

/// What was seen of an image: all of it, or a thumbnail.
#[derive(Clone, Debug, PartialEq)]
pub struct Look {
    pub content: Content,
    /// A side of what was looked at over the output's: under 1 for a
    /// thumbnail.
    pub scale: f64,
}

impl Look {
    /// Of an image made `size`, by a smaller copy of it, in any format DarkLib
    /// reads. A copy larger than the output is first made as small.
    pub fn of_thumbnail(bytes: &[u8], size: &Size) -> Result<Look> {
        let (w, h) = header_dimensions(bytes).ok_or(DarkError::UnsupportedFormat)?;
        let scale = (w as f64 * h as f64 / size.pixels()).sqrt();
        Ok(Look {
            content: Content::of_file(bytes, (1.0 / scale).min(1.0))?,
            scale: scale.min(1.0),
        })
    }
}

/// A size in bytes, and the range that holds the true one 8 times in 10.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Estimate {
    pub low: u64,
    pub expected: u64,
    pub high: u64,
}

/// Deviations that hold 80% of a normal distribution.
const EIGHTY: f64 = 1.28;

impl Estimate {
    /// `doubt` is the deviation of ln(size).
    pub(super) fn around(bytes: f64, doubt: f64) -> Estimate {
        let by = (EIGHTY * doubt).exp();
        Estimate {
            low: (bytes / by).round() as u64,
            expected: bytes.round() as u64,
            high: (bytes * by).round() as u64,
        }
    }
}

/// Bins of the coefficients under half a level: no detail at all.
const NOTHING: usize = 14;

/// What [`features`] says of an image.
pub const INPUTS: usize = 8;

/// How a look is read, for one output at one quality.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Reading {
    /// log₂ of the step; a lossless output has none.
    pub step: f64,
    pub weights: [f64; INPUTS],
    /// Bits per pixel for each unit of [`alpha`].
    pub see: f64,
}

/// The numbers of one output at one quality.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Node {
    /// Of the image itself, and of a thumbnail.
    pub looks: [Reading; 2],
    /// Level and slope of ln(megapixels), for an image not looked at.
    pub size: [f64; 2],
    /// Deviation of ln(size) by the image, by a thumbnail, and by the
    /// dimensions, on scenes the numbers were not fitted on. The first holds 8
    /// images in 10. The others' are the root mean square, wider: some images
    /// are far off, and they decide how far a total is.
    pub doubt: [f64; 3],
}

/// Numbers for every output at [`Model::qualities`]; between two of those,
/// ln(size) is taken along the line that joins them.
#[derive(Clone, Copy, Debug)]
pub struct Model<'a> {
    pub qualities: &'a [u8],
    /// `nodes[output][quality]`, outputs as in [`Output::ALL`].
    pub nodes: &'a [&'a [Node]],
}

/// ln(size) and its deviation.
type Guess = (f64, f64);

impl Model<'static> {
    pub const SHIPPED: Model<'static> = Model {
        qualities: &table::QUALITIES,
        nodes: &table::NODES,
    };
}

impl Model<'_> {
    /// The size of an image by what was seen of it, or `None` for nothing.
    pub fn estimate(&self, look: Option<&Look>, size: &Size, to: Output, quality: u8) -> Estimate {
        let (bytes, doubt) = self.guess(look, size, to, quality);
        Estimate::around(bytes.exp(), doubt)
    }

    pub(super) fn guess(&self, look: Option<&Look>, size: &Size, to: Output, quality: u8) -> Guess {
        let nodes = self.nodes[to as usize];
        let at = |node: &Node| match look {
            Some(look) => {
                let kind = (look.scale < 1.0) as usize;
                let by = &node.looks[kind];
                let bits = dot(&by.weights, &features(look, size, to, by.step)).exp()
                    + by.see * alpha(&look.content);
                (bits.ln(), node.doubt[kind])
            }
            None => (
                node.size[0] + node.size[1] * size.megapixels().ln(),
                node.doubt[2],
            ),
        };
        // No higher quality is smaller, though each has numbers of its own:
        // one counts for at least as much as those below it.
        let mut least = f64::NEG_INFINITY;
        let mut next = |i: usize| {
            let (bits, doubt) = at(&nodes[i]);
            least = least.max(bits);
            (least, doubt)
        };
        let above = self.qualities.partition_point(|&q| q < quality);
        let (bits, doubt) = if above == 0 || to.lossless() {
            next(0)
        } else {
            let a = (0..above).map(&mut next).last().expect("above 0");
            if above == self.qualities.len() {
                a
            } else {
                let b = next(above);
                let [from, until] = [above - 1, above].map(|i| self.qualities[i] as f64);
                let t = (quality as f64 - from) / (until - from);
                (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t)
            }
        };
        (bits + (size.pixels() / 8.0).ln(), doubt)
    }
}

fn dot(a: &[f64; INPUTS], b: &[f64; INPUTS]) -> f64 {
    a.iter().zip(b).map(|(a, b)| a * b).sum()
}

/// What [`Reading::weights`] weigh, at a step of 2^`step` if `to` has one.
pub fn features(look: &Look, size: &Size, to: Output, step: f64) -> [f64; INPUTS] {
    let content = &look.content;
    let megapixels = size.megapixels().ln();
    let scale = look.scale.ln();
    if to.lossless() {
        let error = content.exact.error[(to == Output::WebpLossless) as usize];
        return [
            1.0,
            (error as f64 + 0.01).ln(),
            (content.exact.changed as f64 + 0.005).ln(),
            megapixels,
            0.0,
            0.0,
            0.0,
            scale,
        ];
    }
    // Colour is half as many coefficients as brightness, and codecs give it
    // a coarser step.
    let both = |luma: &[f32; BINS], colour: &[f32; BINS], step: f64| {
        rate(luma, step) + 0.5 * rate(colour, step + 0.4)
    };
    let (luma, colour) = (&content.luma, &content.colour);
    let none: f32 = luma.coefficients[..NOTHING].iter().sum();
    [
        1.0,
        (both(&luma.coefficients, &colour.coefficients, step) + 0.03).ln(),
        (both(&luma.blocks, &colour.blocks, step) + 0.05).ln(),
        megapixels,
        // How much lies just under the step: an encoder's rounding and its
        // masking let some of it through.
        (both(&luma.coefficients, &colour.coefficients, step - 1.0) + 0.03).ln(),
        // The noise between neighbouring pixels, which HEIC pays for the most.
        (content.exact.error[0] as f64 + 0.01).ln(),
        (1.0 - none as f64 + 0.02).ln(),
        scale,
    ]
}

/// What [`Reading::see`] weighs: 0 for an opaque image.
pub fn alpha(content: &Content) -> f64 {
    rate(&content.alpha.coefficients, -1.0)
}

/// The mean of ½·log₂(1 + energy / step²).
fn rate(shares: &[f32; BINS], step: f64) -> f64 {
    let scale = (-2.0 * step).exp2();
    let bits = |(share, energy): (&f32, f64)| *share as f64 * (1.0 + energy * scale).log2();
    shares.iter().zip(energies()).map(bits).sum::<f64>() / 2.0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::codec::{self, Target};

    const PHOTOS: [&[u8]; 2] = [
        include_bytes!("../../../tests/fixtures/paris_icc_exif_xmp.png"),
        include_bytes!("../../../tests/fixtures/seine_sdr_gainmap_srgb.jpg"),
    ];

    /// Fails when an encoder or its settings change the sizes and the table
    /// was not written again: run `size_bench calibrate`.
    #[test]
    fn the_table_is_of_the_encoders_that_ship() {
        for file in PHOTOS {
            let image = codec::decode(file, None).unwrap();
            let look = Look {
                content: Content::of_pixels(&image, 1.0).unwrap(),
                scale: 1.0,
            };
            let size = Size {
                width: image.width,
                height: image.height,
            };
            let avif = |depth| {
                move |quality| Target::Avif {
                    quality,
                    depth: Some(depth),
                }
            };
            let webp = |lossless| move |quality| Target::Webp { quality, lossless };
            let png = |_| Target::Png;
            let targets: [(Output, &dyn Fn(u8) -> Target); 5] = [
                (Output::Avif8, &avif(8)),
                (Output::Avif10, &avif(10)),
                (Output::Webp, &webp(false)),
                (Output::WebpLossless, &webp(true)),
                (Output::Png, &png),
            ];
            for (to, target) in targets {
                for quality in [50, 80, 95] {
                    let real = codec::encode(&image, target(quality)).unwrap().len();
                    let e = Model::SHIPPED.estimate(Some(&look), &size, to, quality);
                    let off = e.expected as f64 / real as f64;
                    eprintln!("{to:?} {quality} {off:.2}");
                    assert!((0.7..1.4).contains(&off), "{to:?} at {quality}: {off:.2}");
                }
            }
        }
    }

    #[test]
    fn a_higher_quality_is_never_smaller() {
        let image = codec::decode(PHOTOS[0], None).unwrap();
        let size = Size {
            width: 403,
            height: 302,
        };
        let look = |scale| Look {
            content: Content::of_pixels(&image, 1.0).unwrap(),
            scale,
        };
        let looks = [None, Some(look(1.0)), Some(look(0.3))];
        for to in Output::ALL {
            let mut last = [0; 3];
            for q in 1..=100 {
                let now = [0, 1, 2].map(|i| {
                    let e = Model::SHIPPED.estimate(looks[i].as_ref(), &size, to, q);
                    e.expected
                });
                assert!((0..3).all(|i| now[i] >= last[i]), "{to:?} at {q}");
                last = now;
            }
        }
    }
}
