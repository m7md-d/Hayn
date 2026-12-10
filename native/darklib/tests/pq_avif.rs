use darklib::engine::{codec, color, inspect, metadata};
use image::RgbaImage;

const SEINE: &[u8] = include_bytes!("fixtures/seine_hdr_rec2020.avif");
const REFERENCE: &[u8] = include_bytes!("fixtures/pq_seine_imageio_sdr.png");
const LIMITED: &[u8] = include_bytes!("fixtures/pq_chart_limited_10.avif");
const GRID: &[u8] = include_bytes!("fixtures/pq_grid_rgb_12.avif");
const FLAT: &[u8] = include_bytes!("fixtures/pq_flat_rgb_12.avif");
const CHART: &[u8] = include_bytes!("fixtures/pq_chart_rgb_12.avif");
const ROTATED: &[u8] = include_bytes!("fixtures/pq_rotated_rgb_12.avif");
const ALPHA: &[u8] = include_bytes!("fixtures/pq_alpha_12.avif");

fn rgba(png: &[u8]) -> RgbaImage {
    image::load_from_memory_with_format(png, image::ImageFormat::Png)
        .unwrap()
        .into_rgba8()
}

fn convert(source: &[u8]) -> RgbaImage {
    rgba(&codec::tone_map_pq_avif(source, None, false).unwrap())
}

#[test]
fn pq_to_srgb_tracks_the_independent_imageio_rendition() {
    let png = codec::tone_map_pq_avif(SEINE, None, false).unwrap();
    let facts = inspect::inspect(&png);
    assert!(!facts.transfer.is_direct_hdr());
    assert_eq!(facts.bit_depth, 8);
    assert_eq!(facts.gain_map, inspect::Presence::Absent);
    assert_eq!(
        metadata::extract(&png).icc,
        color::synthesize_from_cicp(1, 13)
    );
    let (actual, reference) = (rgba(&png), rgba(REFERENCE));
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
    for source in [LIMITED, CHART] {
        let image = convert(source);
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
    assert_eq!(convert(GRID), convert(FLAT));
    let chart = convert(CHART);
    let rotated = convert(ROTATED);
    assert_eq!(rotated.dimensions(), (chart.height(), chart.width()));
    for (x, y, pixel) in chart.enumerate_pixels() {
        assert_eq!(
            rotated.get_pixel(chart.height() - 1 - y, chart.width() - 1 - x),
            pixel
        );
    }
    for (x, _, pixel) in convert(ALPHA).enumerate_pixels() {
        assert_eq!(pixel[3], [0, 64, 128, 255][x as usize / 192]);
    }
}

#[test]
fn pq_refuses_disagreement_with_the_sequence_and_keeps_sdr_opt_in() {
    for source in [SEINE, GRID] {
        let mut conflicting = source.to_vec();
        // Change only the container's range flag. The AV1 payload is untouched.
        let position = conflicting
            .windows(8)
            .position(|v| v == b"colrnclx")
            .unwrap();
        conflicting[position + 14] ^= 0x80;
        assert!(codec::tone_map_pq_avif(&conflicting, None, false).is_err());
    }
    assert!(codec::tone_map_pq_avif(REFERENCE, None, false).is_err());
    assert!(codec::transcode(SEINE, codec::Target::Png, None, false).is_err());
}

#[test]
fn pq_refuses_premultiplied_alpha_and_oversized_decoded_items() {
    use darklib::engine::error::DarkError;

    let premultiplied = include_bytes!("fixtures/pq_premultiplied_12.avif");
    assert!(matches!(
        codec::tone_map_pq_avif(premultiplied, None, false),
        Err(DarkError::Unsupported("premultiplied PQ AVIF"))
    ));

    let mut undersized_header = SEINE.to_vec();
    let ispe = undersized_header
        .windows(4)
        .position(|v| v == b"ispe")
        .unwrap();
    undersized_header[ispe + 8..ispe + 12].copy_from_slice(&1u32.to_be_bytes());
    assert!(codec::tone_map_pq_avif(&undersized_header, None, false).is_err());
}
