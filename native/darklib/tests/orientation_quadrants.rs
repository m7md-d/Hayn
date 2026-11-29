//! Orientation through DarkLib's own decode, judged by an independent reader.
//!
//! The inputs are the quadrant images that Apple ImageIO writes
//! (`test_native/orientation_quadrants.swift make`): JPEG, HEIC and AVIF at
//! EXIF orientations 1..=8, plus AVIFs whose irot matches their EXIF tag.
//! Each one DarkLib can decode is transcoded to PNG (no metadata, so the PNG
//! carries no orientation tag and shows its pixels as stored). The PNGs are
//! then judged by `orientation_quadrants.swift check`, not by this test.
//!
//! That one runs only when DARKLIB_ORIENTATION_IN is set (the swift step makes
//! the files); it writes to DARKLIB_ORIENTATION_OUT. The AVIF EXIF test below
//! always runs. See docs/26-ORIENTATION-TESTS.md.

use darklib::engine::codec::{self, Decoded, Target};
use darklib::engine::metadata::isobmff;
use std::{env, fs, path::PathBuf};

/// Hayn IMG-27: an AVIF's EXIF orientation is not what readers apply (HEIF/
/// MIAF: irot/imir only; ImageIO and Google Photos ignore the tag), so decode
/// must leave the pixels as stored when only the EXIF tag says 6. Before the
/// fix DarkLib turned them, and with irot also set, turned them twice.
#[test]
fn avif_exif_orientation_does_not_turn_pixels() {
    // 4×2, four distinct colours left to right in each row: any turn shows.
    let (w, h) = (4u32, 2u32);
    let mut rgba = Vec::new();
    for y in 0..h {
        for x in 0..w {
            rgba.extend_from_slice(&[(x * 60) as u8, (y * 200) as u8, 255 - (x * 60) as u8, 255]);
        }
    }
    let plain = codec::encode(
        &Decoded {
            width: w,
            height: h,
            rgba,
        },
        Target::Avif {
            quality: 100,
            depth: Some(8),
        },
    )
    .unwrap();
    // Little-endian TIFF, IFD0 = Orientation 6.
    let mut tiff = b"II\x2a\x00".to_vec();
    tiff.extend_from_slice(&8u32.to_le_bytes());
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&[0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0]);
    tiff.extend_from_slice(&0u32.to_le_bytes());
    let tagged = isobmff::inject(&plain, Some(&tiff), None, None);
    assert_ne!(tagged, plain, "the EXIF item was added");
    assert_eq!(isobmff::read_orientation(&tagged), None, "no irot/imir");

    let before = codec::decode(&plain, None).unwrap();
    let after = codec::decode(&tagged, None).unwrap();
    assert_eq!(
        (after.width, after.height),
        (w, h),
        "not turned to portrait"
    );
    assert_eq!(after.rgba, before.rgba, "pixels as stored");
}

#[test]
fn transcode_quadrants_to_png() {
    let Ok(input) = env::var("DARKLIB_ORIENTATION_IN") else {
        eprintln!("DARKLIB_ORIENTATION_IN not set; skipped");
        return;
    };
    let out = PathBuf::from(env::var("DARKLIB_ORIENTATION_OUT").expect("DARKLIB_ORIENTATION_OUT"));
    fs::create_dir_all(&out).unwrap();
    let mut done = 0;
    let mut names: Vec<_> = fs::read_dir(&input)
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect();
    names.sort();
    for path in names {
        let name = path.file_name().unwrap().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        let bytes = fs::read(&path).unwrap();
        match codec::transcode(&bytes, Target::Png, None, false) {
            Ok(t) => {
                let stem = name.rsplit_once('.').unwrap().0;
                fs::write(out.join(format!("{stem}.png")), t.bytes).unwrap();
                done += 1;
            }
            // HEIC decode is hardware-only by design; anything else is a failure.
            Err(e) if name.ends_with(".heic") => eprintln!("{name}: {e} (expected)"),
            Err(e) => panic!("{name}: {e}"),
        }
    }
    assert!(done > 0, "no file transcoded from {input}");
    eprintln!("transcoded {done} files to {}", out.display());
}
