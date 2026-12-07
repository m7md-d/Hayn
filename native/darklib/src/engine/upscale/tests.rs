use super::*;

const GOLDEN: &[u8] = include_bytes!("../../../tests/fixtures/upscale_fallin_45x41_rgb.bin");
const ANIMATED_AVIF: &[u8] =
    include_bytes!("../../../tests/fixtures/libavif_sequence_3frames.avif");
const HDR_JPEG: &[u8] = include_bytes!("../../../tests/fixtures/apple_gainmap_new.jpg");
const SDR_HEIC: &[u8] = include_bytes!("../../../tests/fixtures/libheif_p3_nclx.heic");

fn fixture(width: u32, height: u32, alpha: bool) -> Decoded {
    let mut rgba = Vec::new();
    for y in 0..height {
        for x in 0..width {
            for c in 0..3 {
                rgba.push((31 * x + 17 * y + 53 * c + x * y % 23) as u8);
            }
            rgba.push(if alpha && x < width / 2 { 0 } else { 255 });
        }
    }
    Decoded {
        width,
        height,
        rgba,
    }
}

#[test]
fn fallin_matches_onnx_runtime_on_odd_rgba_dimensions() {
    let pixels = fixture(45, 41, true);
    let png = codec::encode(&pixels, Target::Png).unwrap();
    let output = codec::decode(&run(&png, None, &AtomicBool::new(false)).unwrap(), None).unwrap();
    assert_eq!((output.width, output.height), (90, 82));
    let actual_rgb = output
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .flat_map(|pixel| pixel[..3].iter().copied());
    assert!(actual_rgb
        .zip(GOLDEN)
        .all(|(actual, &reference)| actual.abs_diff(reference) <= 1));
    for row in output.rgba.as_chunks::<{ 90 * 4 }>().0 {
        assert_eq!(row[3], 0);
        assert_eq!(row[90 * 4 - 1], 255);
        assert!(row
            .as_chunks::<4>()
            .0
            .iter()
            .any(|pixel| (1..255).contains(&pixel[3])));
    }
}

#[test]
fn fallin_pads_tiny_axes_and_keeps_exact_dimensions() {
    let png = codec::encode(&fixture(1, 7, false), Target::Png).unwrap();
    let output = run(&png, None, &AtomicBool::new(false)).unwrap();
    assert_eq!(codec::header_dimensions(&output), Some((2, 14)));
}

struct Triple;

impl Backend for Triple {
    fn geometry(&self) -> Geometry {
        Geometry {
            scale: 3,
            tile: 4,
            overlap: 2,
            workspace_bytes: 0,
        }
    }

    fn upscale_rgb(&self, width: u32, height: u32, rgb: &[u8]) -> Result<Vec<u8>> {
        let mut output = Vec::new();
        for y in 0..height * 3 {
            for x in 0..width * 3 {
                let i = ((y / 3 * width + x / 3) * 3) as usize;
                output.extend_from_slice(&rgb[i..i + 3]);
            }
        }
        Ok(output)
    }
}

#[test]
fn replacement_backend_sets_scale_and_owns_tiles_across_the_image() {
    let source = fixture(17, 13, false);
    let png = codec::encode(&source, Target::Png).unwrap();
    let output = run_with(&png, None, &AtomicBool::new(false), &Triple).unwrap();
    let pixels = codec::decode(&output, None).unwrap();
    assert_eq!((pixels.width, pixels.height), (51, 39));
    for y in 0..pixels.height {
        for x in 0..pixels.width {
            let output = ((y * pixels.width + x) * 4) as usize;
            let input = ((y / 3 * source.width + x / 3) * 4) as usize;
            assert_eq!(
                pixels.rgba[output..output + 4],
                source.rgba[input..input + 4]
            );
        }
    }
}

#[test]
fn bakes_orientation_and_carries_color_profile_without_stale_geometry() {
    use image::{codecs::png::PngEncoder, ImageEncoder};
    let pixels = fixture(17, 13, false);
    let icc = super::super::color::synthesize_from_cicp(12, 13).unwrap();
    let exif = super::super::metadata::exif::orientation_only(6).unwrap();
    let mut png = Vec::new();
    let mut writer = PngEncoder::new(&mut png);
    writer.set_exif_metadata(exif).unwrap();
    writer.set_icc_profile(icc.clone()).unwrap();
    writer
        .write_image(&pixels.rgba, 17, 13, image::ExtendedColorType::Rgba8)
        .unwrap();
    assert_eq!(inspect(&png).orientation, 6);
    let output = run_with(&png, None, &AtomicBool::new(false), &Triple).unwrap();
    assert_eq!(codec::header_dimensions(&output), Some((39, 51)));
    let tags = metadata::extract(&output);
    assert_eq!(tags.icc, Some(icc));
    assert!(tags.exif.is_none());
}

#[test]
fn refuses_animated_hdr_and_oversized_sources_before_inference() {
    assert!(matches!(plan(ANIMATED_AVIF), Err(Failure::Animated)));
    assert!(matches!(plan(HDR_JPEG), Err(Failure::Hdr)));
    let oversized = codec::encode(&fixture(4097, 1024, false), Target::Png).unwrap();
    assert!(matches!(plan(&oversized), Err(Failure::TooLarge)));
}

#[test]
fn requires_a_matching_platform_rendition_for_heic() {
    let plan = plan(SDR_HEIC).unwrap();
    assert!(plan.platform_decode);
    let cancelled = AtomicBool::new(false);
    assert_eq!(run(SDR_HEIC, None, &cancelled), Err(Failure::Unsupported));
    let wrong = codec::encode(&fixture(2, 2, false), Target::Png).unwrap();
    assert_eq!(run(SDR_HEIC, Some(&wrong), &cancelled), Err(Failure::Read));
}

#[test]
fn skips_inference_when_cancelled() {
    let source = codec::encode(&fixture(45, 41, false), Target::Png).unwrap();
    assert_eq!(
        run(&source, None, &AtomicBool::new(true)),
        Err(Failure::Cancelled)
    );
}
