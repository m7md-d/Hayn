//! From what is known of an image to the size it will have.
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
//! Alpha adds `see·rate` of its own plane: encoders write it at a quality of
//! its own, near lossless, whatever the image's.
//!
//! **From its facts.** Encoders agree on which images are heavy, so one number
//! says how heavy an image is; the lossless ones have another. A file's own
//! bits per pixel tell it, read according to its format (a PNG's bytes mean
//! something else than a HEIC's):
//!
//! ```text
//! weight = base(format) + slope(format)·ln(source bits per pixel) + size·ln(megapixels)
//! ln(bits per pixel) = level + pull·weight
//! ```
//!
//! with `level` and `pull` of each output and quality.

#[cfg(doc)]
use super::content::Exact;
use super::content::{energies, Content, BINS};
use super::table;
use crate::engine::format::ImageFormat;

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

/// What a library's index knows of an image without opening it. The size is
/// the output's: for an image made smaller, scale `bytes` as the pixels.
/// Moving images are not for this model.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SourceFacts {
    pub width: u32,
    pub height: u32,
    /// Of the source file.
    pub bytes: u64,
    /// Of the source file.
    pub format: ImageFormat,
}

impl SourceFacts {
    pub(super) fn pixels(&self) -> f64 {
        (self.width as f64 * self.height as f64).max(1.0)
    }

    /// The model's row for the source format. What is not known is read as
    /// lossless: BMP and TIFF are.
    pub fn row(&self) -> usize {
        match self.format {
            ImageFormat::Jpeg => 0,
            ImageFormat::Heic => 1,
            ImageFormat::Webp => 2,
            ImageFormat::Avif => 3,
            _ => 4,
        }
    }

    /// ln(source bits per pixel) and ln(megapixels).
    pub fn logs(&self) -> [f64; 2] {
        let pixels = self.pixels();
        let bits = (self.bytes.max(1) as f64 * 8.0 / pixels).clamp(0.01, 64.0);
        [bits.ln(), (pixels / 1e6).ln()]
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
pub const INPUTS: usize = 7;

/// The numbers of one output at one quality.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Node {
    /// log₂ of the step; a lossless output has none.
    pub step: f64,
    pub weights: [f64; INPUTS],
    /// Bits per pixel for each unit of [`alpha`].
    pub see: f64,
    /// Level and pull of the facts' weight.
    pub facts: [f64; 2],
    /// Deviation of ln(size) from the content and from the facts, on scenes
    /// the numbers were not fitted on. The content's holds 8 images in 10. The
    /// facts' is the root mean square, wider: some images are far off, and
    /// they decide how far a total is.
    pub doubt: [f64; 2],
}

/// Numbers for every output at [`Model::qualities`]; between two of those,
/// ln(size) is taken along the line that joins them.
#[derive(Clone, Copy, Debug)]
pub struct Model<'a> {
    pub qualities: &'a [u8],
    /// For lossy outputs, then for lossless ones: these keep the noise that
    /// the others drop, so they put images in another order.
    pub weights: &'a [Weight; 2],
    /// `nodes[output][quality]`, outputs as in [`Output::ALL`].
    pub nodes: &'a [&'a [Node]],
}

/// How heavy an image is by its facts.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Weight {
    /// Base and slope for each [`SourceFacts::row`].
    pub formats: [[f64; 2]; 5],
    /// Slope of ln(megapixels).
    pub size: f64,
}

/// ln(size) and its deviation.
type Guess = (f64, f64);

impl Model<'static> {
    pub const SHIPPED: Model<'static> = Model {
        qualities: &table::QUALITIES,
        weights: &table::WEIGHTS,
        nodes: &table::NODES,
    };
}

impl Model<'_> {
    pub fn from_content(
        &self,
        content: &Content,
        facts: &SourceFacts,
        to: Output,
        quality: u8,
    ) -> Estimate {
        let (size, doubt) = self.guess(Some(content), facts, to, quality);
        Estimate::around(size.exp(), doubt)
    }

    pub fn from_facts(&self, facts: &SourceFacts, to: Output, quality: u8) -> Estimate {
        let (size, doubt) = self.guess(None, facts, to, quality);
        Estimate::around(size.exp(), doubt)
    }

    pub(super) fn guess(
        &self,
        content: Option<&Content>,
        facts: &SourceFacts,
        to: Output,
        quality: u8,
    ) -> Guess {
        let nodes = self.nodes[to as usize];
        let at = |node: &Node| match content {
            Some(c) => (
                (dot(&node.weights, &features(c, facts, to, node.step)).exp()
                    + node.see * alpha(c))
                .ln(),
                node.doubt[0],
            ),
            None => (
                node.facts[0] + node.facts[1] * self.weight(facts, to),
                node.doubt[1],
            ),
        };
        // No higher quality is smaller, though each has numbers of its own:
        // one counts for at least as much as those below it.
        let mut least = f64::NEG_INFINITY;
        let mut next = |i: usize| {
            let (size, doubt) = at(&nodes[i]);
            least = least.max(size);
            (least, doubt)
        };
        let above = self.qualities.partition_point(|&q| q < quality);
        let (size, doubt) = if above == 0 || to.lossless() {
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
        (size + (facts.pixels() / 8.0).ln(), doubt)
    }

    /// How heavy the facts say an image is.
    pub fn weight(&self, facts: &SourceFacts, to: Output) -> f64 {
        let weight = &self.weights[to.lossless() as usize];
        let [base, slope] = weight.formats[facts.row()];
        let [bits, size] = facts.logs();
        base + slope * bits + weight.size * size
    }
}

fn dot(a: &[f64; INPUTS], b: &[f64; INPUTS]) -> f64 {
    a.iter().zip(b).map(|(a, b)| a * b).sum()
}

/// What [`Node::weights`] weigh, at a step of 2^`step` if `to` has one.
pub fn features(content: &Content, facts: &SourceFacts, to: Output, step: f64) -> [f64; INPUTS] {
    let megapixels = facts.logs()[1];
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
    ]
}

/// What [`Node::see`] weighs: 0 for an opaque image.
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
            let content = Content::of_pixels(&image, 1.0).unwrap();
            let facts = SourceFacts {
                width: image.width,
                height: image.height,
                bytes: file.len() as u64,
                format: crate::engine::format::detect(file),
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
                    let e = Model::SHIPPED.from_content(&content, &facts, to, quality);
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
        let content = Content::of_pixels(&image, 1.0).unwrap();
        let facts = SourceFacts {
            width: 403,
            height: 302,
            bytes: 150_000,
            format: ImageFormat::Png,
        };
        for to in Output::ALL {
            let mut last = [0, 0];
            for q in 1..=100 {
                let now = [
                    Model::SHIPPED
                        .from_content(&content, &facts, to, q)
                        .expected,
                    Model::SHIPPED.from_facts(&facts, to, q).expected,
                ];
                assert!(now[0] >= last[0] && now[1] >= last[1], "{to:?} at {q}");
                last = now;
            }
        }
    }
}
