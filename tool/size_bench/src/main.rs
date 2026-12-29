//! Bench of size estimation (docs/size-estimation-research/BASELINE.md).
//!
//!   size_bench corpus <dir>               collect and check the test images
//!   size_bench truth <dir> <out.csv>      encode them all: the real sizes
//!   size_bench batches <out.csv>          draw the simulated batches
//!   size_bench cv <model> <dir> <out.csv> out-of-sample predictions of `flat`,
//!                                         `size`, `thumbnail`, `content`,
//!                                         `batch-<looks>`, `thumbnails-<looks>`
//!                                         or `app-<looks>`
//!   size_bench calibrate <dir> <table.rs> write DarkLib's numbers
//!   size_bench score [--locked] <predictions.csv> [<other.csv>]
//!                                         errors; with two files, the change
//!   size_bench cost [--encodes] <dir>     time and peak memory of each stage
//!                                         over a batch of 1000 images
//!
//! `corpus` and HEIC go through macOS's ImageIO (`sips`), so it runs on a Mac.

mod corpus;
mod draw;
mod fit;
mod model;
mod score;

use corpus::Item;
use darklib::api::codec as api;
use darklib::engine::codec::{self, Target};
use darklib::engine::estimate::Content;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::Instant;

pub type Res<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

/// The app's presets (50, 80, 95), its slider's lowest, and one between.
pub const QUALITIES: [u8; 5] = [30, 50, 65, 80, 95];
/// Qualities the model has numbers for.
pub const NODES: [u8; 10] = [1, 10, 30, 50, 57, 65, 80, 90, 95, 100];
/// Qualities between those, to see what is lost there.
pub const BETWEEN: [u8; 5] = [5, 20, 40, 61, 73];
/// `jpeg` is DarkLib's libjpeg-turbo path (Android), `jpeg_ios` ImageIO's.
/// `heic_android` comes from a phone (integration_test/heic_sizes_test.dart).
/// `webp_lossless` is DarkLib's alone: the app does not offer it.
pub const TARGETS: [&str; 9] = [
    "jpeg",
    "jpeg_ios",
    "webp",
    "webp_lossless",
    "avif8",
    "avif10",
    "heic",
    "heic_android",
    "png",
];

fn main() -> Res<()> {
    // The AVIF encoder cuts a picture into as many tiles as there are threads,
    // so the count decides the bytes. 8 as in avif_bench: the S25 Edge's.
    std::env::set_var("RAYON_NUM_THREADS", "8");
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args[..] {
        ["corpus", dir] => corpus::build(Path::new(dir)),
        ["truth", dir, out] => truth(Path::new(dir), out),
        ["batches", out] => score::batches(out),
        ["cv", name, dir, out] => model::cross_validate(name, dir, out),
        ["calibrate", dir, out] => fit::calibrate(&model::samples(dir)?, out),
        ["score", "--locked", ref files @ ..] if !files.is_empty() => score::score(files, true),
        ["score", ref files @ ..] if !files.is_empty() => score::score(files, false),
        ["cost", dir] => cost(dir, false),
        ["cost", "--encodes", dir] => cost(dir, true),
        ["stage", dir, stage, threads] => stage_child(Path::new(dir), stage, threads.parse()?),
        _ => Err("usage: size_bench corpus|truth|batches|cv|score|cost …, see main.rs".into()),
    }
}

pub fn fnv(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf29ce484222325, |h, &b| {
        (h ^ b as u64).wrapping_mul(0x100000001b3)
    })
}

pub fn temp(ext: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    std::env::temp_dir().join(format!("size-bench-{}-{n}.{ext}", std::process::id()))
}

/// ImageIO: `from` as `format` at `quality`, its long edge made `edge`,
/// smaller or larger.
pub fn sips(
    from: &Path,
    format: &str,
    quality: Option<u8>,
    edge: Option<u32>,
    to: &Path,
) -> Res<()> {
    let mut c = Command::new("sips");
    c.args(["-s", "format", format]);
    if let Some(q) = quality {
        c.args(["-s", "formatOptions", &q.to_string()]);
    }
    if let Some(e) = edge {
        c.args(["-Z", &e.to_string()]);
    }
    // sips ends with 0 even when it wrote nothing.
    let _ = std::fs::remove_file(to);
    let out = c.arg(from).arg("--out").arg(to).output()?;
    if !out.status.success() || !to.exists() {
        return Err(format!(
            "sips {}: {}",
            from.display(),
            String::from_utf8_lossy(&out.stderr)
        )
        .into());
    }
    Ok(())
}

/// `f` over `items` on four threads, results in order.
pub fn each<T: Sync, R: Send>(items: &[T], f: impl Fn(&T) -> Res<R> + Sync) -> Res<Vec<R>> {
    let next = AtomicUsize::new(0);
    let done = Mutex::new(Vec::new());
    std::thread::scope(|s| {
        for _ in 0..4 {
            s.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                let Some(item) = items.get(i) else { break };
                let r = f(item);
                done.lock().unwrap().push((i, r));
            });
        }
    });
    let mut done = done.into_inner().unwrap();
    done.sort_by_key(|(i, _)| *i);
    done.into_iter().map(|(_, r)| r).collect()
}

/// The size of `item` as `target`, by the path the app takes for it, with the
/// metadata kept as the app does by default.
fn encoded(dir: &Path, item: &Item, target: &str, quality: u8) -> Res<u64> {
    let through_sips = |format| -> Res<u64> {
        let out = temp(format);
        sips(&item.file(dir), format, Some(quality), None, &out)?;
        let bytes = std::fs::metadata(&out)?.len();
        std::fs::remove_file(&out)?;
        Ok(bytes)
    };
    let source = || std::fs::read(item.readable(dir));
    let darklib = |t: Target| -> Res<u64> {
        Ok(codec::transcode(&source()?, t, None, true)?.bytes.len() as u64)
    };
    match target {
        "heic" => through_sips("heic"),
        "jpeg_ios" => through_sips("jpeg"),
        "jpeg" => {
            if item.format == "jpg" {
                // Progressive and other unusual ones are the platform's.
                if let Ok(out) = api::jpeg_reencode(source()?, quality.into()) {
                    return Ok(out.len() as u64);
                }
            }
            let flat = temp("png");
            std::fs::write(&flat, codec::flatten_on_white(&source()?)?)?;
            let out = codec::png_file_to_jpeg(&flat, quality);
            std::fs::remove_file(&flat)?;
            Ok(out?.len() as u64)
        }
        "webp" => darklib(Target::Webp {
            quality,
            lossless: false,
        }),
        "webp_lossless" => darklib(Target::Webp {
            quality: 100,
            lossless: true,
        }),
        "avif8" | "avif10" => darklib(Target::Avif {
            quality,
            depth: Some(if target == "avif8" { 8 } else { 10 }),
        }),
        "png" => darklib(Target::Png),
        _ => Err(format!("target {target}").into()),
    }
}

/// Encodes what `out` does not have yet. After an encoder changed, delete the
/// file, or its rows.
fn truth(dir: &Path, out: &str) -> Res<()> {
    let items = corpus::read(&dir.join("manifest.csv"))?;
    let known = std::fs::read_to_string(out).unwrap_or_default();
    let known: std::collections::HashMap<&str, &str> = known
        .lines()
        .skip(1)
        .filter_map(|l| l.rsplit_once(','))
        .collect();
    let qualities: std::collections::BTreeSet<u8> =
        NODES.into_iter().chain(BETWEEN).chain(QUALITIES).collect();
    let rows = each(&items, |item| {
        let mut rows = String::new();
        for target in TARGETS {
            let mut last = None;
            for &quality in &qualities {
                let key = format!("{},{target},{quality}", item.id);
                let bytes = match (known.get(key.as_str()), last) {
                    (Some(b), _) => b.parse()?,
                    // One size whatever the quality.
                    (_, Some(b)) if matches!(target, "png" | "webp_lossless") => b,
                    // The phone's row, still to come.
                    _ if target == "heic_android" => continue,
                    _ => encoded(dir, item, target, quality).map_err(|e| format!("{key}: {e}"))?,
                };
                last = Some(bytes);
                rows += &format!("{key},{bytes}\n");
            }
        }
        Ok(rows)
    })?;
    std::fs::write(out, format!("id,target,quality,bytes\n{}", rows.concat()))?;
    println!("{} images measured", items.len());
    Ok(())
}

// ------------------------------------------------------------------- cost

/// Stages an estimate can be built from, over the first `even` batch of 1000
/// images of the pinned `batches.csv`, each in a process of its own so its
/// peak memory is its own.
fn cost(dir: &str, encodes: bool) -> Res<()> {
    println!("| stage | threads | ms per image | s per 1000 | peak MB |\n|---|--:|--:|--:|--:|");
    let me = std::env::current_exe()?;
    for stage in ["open", "read", "header", "decode", "look"] {
        for threads in ["1", "4"] {
            let run = Command::new(&me)
                .args(["stage", dir, stage, threads])
                .output()?;
            if !run.status.success() {
                return Err(String::from_utf8_lossy(&run.stderr).into_owned().into());
            }
            print!("{}", String::from_utf8_lossy(&run.stdout));
        }
    }
    // Encodes: every real image once, one at a time, as the app would.
    if !encodes {
        return Ok(());
    }
    // The phone's encoder is not here.
    for target in TARGETS.into_iter().filter(|t| *t != "heic_android") {
        let run = Command::new(&me)
            .args(["stage", dir, target, "1"])
            .output()?;
        if !run.status.success() {
            return Err(String::from_utf8_lossy(&run.stderr).into_owned().into());
        }
        print!("{}", String::from_utf8_lossy(&run.stdout));
    }
    Ok(())
}

fn peak_mb() -> f64 {
    // SAFETY: getrusage fills the zeroed struct passed.
    let r = unsafe {
        let mut r: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut r);
        r
    };
    // Bytes on Apple systems, KiB elsewhere.
    r.ru_maxrss as f64
        / if cfg!(target_vendor = "apple") {
            1048576.0
        } else {
            1024.0
        }
}

fn stage_child(dir: &Path, stage: &str, threads: usize) -> Res<()> {
    let items = corpus::read(&dir.join("manifest.csv"))?;
    let encode = TARGETS.contains(&stage);
    let batch: Vec<&Item> = if encode {
        items.iter().filter(|i| i.split != "study").collect()
    } else {
        let find = |id: &String| items.iter().find(|i| i.id == *id).ok_or("batch id");
        let batches = score::read_batches()?;
        let big = batches
            .iter()
            .find(|b| b.set == "dev" && b.mix == "even" && b.items.len() == 1000)
            .ok_or("no batch of 1000")?;
        big.items.iter().map(find).collect::<Result<_, _>>()?
    };
    let before = peak_mb();
    let next = AtomicUsize::new(0);
    let failed = Mutex::new(None);
    let start = Instant::now();
    std::thread::scope(|s| {
        for _ in 0..threads {
            s.spawn(|| {
                while let Some(item) = batch.get(next.fetch_add(1, Ordering::Relaxed)) {
                    if let Err(e) = one(dir, item, stage) {
                        *failed.lock().unwrap() = Some(format!("{} {stage}: {e}", item.id));
                    }
                }
            });
        }
    });
    let ms = start.elapsed().as_secs_f64() * 1e3 / batch.len() as f64;
    if let Some(e) = failed.into_inner().unwrap() {
        return Err(e.into());
    }
    let what = if encode {
        format!("encode {stage} q80")
    } else {
        stage.into()
    };
    // sips works in a process of its own, whose memory is not seen here.
    let peak = match stage {
        "heic" | "jpeg_ios" => "not measured".into(),
        _ => format!("{:.0}", peak_mb() - before),
    };
    println!("| {what} | {threads} | {ms:.3} | {ms:.1} | {peak} |");
    Ok(())
}

fn one(dir: &Path, item: &Item, stage: &str) -> Res<()> {
    // HEIC pixels come from the platform; here its decoded PNG stands in.
    let path = item.readable(dir);
    match stage {
        "open" => {
            std::fs::metadata(&path)?;
        }
        "read" => {
            std::hint::black_box(std::fs::read(&path)?);
        }
        "header" => {
            codec::header_dimensions(&std::fs::read(&path)?).ok_or("no size in the header")?;
        }
        "decode" => {
            std::hint::black_box(codec::decode(&std::fs::read(&path)?, None)?);
        }
        "look" => {
            std::hint::black_box(Content::of_file(&std::fs::read(&path)?, 1.0)?);
        }
        target => {
            encoded(dir, item, target, 80)?;
        }
    }
    Ok(())
}
