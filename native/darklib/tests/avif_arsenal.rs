//! The AVIF arsenal of `tool/avif_arsenal.py`: sound files of every unusual
//! kind, and damaged ones (Hayn IMG-55). Run through
//! `tool/hdr_fixtures.py rust`, which generates it. libavif is the
//! independent reader: its verdict and its pictures are what we compare with.

use std::path::PathBuf;

use darklib::engine::codec;

/// Damage outside the picture, which libavif refuses the whole file for: the
/// image decodes, so it is not called damaged.
const PICTURE_WHOLE: &[(&str, &str)] = &[
    ("color_grid_alpha_grid_gainmap_nogrid__", "gain map"),
    ("derived_colr_order__", "gain map"),
    ("seine_hdr_gainmap_srgb__", "gain map"),
    ("seine_sdr_gainmap_srgb__", "gain map"),
    ("libavif_alpha_gainmap_sdr__", "gain map"),
    ("colors_wcg_hdr_rec2020__", "EXIF and XMP"),
    ("seine_hdr_rec2020__", "EXIF and XMP"),
    ("libavif_sequence_3frames__", "the later frames"),
];

/// Not decoded here by design: a clean aperture is left to the platform
/// (Hayn IMG-38).
const REFUSED: &[&str] = &["clean_aperture", "libavif_clap"];

/// Open defects, by tag or name. A file here that comes out right fails the
/// test: the defect is fixed, take it off the list.
const KNOWN_WRONG: &[(&str, &str)] = &[];

struct Entry {
    name: String,
    sound: bool,
    libavif_reads: bool,
    reference: bool,
    tags: Vec<String>,
}

impl Entry {
    fn has(&self, tag: &str) -> bool {
        self.tags.iter().any(|t| t == tag)
    }

    fn bytes(&self) -> Vec<u8> {
        let kind = if self.sound { "sound" } else { "damaged" };
        std::fs::read(root().join(kind).join(format!("{}.avif", self.name))).unwrap()
    }
}

fn root() -> PathBuf {
    std::env::var_os("HAYN_AVIF_ARSENAL")
        .expect("run through: python3 tool/hdr_fixtures.py rust cargo test …")
        .into()
}

fn entries() -> Vec<Entry> {
    let manifest = std::fs::read_to_string(root().join("manifest.tsv")).unwrap();
    let all: Vec<_> = manifest
        .lines()
        .map(|line| {
            let f: Vec<_> = line.split('\t').collect();
            Entry {
                name: f[0].into(),
                sound: f[1] == "sound",
                libavif_reads: f[2] == "1",
                reference: f[3] == "1",
                tags: f[4].split(',').map(Into::into).collect(),
            }
        })
        .collect();
    assert!(all.iter().filter(|e| e.sound).count() > 60);
    assert!(all.iter().filter(|e| !e.sound).count() > 200);
    all
}

#[test]
fn no_sound_file_is_called_damaged() {
    let wrong: Vec<_> = entries()
        .iter()
        .filter(|e| e.sound && codec::avif_damaged(&e.bytes()))
        .map(|e| e.name.clone())
        .collect();
    assert!(wrong.is_empty(), "sound, but called damaged: {wrong:?}");
}

#[test]
fn what_libavif_refuses_is_called_damaged() {
    let mut missed = Vec::new();
    for entry in entries().iter().filter(|e| !e.sound && !e.libavif_reads) {
        let bytes = entry.bytes();
        if codec::avif_damaged(&bytes) {
            continue;
        }
        let whole = PICTURE_WHOLE
            .iter()
            .any(|(prefix, _)| entry.name.starts_with(prefix));
        if !whole {
            missed.push(entry.name.clone());
        }
    }
    assert!(missed.is_empty(), "damaged, but not noticed: {missed:?}");
}

/// Mean difference from libavif's picture, of 255.
fn difference(entry: &Entry, ours: &codec::Decoded) -> f64 {
    let path = root().join("reference").join(format!("{}.png", entry.name));
    let theirs = image::open(path).unwrap().to_rgba8();
    if (ours.width, ours.height) != theirs.dimensions() {
        return 255.0;
    }
    let total: u64 = ours
        .rgba
        .iter()
        .zip(theirs.as_raw())
        .map(|(a, b)| u64::from(a.abs_diff(*b)))
        .sum();
    total as f64 / ours.rgba.len() as f64
}

/// Limited-range grey is stretched to full range like any other image. Other
/// readers show it washed out, so the encoded picture is the reference.
#[test]
fn limited_range_grey_is_expanded() {
    let grey = |name: &str| {
        let path = root().join("sound").join(format!("{name}.avif"));
        codec::decode(&std::fs::read(path).unwrap(), None)
            .unwrap()
            .rgba
    };
    let (full, limited) = (grey("d8_y400"), grey("d8_y400__container_limited"));
    for (f, l) in full.iter().zip(&limited).step_by(4) {
        let wanted = ((f64::from(*f) - 16.0) * 255.0 / 219.0).clamp(0.0, 255.0);
        assert!((f64::from(*l) - wanted).abs() <= 1.0, "{f} gave {l}");
    }
}

/// A sound file decodes to libavif's picture. A box that ends past the file
/// may be refused, for another decoder to take; nothing may come out as
/// another picture.
#[test]
fn sound_files_decode_to_libavifs_picture() {
    let (mut wrong, mut fixed) = (Vec::new(), Vec::new());
    let mut compared = 0;
    for entry in entries().iter().filter(|e| e.sound) {
        let known = KNOWN_WRONG
            .iter()
            .any(|(what, _)| entry.name == *what || entry.has(what));
        let result = match codec::decode(&entry.bytes(), None) {
            Err(_) if entry.has("short_box") || REFUSED.contains(&entry.name.as_str()) => continue,
            Err(e) => Err(e.to_string()),
            Ok(_) if !entry.reference => continue,
            // Chroma upsampling differs a little: 0.6 in 4:2:0.
            Ok(ours) => match difference(entry, &ours) {
                d if d <= 2.0 => Ok(()),
                d => Err(format!("{d:.1} from libavif")),
            },
        };
        compared += 1;
        match result {
            Ok(()) if known => fixed.push(entry.name.clone()),
            Err(e) if !known => wrong.push((entry.name.clone(), e)),
            _ => {}
        }
    }
    assert!(wrong.is_empty(), "{wrong:?}");
    assert!(fixed.is_empty(), "right now, so not KNOWN_WRONG: {fixed:?}");
    assert!(compared > 50, "{compared}");
}
