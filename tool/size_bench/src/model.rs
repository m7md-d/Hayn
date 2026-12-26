//! Models that estimate a size, and the only way they are measured: fitted on
//! some scenes, asked about others.

use crate::corpus::{self, Item, MANIFEST};
use crate::score::{median, Truth};
use crate::{Res, QUALITIES, TARGETS};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

pub trait Model {
    /// Learns from `items` alone. `truth` is only for them.
    fn fit(items: &[&Item], truth: &Truth) -> Self
    where
        Self: Sized;
    fn bytes(&self, item: &Item, target: &str, quality: u8) -> f64;
}

/// Reference: the middle bits per pixel of each target and quality, blind to
/// the picture. A model that does not beat it learned nothing from content.
struct Flat(BTreeMap<(String, u8), f64>);

impl Model for Flat {
    fn fit(items: &[&Item], truth: &Truth) -> Self {
        let mut bpp = BTreeMap::new();
        for target in TARGETS {
            for q in QUALITIES {
                let all = items
                    .iter()
                    .map(|i| truth.of(&i.id, target, q) / (i.width as f64 * i.height as f64))
                    .collect();
                bpp.insert((target.to_owned(), q), median(all));
            }
        }
        Flat(bpp)
    }
    fn bytes(&self, item: &Item, target: &str, quality: u8) -> f64 {
        self.0[&(target.to_owned(), quality)] * item.width as f64 * item.height as f64
    }
}

pub fn cross_validate(name: &str, out: &str) -> Res<()> {
    let rows = match name {
        "flat" => predictions::<Flat>()?,
        _ => return Err(format!("no model {name}").into()),
    };
    Ok(std::fs::write(
        out,
        format!("{}\n{}", crate::score::PREDICTIONS, rows),
    )?)
}

/// `cv`: each dev scene by a fit on the other dev scenes. `transfer`: dev by a
/// fit on the study set. `study` and `locked`: by a fit on all of dev.
fn predictions<M: Model>() -> Res<String> {
    let items = corpus::read(Path::new(MANIFEST))?;
    let truth = Truth::read()?;
    let of = |split: &str| -> Vec<&Item> { items.iter().filter(|i| i.split == split).collect() };
    let (dev, study, locked) = (of("dev"), of("study"), of("locked"));
    let mut rows = String::new();
    let mut ask = |scope: &str, model: &M, items: &[&Item]| {
        for i in items {
            for target in TARGETS {
                for q in QUALITIES {
                    let bytes = model.bytes(i, target, q);
                    rows += &format!("{scope},{},{target},{q},{bytes:.0}\n", i.id);
                }
            }
        }
    };
    for scene in dev.iter().map(|i| &i.scene).collect::<BTreeSet<_>>() {
        let (asked, taught): (Vec<&Item>, Vec<&Item>) = dev.iter().partition(|i| i.scene == *scene);
        ask("cv", &M::fit(&taught, &truth), &asked);
    }
    ask("transfer", &M::fit(&study, &truth), &dev);
    let whole = M::fit(&dev, &truth);
    ask("study", &whole, &study);
    ask("locked", &whole, &locked);
    Ok(rows)
}
