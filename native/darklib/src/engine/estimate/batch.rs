//! The total of many images, known at once and better as some are looked at.
//!
//! Every image has an estimate from its dimensions. Those are wrong together: a
//! library of screenshots from one phone is off in one direction. The images
//! looked at tell by how much, and the rest are corrected by it.
//!
//! Which to look at first: heavy images decide the total, so they come up as
//! often as they weigh. The images are laid end to end, each as long as its
//! estimate, alike ones side by side, and [`Batch::order`] steps along that
//! line by the golden ratio, which spreads any number of steps evenly. So the
//! caller may stop whenever its time is up.
//!
//! The correction is the mean of (size from the look ÷ size from dimensions) over
//! the images looked at, which is right on average for images picked by weight
//! (the Hansen–Hurwitz estimator), each counted by its chance of having been
//! left: one so heavy that it is always looked at says nothing of the rest,
//! which is lighter. Without that, looking at more made large batches worse.
//! Its logarithm is shrunk by n / (n + 2), because a few images say little of
//! the rest: images of one library are off together about half, in variance,
//! of what each is off alone.

use super::model::{Estimate, Look, Model, Output, Size};

/// The variance of one image's error over the variance a whole library's
/// errors share, from the dimensions or from looks: so many images looked at
/// weigh as much as knowing nothing. About 2 between the images' origins when
/// one is left out of the fit (EXP-045, EXP-047, EXP-050).
const ALIKE: f64 = 2.0;

/// The output and quality the order is made for. Encoders agree on which
/// images are heavy, so it serves for all.
const HEAVY: (Output, u8) = (Output::Avif8, 80);

pub struct Batch<'a> {
    model: Model<'a>,
    images: Vec<(Size, Option<Look>)>,
}

impl<'a> Batch<'a> {
    pub fn new(model: Model<'a>, sizes: Vec<Size>) -> Self {
        Batch {
            model,
            images: sizes.into_iter().map(|s| (s, None)).collect(),
        }
    }

    /// Notes what was seen of image `at`. Any order will do; [`Batch::order`]'s is
    /// the one the total is best for. A thumbnail adds nothing to an image that
    /// was seen whole.
    pub fn look(&mut self, at: usize, look: Look) {
        let Some((_, seen)) = self.images.get_mut(at) else {
            return;
        };
        if seen.as_ref().is_none_or(|s| s.scale <= look.scale) {
            *seen = Some(look);
        }
    }

    /// Notes for image `at` what `other` saw of its image `from`: the same
    /// image, at the same size.
    pub fn take(&mut self, at: usize, other: &Batch, from: usize) {
        if let Some((_, Some(look))) = other.images.get(from) {
            self.look(at, look.clone());
        }
    }

    /// The size of image `at` alone, by what was seen of it once looked at. `None`
    /// past the last.
    pub fn image(&self, at: usize, to: Output, quality: u8) -> Option<Estimate> {
        let (size, look) = self.images.get(at)?;
        Some(self.model.estimate(look.as_ref(), size, to, quality))
    }

    /// The first `count` images to look at.
    pub fn order(&self, count: usize) -> Vec<usize> {
        let (to, quality) = HEAVY;
        let mut line: Vec<(usize, f64)> = self
            .images
            .iter()
            .map(|(s, _)| self.model.guess(None, s, to, quality).0.exp())
            .enumerate()
            .collect();
        let alike = |i: usize| {
            let Size { width, height } = self.images[i].0;
            (width as u64 * height as u64, width)
        };
        line.sort_by_key(|&(i, _)| alike(i));
        let mut end = 0.0;
        for (_, length) in &mut line {
            end += *length;
            *length = end;
        }
        let count = count.min(line.len());
        let mut taken = vec![false; line.len()];
        let mut out = Vec::with_capacity(count);
        let mut at = 0.5f64;
        // Steps that land on an image already taken add nothing. After many of
        // them only light images are left, and those are taken as they come.
        for _ in 0..8 * count {
            if out.len() == count {
                break;
            }
            let i = line
                .partition_point(|&(_, e)| e <= at * end)
                .min(line.len() - 1);
            if !std::mem::replace(&mut taken[i], true) {
                out.push(line[i].0);
            }
            at = (at + 0.618_033_988_749_894_9).fract();
        }
        let left = (0..line.len()).filter(|&i| !taken[i]).map(|i| line[i].0);
        let short = count - out.len();
        out.extend(left.take(short));
        out
    }

    /// The size of the whole batch at `quality`, image `i` as `to(i)`: an
    /// image that is `None` is left out.
    ///
    /// Its doubt adds up three things: what each image is off alone, which
    /// evens out over many; what those looked at are off together; and what the
    /// correction of the rest may be off.
    pub fn total(&self, to: impl Fn(usize) -> Option<Output>, quality: u8) -> Estimate {
        let (mut seen, mut seen_doubt) = (0.0, 0.0);
        // Squares of what each is off alone.
        let (mut seen_alone, mut rest_alone) = (0.0, 0.0);
        // Of each image looked at: its size by the dimensions, and by how much
        // the look differs.
        let mut ratios: Vec<(f64, f64)> = Vec::new();
        let (mut rest, mut rest_doubt) = (0.0, 0.0);
        for (at, (size, look)) in self.images.iter().enumerate() {
            let Some(to) = to(at) else { continue };
            let (guess, doubt) = self.model.guess(None, size, to, quality);
            let guess = guess.exp();
            if look.is_some() {
                let (size, doubt) = self.model.guess(look.as_ref(), size, to, quality);
                let size = size.exp();
                seen += size;
                seen_doubt += size * doubt;
                seen_alone += (size * doubt).powi(2);
                ratios.push((guess, size / guess));
            } else {
                rest += guess;
                rest_doubt += guess * doubt;
                rest_alone += (guess * doubt).powi(2);
            }
        }
        let sure = always_from(&ratios, rest);
        let (mut count, mut sum) = (0.0, 0.0);
        for (guess, ratio) in &ratios {
            let left = (1.0 - guess / sure).max(0.0);
            count += left;
            sum += left * ratio;
        }
        let correction = if count > 0.0 {
            (sum / count).powf(count / (count + ALIKE))
        } else {
            1.0
        };
        let together =
            seen_doubt.powi(2) / ALIKE + (rest_doubt * correction).powi(2) / (count + ALIKE);
        let total = seen + rest * correction;
        if total <= 0.0 {
            return Estimate::around(0.0, 0.0);
        }
        let alone = seen_alone + rest_alone * correction.powi(2);
        let doubt = (alone + together).sqrt() / total;
        Estimate::around(total, doubt)
    }
}

/// The size from which an image is looked at whatever happens, when as many
/// as `looked` (sizes first) are picked by weight and `rest` is left: a line
/// cut in that many steps, once the images longer than a step are off it.
fn always_from(looked: &[(f64, f64)], rest: f64) -> f64 {
    let mut step = f64::INFINITY;
    // Each round takes more off; few are ever needed.
    for _ in 0..8 {
        let on = looked.iter().filter(|(size, _)| *size < step);
        let (count, sum) = on.fold((0.0, rest), |s, (size, _)| (s.0 + 1.0, s.1 + size));
        step = sum / f64::max(count, 1.0);
    }
    step
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::codec::Decoded;
    use crate::engine::estimate::Content;

    fn library() -> Vec<Size> {
        (0..200u32)
            .map(|i| Size {
                width: 400 + i % 7 * 600,
                height: 300 + i % 5 * 500,
            })
            .collect()
    }

    /// Two images, of no detail and of noise.
    fn looks() -> [Look; 2] {
        [0u32, 255].map(|noise| {
            let mut s = 1u32;
            let rgba = (0..64 * 64)
                .flat_map(|_| {
                    s = s.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                    let v = (s >> 24 & noise) as u8;
                    [v, v, v, 255]
                })
                .collect();
            let content = Content::of_pixels(
                &Decoded {
                    width: 64,
                    height: 64,
                    rgba,
                },
                1.0,
            )
            .unwrap();
            Look {
                content,
                scale: 1.0,
            }
        })
    }

    #[test]
    fn the_order_has_each_image_once_and_heavy_ones_early() {
        let batch = Batch::new(Model::SHIPPED, library());
        let mut all = batch.order(1000);
        let (to, q) = HEAVY;
        let size = |i: &usize| {
            Model::SHIPPED
                .estimate(None, &library()[*i], to, q)
                .expected
        };
        let mean = |v: &[usize]| v.iter().map(size).sum::<u64>() / v.len() as u64;
        assert!(mean(&all[..40]) > mean(&all[160..]) * 2);
        assert_eq!(batch.order(20), all[..20]);
        all.sort_unstable();
        assert!(all.into_iter().eq(0..200));
    }

    #[test]
    fn looking_corrects_the_images_not_looked_at() {
        let [flat, noise] = looks();
        let total = |look: &Look| {
            let mut batch = Batch::new(Model::SHIPPED, library());
            for at in batch.order(30) {
                batch.look(at, look.clone());
            }
            batch.total(|_| Some(Output::Webp), 80)
        };
        let blind = Batch::new(Model::SHIPPED, library()).total(|_| Some(Output::Webp), 80);
        assert!(total(&flat).high < blind.expected);
        assert!(total(&noise).low > blind.expected);
        let width = |e: Estimate| e.high as f64 / e.low as f64;
        assert!(width(total(&noise)) < width(blind));
    }

    #[test]
    fn each_image_is_counted_as_its_own_output() {
        let batch = Batch::new(Model::SHIPPED, library());
        let expected = |to: &dyn Fn(usize) -> Output| batch.total(|i| Some(to(i)), 80).expected;
        let one = |i, to| batch.image(i, to, 80).unwrap().expected;
        let mixed = expected(&|i| if i == 7 { Output::Png } else { Output::Avif8 });
        let more = one(7, Output::Png) - one(7, Output::Avif8);
        let all = expected(&|_| Output::Avif8);
        assert!(mixed.abs_diff(all + more) <= 2);
        let but_one = batch.total(|i| (i != 7).then_some(Output::Avif8), 80);
        assert!(but_one.expected.abs_diff(all - one(7, Output::Avif8)) <= 2);
    }

    /// Heavy images that are all looked at do not speak for the light ones.
    #[test]
    fn heavy_images_do_not_correct_light_ones() {
        let size = |i: u32| Size {
            width: if i < 10 { 8000 } else { 800 },
            height: if i < 10 { 6000 } else { 600 },
        };
        let mut batch = Batch::new(Model::SHIPPED, (0..400).map(size).collect());
        let [flat, noise] = looks();
        let holds = |i: usize| if i < 10 { &noise } else { &flat };
        for i in batch.order(40) {
            batch.look(i, holds(i).clone());
        }
        let total = |b: &Batch| b.total(|_| Some(Output::Webp), 80).expected as f64;
        let few = total(&batch);
        (0..400).for_each(|i| batch.look(i, holds(i).clone()));
        let off = few / total(&batch);
        assert!((0.95..1.05).contains(&off), "{off}");
    }

    #[test]
    fn a_thumbnail_does_not_replace_the_image() {
        let mut batch = Batch::new(Model::SHIPPED, library());
        let [flat, noise] = looks();
        let small = Look { scale: 0.3, ..flat };
        let size = |b: &Batch| b.image(0, Output::Webp, 80).unwrap().expected;
        batch.look(0, small.clone());
        let by_thumbnail = size(&batch);
        batch.look(0, noise);
        let whole = size(&batch);
        assert_ne!(by_thumbnail, whole);
        batch.look(0, small);
        assert_eq!(size(&batch), whole);
    }

    #[test]
    fn what_was_seen_goes_with_the_images() {
        let [flat, noise] = looks();
        let mut first = Batch::new(Model::SHIPPED, library());
        first.look(3, noise);
        first.look(5, flat);
        let mut next = Batch::new(
            Model::SHIPPED,
            vec![library()[5], library()[3], library()[9]],
        );
        for (at, from) in [(0, 5), (1, 3), (2, 9), (2, 900)] {
            next.take(at, &first, from);
        }
        let size = |b: &Batch, i| b.image(i, Output::Webp, 80);
        assert_eq!(size(&next, 0), size(&first, 5));
        assert_eq!(size(&next, 1), size(&first, 3));
        let blind = Batch::new(Model::SHIPPED, library());
        assert_ne!(size(&next, 1), size(&blind, 3));
        assert_eq!(size(&next, 2), size(&blind, 9));
    }

    #[test]
    fn an_empty_batch_is_nothing() {
        let mut batch = Batch::new(Model::SHIPPED, Vec::new());
        batch.look(3, looks()[0].clone());
        assert!(batch.order(5).is_empty());
        assert_eq!(batch.total(|_| Some(Output::Png), 80).high, 0);
    }
}
