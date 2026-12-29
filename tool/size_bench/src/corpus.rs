//! Collects the test images as files: the user's real ones (`per_images`,
//! never in Git, named only by hash in real.csv), and the study set drawn and
//! derived here for what those lack (12 MP camera photos, alpha, smooth
//! slopes, night noise). Each picture is stored in a source format of its own,
//! since a source's bytes are what the app's estimate reads.

use crate::{draw, each, fnv, sips, Res};
use darklib::engine::codec::{self, Decoded, Target};
use image::imageops::{self, FilterType};
use std::path::{Path, PathBuf};

pub const MANIFEST: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/manifest.csv");
pub const HEADER: &str = "id,class,kind,scene,split,format,width,height,bytes,alpha,fnv";

#[derive(Clone)]
pub struct Item {
    pub id: String,
    pub class: String,
    /// `real`, `simulated` (a real photo enlarged and given noise) or `drawn`.
    pub kind: String,
    /// Images of one scene are never on both sides of a fit.
    pub scene: String,
    /// `dev` and `locked` are the real images, `camera` photos as cameras
    /// write them, and `study` the rest.
    pub split: String,
    pub format: String,
    pub width: u32,
    pub height: u32,
    pub bytes: u64,
    pub alpha: bool,
    pub fnv: String,
}

impl Item {
    pub fn file(&self, dir: &Path) -> PathBuf {
        dir.join("src").join(format!("{}.{}", self.id, self.format))
    }
    /// What DarkLib is given: a HEIC goes to it as the platform's PNG.
    pub fn readable(&self, dir: &Path) -> PathBuf {
        match self.format.as_str() {
            "heic" => dir.join("decoded").join(format!("{}.png", self.id)),
            _ => self.file(dir),
        }
    }
}

pub fn read(path: &Path) -> Res<Vec<Item>> {
    let text = std::fs::read_to_string(path)?;
    let mut lines = text.lines();
    if lines.next() != Some(HEADER) {
        return Err("manifest header".into());
    }
    lines
        .map(|l| {
            let f: Vec<&str> = l.split(',').collect();
            let [id, class, kind, scene, split, format, width, height, bytes, alpha, fnv] = f[..]
            else {
                return Err(format!("manifest row: {l}").into());
            };
            Ok(Item {
                id: id.into(),
                class: class.into(),
                kind: kind.into(),
                scene: scene.into(),
                split: split.into(),
                format: format.into(),
                width: width.parse()?,
                height: height.parse()?,
                bytes: bytes.parse()?,
                alpha: alpha.parse()?,
                fnv: fnv.into(),
            })
        })
        .collect()
}

type Make = Box<dyn Fn() -> Res<Decoded> + Send + Sync>;

struct Plan {
    id: String,
    class: &'static str,
    kind: &'static str,
    scene: String,
    /// The formats it is stored in; one file each.
    formats: Vec<(&'static str, u8)>,
    make: Make,
    /// Copied as it is, instead of encoded.
    file: Option<PathBuf>,
}

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn images_in(dir: &Path, ext: &str) -> Res<Vec<(String, PathBuf)>> {
    let mut out: Vec<_> = std::fs::read_dir(dir)
        .map_err(|e| format!("{}: {e}", dir.display()))?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|e| e == ext))
        .map(|p| {
            let stem = p.file_stem().unwrap_or_default().to_string_lossy();
            (stem.to_lowercase().replace([' ', '_'], "-"), p)
        })
        .collect();
    out.sort();
    Ok(out)
}

fn decoded(path: &Path) -> Res<Decoded> {
    let bytes = std::fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(codec::decode(&bytes, None)?)
}

/// A HEIC or BMP through ImageIO, its long edge made `edge` when given.
fn system(path: &Path, edge: Option<u32>) -> Res<Decoded> {
    let tmp = crate::temp("png");
    sips(path, "png", None, edge, &tmp)?;
    let img = decoded(&tmp);
    std::fs::remove_file(&tmp)?;
    img
}

/// Any size, the picture's proportions.
fn sized(img: Decoded, width: u32) -> Decoded {
    let height = (img.height as u64 * width as u64 / img.width as u64) as u32;
    let buf = image::RgbaImage::from_raw(img.width, img.height, img.rgba).expect("rgba size");
    let out = imageops::resize(&buf, width, height, FilterType::CatmullRom);
    Decoded {
        width,
        height,
        rgba: out.into_raw(),
    }
}

fn window(img: &Decoded, x0: u32, y0: u32, width: u32, height: u32) -> Decoded {
    let rgba = (y0..y0 + height)
        .flat_map(|y| {
            let at = (y * img.width + x0) as usize * 4;
            &img.rgba[at..at + width as usize * 4]
        })
        .copied()
        .collect();
    Decoded {
        width,
        height,
        rgba,
    }
}

fn plans() -> Res<Vec<Plan>> {
    let root = root();
    let mut out: Vec<Plan> = Vec::new();
    let mut add =
        |id: String, class, kind, scene: String, formats: &[(&'static str, u8)], make: Make| {
            out.push(Plan {
                id,
                class,
                kind,
                scene,
                formats: formats.to_vec(),
                make,
                file: None,
            })
        };

    // Photos: LIVE1, at their size and enlarged to 6 MP with a phone's noise,
    // since a phone's photo is soft at pixel level and large.
    let live = root.join("test-data/upscale-research/vendor/fbcnn/testsets/LIVE1_color");
    const DETAILED: [&str; 7] = [
        "bikes",
        "buildings",
        "flowersonih35",
        "rapids",
        "stream",
        "house",
        "paintedhouse",
    ];
    // DarkLib reads no BMP, so the platform hands it a PNG.
    for (i, (name, path)) in images_in(&live, "bmp")?.into_iter().enumerate() {
        let class = if DETAILED.contains(&name.as_str()) {
            "texture"
        } else {
            "photo"
        };
        let scene = format!("live-{name}");
        let read = move || system(&path, None);
        let second = [("png", 0), ("webp", 85), ("heic", 75), ("avif", 75)][i % 4];
        let r = read.clone();
        add(
            format!("live-{name}"),
            class,
            "real",
            scene.clone(),
            &[("jpg", 92), second],
            Box::new(r),
        );
        let grain = [1.0, 2.5, 4.0][i % 3];
        let r = read.clone();
        add(
            format!("phone-{name}"),
            class,
            "simulated",
            scene.clone(),
            &[("jpg", 95), ("heic", 80)],
            Box::new(move || {
                let img = r()?;
                let width = img.width * 4;
                Ok(draw::noisy(sized(img, width), i as u64, 1.0, grain))
            }),
        );
        if i % 3 == 0 {
            add(
                format!("night-{name}"),
                "noisy",
                "simulated",
                scene.clone(),
                &[("jpg", 92), ("heic", 80)],
                Box::new(move || {
                    let img = read()?;
                    let width = img.width * 2;
                    Ok(draw::noisy(
                        sized(img, width),
                        100 + i as u64,
                        0.45,
                        9.0 + i as f32 / 3.0,
                    ))
                }),
            );
        } else if i % 6 == 1 {
            add(
                format!("cutout-{name}"),
                "alpha",
                "real",
                scene,
                &[("png", 0), ("webp", 85)],
                Box::new(move || Ok(draw::disc(read()?))),
            );
        }
    }

    // The one 12 MP photo, and pieces of it at full detail.
    let mill = root.join("test-data/perf-fixtures/photo-12mp.jpg");
    for (i, (x, y)) in [(0, 0), (1984, 0), (0, 1488), (1984, 1488)]
        .into_iter()
        .enumerate()
    {
        let mill = mill.clone();
        add(
            format!("mill-part{i}"),
            "texture",
            "real",
            "mill".into(),
            &[[("jpg", 95), ("heic", 80), ("png", 0), ("webp", 90)][i]],
            Box::new(move || Ok(window(&decoded(&mill)?, x, y, 2048, 1536))),
        );
    }
    for (width, format) in [(1280, ("webp", 80)), (2560, ("jpg", 88))] {
        let mill = mill.clone();
        add(
            format!("mill-{width}"),
            "texture",
            "real",
            "mill".into(),
            &[format],
            Box::new(move || Ok(sized(decoded(&mill)?, width))),
        );
    }

    // macOS's own pictures: smooth shapes at 9 MP, small photos.
    let desktop = Path::new("/System/Library/Desktop Pictures");
    for (i, (name, path)) in images_in(desktop, "heic")?.into_iter().enumerate() {
        let scene = name.split('-').next().unwrap_or(&name).to_owned();
        add(
            format!("desktop-{name}"),
            "gradient",
            "real",
            format!("desktop-{scene}"),
            &[[("heic", 80), ("jpg", 92), ("png", 0)][i % 3]],
            Box::new(move || system(&path, Some(3008))),
        );
    }
    const DRAWN_THERE: [&str; 3] = ["solar-gradients", "the-beach", "the-lake"];
    for (name, path) in images_in(&desktop.join(".thumbnails"), "heic")? {
        let photo = (name.starts_with("big-sur-") || name.starts_with("catalina-"))
            && !["dark", "light", "graphic"]
                .iter()
                .any(|w| name.contains(w));
        if !photo && !DRAWN_THERE.contains(&name.as_str()) {
            continue;
        }
        add(
            format!("small-{name}"),
            if photo { "photo" } else { "illustration" },
            "real",
            format!("small-{name}"),
            &[("jpg", 85)],
            Box::new(move || system(&path, None)),
        );
    }

    // Screens and drawings.
    for (dir, class, scene) in [
        ("docs/screenshots", "screen", ""),
        ("test-data/ui-audit", "screen", ""),
        ("test-data/store_shots/iphone-en", "screen", ""),
        (
            "test-data/store_shots/backgrounds",
            "illustration",
            "backgrounds",
        ),
    ] {
        for (i, (name, path)) in images_in(&root.join(dir), "png")?.into_iter().enumerate() {
            let subject = name.trim_end_matches("-dark").trim_end_matches("-light");
            let scene = if scene.is_empty() {
                format!("screen-{subject}")
            } else {
                scene.into()
            };
            let formats = [("png", 0), ("jpg", 85)];
            add(
                format!("{}-{name}", dir.rsplit('/').next().unwrap_or(dir)),
                class,
                "real",
                scene,
                // Some reach a phone again as a chat's JPEG.
                &formats[..if i % 4 == 0 { 2 } else { 1 }],
                Box::new(move || decoded(&path)),
            );
        }
    }
    for i in 0..8u64 {
        let f = |formats: [(&'static str, u8); 4]| formats[i as usize % 4];
        let mut drawn = |name: &str, class, format, make: Make| {
            add(
                format!("{name}-{i}"),
                class,
                "drawn",
                format!("{name}-{i}"),
                &[format],
                make,
            )
        };
        let png = ("png", 0);
        drawn(
            "screen",
            "screen",
            png,
            Box::new(move || Ok(draw::screen(i, 1170, 2532))),
        );
        drawn(
            "page",
            "screen",
            f([png, ("jpg", 90), png, ("webp", 85)]),
            Box::new(move || Ok(draw::page(20 + i, 1654, 2339))),
        );
        drawn(
            "vector",
            "illustration",
            f([png, ("webp", 90), ("jpg", 90), ("avif", 80)]),
            Box::new(move || Ok(draw::vector(40 + i, 1600 + 200 * i as u32, 2000, false))),
        );
        drawn(
            "slope",
            "gradient",
            f([("jpg", 90), png, ("heic", 80), ("webp", 90)]),
            Box::new(move || Ok(draw::gradient(60 + i, 3000, 2000, (i % 3) as f32 * 0.8))),
        );
        drawn(
            "leaves",
            "texture",
            f([("jpg", 95), ("heic", 80), ("jpg", 88), png]),
            Box::new(move || Ok(draw::texture(80 + i, 4000, 3000, 0.45 + 0.06 * i as f32))),
        );
        drawn(
            "sticker",
            "alpha",
            f([png, ("webp", 90), png, ("avif", 80)]),
            Box::new(move || Ok(draw::vector(100 + i, 512 + 256 * i as u32, 1024, true))),
        );
    }
    // Photos at a camera's full size (CALIBRATION.md says where from), as they
    // are, and a JPEG as the HEIC an iPhone would have made of it.
    let camera = root.join("test-data/camera");
    for ext in ["jpg", "heic", "avif"] {
        for (name, path) in images_in(&camera, ext)? {
            let plan = |id: &str, format, quality, file| Plan {
                id: id.into(),
                class: "photo",
                kind: "camera",
                scene: name.clone(),
                formats: vec![(format, quality)],
                make: Box::new({
                    let path = path.clone();
                    move || decoded(&path)
                }),
                file,
            };
            out.push(plan(&name, ext, 0, Some(path.clone())));
            if ext == "jpg" {
                out.push(plan(&format!("{name}-phone"), "heic", 80, None));
            }
        }
    }
    // Real camera files, copied as they are.
    for (name, file, format) in [
        ("mill-camera", "photo-12mp.jpg", "jpg"),
        ("mill-camera", "photo-12mp.heic", "heic"),
    ] {
        out.push(Plan {
            id: name.into(),
            class: "texture",
            kind: "real",
            scene: "mill".into(),
            formats: vec![(format, 0)],
            make: Box::new(|| Err("copied".into())),
            file: Some(root.join("test-data/perf-fixtures").join(file)),
        });
    }
    Ok(out)
}

pub fn build(dir: &Path) -> Res<()> {
    for sub in ["src", "decoded"] {
        std::fs::create_dir_all(dir.join(sub))?;
    }
    let plans = plans()?;
    let mut items: Vec<Item> = each(&plans, |p| store(dir, p))?
        .into_iter()
        .flatten()
        .collect();
    items.extend(real(dir)?);
    items.sort_by(|a, b| a.id.cmp(&b.id));
    let rows: Vec<String> = items
        .iter()
        .map(|i| {
            format!(
                "{},{},{},{},{},{},{},{},{},{},{}",
                i.id,
                i.class,
                i.kind,
                i.scene,
                i.split,
                i.format,
                i.width,
                i.height,
                i.bytes,
                i.alpha,
                i.fnv
            )
        })
        .collect();
    std::fs::write(
        dir.join("manifest.csv"),
        format!("{HEADER}\n{}\n", rows.join("\n")),
    )?;
    println!("{} images", items.len());
    match read(Path::new(MANIFEST)) {
        Ok(pinned) => {
            let other = items
                .iter()
                .filter(|i| !pinned.iter().any(|p| p.id == i.id && p.fnv == i.fnv))
                .count();
            if other > 0 || pinned.len() != items.len() {
                return Err(format!(
                    "{other} files are not the pinned ones ({} pinned): measure truth again, \
                     results are not comparable with BASELINE.md",
                    pinned.len()
                )
                .into());
            }
            println!("same files as the pinned manifest");
        }
        Err(_) => println!(
            "no pinned manifest: copy {} there",
            dir.join("manifest.csv").display()
        ),
    }
    Ok(())
}

fn store(dir: &Path, plan: &Plan) -> Res<Vec<Item>> {
    let img = match &plan.file {
        Some(_) => None,
        None => Some((plan.make)().map_err(|e| format!("{}: {e}", plan.id))?),
    };
    let mut out = Vec::new();
    for &(format, quality) in &plan.formats {
        let mut item = Item {
            id: format!("{}_{format}", plan.id),
            class: plan.class.into(),
            kind: plan.kind.into(),
            scene: plan.scene.clone(),
            split: if plan.kind == "camera" {
                "camera"
            } else {
                "study"
            }
            .into(),
            format: format.into(),
            width: 0,
            height: 0,
            bytes: 0,
            alpha: false,
            fnv: String::new(),
        };
        let file = item.file(dir);
        if let Some(from) = &plan.file {
            std::fs::copy(from, &file)?;
        } else if let Some(img) = &img {
            write(img, format, quality, &file)?;
        }
        measure(dir, &mut item)?;
        out.push(item);
    }
    Ok(out)
}

/// Fills in what the stored file says of itself.
fn measure(dir: &Path, item: &mut Item) -> Res<()> {
    let file = item.file(dir);
    if item.format == "heic" {
        sips(&file, "png", None, None, &item.readable(dir))?;
    }
    let shown = decoded(&item.readable(dir))?;
    let bytes = std::fs::read(&file)?;
    item.width = shown.width;
    item.height = shown.height;
    item.bytes = bytes.len() as u64;
    item.alpha = shown.rgba.as_chunks::<4>().0.iter().any(|p| p[3] != 255);
    item.fnv = format!("{:016x}", fnv(&bytes));
    Ok(())
}

/// The images of `per_images` that real.csv knows by their bytes.
fn real(dir: &Path) -> Res<Vec<Item>> {
    let table = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/real.csv"))?;
    let mut files = std::collections::HashMap::new();
    for entry in
        std::fs::read_dir(root().join("per_images")).map_err(|e| format!("per_images: {e}"))?
    {
        let path = entry?.path();
        files.insert(format!("{:016x}", fnv(&std::fs::read(&path)?)), path);
    }
    let mut out = Vec::new();
    for row in table.lines().skip(1) {
        let [id, hash, class, scene, split] = row.split(',').collect::<Vec<_>>()[..] else {
            return Err(format!("real.csv row: {row}").into());
        };
        if split == "unused" {
            continue;
        }
        let from = files
            .get(hash)
            .ok_or(format!("per_images lacks {id} ({hash})"))?;
        let format = match std::fs::read(from)?.get(..12).unwrap_or_default() {
            [0xff, 0xd8, ..] => "jpg",
            [0x89, b'P', ..] => "png",
            [.., b'a', b'v', b'i', b'f'] => "avif",
            [_, _, _, _, b'f', b't', b'y', b'p', ..] => "heic",
            _ => return Err(format!("{id}: format").into()),
        };
        let mut item = Item {
            id: format!("{id}_{format}"),
            class: class.into(),
            kind: "real".into(),
            scene: scene.into(),
            split: split.into(),
            format: format.into(),
            width: 0,
            height: 0,
            bytes: 0,
            alpha: false,
            fnv: String::new(),
        };
        std::fs::copy(from, item.file(dir))?;
        measure(dir, &mut item)?;
        out.push(item);
    }
    Ok(out)
}

fn write(img: &Decoded, format: &str, quality: u8, to: &Path) -> Res<()> {
    let bytes = match format {
        "png" => codec::encode(img, Target::Png)?,
        "webp" => codec::encode(
            img,
            Target::Webp {
                quality,
                lossless: false,
            },
        )?,
        "avif" => codec::encode(
            img,
            Target::Avif {
                quality,
                depth: Some(8),
            },
        )?,
        "jpg" | "heic" => {
            let png = crate::temp("png");
            let whole = codec::encode(img, Target::Png)?;
            // Some screenshots carry alpha, which a JPEG cannot.
            let input = if format == "jpg" {
                codec::flatten_on_white(&whole)?
            } else {
                whole
            };
            std::fs::write(&png, input)?;
            let done = if format == "jpg" {
                codec::png_file_to_jpeg(&png, quality)
                    .map_err(Into::into)
                    .and_then(|b| Ok(std::fs::write(to, b)?))
            } else {
                sips(&png, "heic", Some(quality), None, to)
            };
            std::fs::remove_file(&png)?;
            return done;
        }
        _ => return Err("source format".into()),
    };
    Ok(std::fs::write(to, bytes)?)
}
