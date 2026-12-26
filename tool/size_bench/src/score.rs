//! Errors of predictions against the real sizes, per image and per batch.

use crate::corpus::{self, Item, MANIFEST};
use crate::draw::Rng;
use crate::{Res, TARGETS};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::Path;

pub const PREDICTIONS: &str = "scope,id,target,quality,bytes";
const TRUTH: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/truth.csv");
const BATCHES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/batches.csv");

pub struct Truth(HashMap<(String, String, u8), f64>);

impl Truth {
    pub fn read() -> Res<Self> {
        let text = std::fs::read_to_string(TRUTH).map_err(|e| format!("{TRUTH}: {e}"))?;
        let mut all = HashMap::new();
        for l in text.lines().skip(1) {
            let [id, target, q, bytes] = l.split(',').collect::<Vec<_>>()[..] else {
                return Err(format!("truth row: {l}").into());
            };
            all.insert((id.into(), target.into(), q.parse()?), bytes.parse()?);
        }
        Ok(Truth(all))
    }
    pub fn of(&self, id: &str, target: &str, quality: u8) -> f64 {
        self.0[&(id.to_owned(), target.to_owned(), quality)]
    }
}

pub fn median(v: Vec<f64>) -> f64 {
    quantile(v, 0.5)
}

fn quantile(mut v: Vec<f64>, q: f64) -> f64 {
    if v.is_empty() {
        return f64::NAN;
    }
    v.sort_by(f64::total_cmp);
    let at = q * (v.len() - 1) as f64;
    let (lo, hi) = (at.floor() as usize, at.ceil() as usize);
    v[lo] + (v[hi] - v[lo]) * (at - lo as f64)
}

fn mean(v: &[f64]) -> f64 {
    v.iter().sum::<f64>() / v.len() as f64
}

// ---------------------------------------------------------------- batches

pub struct Batch {
    pub id: String,
    pub set: String,
    pub mix: String,
    /// The first [`PROBES`] are of as many scenes, and no other image of the
    /// batch is of those: an estimator may encode them and correct the rest,
    /// but a real batch holds no copies of what it encoded.
    pub items: Vec<String>,
}

const PROBES: usize = 8;

/// 20 batches for each mix and size, drawn with replacement.
pub fn batches(out: &str) -> Res<()> {
    let items = corpus::read(Path::new(MANIFEST))?;
    let mut text = String::from("batch,set,mix,items\n");
    for set in ["dev", "all"] {
        let real: Vec<&Item> = items
            .iter()
            .filter(|i| i.split == "dev" || set == "all" && i.split == "locked")
            .collect();
        for mix in ["even", "photos", "screens"] {
            for size in [50, 500, 1000] {
                for n in 0..20 {
                    let id = format!("{set}-{mix}-{size}-{n:02}");
                    let mut rng = Rng::new(crate::fnv(id.as_bytes()));
                    let mut picked: Vec<&Item> = Vec::new();
                    let mut probed = BTreeSet::new();
                    while picked.len() < PROBES {
                        let i = real[rng.below(real.len() as u32) as usize];
                        if probed.insert(&i.scene) {
                            picked.push(i);
                        }
                    }
                    let rest: Vec<&&Item> =
                        real.iter().filter(|i| !probed.contains(&i.scene)).collect();
                    let favoured: Vec<&&Item> = rest
                        .iter()
                        .filter(|i| {
                            mix == "photos" && i.class == "photo"
                                || mix == "screens" && i.class == "screen"
                        })
                        .copied()
                        .collect();
                    while picked.len() < size {
                        let from = if !favoured.is_empty() && rng.below(10) < 7 {
                            &favoured
                        } else {
                            &rest
                        };
                        picked.push(from[rng.below(from.len() as u32) as usize]);
                    }
                    let ids: Vec<&str> = picked.iter().map(|i| i.id.as_str()).collect();
                    text += &format!("{id},{set},{mix},{}\n", ids.join(" "));
                }
            }
        }
    }
    // No image twice, as in a library: 100 of half the scenes, for a model
    // fitted on the other half. Each batch leans to other classes.
    for half in 0..2u64 {
        let own: Vec<&Item> = items
            .iter()
            .filter(|i| !["locked", "new"].contains(&i.split.as_str()) && half_of(&i.scene) == half)
            .collect();
        let classes: BTreeSet<&str> = own.iter().map(|i| i.class.as_str()).collect();
        for n in 0..60 {
            let id = format!("distinct{half}-{n:02}");
            let mut rng = Rng::new(crate::fnv(id.as_bytes()));
            let lean: BTreeMap<&str, f32> = classes.iter().map(|c| (*c, rng.unit())).collect();
            // The largest of weighted random keys (Efraimidis and Spirakis).
            let mut keyed: Vec<(f32, &str)> = own
                .iter()
                .map(|i| {
                    let real = if i.split == "dev" { 4.0 } else { 1.0 };
                    let weight = lean[i.class.as_str()].powi(2) * real + 0.01;
                    (rng.unit().max(1e-9).powf(1.0 / weight), i.id.as_str())
                })
                .collect();
            keyed.sort_by(|a, b| b.0.total_cmp(&a.0));
            let ids: Vec<&str> = keyed[..100].iter().map(|k| k.1).collect();
            text += &format!("{id},distinct{half},leaning,{}\n", ids.join(" "));
        }
    }
    // The user's own, whenever they came: 25 of half the scenes, for a model
    // fitted on the other half.
    for half in 0..2u64 {
        let own: Vec<&Item> = items
            .iter()
            .filter(|i| ["dev", "new"].contains(&i.split.as_str()) && half_of(&i.scene) == half)
            .collect();
        for n in 0..60 {
            let id = format!("mine{half}-{n:02}");
            let mut rng = Rng::new(crate::fnv(id.as_bytes()));
            let mut keyed: Vec<(f32, &str)> = own.iter().map(|i| (rng.unit(), &*i.id)).collect();
            keyed.sort_by(|a, b| a.0.total_cmp(&b.0));
            let ids: Vec<&str> = keyed.iter().take(25).map(|k| k.1).collect();
            text += &format!("{id},mine{half},any,{}\n", ids.join(" "));
        }
    }
    // Photos as cameras write them: 15 of the 19.
    let camera: Vec<&Item> = items.iter().filter(|i| i.split == "camera").collect();
    for n in 0..60 {
        let id = format!("camera-{n:02}");
        let mut rng = Rng::new(crate::fnv(id.as_bytes()));
        let mut keyed: Vec<(f32, &str)> = camera.iter().map(|i| (rng.unit(), &*i.id)).collect();
        keyed.sort_by(|a, b| a.0.total_cmp(&b.0));
        let ids: Vec<&str> = keyed.iter().take(15).map(|k| k.1).collect();
        text += &format!("{id},camera,any,{}\n", ids.join(" "));
    }
    // The images that came later, 40 at a time.
    let new: Vec<&Item> = items.iter().filter(|i| i.split == "new").collect();
    for n in 0..60 {
        let id = format!("new-{n:02}");
        let mut rng = Rng::new(crate::fnv(id.as_bytes()));
        let mut keyed: Vec<(f32, &str)> = new.iter().map(|i| (rng.unit(), &*i.id)).collect();
        keyed.sort_by(|a, b| a.0.total_cmp(&b.0));
        let ids: Vec<&str> = keyed.iter().take(40).map(|k| k.1).collect();
        text += &format!("{id},new,any,{}\n", ids.join(" "));
    }
    Ok(std::fs::write(out, text)?)
}

/// Which half of the scenes, for the `distinct` batches.
pub fn half_of(scene: &str) -> u64 {
    crate::fnv(scene.as_bytes()) >> 7 & 1
}

pub fn read_batches() -> Res<Vec<Batch>> {
    std::fs::read_to_string(BATCHES)
        .map_err(|e| format!("{BATCHES}: {e}"))?
        .lines()
        .skip(1)
        .map(|l| {
            let [id, set, mix, items] = l.split(',').collect::<Vec<_>>()[..] else {
                return Err(format!("batch row: {l}").into());
            };
            Ok(Batch {
                id: id.into(),
                set: set.into(),
                mix: mix.into(),
                items: items.split(' ').map(Into::into).collect(),
            })
        })
        .collect()
}

// ------------------------------------------------------------------ score

/// (scope, id, target, quality) → bytes. `batch` rows are a batch's total, for
/// an estimator that is more than the sum of its images.
type Predictions = HashMap<(String, String, String, u8), f64>;

fn read(path: &str) -> Res<Predictions> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    if text.lines().next() != Some(PREDICTIONS) {
        return Err(format!("{path}: header is not {PREDICTIONS}").into());
    }
    let mut all = HashMap::new();
    for l in text.lines().skip(1) {
        let [scope, id, target, q, bytes] = l.split(',').collect::<Vec<_>>()[..] else {
            return Err(format!("{path}: {l}").into());
        };
        let bytes: f64 = bytes.parse()?;
        if !bytes.is_finite() || bytes < 0.0 {
            return Err(format!("{path}: {l}").into());
        }
        all.insert((scope.into(), id.into(), target.into(), q.parse()?), bytes);
    }
    Ok(all)
}

/// One signed relative error, and the scene (or batch) it is resampled by.
struct Error {
    scene: String,
    class: String,
    target: String,
    quality: u8,
    of: f64,
    key: String,
}

fn image_errors(
    p: &Predictions,
    items: &[Item],
    truth: &Truth,
    scope: &str,
    qualities: &[u8],
) -> Res<Vec<Error>> {
    let asked = |i: &&Item| match scope {
        "cv" | "transfer" => i.split == "dev",
        "clear" => i.split == "study" && i.alpha,
        "unseen" => i.split == "camera",
        "fresh" => i.split == "new",
        _ => i.split == scope,
    };
    let mut out = Vec::new();
    for i in items.iter().filter(asked) {
        for t in TARGETS {
            for &q in qualities {
                let key = (scope.to_owned(), i.id.clone(), t.to_owned(), q);
                if let Some(&bytes) = p.get(&key) {
                    out.push(Error {
                        scene: i.scene.clone(),
                        class: i.class.clone(),
                        target: t.into(),
                        quality: q,
                        of: bytes / truth.of(&i.id, t, q) - 1.0,
                        key: format!("{} {t} {q}", i.id),
                    });
                }
            }
        }
    }
    // A model that skips what it finds hard would score better than it is.
    let ids: BTreeSet<&str> = out
        .iter()
        .map(|e| e.key.split(' ').next().unwrap_or(""))
        .collect();
    let targets: BTreeSet<&str> = out.iter().map(|e| e.target.as_str()).collect();
    let whole = items.iter().filter(asked).count();
    if !out.is_empty()
        && (ids.len() != whole || out.len() != whole * targets.len() * qualities.len())
    {
        return Err(format!("{scope}: predictions are missing for some images").into());
    }
    Ok(out)
}

fn batch_errors(p: &Predictions, truth: &Truth, set: &str) -> Res<Vec<Error>> {
    let mut out = Vec::new();
    for b in read_batches()?
        .into_iter()
        .filter(|b| b.set.starts_with(set))
    {
        for t in TARGETS {
            for q in crate::QUALITIES {
                let whole = p.get(&("batch".into(), b.id.clone(), t.into(), q)).copied();
                let each = || {
                    b.items.iter().try_fold(0.0, |sum, id| {
                        let of = |scope: &str| p.get(&(scope.into(), id.clone(), t.into(), q));
                        Some(sum + of("cv").or(of("locked"))?)
                    })
                };
                let Some(bytes) = whole.or_else(each) else {
                    continue;
                };
                let real: f64 = b.items.iter().map(|id| truth.of(id, t, q)).sum();
                out.push(Error {
                    scene: b.id.clone(),
                    class: format!("{} {}", b.mix, b.items.len()),
                    target: t.into(),
                    quality: q,
                    of: bytes / real - 1.0,
                    key: format!("{} {t} {q}", b.id),
                });
            }
        }
    }
    Ok(out)
}

fn row(name: &str, e: &[&Error]) {
    let abs: Vec<f64> = e.iter().map(|e| e.of.abs() * 100.0).collect();
    let signed: Vec<f64> = e.iter().map(|e| e.of * 100.0).collect();
    println!(
        "| {name} | {} | {:.1} | {:.1} | {:.1} | {:.1} | {:+.1} |",
        e.len(),
        mean(&abs),
        median(abs.clone()),
        quantile(abs.clone(), 0.9),
        quantile(abs, 0.95),
        median(signed),
    );
}

fn table(title: &str, errors: &[Error]) {
    if errors.is_empty() {
        return;
    }
    println!(
        "\n### {title}\n\n| | n | MAPE % | median % | P90 % | P95 % | median signed % |\n\
         |---|--:|--:|--:|--:|--:|--:|"
    );
    row("all", &errors.iter().collect::<Vec<_>>());
    type Name = fn(&Error) -> String;
    let ways: [Name; 3] = [
        |e| e.target.clone(),
        |e| format!("quality {}", e.quality),
        |e| e.class.clone(),
    ];
    for way in ways {
        let mut groups: BTreeMap<String, Vec<&Error>> = BTreeMap::new();
        for e in errors {
            groups.entry(way(e)).or_default().push(e);
        }
        for (name, e) in groups {
            row(&name, &e);
        }
    }
}

/// How much `new` changed the mean absolute error, with the 95% range of a
/// bootstrap over scenes: rows of one scene are not independent.
fn change(title: &str, old: &[Error], new: &[Error]) -> Res<()> {
    let before: HashMap<&str, f64> = old.iter().map(|e| (e.key.as_str(), e.of.abs())).collect();
    let mut by: BTreeMap<&str, Vec<f64>> = BTreeMap::new();
    for e in new {
        if let Some(b) = before.get(e.key.as_str()) {
            by.entry(&e.scene)
                .or_default()
                .push((e.of.abs() - b) * 100.0);
        }
    }
    let scenes: Vec<&Vec<f64>> = by.values().collect();
    if scenes.is_empty() {
        return Ok(());
    }
    let mut rng = Rng::new(1);
    let draws: Vec<f64> = (0..2000)
        .map(|_| {
            let picked = (0..scenes.len()).map(|_| scenes[rng.below(scenes.len() as u32) as usize]);
            mean(&picked.flatten().copied().collect::<Vec<_>>())
        })
        .collect();
    let all: Vec<f64> = by.values().flatten().copied().collect();
    println!(
        "- {title}: MAPE {:+.1} points, 95% range {:+.1} to {:+.1} ({} shared rows)",
        mean(&all),
        quantile(draws.clone(), 0.025),
        quantile(draws, 0.975),
        all.len()
    );
    Ok(())
}

pub fn score(files: &[&str], locked: bool) -> Res<()> {
    let items = corpus::read(Path::new(MANIFEST))?;
    let truth = Truth::read()?;
    let mut scopes = vec![
        "cv", "clear", "transfer", "study", "camera", "unseen", "fresh", "new",
    ];
    if locked {
        scopes.push("locked");
    }
    let set = if locked { "all" } else { "dev" };
    let mut seen: Vec<Vec<(String, Vec<Error>)>> = Vec::new();
    for file in files {
        println!(
            "\n## {}",
            Path::new(file)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
        );
        let p = read(file)?;
        let mut all = Vec::new();
        for scope in &scopes {
            all.push((
                format!("images, {scope}"),
                image_errors(&p, &items, &truth, scope, &crate::QUALITIES)?,
            ));
        }
        let others: Vec<u8> = crate::NODES.into_iter().chain(crate::BETWEEN).collect();
        let others: Vec<u8> = others
            .into_iter()
            .filter(|q| !crate::QUALITIES.contains(q))
            .collect();
        all.push((
            "images, cv, other qualities".into(),
            image_errors(&p, &items, &truth, "cv", &others)?,
        ));
        for set in [set, "distinct", "new", "mine", "camera"] {
            all.push((format!("batches, {set}"), batch_errors(&p, &truth, set)?));
        }
        for (title, e) in &all {
            table(title, e);
        }
        seen.push(all);
    }
    if let [old, new] = &seen[..] {
        println!("\n## change\n");
        for ((title, a), (_, b)) in old.iter().zip(new) {
            change(title, a, b)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quantiles_are_interpolated() {
        assert_eq!(quantile(vec![4.0, 1.0, 3.0, 2.0], 0.5), 2.5);
        assert_eq!(quantile(vec![0.0, 10.0], 0.9), 9.0);
    }

    /// No scene is both fitted on and asked about, and a batch holds no copy
    /// of an image an estimator may have encoded.
    #[test]
    fn the_protocol_keeps_scenes_apart() {
        let items = corpus::read(Path::new(MANIFEST)).unwrap();
        let of = |split: &str| -> BTreeSet<&str> {
            items
                .iter()
                .filter(|i| i.split == split)
                .map(|i| i.scene.as_str())
                .collect()
        };
        assert!(of("dev").is_disjoint(&of("locked")));
        assert!(of("new").is_disjoint(&of("locked")));
        let scene: HashMap<&str, &str> = items
            .iter()
            .map(|i| (i.id.as_str(), i.scene.as_str()))
            .collect();
        for b in read_batches().unwrap() {
            if let Some(half) = b.set.strip_prefix("mine") {
                let own = |i: &String| half_of(scene[i.as_str()]).to_string() == half;
                assert!(b.items.iter().all(own), "{}", b.id);
            }
            if !["dev", "all"].contains(&&*b.set) {
                continue;
            }
            let (probes, rest) = b.items.split_at(PROBES);
            let probes: BTreeSet<&str> = probes.iter().map(|i| scene[i.as_str()]).collect();
            assert_eq!(probes.len(), PROBES, "{}", b.id);
            assert!(
                rest.iter().all(|i| !probes.contains(scene[i.as_str()])),
                "{}",
                b.id
            );
        }
    }
}
