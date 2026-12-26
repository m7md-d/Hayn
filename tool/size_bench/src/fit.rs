//! Fits DarkLib's estimate model to real sizes. Least squares on ln(size), so
//! being twice too large and twice too small count the same.

use crate::model::Sample;
use crate::{Res, NODES};
use darklib::engine::estimate::model::{
    alpha, features, Model, Node, Output, SourceFacts, Weight, INPUTS,
};
use darklib::engine::estimate::Content;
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
    pub weights: [Weight; 2],
    pub nodes: Vec<Vec<Node>>,
}

impl Numbers {
    pub fn model<'a>(&'a self, nodes: &'a mut Vec<&'a [Node]>) -> Model<'a> {
        nodes.extend(self.nodes.iter().map(Vec::as_slice));
        Model {
            qualities: &NODES,
            weights: &self.weights,
            nodes,
        }
    }
}

/// Bits per pixel, as a logarithm.
fn target(s: &Sample, to: Output, q: usize) -> f64 {
    (s.sizes[to as usize][&NODES[q]] * 8.0 / s.pixels()).ln()
}

pub fn fit(samples: &[&Sample]) -> Numbers {
    let mut nodes: Vec<Vec<Node>> = Output::ALL
        .iter()
        .map(|&to| {
            // A lossless output has one size, written once.
            let count = if to.lossless() { 1 } else { NODES.len() };
            (0..count).map(|q| of_content(samples, to, q)).collect()
        })
        .collect();
    let weights = [false, true].map(|lossless| of_facts(samples, lossless, &mut nodes));
    Numbers { weights, nodes }
}

/// Whether the output writes alpha beside the colours at a cost of its own.
fn adds_alpha(to: Output) -> bool {
    !to.lossless() && !matches!(to, Output::Jpeg | Output::JpegImageIo)
}

/// The step that explains the sizes best, and its weights.
fn of_content(samples: &[&Sample], to: Output, q: usize) -> Node {
    // The colours' numbers come from the opaque images, and what the others
    // take above them is their alpha's.
    let (clear, opaque): (Vec<&Sample>, Vec<&Sample>) = samples.iter().partition(|s| s.item.alpha);
    let mut best = (f64::INFINITY, 0.0, [0.0; INPUTS]);
    for step in steps().take(if to.lossless() { 1 } else { usize::MAX }) {
        let rows = || {
            let row = move |s: &&Sample| (s.features(to, step), target(s, to, q), weight(s));
            opaque.iter().map(row)
        };
        let w = solve(rows());
        let off: f64 = rows()
            .map(|(x, y, k)| k * (x.iter().zip(w).map(|(x, w)| x * w).sum::<f64>() - y).powi(2))
            .sum();
        if off < best.0 {
            best = (off, step, w);
        }
    }
    let (_, step, weights) = best;
    let mut see: Vec<f64> = clear
        .iter()
        // A JPEG has none, and a lossless file is not this regular.
        .filter(|s| adds_alpha(to) && alpha(&s.content) > 0.0)
        .map(|s| {
            let colours: f64 = s
                .features(to, step)
                .iter()
                .zip(weights)
                .map(|(x, w)| x * w)
                .sum();
            (target(s, to, q).exp() - colours.exp()) / alpha(&s.content)
        })
        .collect();
    // The middle: a file that keeps the colours its alpha hides is far off.
    see.sort_by(f64::total_cmp);
    Node {
        step,
        weights,
        see: see.get(see.len() / 2).map_or(0.0, |v| v.max(0.0)),
        facts: [0.0; 2],
        doubt: [0.0; 2],
    }
}

/// One weight for each image that the sizes of every lossy output, or of every
/// lossless one, follow in a line of its own: fits the lines to the weight and
/// the weight to the lines, in turns.
fn of_facts(samples: &[&Sample], lossless: bool, nodes: &mut [Vec<Node>]) -> Weight {
    let inputs = |s: &Sample| -> [f64; 11] {
        let [bits, size] = s.facts.logs();
        let mut x = [0.0; 11];
        x[s.facts.row()] = 1.0;
        x[5 + s.facts.row()] = bits;
        x[10] = size;
        x
    };
    let all: Vec<(Output, usize)> = Output::ALL
        .iter()
        .filter(|o| o.lossless() == lossless)
        .flat_map(|&o| (0..nodes[o as usize].len()).map(move |q| (o, q)))
        .collect();
    let mut lines = vec![[0.0, 1.0]; all.len()];
    let mut w = [0.0; 11];
    let line = |w: &[f64; 11], to, q| {
        solve(samples.iter().map(|s| {
            let z: f64 = inputs(s).iter().zip(w).map(|(x, w)| x * w).sum();
            ([1.0, z], target(s, to, q), weight(s))
        }))
    };
    for _ in 0..20 {
        let pull: f64 = lines.iter().map(|l| l[1] * l[1]).sum();
        w = solve(samples.iter().map(|s| {
            let y: f64 = all
                .iter()
                .zip(&lines)
                .map(|(&(to, q), l)| (target(s, to, q) - l[0]) * l[1])
                .sum();
            (inputs(s), y / pull, weight(s))
        }));
        for (l, &(to, q)) in lines.iter_mut().zip(&all) {
            *l = line(&w, to, q);
        }
    }
    for (to, q) in all {
        nodes[to as usize][q].facts = line(&w, to, q);
    }
    Weight {
        formats: std::array::from_fn(|i| [w[i], w[5 + i]]),
        size: w[10],
    }
}

/// |ln(estimate ÷ real)| of an image, and its weight.
type Miss = (f64, f64);

/// [`fit`], and how far off it is on scenes it has not seen, as
/// [`Node::doubt`] says.
pub fn fit_with_doubt(samples: &[&Sample]) -> Numbers {
    let mut out = fit(samples);
    let folds = 6;
    let fold = |s: &Sample| crate::fnv(s.item.scene.as_bytes()) % folds;
    let mut off: Vec<Vec<[Vec<Miss>; 2]>> = out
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
                    let guesses = [
                        model.from_content(&s.content, &s.facts, to, NODES[q]),
                        model.from_facts(&s.facts, to, NODES[q]),
                    ];
                    for (per, g) in per.iter_mut().zip(guesses) {
                        per.push(((g.expected.max(1) as f64 / real).ln().abs(), weight(s)));
                    }
                }
            }
        }
    }
    for (nodes, off) in out.nodes.iter_mut().zip(off) {
        for (node, off) in nodes.iter_mut().zip(off) {
            let all: f64 = off[1].iter().map(|e| e.1).sum();
            let spread = (off[1].iter().map(|e| e.0 * e.0 * e.1).sum::<f64>() / all).sqrt();
            node.doubt = off.map(|mut e| {
                e.sort_by(|a, b| a.0.total_cmp(&b.0));
                let all: f64 = e.iter().map(|e| e.1).sum();
                let mut sum = 0.0;
                let at = e.iter().find(|e| {
                    sum += e.1;
                    sum >= 0.8 * all
                });
                at.map_or(0.0, |e| e.0 / 1.28)
            });
            node.doubt[1] = spread;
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
         use super::model::{{Node, Weight, INPUTS}};\n\n\
         pub const QUALITIES: [u8; {}] = {:?};\n\n\
         /// Rows: JPEG, HEIC, WebP, AVIF, lossless.\n\
         pub const WEIGHTS: [Weight; 2] = [\n",
        all.len(),
        scenes.len(),
        NODES.len(),
        NODES,
    );
    for w in &n.weights {
        text += "    Weight {\n        formats: [\n";
        for f in &w.formats {
            text += &format!("            [{}],\n", list(f));
        }
        text += &format!("        ],\n        size: {:.4},\n    }},\n", w.size);
    }
    text += "];\n\n";
    text += "const fn node(\n    step: f64,\n    weights: [f64; INPUTS],\n    see: f64,\n    \
             facts: [f64; 2],\n    doubt: [f64; 2],\n) -> Node {\n    \
             Node {\n        step,\n        weights,\n        see,\n        facts,\n        doubt,\n    }\n}\n\n\
             #[rustfmt::skip]\npub const NODES: [&[Node]; 8] = [\n";
    for (to, nodes) in Output::ALL.iter().zip(&n.nodes) {
        text += &format!("    // {to:?}\n    &[\n");
        for v in nodes {
            text += &format!(
                "        node({:.1}, [{}], {:.4}, [{}], [{}]),\n",
                v.step,
                list(&v.weights),
                v.see,
                list(&v.facts),
                list(&v.doubt)
            );
        }
        text += "    ],\n";
    }
    text += "];\n";
    Ok(std::fs::write(out, text)?)
}

pub fn features_at(content: &Content, facts: &SourceFacts) -> Vec<[f64; INPUTS]> {
    // The step tells the lossy outputs apart, and the features do not.
    steps()
        .map(|step| features(content, facts, Output::Jpeg, step))
        .collect()
}

pub fn step_index(step: f64) -> usize {
    ((step + 2.0) * 2.0).round() as usize
}
