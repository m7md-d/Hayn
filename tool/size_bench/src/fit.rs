//! Fits DarkLib's estimate model to real sizes. Least squares on ln(size), so
//! being twice too large and twice too small count the same.

use crate::model::{Sample, Seen};
use crate::{Res, NODES};
use darklib::engine::estimate::model::{
    alpha, features, Look, Model, Node, Output, Reading, Size, INPUTS,
};
use std::collections::BTreeSet;

/// log₂ of the steps tried for each output and quality.
fn steps() -> impl Iterator<Item = f64> {
    (-4..=16).map(|i| i as f64 / 2.0)
}

/// A photo of the user's stands for more libraries than one made here.
fn weight(s: &Sample) -> f64 {
    if s.item.split == "study" {
        1.0
    } else {
        4.0
    }
}

/// Least squares of `y` on `x`, with a trace of ridge so that inputs that say
/// the same do not blow up. Cholesky would do as well; this is Gauss's.
fn solve<const N: usize>(rows: impl Iterator<Item = ([f64; N], f64, f64)>) -> [f64; N] {
    let mut a = [[0.0; N]; N];
    let mut b = [0.0; N];
    for (x, y, w) in rows {
        for i in 0..N {
            for j in 0..N {
                a[i][j] += w * x[i] * x[j];
            }
            b[i] += w * x[i] * y;
        }
    }
    let ridge = (0..N).map(|i| a[i][i]).sum::<f64>() / N as f64 * 1e-6;
    for (i, row) in a.iter_mut().enumerate() {
        row[i] += ridge;
    }
    for i in 0..N {
        let at = (i..N)
            .max_by(|&p, &q| a[p][i].abs().total_cmp(&a[q][i].abs()))
            .unwrap();
        a.swap(i, at);
        b.swap(i, at);
        for r in 0..N {
            if r != i {
                let k = a[r][i] / a[i][i];
                for c in i..N {
                    a[r][c] -= k * a[i][c];
                }
                b[r] -= k * b[i];
            }
        }
    }
    std::array::from_fn(|i| b[i] / a[i][i])
}

/// A model with its numbers.
pub struct Numbers {
    pub nodes: Vec<Vec<Node>>,
}

impl Numbers {
    pub fn model<'a>(&'a self, nodes: &'a mut Vec<&'a [Node]>) -> Model<'a> {
        nodes.extend(self.nodes.iter().map(Vec::as_slice));
        Model {
            qualities: &NODES,
            nodes,
        }
    }
}

/// Bits per pixel, as a logarithm.
fn target(s: &Sample, to: Output, q: usize) -> f64 {
    (s.sizes[to as usize][&NODES[q]] * 8.0 / s.pixels()).ln()
}

pub fn fit(samples: &[&Sample]) -> Numbers {
    let nodes = Output::ALL
        .iter()
        .map(|&to| {
            // A lossless output has one size, written once.
            let count = if to.lossless() { 1 } else { NODES.len() };
            let node = |q| Node {
                looks: [false, true].map(|small| of_looks(samples, small, to, q)),
                size: solve(samples.iter().map(|s| {
                    let x = [1.0, s.size.megapixels().ln()];
                    (x, target(s, to, q), weight(s))
                })),
                doubt: [0.0; 3],
            };
            (0..count).map(node).collect()
        })
        .collect();
    Numbers { nodes }
}

/// Whether the output writes alpha beside the colours at a cost of its own.
fn adds_alpha(to: Output) -> bool {
    !to.lossless() && !matches!(to, Output::Jpeg | Output::JpegImageIo)
}

/// The step that explains the sizes best, and its weights: of the images, or
/// of their thumbnails, which count together as one image.
fn of_looks(samples: &[&Sample], small: bool, to: Output, q: usize) -> Reading {
    // The colours' numbers come from the opaque images, and what the others
    // take above them is their alpha's.
    let (clear, opaque): (Vec<&Sample>, Vec<&Sample>) = samples.iter().partition(|s| s.item.alpha);
    let opaque: Vec<(&Sample, &Seen, f64)> = opaque
        .into_iter()
        .flat_map(|s| {
            let looks = if small {
                &s.thumbnails[..]
            } else {
                std::slice::from_ref(&s.whole)
            };
            let share = weight(s) / looks.len().max(1) as f64;
            looks.iter().map(move |seen| (s, seen, share))
        })
        .collect();
    let mut best = (f64::INFINITY, 0.0, [0.0; INPUTS]);
    for step in steps().take(if to.lossless() { 1 } else { usize::MAX }) {
        let rows = || {
            opaque
                .iter()
                .map(|(s, seen, w)| (seen.features(&s.size, to, step), target(s, to, q), *w))
        };
        let w = solve(rows());
        let off: f64 = rows().map(|(x, y, k)| k * (dot(&x, &w) - y).powi(2)).sum();
        if off < best.0 {
            best = (off, step, w);
        }
    }
    let (_, step, weights) = best;
    let mut see: Vec<f64> = clear
        .iter()
        // A JPEG has none, a thumbnail shows none, and a lossless file is not
        // this regular.
        .filter(|s| !small && adds_alpha(to) && alpha(&s.whole.look.content) > 0.0)
        .map(|s| {
            let colours = dot(&s.whole.features(&s.size, to, step), &weights);
            (target(s, to, q).exp() - colours.exp()) / alpha(&s.whole.look.content)
        })
        .collect();
    // The middle: a file that keeps the colours its alpha hides is far off.
    see.sort_by(f64::total_cmp);
    Reading {
        step,
        weights,
        see: see.get(see.len() / 2).map_or(0.0, |v| v.max(0.0)),
    }
}

fn dot(a: &[f64; INPUTS], b: &[f64; INPUTS]) -> f64 {
    a.iter().zip(b).map(|(a, b)| a * b).sum()
}

/// |ln(estimate ÷ real)| of an image, and its weight.
type Miss = (f64, f64);

/// [`fit`], and how far off it is on scenes it has not seen, as
/// [`Node::doubt`] says.
pub fn fit_with_doubt(samples: &[&Sample]) -> Numbers {
    let mut out = fit(samples);
    let folds = 6;
    let fold = |s: &Sample| crate::fnv(s.item.scene.as_bytes()) % folds;
    let mut off: Vec<Vec<[Vec<Miss>; 3]>> = out
        .nodes
        .iter()
        .map(|n| vec![Default::default(); n.len()])
        .collect();
    for f in 0..folds {
        let (asked, taught): (Vec<&Sample>, Vec<&Sample>) =
            samples.iter().partition(|s| fold(s) == f);
        if asked.is_empty() || taught.is_empty() {
            continue;
        }
        let numbers = fit(&taught);
        let mut nodes = Vec::new();
        let model = numbers.model(&mut nodes);
        for s in asked {
            for (o, per) in off.iter_mut().enumerate() {
                for (q, per) in per.iter_mut().enumerate() {
                    let to = Output::ALL[o];
                    let real = s.sizes[o][&NODES[q]];
                    let mut miss = |kind: usize, look: Option<&Look>, w: f64| {
                        let e = model.estimate(look, &s.size, to, NODES[q]).expected;
                        per[kind].push(((e.max(1) as f64 / real).ln().abs(), w));
                    };
                    miss(0, Some(&s.whole.look), weight(s));
                    for seen in &s.thumbnails {
                        let share = weight(s) / s.thumbnails.len() as f64;
                        miss(1, Some(&seen.look), share);
                    }
                    miss(2, None, weight(s));
                }
            }
        }
    }
    let sum = |e: &[Miss], of: fn(f64) -> f64| e.iter().map(|e| of(e.0) * e.1).sum::<f64>();
    for (nodes, off) in out.nodes.iter_mut().zip(off) {
        for (node, [mut whole, small, size]) in nodes.iter_mut().zip(off) {
            let spread = |e: &[Miss]| (sum(e, |v| v * v) / sum(e, |_| 1.0)).sqrt();
            whole.sort_by(|a, b| a.0.total_cmp(&b.0));
            let all = sum(&whole, |_| 1.0);
            let mut within = 0.0;
            let at = whole.iter().find(|e| {
                within += e.1;
                within >= 0.8 * all
            });
            node.doubt = [
                at.map_or(0.0, |e| e.0 / 1.28),
                spread(&small),
                spread(&size),
            ];
        }
    }
    out
}

/// Writes DarkLib's table from every image there is.
pub fn calibrate(samples: &[Sample], out: &str) -> Res<()> {
    let all: Vec<&Sample> = samples.iter().collect();
    let n = fit_with_doubt(&all);
    let scenes: BTreeSet<&str> = all.iter().map(|s| s.item.scene.as_str()).collect();
    let list = |v: &[f64]| {
        v.iter()
            .map(|v| format!("{v:.4}"))
            .collect::<Vec<_>>()
            .join(", ")
    };
    let mut text = format!(
        "//! Written by `size_bench calibrate` from {} images of {} scenes; do not edit.\n\n\
         #![allow(clippy::approx_constant)]\n\n\
         use super::model::{{Node, Reading, INPUTS}};\n\n\
         pub const QUALITIES: [u8; {}] = {:?};\n\n",
        all.len(),
        scenes.len(),
        NODES.len(),
        NODES,
    );
    text += "const fn reading(step: f64, weights: [f64; INPUTS], see: f64) -> Reading {\n    \
             Reading { step, weights, see }\n}\n\n\
             const fn node(looks: [Reading; 2], size: [f64; 2], doubt: [f64; 3]) -> Node {\n    \
             Node { looks, size, doubt }\n}\n\n\
             #[rustfmt::skip]\npub const NODES: [&[Node]; 9] = [\n";
    for (to, nodes) in Output::ALL.iter().zip(&n.nodes) {
        text += &format!("    // {to:?}\n    &[\n");
        for v in nodes {
            let looks = v.looks.map(|r| {
                format!(
                    "reading({:.1}, [{}], {:.4})",
                    r.step,
                    list(&r.weights),
                    r.see
                )
            });
            text += &format!(
                "        node([\n            {},\n            {},\n        ], [{}], [{}]),\n",
                looks[0],
                looks[1],
                list(&v.size),
                list(&v.doubt)
            );
        }
        text += "    ],\n";
    }
    text += "];\n";
    Ok(std::fs::write(out, text)?)
}

pub fn features_at(look: &Look, size: &Size) -> Vec<[f64; INPUTS]> {
    // The step tells the lossy outputs apart, and the features do not.
    steps()
        .map(|step| features(look, size, Output::Jpeg, step))
        .collect()
}

pub fn step_index(step: f64) -> usize {
    ((step + 2.0) * 2.0).round() as usize
}
