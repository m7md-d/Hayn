use std::{env, fs, path::PathBuf};

use darklib::engine::{codec, color, inspect, metadata};
use image::RgbaImage;

const SEINE: &[u8] = include_bytes!("fixtures/seine_hdr_rec2020.avif");

fn fixture(name: &str) -> Vec<u8> {
    let root = env::var_os("HAYN_HDR_FIXTURES").expect(
        "Run the Rust tests through python3 tool/hdr_fixtures.py rust cargo test --manifest-path native/darklib/Cargo.toml --locked",
    );
    let path = PathBuf::from(root).join(name);
    fs::read(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

fn rgba(png: &[u8]) -> RgbaImage {
    image::load_from_memory_with_format(png, image::ImageFormat::Png)
        .unwrap()
        .into_rgba8()
}

fn convert(source: &[u8]) -> RgbaImage {
    rgba(&codec::tone_map_pq_avif(source, None, false).unwrap())
}

#[test]
fn pq_to_srgb_is_eight_bit_without_a_gain_map() {
    let png = codec::tone_map_pq_avif(SEINE, None, false).unwrap();
    let facts = inspect::inspect(&png);
    assert!(!facts.transfer.is_direct_hdr());
    assert_eq!(facts.bit_depth, 8);
    assert_eq!(facts.gain_map, inspect::Presence::Absent);
    assert_eq!(
        metadata::extract(&png).icc,
        color::synthesize_from_cicp(1, 13)
    );
}

#[cfg(target_os = "macos")]
#[test]
fn pq_to_srgb_tracks_the_independent_imageio_rendition() {
    let (actual, reference) = (convert(SEINE), rgba(&fixture("pq_seine_imageio_sdr.png")));
    assert_eq!(actual.dimensions(), reference.dimensions());
    let error: f64 = actual
        .pixels()
        .zip(reference.pixels())
        .flat_map(|(a, b)| {
            (0..3).map(move |channel| (f64::from(a[channel]) - f64::from(b[channel])).powi(2))
        })
        .sum();
    let mse = error / f64::from(actual.width() * actual.height() * 3);
    let psnr = 10.0 * (255.0f64.powi(2) / mse).log10();
    assert!(psnr > 26.0, "PQ rendition scored {psnr} dB");
}

#[test]
fn pq_retains_highlights_in_limited_range_yuv_and_full_range_rgb() {
    for name in ["pq_chart_limited_10.avif", "pq_chart_rgb_12.avif"] {
        let image = convert(&fixture(name));
        let levels: Vec<_> = (0..16)
            .map(|i| {
                let p = image.get_pixel(image.width() * (2 * i + 1) / 32, image.height() / 4);
                assert_eq!(p[0], p[1]);
                assert_eq!(p[1], p[2]);
                p[0]
            })
            .collect();
        assert!(levels.windows(2).all(|levels| levels[0] < levels[1]));
        assert!(levels[15] > 240);
    }
}

#[test]
fn pq_twelve_bit_grid_orientation_and_alpha_match_the_source_geometry() {
    assert_eq!(
        convert(&fixture("pq_grid_rgb_12.avif")),
        convert(&fixture("pq_flat_rgb_12.avif"))
    );
    let chart = convert(&fixture("pq_chart_rgb_12.avif"));
    let rotated = convert(&fixture("pq_rotated_rgb_12.avif"));
    assert_eq!(rotated.dimensions(), (chart.height(), chart.width()));
    for (x, y, pixel) in chart.enumerate_pixels() {
        assert_eq!(
            rotated.get_pixel(chart.height() - 1 - y, chart.width() - 1 - x),
            pixel
        );
    }
    for (x, _, pixel) in convert(&fixture("pq_alpha_12.avif")).enumerate_pixels() {
        assert_eq!(pixel[3], [0, 64, 128, 255][x as usize / 192]);
    }
}

#[test]
fn pq_refuses_disagreement_with_the_sequence_and_keeps_sdr_opt_in() {
    let grid = fixture("pq_grid_rgb_12.avif");
    for source in [SEINE, grid.as_slice()] {
        let mut conflicting = source.to_vec();
        // Change only the container's range flag. The AV1 payload is untouched.
        let position = conflicting
            .windows(8)
            .position(|v| v == b"colrnclx")
            .unwrap();
        conflicting[position + 14] ^= 0x80;
        assert!(codec::tone_map_pq_avif(&conflicting, None, false).is_err());
    }
    let sdr = include_bytes!("fixtures/libavif_clap.avif");
    assert!(codec::tone_map_pq_avif(sdr, None, false).is_err());
    assert!(codec::transcode(SEINE, codec::Target::Png, None, false).is_err());
}

// libavif 1.3.0 (Ubuntu 26.04, aom 3.13.1) writes the PQ charts' AV1
// sequence headers without a colour description (CICP 2/2/2) and leaves
// 9/16/0 and 9/16/9 to the container's `colr`. The container governs: the
// files decode as the charts libavif 1.4 writes with both described, by the
// container's matrix (identity RGB, BT.2020 YUV), not refused or read as YUV.
// The lossless RGB chart matches exactly (with the stream's unspecified
// matrix it was off by up to 216, mean 39.5); the lossy YUV one carries the
// two aom versions' encoding noise (measured worst 34, mean 0.32).
#[test]
fn pq_stream_without_colour_follows_the_container() {
    for (unspecified, described, worst_allowed, mean_allowed) in [
        (
            &include_bytes!("fixtures/libavif130_pq_rgb_unspecified_stream.avif")[..],
            "pq_chart_rgb_12.avif",
            0,
            0.0,
        ),
        (
            &include_bytes!("fixtures/libavif130_pq_yuv_unspecified_stream.avif")[..],
            "pq_chart_limited_10.avif",
            48,
            1.0,
        ),
    ] {
        let (actual, reference) = (convert(unspecified), convert(&fixture(described)));
        assert_eq!(actual.dimensions(), reference.dimensions(), "{described}");
        let diffs: Vec<u8> = actual
            .pixels()
            .zip(reference.pixels())
            .flat_map(|(a, b)| (0..4).map(move |c| a[c].abs_diff(b[c])))
            .collect();
        let worst = *diffs.iter().max().unwrap();
        let mean = diffs.iter().map(|&d| f64::from(d)).sum::<f64>() / diffs.len() as f64;
        assert!(
            worst <= worst_allowed && mean <= mean_allowed,
            "{described}: worst {worst}, mean {mean:.3}"
        );
    }
}

#[test]
fn pq_unpremultiplies_before_tone_mapping() {
    let premultiplied = convert(&fixture("pq_premultiplied_12.avif"));
    let straight = convert(&fixture("pq_alpha_12.avif"));
    assert_eq!(premultiplied.dimensions(), straight.dimensions());
    for (x, y, pixel) in premultiplied.enumerate_pixels() {
        let reference = straight.get_pixel(x, y);
        assert_eq!(pixel[3], reference[3]);
        if pixel[3] == 0 {
            assert_eq!(pixel.0, [0; 4]);
        } else {
            for channel in 0..3 {
                assert!(
                    pixel[channel].abs_diff(reference[channel]) <= 2,
                    "({x}, {y}) {pixel:?} differs from {reference:?}"
                );
            }
        }
    }
}

#[test]
fn pq_refuses_oversized_decoded_items() {
    let mut undersized_header = SEINE.to_vec();
    let ispe = undersized_header
        .windows(4)
        .position(|v| v == b"ispe")
        .unwrap();
    undersized_header[ispe + 8..ispe + 12].copy_from_slice(&1u32.to_be_bytes());
    assert!(codec::tone_map_pq_avif(&undersized_header, None, false).is_err());
}
