//! The only way a model is measured: fitted on some scenes, asked about others.

use crate::corpus::{self, Item, MANIFEST};
use crate::score::{median, Truth, PREDICTIONS};
use crate::{each, fit, Res, BETWEEN, NODES, QUALITIES, TARGETS};
use darklib::engine::codec;
use darklib::engine::estimate::model::{features, Model, Output, INPUTS};
use darklib::engine::estimate::{Batch, Content, Look, Size};
use std::collections::{BTreeSet, HashMap};
use std::path::Path;

/// Short sides of the thumbnails a model learns from: a gallery gives what it
/// has. The first is the app's own.
const THUMBNAILS: [u32; 3] = [360, 180, 720];

/// A look, and what the lossy outputs weigh of it at each step: the fit asks
/// for that often.
pub struct Seen {
    pub look: Look,
    features: Vec<[f64; INPUTS]>,
}

impl Seen {
    fn new(look: Look, size: &Size) -> Seen {
        Seen {
            features: fit::features_at(&look, size),
            look,
        }
    }

    pub fn features(&self, size: &Size, to: Output, step: f64) -> [f64; INPUTS] {
        if to.lossless() {
            return features(&self.look, size, to, step);
        }
        self.features[fit::step_index(step)]
    }
}

/// An image, what a model may know of it, and its real sizes.
pub struct Sample {
    pub item: Item,
    pub size: Size,
    pub whole: Seen,
    /// None for an image no larger than they are.
    pub thumbnails: Vec<Seen>,
    /// `sizes[output][&quality]`, outputs as in [`Output::ALL`].
    pub sizes: Vec<HashMap<u8, f64>>,
}

impl Sample {
    pub fn pixels(&self) -> f64 {
        self.item.width as f64 * self.item.height as f64
    }

    /// What the app sees in the gallery's thumbnail.
    fn glance(&self) -> &Look {
        &self.thumbnails.first().unwrap_or(&self.whole).look
    }
}

/// Of `item` with a short side of `edge`, as Android's and iOS's galleries make
/// them for the app: a JPEG at quality 100, colours halved (EXP-048).
fn thumbnail(dir: &Path, item: &Item, edge: u32) -> Res<Vec<u8>> {
    let to = dir.join(format!("thumbnails/{edge}/{}.jpg", item.id));
    if !to.exists() {
        std::fs::create_dir_all(to.parent().ok_or("no folder")?)?;
        let (short, long) = (item.width.min(item.height), item.width.max(item.height));
        let long = (edge as f64 * long as f64 / short as f64).round() as u32;
        let small = codec::decode(&std::fs::read(item.readable(dir))?, Some(long))?;
        let flat = crate::temp("png");
        let png = codec::encode(small, codec::Target::Png)?;
        std::fs::write(&flat, codec::flatten_on_white(&png)?)?;
        let jpeg = codec::png_file_to_jpeg(&flat, 100);
        std::fs::remove_file(&flat)?;
        std::fs::write(&to, jpeg?)?;
    }
    Ok(std::fs::read(to)?)
}

fn target(to: Output) -> &'static str {
    TARGETS[to as usize]
}

pub fn samples(dir: &str) -> Res<Vec<Sample>> {
    let items = corpus::read(Path::new(MANIFEST))?;
    let truth = Truth::read()?;
    each(&items, |item| {
        let dir = Path::new(dir);
        let size = Size {
            width: item.width,
            height: item.height,
        };
        let content = Content::of_file(&std::fs::read(item.readable(dir))?, 1.0)?;
        let thumbnails = THUMBNAILS
            .into_iter()
            .filter(|edge| *edge < item.width.min(item.height))
            .map(|edge| {
                let look = Look::of_thumbnail(&thumbnail(dir, item, edge)?, &size)?;
                Ok(Seen::new(look, &size))
            })
            .collect::<Res<_>>()?;
        let sizes = Output::ALL
            .iter()
            .map(|&to| {
                NODES
                    .into_iter()
                    .chain(BETWEEN)
                    .map(|q| (q, truth.of(&item.id, target(to), q)))
                    .collect()
            })
            .collect();
        Ok(Sample {
            item: item.clone(),
            whole: Seen::new(
                Look {
                    content,
                    scale: 1.0,
                },
                &size,
            ),
            size,
            thumbnails,
            sizes,
        })
    })
}

/// What a model says of an image.
type Say<'a> = &'a dyn Fn(&Sample, Output, u8) -> f64;

/// Writes out-of-sample predictions of `name` to `out`:
/// - `cv`: each dev scene by a fit on the other dev scenes and the study set;
/// - `clear`: each transparent study scene by a fit on all the others;
/// - `transfer`: dev by a fit on the study set alone;
/// - `study`: by a fit on dev alone;
/// - `locked`: by a fit on dev, the study set and the camera's;
/// - `camera`: each camera scene by a fit on all the others but `locked`, and
///   `unseen` by one on no camera scene at all;
/// - `new`: each scene of the `new` images as `cv`, and
///   `fresh`: these images, which came after the model was made, by a fit
///   on all that was there before but `locked`;
/// - `batch`, for `batch-N`: totals after looking at N images, or for
///   `thumbnails-N` at N thumbnails, or for `app-N` at 64 thumbnails and N of
///   those images, as the compress screen does, by a fit on the
///   study set alone, since a batch has images of every dev scene; the
///   `distinct` ones by a fit on the other half of the scenes, and those of
///   `new` as `fresh`; those of `camera` by a fit on no camera scene.
pub fn cross_validate(name: &str, dir: &str, out: &str) -> Res<()> {
    let samples = samples(dir)?;
    let of = |split: &str| -> Vec<&Sample> {
        samples.iter().filter(|s| s.item.split == split).collect()
    };
    let (dev, mut study, locked) = (of("dev"), of("study"), of("locked"));
    let new = of("new");
    let camera = of("camera");
    let without = study.clone();
    study.extend(&camera);
    let before: Vec<&Sample> = dev.iter().chain(&study).copied().collect();
    study.extend(&new);
    let mut rows = String::from(PREDICTIONS);
    rows.push('\n');
    // How many are looked at, and how many of those whole.
    let counts = |prefix: &str| -> Option<usize> { name.strip_prefix(prefix)?.parse().ok() };
    let looks = (counts("batch-").map(|n| (n, n)))
        .or(counts("thumbnails-").map(|n| (n, 0)))
        .or(counts("app-").map(|n| (64, n)));
    if let Some(count) = looks {
        rows += &batches(&samples, &study, "dev", count)?;
        for half in 0..2 {
            let other: Vec<&Sample> = dev
                .iter()
                .chain(&study)
                .filter(|s| crate::score::half_of(&s.item.scene) != half)
                .copied()
                .collect();
            rows += &batches(&samples, &other, &format!("distinct{half}"), count)?;
            rows += &batches(&samples, &other, &format!("mine{half}"), count)?;
        }
        rows += &batches(&samples, &before, "new", count)?;
        let none: Vec<&Sample> = dev.iter().chain(&without).copied().collect();
        rows += &batches(&samples, &none, "camera", count)?;
        return Ok(std::fs::write(out, rows)?);
    }
    let mut ask = |scope: &str, taught: &[&Sample], asked: &[&Sample]| -> Res<()> {
        let mut write = |say: Say| {
            for s in asked {
                for to in Output::ALL {
                    for q in NODES.into_iter().chain(BETWEEN) {
                        let bytes = say(s, to, q);
                        rows += &format!("{scope},{},{},{q},{bytes:.0}\n", s.item.id, target(to));
                    }
                }
            }
        };
        let numbers = fit::fit(taught);
        let mut nodes = Vec::new();
        let model = numbers.model(&mut nodes);
        match name {
            "flat" => {
                // The middle bits per pixel, blind to the picture: a model that
                // does not beat it learned nothing from content.
                let mut middle = HashMap::new();
                for to in Output::ALL {
                    for q in NODES.into_iter().chain(BETWEEN) {
                        let all = taught.iter().map(|s| s.sizes[to as usize][&q] / s.pixels());
                        middle.insert((to as usize, q), median(all.collect()));
                    }
                }
                write(&|s, to, q| middle[&(to as usize, q)] * s.pixels());
            }
            "size" | "thumbnail" | "content" => write(&|s, to, q| {
                let look = match name {
                    "size" => None,
                    "thumbnail" => Some(s.glance()),
                    _ => Some(&s.whole.look),
                };
                model.estimate(look, &s.size, to, q).expected as f64
            }),
            _ => return Err(format!("no model {name}").into()),
        }
        Ok(())
    };
    for scene in dev.iter().map(|s| &s.item.scene).collect::<BTreeSet<_>>() {
        let (asked, mut taught): (Vec<&Sample>, Vec<&Sample>) =
            dev.iter().partition(|s| s.item.scene == *scene);
        taught.extend(&study);
        ask("cv", &taught, &asked)?;
    }
    // No photo of the user's is transparent.
    let clear = without.iter().filter(|s| s.item.alpha);
    for scene in clear.map(|s| &s.item.scene).collect::<BTreeSet<_>>() {
        let (asked, taught): (Vec<&Sample>, Vec<&Sample>) =
            (dev.iter().chain(&study).copied()).partition(|s| s.item.scene == *scene);
        let asked: Vec<&Sample> = asked.into_iter().filter(|s| s.item.alpha).collect();
        ask("clear", &taught, &asked)?;
    }
    ask("transfer", &study, &dev)?;
    ask("study", &dev, &without)?;
    let whole: Vec<&Sample> = dev.iter().chain(&study).copied().collect();
    ask("locked", &whole, &locked)?;
    ask("fresh", &before, &new)?;
    for scene in new.iter().map(|s| &s.item.scene).collect::<BTreeSet<_>>() {
        let (asked, taught): (Vec<&Sample>, Vec<&Sample>) =
            whole.iter().partition(|s| s.item.scene == *scene);
        // The scene `game` has images of `dev` too.
        let asked: Vec<&Sample> = (asked.into_iter())
            .filter(|s| s.item.split == "new")
            .collect();
        ask("new", &taught, &asked)?;
    }
    for scene in camera
        .iter()
        .map(|s| &s.item.scene)
        .collect::<BTreeSet<_>>()
    {
        let (asked, taught): (Vec<&Sample>, Vec<&Sample>) =
            whole.iter().partition(|s| s.item.scene == *scene);
        ask("camera", &taught, &asked)?;
    }
    let blind: Vec<&Sample> = dev.iter().chain(&without).copied().collect();
    ask("unseen", &blind, &camera)?;
    Ok(std::fs::write(out, rows)?)
}

/// Totals of the simulated batches through [`Batch`] itself, and how often
/// its range held the real one.
fn batches(
    samples: &[Sample],
    taught: &[&Sample],
    set: &str,
    looks: (usize, usize),
) -> Res<String> {
    let numbers = fit::fit_with_doubt(taught);
    let mut nodes = Vec::new();
    let model = numbers.model(&mut nodes);
    let by: HashMap<&str, &Sample> = samples.iter().map(|s| (s.item.id.as_str(), s)).collect();
    let mut rows = String::new();
    let mut held: HashMap<&str, (u32, u32)> = HashMap::new();
    for b in crate::score::read_batches()?
        .into_iter()
        .filter(|b| b.set == set)
    {
        let images: Vec<&Sample> = b.items.iter().map(|i| by[i.as_str()]).collect();
        let mut batch = Batch::new(model as Model, images.iter().map(|s| s.size).collect());
        let (count, whole) = looks;
        for (n, at) in batch.order(count).into_iter().enumerate() {
            let image = images[at];
            let look = if n < whole {
                &image.whole.look
            } else {
                image.glance()
            };
            batch.look(at, look.clone());
        }
        for to in Output::ALL {
            for q in QUALITIES {
                let e = batch.total(|_| Some(to), q);
                let real: f64 = images.iter().map(|s| s.sizes[to as usize][&q]).sum();
                let h = held.entry(target(to)).or_default();
                h.0 += (e.low as f64 <= real && real <= e.high as f64) as u32;
                h.1 += 1;
                rows += &format!("batch,{},{},{q},{}\n", b.id, target(to), e.expected);
            }
        }
    }
    let mut held: Vec<_> = held.into_iter().collect();
    held.sort();
    let (yes, all) = held.iter().fold((0, 0), |s, (_, h)| (s.0 + h.0, s.1 + h.1));
    print!(
        "{set}: range held the total in {:.0}%:",
        100.0 * yes as f64 / all as f64
    );
    for (to, (yes, all)) in held {
        print!(" {to} {:.0}%", 100.0 * yes as f64 / all as f64);
    }
    println!();
    Ok(rows)
}
