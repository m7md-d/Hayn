//! The source's bit depth from its container (`Facts::bit_depth`, Hayn
//! IMG-23): what "match the source" means when the user picks a depth.
//! Expected values from pillow-heif 1.x (libheif 1.23) and the PNG IHDR as
//! Pillow reads it, not from DarkLib.

use std::path::Path;

use darklib::engine::codec::{self, Decoded, Target};
use darklib::engine::inspect::inspect;

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures")
            .join(name),
    )
    .unwrap()
}

#[test]
fn fixtures_report_their_depth() {
    for (name, depth) in [
        ("apple_heic_10bit_p3.heic", 10),
        ("apple_heic_hlg.heic", 10),
        ("apple_heic_alpha_grid.heic", 8),
        ("android_heifwriter_grid.heic", 8),
        ("libheif_p3_icc.heic", 8),
        ("seine_hdr_rec2020.avif", 10),
        ("color_grid_alpha_grid_gainmap_nogrid.avif", 10),
        ("sofa_grid1x5_420.avif", 8),
        ("abc_color_irot_alpha_irot.avif", 8),
        ("apple_png_p3_icc.png", 8),
        ("apple_gainmap_new.jpg", 8),
        ("pillow_webp_lossy_opaque.webp", 8),
    ] {
        assert_eq!(inspect(&fixture(name)).bit_depth, depth, "{name}");
    }
}

#[test]
fn darklib_avif_reports_the_depth_it_wrote() {
    // Detail, so the speeds have something to code differently.
    let img = Decoded {
        width: 64,
        height: 64,
        rgba: (0..64 * 64u32)
            .flat_map(|i| {
                let (x, y) = (i % 64, i / 64);
                [(x * 4) as u8, (y * 4) as u8, (x * y / 16) as u8, 255]
            })
            .collect(),
    };
    for (depth, want) in [(None, 10), (Some(8), 8), (Some(10), 10)] {
        let avif = codec::encode(&img, Target::Avif { quality: 80, depth }).unwrap();
        assert_eq!(inspect(&avif).bit_depth, want, "{depth:?}");
        // Hayn IMG-74: the other speeds keep the depth and the picture.
        for speed in [4, 9, 10] {
            let at = Target::AvifAt {
                quality: 80,
                depth,
                speed,
            };
            let out = codec::encode(&img, at).unwrap();
            assert_eq!(inspect(&out).bit_depth, want, "{depth:?} speed {speed}");
            let shown = codec::decode(&out, None).unwrap();
            assert_eq!((shown.width, shown.height), (img.width, img.height));
            let off = |(a, b): (&u8, &u8)| a.abs_diff(*b) as usize;
            let total: usize = shown.rgba.iter().zip(&img.rgba).map(off).sum();
            assert!(total < 3 * img.rgba.len(), "speed {speed}: {total}");
            assert_eq!(out == avif, speed == 9, "9 is Avif's own speed");
        }
    }
}

/// Hayn IMG-79: at speed 10 a 10-bit picture's last rows, below its last whole
/// 64-row superblock, came out blurred (a mean error of 18 where the rows
/// above had 4).
#[test]
fn the_fastest_ten_bit_encode_keeps_the_last_rows() {
    let photo = codec::decode(&fixture("seine_sdr_gainmap_srgb.jpg"), None).unwrap();
    let (w, h) = (photo.width as usize, photo.height as usize);
    let whole = h / 64 * 64;
    assert_ne!(whole, h);
    let target = Target::AvifAt {
        quality: 80,
        depth: Some(10),
        speed: 10,
    };
    let shown = codec::decode(&codec::encode(&photo, target).unwrap(), None).unwrap();
    let error = |rows: std::ops::Range<usize>| {
        let bytes = rows.start * w * 4..rows.end * w * 4;
        let pairs = photo.rgba[bytes.clone()].iter().zip(&shown.rgba[bytes]);
        let sum: usize = pairs.map(|(a, b)| a.abs_diff(*b) as usize).sum();
        sum as f64 / (rows.len() * w * 3) as f64
    };
    let (above, last) = (error(whole - 64..whole), error(whole..h));
    assert!(last < 1.5 * above, "{last:.1} against {above:.1} above");
}

/// Hayn EXP-002: the fast speeds split a block that the picture's edge cuts
/// until it fits. A size that breaks that shifts everything coded after it.
#[test]
fn the_fast_speeds_keep_pictures_of_any_size() {
    let photo = codec::decode(&fixture("seine_sdr_gainmap_srgb.jpg"), None).unwrap();
    let sizes = [
        (1, 1),
        (7, 5),
        (9, 17),
        (31, 33),
        (65, 127),
        (130, 66),
        (257, 71),
    ];
    for (width, height) in sizes {
        let rows = photo.rgba.chunks_exact(photo.width as usize * 4);
        let img = Decoded {
            width,
            height,
            rgba: rows
                .take(height as usize)
                .flat_map(|row| &row[..width as usize * 4])
                .copied()
                .collect(),
        };
        for (speed, depth) in [(9, 8), (9, 10), (10, 8), (10, 10)] {
            let target = Target::AvifAt {
                quality: 80,
                depth: Some(depth),
                speed,
            };
            let shown = codec::decode(&codec::encode(&img, target).unwrap(), None).unwrap();
            assert_eq!((shown.width, shown.height), (width, height));
            let pairs = img.rgba.iter().zip(&shown.rgba);
            let off: usize = pairs.map(|(a, b)| a.abs_diff(*b) as usize).sum();
            let mean = off as f64 / img.rgba.len() as f64;
            assert!(
                mean < 6.0,
                "{width}x{height} speed {speed} {depth} bits: {mean:.1}"
            );
        }
    }
}

#[test]
fn unreadable_is_zero() {
    assert_eq!(inspect(b"not an image at all").bit_depth, 0);
}

/// EXP-009: what is transparent keeps its edges at the fast speeds, whatever
/// quality the colours were asked for.
#[test]
fn the_fast_speeds_keep_sharp_transparency() {
    let (width, height) = (256u32, 192u32);
    // Hard-edged one and two pixel lines, as text and icons have.
    let alpha = |i: usize| -> u8 {
        let (x, y) = (i % 256, i / 256);
        if x % 23 < 2 || (x + y) % 31 == 0 {
            255
        } else {
            0
        }
    };
    let rgba = (0..(width * height) as usize)
        .flat_map(|i| [40, 90, 200, alpha(i)])
        .collect();
    let source = Decoded {
        width,
        height,
        rgba,
    };
    for speed in [9, 10] {
        let target = Target::AvifAt {
            quality: 50,
            depth: Some(8),
            speed,
        };
        let back = codec::decode(&codec::encode(&source, target).unwrap(), None).unwrap();
        let worst = (0..(width * height) as usize)
            .map(|i| back.rgba[i * 4 + 3].abs_diff(alpha(i)))
            .max()
            .unwrap();
        println!("speed {speed}: worst alpha error {worst}");
        assert!(worst <= 16, "speed {speed}: alpha off by {worst}");
    }
}
