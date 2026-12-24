//! Bench of DarkLib's AVIF path (docs/avif-research/BASELINE.md).
//!
//!   avif_bench corpus <dir>                 build and check the test images
//!   avif_bench run <dir> <out.csv> [name [speed]]
//!                                           measure (only images named so)
//!   avif_bench score <image.raw> <avif>     PSNR, SSIM, SSIMULACRA2, alpha error of
//!                                           a file another encoder wrote
//!   avif_bench compare <old.csv> <new.csv>  deltas, and BD-rate over quality
//!
//! Every measurement runs in a process of its own (`child`), so its peak
//! memory is its own, and with a fixed thread count, because ravif splits a
//! picture into as many tiles as there are threads: the count decides the
//! bytes as well as the time.

mod metrics;

use darklib::api::avif_sequence::{self, Settings};
use darklib::engine::codec::{self, Decoded, Target};
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::Path;
use std::process::Command;
use std::time::Instant;

type Res<T> = Result<T, Box<dyn std::error::Error>>;

/// The S25 Edge's core count; an iPhone 13 Pro has 6.
const THREADS: &str = "8";
const FRAMES: u32 = 20;
const FRAME_MS: u32 = 100;
const HEADER: &str = "image,op,quality,speed,depth,ms,ms_min,cpu_ms,ginstr,peak_mb,bytes,bpp,psnr,ssim,ssimu2,alpha_err,fnv";

fn main() -> Res<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args[..] {
        ["corpus", dir] => corpus(Path::new(dir)),
        ["run", dir, out] => run(Path::new(dir), out, "", ""),
        ["run", dir, out, only] => run(Path::new(dir), out, only, ""),
        ["run", dir, out, only, speed] => run(Path::new(dir), out, only, speed),
        ["compare", old, new] => compare(old, new),
        ["score", raw, avif] => {
            let shown = codec::decode(&std::fs::read(avif)?, None)?;
            println!("{}", metrics::quality(&load(Path::new(raw))?, &shown)?);
            Ok(())
        }
        ["child", op, input, output, quality, speed, depth, runs] => child(
            op,
            input,
            output,
            quality.parse()?,
            speed.parse()?,
            depth.parse()?,
            runs.parse()?,
        ),
        _ => Err(
            "usage: avif_bench corpus <dir> | run <dir> <csv> [name [speed]] | compare <csv> <csv>"
                .into(),
        ),
    }
}

// ---------------------------------------------------------------- images

/// Raw images: width and height as little-endian u32, then RGBA.
fn load(path: &Path) -> Res<Decoded> {
    let mut b = std::fs::read(path)?;
    let at = |i: usize| u32::from_le_bytes([b[i], b[i + 1], b[i + 2], b[i + 3]]);
    let (width, height) = (at(0), at(4));
    b.drain(..8);
    if b.len() != width as usize * height as usize * 4 {
        return Err("raw image size".into());
    }
    Ok(Decoded {
        width,
        height,
        rgba: b,
    })
}

fn save(path: &Path, img: &Decoded) -> Res<()> {
    let mut b = Vec::with_capacity(img.rgba.len() + 8);
    b.extend(img.width.to_le_bytes());
    b.extend(img.height.to_le_bytes());
    b.extend(&img.rgba);
    Ok(std::fs::write(path, b)?)
}

fn fnv(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf29ce484222325, |h, &b| {
        (h ^ b as u64).wrapping_mul(0x100000001b3)
    })
}

/// `w`×`h` from (x0, y0), mirrored past the edges.
fn window(img: &Decoded, x0: u32, y0: u32, w: u32, h: u32) -> Decoded {
    let mirror = |v: u32, n: u32| {
        let m = v % (2 * n);
        if m < n {
            m
        } else {
            2 * n - 1 - m
        }
    };
    let mut rgba = Vec::with_capacity((w * h * 4) as usize);
    for y in 0..h {
        let row = mirror(y0 + y, img.height);
        for x in 0..w {
            let i = ((row * img.width + mirror(x0 + x, img.width)) * 4) as usize;
            rgba.extend(&img.rgba[i..i + 4]);
        }
    }
    Decoded {
        width: w,
        height: h,
        rgba,
    }
}

/// Sensor-like noise from a generator started at `seed`, each channel on its
/// own: a deviation of about 9 levels, divided by `less`.
fn noisy(mut img: Decoded, seed: u64, less: i32) -> Decoded {
    let mut s = 0x9e3779b97f4a7c15u64.wrapping_mul(seed);
    let mut next = || {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        s
    };
    for p in img.rgba.as_chunks_mut::<4>().0 {
        for c in &mut p[..3] {
            let r = next();
            // Four uniform values summed are close to a normal one.
            let sum: i32 = (0..4).map(|i| (r >> (i * 8) & 31) as i32).sum();
            *c = (*c as i32 + (sum - 62) / (2 * less)).clamp(0, 255) as u8;
        }
    }
    img
}

/// A soft-edged disc: opaque inside, clear outside.
fn disc(mut img: Decoded) -> Decoded {
    let (w, h) = (img.width as i64, img.height as i64);
    let radius = w.min(h) * 45 / 100;
    for (i, p) in img.rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        let (x, y) = (i as i64 % w - w / 2, i as i64 / w - h / 2);
        // Falls from 255 to 0 over the last tenth of the radius, squared.
        let (r2, d2) = (radius * radius, x * x + y * y);
        p[3] = ((r2 - d2) * 255 * 5 / r2).clamp(0, 255) as u8;
    }
    img
}

/// FNV of each image's pixels: a bench on other pixels is not comparable.
const CORPUS: [(&str, u64); 10] = include!("corpus.in");

fn corpus(dir: &Path) -> Res<()> {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let read = |p: &str, edge| -> Res<Decoded> {
        let bytes = std::fs::read(root.join(p)).map_err(|e| format!("{p}: {e}"))?;
        Ok(codec::decode(&bytes, edge)?)
    };
    std::fs::create_dir_all(dir)?;
    const PHOTO: &str = "test-data/perf-fixtures/photo-12mp.jpg";
    std::fs::copy(root.join(PHOTO), dir.join("photo-12mp.jpg"))
        .map_err(|e| format!("{PHOTO}: {e} (tool/test_performance.sh downloads it)"))?;
    let photo = read(PHOTO, None)?;
    let crop = window(&photo, 992, 744, 2048, 1536);
    let small = read(PHOTO, Some(1280))?;
    let images = [
        ("photo_1mp", window(&small, 0, 0, small.width, small.height)),
        ("alpha_1mp", disc(small)),
        ("photo_3mp", window(&crop, 0, 0, 2048, 1536)),
        ("noisy_3mp", noisy(crop, 1, 1)),
        (
            "photo_12mp",
            window(&photo, 0, 0, photo.width, photo.height),
        ),
        ("grid_24mp", window(&photo, 0, 0, 5712, 4284)),
        (
            "screen_photos",
            read("docs/screenshots/library-light.png", None)?,
        ),
        // Two other scenes, small: the only ones the repository holds.
        (
            "paris_tiny",
            read("native/darklib/tests/fixtures/paris_icc_exif_xmp.png", None)?,
        ),
        (
            "seine_tiny",
            read(
                "native/darklib/tests/fixtures/seine_sdr_gainmap_srgb.jpg",
                None,
            )?,
        ),
        (
            "screen_text",
            read("docs/screenshots/settings-dark.png", None)?,
        ),
    ];
    let mut wrong = false;
    for ((name, img), (pinned, want)) in images.iter().zip(CORPUS) {
        assert_eq!(*name, pinned);
        let got = fnv(&img.rgba);
        println!("(\"{name}\", {got:#018x}), // {}x{}", img.width, img.height);
        wrong |= got != want;
        save(&dir.join(format!("{name}.raw")), img)?;
    }
    if wrong {
        return Err(
            "the pixels are not the pinned ones: results are not comparable with BASELINE.md"
                .into(),
        );
    }
    Ok(())
}

// ------------------------------------------------------------ measurement

struct Usage {
    peak_mb: f64,
    cpu_ms: f64,
    ginstr: f64,
}

fn usage() -> Usage {
    // SAFETY: getrusage and proc_pid_rusage fill the zeroed structs passed.
    unsafe {
        let mut r: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut r);
        let ms = |t: libc::timeval| t.tv_sec as f64 * 1e3 + t.tv_usec as f64 / 1e3;
        // Bytes on Apple systems, KiB on Linux and Android.
        let unit = if cfg!(target_vendor = "apple") {
            1048576.0
        } else {
            1024.0
        };
        #[cfg(target_vendor = "apple")]
        let ginstr = {
            let mut i: libc::rusage_info_v4 = std::mem::zeroed();
            libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, (&raw mut i).cast());
            i.ri_instructions as f64 / 1e9
        };
        #[cfg(not(target_vendor = "apple"))]
        let ginstr = 0.0;
        Usage {
            peak_mb: r.ru_maxrss as f64 / unit,
            cpu_ms: ms(r.ru_utime) + ms(r.ru_stime),
            ginstr,
        }
    }
}

/// Runs `work` `runs` times and prints: median ms, fastest ms, CPU ms and
/// giga-instructions per run, and how far the first run raised the peak.
fn measure(runs: u32, mut work: impl FnMut() -> Res<()>) -> Res<()> {
    let before = usage();
    let mut times = Vec::new();
    let mut peak = 0.0;
    for run in 0..runs {
        let t = Instant::now();
        work()?;
        times.push(t.elapsed().as_secs_f64() * 1e3);
        if run == 0 {
            peak = usage().peak_mb - before.peak_mb;
        }
    }
    let after = usage();
    times.sort_by(f64::total_cmp);
    let n = runs as f64;
    println!(
        "{:.1},{:.1},{:.0},{:.2},{:.0}",
        times[times.len() / 2],
        times[0],
        (after.cpu_ms - before.cpu_ms) / n,
        (after.ginstr - before.ginstr) / n,
        peak
    );
    Ok(())
}

fn child(
    op: &str,
    input: &str,
    output: &str,
    quality: u8,
    speed: u8,
    depth: u8,
    runs: u32,
) -> Res<()> {
    let target = Target::AvifAt {
        quality,
        depth: Some(depth),
        speed,
    };
    match op {
        "encode" => {
            let img = load(Path::new(input))?;
            let mut out = Vec::new();
            measure(runs, || {
                out = codec::encode(&img, target)?;
                Ok(())
            })?;
            std::fs::write(output, out)?;
        }
        "decode" => {
            let bytes = std::fs::read(input)?;
            let mut out = None;
            measure(runs, || {
                out = None; // or two pictures would be held
                out = Some(codec::decode(&bytes, None)?);
                Ok(())
            })?;
            save(Path::new(output), &out.ok_or("no run")?)?;
        }
        // The app's call: file bytes in, file bytes out, metadata kept.
        "transcode" => {
            let bytes = std::fs::read(input)?;
            let mut out = Vec::new();
            measure(runs, || {
                out = codec::transcode(&bytes, target, None, true)?.bytes;
                Ok(())
            })?;
            std::fs::write(output, out)?;
        }
        "sequence" => {
            let frames: Vec<String> = (0..FRAMES).map(|i| format!("{input}/{i}.rgba")).collect();
            let max = (63.0 - quality as f64 * 0.5).round().clamp(12.0, 55.0) as u8;
            let settings = Settings {
                width: 720,
                height: 1280,
                speed,
                threads: 6, // as the app: also the tiles of a frame
                min_quantizer: max.saturating_sub(12),
                max_quantizer: max,
            };
            let delays = [FRAME_MS; FRAMES as usize];
            let alpha = format!("{output}.alpha");
            measure(runs, || {
                Ok(avif_sequence::encode(
                    &frames,
                    &delays,
                    &settings,
                    output,
                    &alpha,
                    &mut |_| Ok(()),
                )?)
            })?;
        }
        _ => return Err("unknown op".into()),
    }
    Ok(())
}

fn spawn(
    op: &str,
    input: &Path,
    output: &Path,
    [quality, speed, depth]: [u8; 3],
    runs: u32,
) -> Res<String> {
    let out = Command::new(std::env::current_exe()?)
        .arg("child")
        .arg(op)
        .arg(input)
        .arg(output)
        .args([quality, speed, depth].map(|v| v.to_string()))
        .arg(runs.to_string())
        .env("RAYON_NUM_THREADS", THREADS)
        .output()?;
    if !out.status.success() {
        return Err(format!(
            "{op} {}: {}",
            input.display(),
            String::from_utf8_lossy(&out.stderr)
        )
        .into());
    }
    Ok(String::from_utf8(out.stdout)?.trim().to_string())
}

fn run(dir: &Path, csv: &str, only: &str, only_speed: &str) -> Res<()> {
    let timed = |speed: u8| only_speed.is_empty() || only_speed == speed.to_string();
    let work = std::env::temp_dir().join(format!("avif_bench_{}", std::process::id()));
    std::fs::create_dir_all(&work)?;
    let mut table = format!("{HEADER}\n");
    let mut add = |row: String| {
        println!("{row}");
        table += &row;
        table += "\n";
        std::fs::write(csv, &table)
    };
    println!("{HEADER}");
    for (name, _) in CORPUS.iter().filter(|(name, _)| name.contains(only)) {
        let raw = dir.join(format!("{name}.raw"));
        let source = load(&raw)?;
        let px = source.width as f64 * source.height as f64;
        // The app's three qualities and one more for the BD-rate, at the
        // default level, then its two other levels at the default quality.
        // 8 bits is what the app asks for an 8-bit source (`depthFor`).
        let settings = [
            [50, 9, 8],
            [65, 9, 8],
            [80, 9, 8],
            [95, 9, 8],
            [80, 10, 8],
            [80, 4, 8],
            [80, 9, 10],
            [80, 10, 10],
        ];
        for [quality, speed, depth] in settings.into_iter().filter(|s| timed(s[1])) {
            let (avif, back) = (work.join("out.avif"), work.join("back.raw"));
            let runs = if speed == 4 { 1 } else { 3 };
            let cost = spawn("encode", &raw, &avif, [quality, speed, depth], runs)?;
            let bytes = std::fs::read(&avif)?;
            let size = bytes.len();
            let decode = spawn("decode", &avif, &back, [quality, speed, depth], 5)?;
            let q = metrics::quality(&source, &load(&back)?)?;
            add(format!(
                "{name},encode,{quality},{speed},{depth},{cost},{size},{:.4},{q},{:016x}",
                size as f64 * 8.0 / px,
                fnv(&bytes)
            ))?;
            if speed == 9 {
                add(format!(
                    "{name},decode,{quality},{speed},{depth},{decode},,,,,,,"
                ))?;
            }
        }
    }
    if "transcode_12mp".contains(only) {
        let avif = work.join("out.avif");
        let cost = spawn(
            "transcode",
            &dir.join("photo-12mp.jpg"),
            &avif,
            [80, 9, 8],
            3,
        )?;
        let bytes = std::fs::read(&avif)?;
        add(format!(
            "transcode_12mp,transcode,80,9,8,{cost},{},,,,,,{:016x}",
            bytes.len(),
            fnv(&bytes)
        ))?;
    }
    if "sequence_720p".contains(only) {
        sequence(dir, &work, &mut add)?;
    }
    std::fs::remove_dir_all(&work)?;
    Ok(())
}

/// Twenty 720×1280 frames: a hand-held pan over the photo, with noise of its
/// own in each frame, as from a camera (without it a pan is copied for free).
fn sequence(
    dir: &Path,
    work: &Path,
    add: &mut dyn FnMut(String) -> std::io::Result<()>,
) -> Res<()> {
    let photo = load(&dir.join("photo_12mp.raw"))?;
    let mut frames = Vec::new();
    for i in 0..FRAMES {
        let sway = [0, 1, 3, 4, 3, 1][i as usize % 6];
        let frame = noisy(
            window(&photo, 1500 + i * 5, 800 + i * 2 + sway, 720, 1280),
            i as u64 + 1,
            4,
        );
        std::fs::write(work.join(format!("{i}.rgba")), &frame.rgba)?;
        frames.push(frame);
    }
    for (quality, speed) in [(75, 10), (75, 9), (75, 8)] {
        let ivf = work.join("color.ivf");
        let cost = spawn("sequence", work, &ivf, [quality, speed, 8], 3)?;
        let bytes = std::fs::read(&ivf)?;
        let q = metrics::sequence_quality(&frames, &bytes)?;
        let bpp = bytes.len() as f64 * 8.0 / (720.0 * 1280.0 * FRAMES as f64);
        add(format!(
            "sequence_720p,sequence,{quality},{speed},8,{cost},{},{bpp:.4},{q},{:016x}",
            bytes.len(),
            fnv(&bytes)
        ))?;
    }
    Ok(())
}

// ------------------------------------------------------------- comparison

/// By image, op, quality, speed and depth.
type Rows = BTreeMap<(String, String, u8, u8, u8), Vec<String>>;

fn read_csv(path: &str) -> Res<Rows> {
    let text = std::fs::read_to_string(path)?;
    let mut lines = text.lines();
    if lines.next() != Some(HEADER) {
        return Err(format!("{path}: another column layout").into());
    }
    lines
        .map(|l| {
            let f: Vec<String> = l.split(',').map(str::to_string).collect();
            if f.len() != HEADER.split(',').count() {
                return Err(format!("{path}: bad row {l}").into());
            }
            Ok((
                (
                    f[0].clone(),
                    f[1].clone(),
                    f[2].parse()?,
                    f[3].parse()?,
                    f[4].parse()?,
                ),
                f,
            ))
        })
        .collect()
}

fn compare(old: &str, new: &str) -> Res<()> {
    let (old, new) = (read_csv(old)?, read_csv(new)?);
    let column = |name| HEADER.split(',').position(|h| h == name).expect("a column");
    let num = |row: &[String], name| row[column(name)].parse::<f64>().ok();
    let mut text = String::from("| image | op | q | speed | bits | time | CPU | instr | peak MB | size | SSIMU2 | bytes |\n|---|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|\n");
    const SCORES: [&str; 3] = ["ssimu2", "ssim", "psnr"];
    let mut curves: BTreeMap<&str, [[Vec<(f64, f64)>; 2]; 3]> = BTreeMap::new();
    let mut costs: BTreeMap<(&str, u8), Vec<[f64; 3]>> = BTreeMap::new();
    for (key, a) in &old {
        let Some(b) = new.get(key) else { continue };
        let pct = |name| match (num(a, name), num(b, name)) {
            (Some(x), Some(y)) if x > 0.0 => format!("{:+.1}%", (y / x - 1.0) * 100.0),
            _ => "—".into(),
        };
        let diff = |name| match (num(a, name), num(b, name)) {
            (Some(x), Some(y)) => format!("{:+.2}", y - x),
            _ => "—".into(),
        };
        let fnv = column("fnv");
        let same = if a[fnv].is_empty() {
            "—"
        } else if a[fnv] == b[fnv] {
            "same"
        } else {
            "new"
        };
        writeln!(
            text,
            "| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {same} |",
            key.0,
            key.1,
            key.2,
            key.3,
            key.4,
            pct("ms"),
            pct("cpu_ms"),
            pct("ginstr"),
            diff("peak_mb"),
            pct("bytes"),
            diff("ssimu2"),
        )?;
        let ratio = |name| Some(num(b, name)? / num(a, name)?);
        if let (Some(ms), Some(cpu), Some(instr)) = (ratio("ms"), ratio("cpu_ms"), ratio("ginstr"))
        {
            costs
                .entry((&key.1, key.3))
                .or_default()
                .push([ms, cpu, instr]);
        }
        if key.1 == "encode" && (key.3, key.4) == (9, 8) {
            for (score, c) in SCORES.iter().zip(curves.entry(&key.0).or_default()) {
                let point = |r: &[String]| Some((num(r, score)?, num(r, "bytes")?.ln()));
                if let (Some(x), Some(y)) = (point(a), point(b)) {
                    c[0].push(x);
                    c[1].push(y);
                }
            }
        }
    }
    println!("{text}\n| op, speed | time | CPU | instr |\n|---|--:|--:|--:|");
    for ((op, speed), ratios) in costs {
        let mean = |i: usize| {
            let logs: f64 = ratios.iter().map(|r| r[i].ln()).sum();
            ((logs / ratios.len() as f64).exp() - 1.0) * 100.0
        };
        println!(
            "| {op} {speed} | {:+.1}% | {:+.1}% | {:+.1}% |",
            mean(0),
            mean(1),
            mean(2)
        );
    }
    println!("\nBD-rate at speed 9, 8 bits (negative: smaller at equal quality)\n");
    println!("| image | SSIMU2 | SSIM | PSNR |\n|---|--:|--:|--:|");
    let mut sums = [(0.0, 0); 3];
    for (name, scores) in curves {
        let mut row = format!("| {name} |");
        for ([a, b], sum) in scores.into_iter().zip(&mut sums) {
            match metrics::bd_rate(a, b) {
                Some(rate) => {
                    write!(row, " {rate:+.2}% |")?;
                    *sum = (sum.0 + rate, sum.1 + 1);
                }
                None => row += " — |",
            }
        }
        println!("{row}");
    }
    let mean = sums.map(|(sum, n)| format!("{:+.2}%", sum / f64::from(n.max(1))));
    println!("| **mean** | {} |", mean.join(" | "));
    Ok(())
}
