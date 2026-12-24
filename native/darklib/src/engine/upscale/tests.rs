use super::*;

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

/// Stands in for the model: each pixel becomes a SCALE × SCALE block.
fn blocks(tile: &[u8]) -> Vec<u8> {
    let (side, out) = (SIDE as usize, (SIDE * SCALE) as usize);
    let mut enlarged = vec![0; out * out * 3];
    for y in 0..out {
        for x in 0..out {
            let from = ((y / 2) * side + x / 2) * 3;
            enlarged[(y * out + x) * 3..][..3].copy_from_slice(&tile[from..from + 3]);
        }
    }
    enlarged
}

fn enlarge(source: &[u8], normalized: Option<&[u8]>) -> Result<Vec<u8>> {
    let mut job = Job::open(source, normalized)?;
    for index in 0..job.tile_count() {
        let tile = job.tile(index)?;
        assert_eq!(tile.len(), (SIDE * SIDE * 3) as usize);
        job.put(index, &blocks(&tile))?;
    }
    job.finish()
}

#[test]
fn tiles_cover_every_pixel_once_at_any_size() {
    // Smaller than a tile (mirrored), one partial tile, several with the
    // last windows pulled inside, and the photo from UI-36.
    for (width, height, alpha) in [
        (1, 7, false),
        (17, 13, true),
        (700, 530, false),
        (1100, 609, true),
        (1795, 1170, false),
    ] {
        let source = fixture(width, height, alpha);
        let png = codec::encode(&source, Target::Png).unwrap();
        let pixels = codec::decode(&enlarge(&png, None).unwrap(), None).unwrap();
        assert_eq!((pixels.width, pixels.height), (width * 2, height * 2));
        for y in 0..pixels.height {
            for x in 0..pixels.width {
                let output = ((y * pixels.width + x) * 4) as usize;
                let input = ((y / 2 * width + x / 2) * 4) as usize;
                // A transparent pixel's hidden colour is free to change.
                if source.rgba[input + 3] != 0 {
                    assert_eq!(
                        pixels.rgba[output..output + 3],
                        source.rgba[input..input + 3],
                        "{width}x{height} at {x},{y}"
                    );
                }
                // The model decides transparency too, so its hard edge stays
                // hard (IMG-53).
                assert_eq!(
                    pixels.rgba[output + 3],
                    source.rgba[input + 3],
                    "alpha of {width}x{height} at {x},{y}"
                );
            }
        }
    }
}

#[test]
fn an_opaque_source_gives_an_image_without_an_alpha_channel() {
    // Android cannot write HEIC for a transparent source, and every probe
    // reads an RGBA PNG as transparent (UI-44).
    for (alpha, presence) in [(false, Presence::Absent), (true, Presence::Present)] {
        let png = codec::encode(fixture(700, 530, alpha), Target::Png).unwrap();
        let enlarged = enlarge(&png, None).unwrap();
        assert_eq!(inspect(&enlarged).alpha, presence, "alpha {alpha}");
    }
}

#[test]
fn only_tiles_with_an_alpha_edge_cost_another_pass() {
    let colour = tiles(1795, 1170).len() as u32;
    let count = |change: &dyn Fn(u32, u32) -> u8| {
        let mut source = fixture(1795, 1170, false);
        for (i, pixel) in source.rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            pixel[3] = change(i as u32 % 1795, i as u32 / 1795);
        }
        let png = codec::encode(&source, Target::Png).unwrap();
        Job::open(&png, None).unwrap().tile_count() - colour
    };
    assert_eq!(count(&|_, _| 255), 0);
    assert_eq!(count(&|_, _| 90), 0);
    // A hole inside the first tile.
    assert_eq!(count(&|x, y| if x == 100 && y == 100 { 0 } else { 255 }), 1);
    // An edge exactly between the first two columns reaches both.
    assert_eq!(count(&|x, _| if x < TILE { 0 } else { 255 }), 6);
}

#[test]
fn empty_tiles_never_reach_the_model() {
    let (width, height) = (1795, 1170);
    let enlarged_from = |visible_from: u32| {
        let mut source = fixture(width, height, false);
        for (i, pixel) in source.rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            pixel[3] = if i as u32 % width < visible_from {
                0
            } else {
                255
            };
        }
        let png = codec::encode(&source, Target::Png).unwrap();
        let tiles = Job::open(&png, None).unwrap().tile_count();
        let output = codec::decode(&enlarge(&png, None).unwrap(), None).unwrap();
        for (i, pixel) in output.rgba.as_chunks::<4>().0.iter().enumerate() {
            let (x, y) = (i as u32 % (width * 2) / 2, i as u32 / (width * 2) / 2);
            let from = &source.rgba[((y * width + x) * 4) as usize..][..4];
            assert_eq!(pixel[3], from[3], "alpha at {x},{y}");
            if pixel[3] != 0 {
                assert_eq!(pixel[..3], from[..3], "colour at {x},{y}");
            }
        }
        tiles
    };
    // Four columns of three tiles. The first two are empty, the third holds
    // the edge.
    assert_eq!(enlarged_from(1100), 6 + 3);
    // The edge lies on the border of the second column: its last pixels can
    // still turn visible, so only the first column is left out.
    assert_eq!(enlarged_from(2 * TILE), 9 + 6);
    // Nothing to see at all.
    assert_eq!(enlarged_from(width), 0);
}

#[test]
fn flat_transparency_stays_flat_whatever_the_model_adds() {
    let source = fixture(700, 530, true);
    let png = codec::encode(&source, Target::Png).unwrap();
    let mut job = Job::open(&png, None).unwrap();
    for index in 0..job.tile_count() {
        let noisy: Vec<u8> = blocks(&job.tile(index).unwrap())
            .iter()
            .map(|&v| if v < 128 { v + 9 } else { v - 9 })
            .collect();
        job.put(index, &noisy).unwrap();
    }
    let pixels = codec::decode(&job.finish().unwrap(), None).unwrap();
    for (i, pixel) in pixels.rgba.as_chunks::<4>().0.iter().enumerate() {
        match i as u32 % pixels.width {
            // The edge is between columns 699 and 700.
            x if x < 698 => assert_eq!(pixel[3], 0),
            x if x > 701 => assert_eq!(pixel[3], 255),
            _ => {}
        }
    }
}

#[test]
fn the_model_never_sees_the_colour_hidden_under_transparency() {
    // Black under full transparency, as most editors write it: read as is, it
    // darkens the visible edge.
    let (width, height) = (700, 530);
    let mut source = fixture(width, height, true);
    for pixel in source.rgba.as_chunks_mut::<4>().0 {
        let colour = if pixel[3] == 0 { [0; 3] } else { [200, 90, 30] };
        pixel[..3].copy_from_slice(&colour);
    }
    let png = codec::encode(&source, Target::Png).unwrap();
    let tile = Job::open(&png, None).unwrap().tile(0).unwrap();
    let at = |x: u32, y: u32| &tile[((y * SIDE + x) * 3) as usize..][..3];
    for x in width / 2 - HALO..width / 2 + 8 {
        assert_eq!(at(x, 40), [200, 90, 30], "column {x}");
    }
    assert_eq!(at(0, 40), [0; 3]);
}

#[test]
fn windows_stay_inside_the_image_and_hold_their_tile_with_context() {
    let all = tiles(1795, 1170);
    assert_eq!(all.len(), 12);
    for tile in &all {
        for (start, end, window, size) in [
            (tile.x, tile.right, tile.window_x, 1795),
            (tile.y, tile.bottom, tile.window_y, 1170),
        ] {
            assert!(window + SIDE <= size);
            assert!(window <= start && end <= window + SIDE);
            // Context on every side that is not the image's edge.
            if start > 0 {
                assert!(start - window >= HALO);
            }
            if end < size {
                assert!(window + SIDE - end >= HALO);
            }
        }
    }
}

#[test]
fn small_images_are_mirrored_to_the_model_side() {
    let source = fixture(3, 2, false);
    let png = codec::encode(&source, Target::Png).unwrap();
    let job = Job::open(&png, None).unwrap();
    assert_eq!(job.tile_count(), 1);
    let tile = job.tile(0).unwrap();
    let at = |x: u32, y: u32| &tile[((y * SIDE + x) * 3) as usize..][..3];
    let src = |x: u32, y: u32| &source.rgba[((y * 3 + x) * 4) as usize..][..3];
    // Columns 0 1 2 | 2 1 0 | 0 1 2 …, rows 0 1 | 1 0 | 0 1 …
    assert_eq!(at(3, 0), src(2, 0));
    assert_eq!(at(5, 0), src(0, 0));
    assert_eq!(at(6, 0), src(0, 0));
    assert_eq!(at(0, 2), src(0, 1));
    assert_eq!(at(0, 3), src(0, 0));
    assert_eq!(
        at(SIDE - 1, SIDE - 1),
        src(mirror(SIDE - 1, 3), mirror(SIDE - 1, 2))
    );
}

#[test]
fn refuses_a_wrong_tile_and_an_unfinished_image() {
    let png = codec::encode(fixture(700, 20, false), Target::Png).unwrap();
    let mut job = Job::open(&png, None).unwrap();
    assert_eq!(job.tile_count(), 2);
    assert_eq!(job.put(0, &[0; 12]), Err(Failure::Engine));
    assert_eq!(job.tile(2).err(), Some(Failure::Engine));
    let tile = job.tile(0).unwrap();
    job.put(0, &blocks(&tile)).unwrap();
    assert_eq!(job.finish().err(), Some(Failure::Engine));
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
    let output = enlarge(&png, None).unwrap();
    assert_eq!(codec::header_dimensions(&output), Some((26, 34)));
    let tags = metadata::extract(&output);
    assert_eq!(tags.icc, Some(icc));
    assert!(tags.exif.is_none());
}

#[test]
fn refuses_animated_and_oversized_sources_and_reads_hdr_through_the_platform() {
    assert!(matches!(plan(ANIMATED_AVIF, false), Err(Failure::Animated)));
    // A gain-map photo is no longer refused: the platform gives its SDR look.
    assert!(plan(HDR_JPEG, false).unwrap().platform_decode);
    // The limit is on the source: 25 MP passes, one row more does not. Only
    // the header is read before the refusal, so a header-only PNG is enough.
    assert_eq!(plan(&png_header(5000, 5000), false).err(), None);
    assert!(matches!(
        plan(&png_header(5000, 5001), false),
        Err(Failure::TooLarge)
    ));
}

/// A PNG signature and IHDR (8-bit RGB) with empty image data.
fn png_header(width: u32, height: u32) -> Vec<u8> {
    png_header_laced(width, height, false)
}

fn png_header_laced(width: u32, height: u32, interlaced: bool) -> Vec<u8> {
    fn crc(bytes: &[u8]) -> u32 {
        let mut c = !0u32;
        for &b in bytes {
            c ^= u32::from(b);
            for _ in 0..8 {
                c = if c & 1 != 0 {
                    0xEDB8_8320 ^ (c >> 1)
                } else {
                    c >> 1
                };
            }
        }
        !c
    }
    let mut chunk = b"IHDR".to_vec();
    chunk.extend_from_slice(&width.to_be_bytes());
    chunk.extend_from_slice(&height.to_be_bytes());
    chunk.extend_from_slice(&[8, 2, 0, 0, u8::from(interlaced)]);
    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    png.extend_from_slice(&13u32.to_be_bytes());
    png.extend_from_slice(&chunk);
    png.extend_from_slice(&crc(&chunk).to_be_bytes());
    // The reader stops at the first IDAT; an empty one ends the header.
    for kind in [b"IDAT", b"IEND"] {
        png.extend_from_slice(&0u32.to_be_bytes());
        png.extend_from_slice(kind);
        png.extend_from_slice(&crc(kind).to_be_bytes());
    }
    png
}

#[test]
fn requires_a_matching_platform_rendition_for_heic() {
    let plan = plan(SDR_HEIC, false).unwrap();
    assert!(plan.platform_decode);
    assert_eq!(Job::open(SDR_HEIC, None).err(), Some(Failure::Unsupported));
    let wrong = codec::encode(fixture(2, 2, false), Target::Png).unwrap();
    assert_eq!(Job::open(SDR_HEIC, Some(&wrong)).err(), Some(Failure::Read));
}

#[test]
fn planes_and_bytes_convert_both_ways() {
    let rgb: Vec<u8> = (0..256 * 3).map(|i| (i * 37 % 256) as u8).collect();
    let mut planes = vec![0.0; rgb.len()];
    assert!(to_planes(&rgb, &mut planes));
    for (i, pixel) in rgb.chunks(3).enumerate() {
        for channel in 0..3 {
            assert_eq!(planes[channel * 256 + i], f32::from(pixel[channel]) / 255.0);
        }
    }
    let mut back = vec![0; rgb.len()];
    assert!(from_planes(&planes, &mut back));
    assert_eq!(back, rgb);
    // Rounded to the nearest, and kept inside a byte.
    let mut one = [0; 3];
    assert!(from_planes(&[-0.2, 0.5, 1.7], &mut one));
    assert_eq!(one, [0, 128, 255]);
    assert!(!to_planes(&rgb, &mut planes[1..]));
    assert!(!from_planes(&planes, &mut back[1..]));
}

/// What [`strips::Job`] writes, with the stand-in model.
fn enlarge_strips(source: &[u8], normalized: Option<&[u8]>) -> Result<Vec<u8>> {
    let dir = std::env::temp_dir().join(format!(
        "darklib-strips-{}-{:?}",
        std::process::id(),
        std::thread::current().id()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("out.png");
    let run = || {
        let mut job = strips::Job::open(source, normalized, &path)?;
        for index in 0..job.tile_count() {
            let tile = job.tile(index)?;
            job.put(index, &blocks(&tile))?;
        }
        job.finish()
    };
    let result = run().map(|()| std::fs::read(&path).unwrap());
    // Only the PNG is ever left in the folder.
    let left = std::fs::read_dir(&dir).unwrap().count();
    assert!(left <= 1, "{left} files left");
    std::fs::remove_dir_all(&dir).unwrap();
    result
}

#[test]
fn strips_give_the_pixels_of_the_whole_image_path() {
    for (width, height) in [(17, 13), (700, 530), (1100, 609), (1795, 1170), (520, 1700)] {
        let png = codec::encode(fixture(width, height, false), Target::Png).unwrap();
        let whole = codec::decode(&enlarge(&png, None).unwrap(), None).unwrap();
        let strips = codec::decode(&enlarge_strips(&png, None).unwrap(), None).unwrap();
        assert_eq!((strips.width, strips.height), (width * 2, height * 2));
        assert!(strips.rgba == whole.rgba, "{width}x{height}");
    }
}

#[test]
fn strips_turn_every_orientation_upright() {
    use image::{codecs::png::PngEncoder, ImageEncoder};
    let pixels = fixture(701, 530, false);
    let icc = super::super::color::synthesize_from_cicp(12, 13).unwrap();
    for orientation in 1..=8 {
        let mut png = Vec::new();
        let mut writer = PngEncoder::new(&mut png);
        // Upright needs no tag.
        if let Some(exif) = super::super::metadata::exif::orientation_only(orientation) {
            writer.set_exif_metadata(exif).unwrap();
        }
        writer.set_icc_profile(icc.clone()).unwrap();
        writer
            .write_image(&pixels.rgba, 701, 530, image::ExtendedColorType::Rgba8)
            .unwrap();
        let strips = enlarge_strips(&png, None).unwrap();
        let tags = metadata::extract(&strips);
        assert_eq!(tags.icc.as_ref(), Some(&icc));
        assert!(tags.exif.is_none());
        let whole = codec::decode(&enlarge(&png, None).unwrap(), None).unwrap();
        let strips = codec::decode(&strips, None).unwrap();
        assert_eq!((strips.width, strips.height), (whole.width, whole.height));
        assert!(strips.rgba == whole.rgba, "orientation {orientation}");
    }
}

#[test]
fn strips_read_jpeg_and_formats_that_decode_whole() {
    let mut smooth = fixture(1300, 700, false);
    for (i, pixel) in smooth.rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        let (x, y) = (i % 1300, i / 1300);
        *pixel = [(x / 6) as u8, (y / 3) as u8, ((x + y) / 9) as u8, 255];
    }
    for target in [
        Target::Jpeg(95),
        Target::Webp {
            quality: 100,
            lossless: true,
        },
    ] {
        let source = codec::encode(&smooth, target).unwrap();
        let strips = codec::decode(&enlarge_strips(&source, None).unwrap(), None).unwrap();
        let whole = codec::decode(&enlarge(&source, None).unwrap(), None).unwrap();
        let most = strips
            .rgba
            .iter()
            .zip(&whole.rgba)
            .map(|(a, b)| a.abs_diff(*b))
            .max();
        // Two JPEG decoders round their colour conversion differently.
        assert!(most <= Some(4), "{most:?}");
    }
}

#[test]
fn strips_refuse_transparency_tiles_out_of_order_and_an_unfinished_image() {
    let clear = codec::encode(fixture(700, 530, true), Target::Png).unwrap();
    assert_eq!(enlarge_strips(&clear, None).err(), Some(Failure::TooLarge));
    let png = codec::encode(fixture(700, 20, false), Target::Png).unwrap();
    let path = std::env::temp_dir().join(format!("darklib-order-{}.png", std::process::id()));
    let mut job = strips::Job::open(&png, None, &path).unwrap();
    assert_eq!(job.tile(1).err(), Some(Failure::Engine));
    let tile = job.tile(0).unwrap();
    assert_eq!(job.put(0, &[0; 12]), Err(Failure::Engine));
    job.put(0, &blocks(&tile)).unwrap();
    assert_eq!(job.put(0, &blocks(&tile)), Err(Failure::Engine));
    assert_eq!(job.finish().err(), Some(Failure::Engine));
    std::fs::remove_file(&path).unwrap();
}

#[test]
fn a_truncated_source_ends_as_it_does_under_the_limit() {
    for target in [Target::Png, Target::Jpeg(90)] {
        let mut source = codec::encode(fixture(700, 1300, false), target).unwrap();
        source.truncate(source.len() * 2 / 3);
        assert_eq!(
            enlarge_strips(&source, None).err(),
            enlarge(&source, None).err(),
            "{target:?}"
        );
    }
}

#[test]
fn the_limit_is_lifted_only_when_asked_and_keeps_its_memory_small() {
    let photo = png_header(16128, 12096);
    assert!(matches!(plan(&photo, false), Err(Failure::TooLarge)));
    let lifted = plan(&photo, true).unwrap();
    assert!(lifted.large);
    assert!(lifted.working_bytes < 420 << 20, "{}", lifted.working_bytes);
    // Interlaced, the strips decode it whole: that is asked for (IMG-85).
    let laced = plan(&png_header_laced(16128, 12096, true), true).unwrap();
    assert_eq!(
        laced.working_bytes - lifted.working_bytes,
        16128 * 12096 * 8
    );
    // Under the limit the plan is the same either way.
    let (a, b) = (
        plan(&png_header(5000, 5000), false).unwrap(),
        plan(&png_header(5000, 5000), true).unwrap(),
    );
    assert!(!a.large && !b.large);
    assert_eq!(a.working_bytes, b.working_bytes);
    // Past what DarkLib decodes at all.
    assert!(matches!(
        plan(&png_header(20000, 20000), true),
        Err(Failure::TooLarge)
    ));
}
