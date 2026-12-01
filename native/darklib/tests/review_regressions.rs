//! Regressions for the 2026-11-29 code review (Hayn docs/14-ISSUES, section
//! "مراجعة الوكلاء الأربعة"). Each test failed before its fix.

use darklib::engine::codec::{self, HdrOutcome, Target};
use darklib::engine::inspect::{inspect, Presence};

/// IMG-30: the gain-map keep path re-encoded only the colour item and wrote
/// no alpha item, yet reported GainMapKept: a transparent HDR AVIF came out
/// opaque. Transparency is kept; the gain map is what goes. The sample is
/// libavif's (avifgainmaputil): alpha, gain map and an SDR base together.
#[test]
fn gain_map_keep_does_not_drop_alpha() {
    let src = include_bytes!("fixtures/libavif_alpha_gainmap_sdr.avif");
    let before = inspect(src);
    assert_eq!(before.alpha, Presence::Present);
    assert_eq!(before.gain_map, Presence::Present);
    let out = codec::transcode(
        src,
        Target::Avif {
            quality: 70,
            depth: Some(8),
        },
        None,
        true,
    )
    .unwrap();
    if let Ok(dir) = std::env::var("DARKLIB_REVIEW_OUT") {
        // For an independent reader (avifdec --info), docs/14 IMG-30.
        std::fs::write(format!("{dir}/img30.avif"), &out.bytes).unwrap();
    }
    assert_eq!(inspect(&out.bytes).alpha, Presence::Present, "alpha kept");
    assert_ne!(
        out.hdr,
        HdrOutcome::GainMapKept,
        "not claimed kept without alpha"
    );
}

/// IMG-32: the JPEG strip copied everything after the scan, so bytes past the
/// image that no MPF entry covers (Samsung's SEFT trailer with the capture
/// time, a Motion Photo's video with its location) survived a "clean" strip.
#[test]
fn jpeg_strip_drops_unindexed_trailing_bytes() {
    use darklib::engine::metadata::{self, StripPolicy};
    let src = include_bytes!("fixtures/meta_rich.jpg");
    let mut trailed = src.to_vec();
    trailed.extend_from_slice(b"SEFH\0\0\0\0Image_UTC_Data1700000000000SEFT");
    let out = metadata::strip(&trailed, StripPolicy::default()).unwrap();
    let hay = |b: &[u8], n: &[u8]| b.windows(n.len()).any(|w| w == n);
    assert!(!hay(&out, b"Image_UTC_Data"), "trailer removed");
    assert_eq!(&out[out.len() - 2..], &[0xFF, 0xD9], "ends at the EOI");
    // The same pixels: the strip of the untrailed file is identical.
    assert_eq!(out, metadata::strip(src, StripPolicy::default()).unwrap());
}

/// IMG-32, the other side: an Ultra HDR JPEG keeps its MPF-listed gain map.
#[test]
fn jpeg_strip_keeps_the_mpf_gain_map() {
    use darklib::engine::metadata::{self, StripPolicy};
    for src in [
        &include_bytes!("fixtures/seine_sdr_gainmap_srgb.jpg")[..],
        &include_bytes!("fixtures/apple_gainmap_new.jpg")[..],
    ] {
        let out = metadata::strip(src, StripPolicy::default()).unwrap();
        assert_eq!(inspect(&out).gain_map, Presence::Present);
    }
}

/// IMG-31: the ISOBMFF strip rebuilt `mdat` from the `iloc` extents only and
/// copied `moov` as it was, so an animated AVIF's sample offsets pointed at
/// the wrong bytes: the still survived, the animation did not, and the file
/// was reported clean. A sequence is refused; nothing is handed back broken.
#[test]
fn animated_avif_strip_is_refused() {
    use darklib::engine::metadata::{self, StripPolicy};
    let src = include_bytes!("fixtures/libavif_sequence_3frames.avif");
    let out = metadata::strip(src, StripPolicy::default());
    if let (Ok(bytes), Ok(dir)) = (&out, std::env::var("DARKLIB_REVIEW_OUT")) {
        std::fs::write(format!("{dir}/img31.avif"), bytes).unwrap();
    }
    assert!(out.is_err(), "a sequence is not stripped by item surgery");
    assert!(!darklib::api::metadata::can_strip_lossless(src.to_vec()));
}

/// IMG-35: the AVIF/HEIF inject added a kind only when the target had none,
/// so a target with its own EXIF kept it and the source's camera, date and
/// GPS were silently lost. Each kind carried now replaces the target's own;
/// a kind the source lacks stays.
#[test]
fn isobmff_inject_replaces_the_targets_own_exif() {
    use darklib::engine::metadata::{self as em, exif};
    let target = include_bytes!("fixtures/paris_icc_exif_xmp.avif");
    let source = include_bytes!("fixtures/meta_rich.jpg");
    let own = em::extract(target);
    assert!(
        own.exif.is_some() && own.xmp.is_some(),
        "target has EXIF and XMP"
    );
    let carried = em::extract(source);
    let meta = em::Canonical {
        exif: carried.exif.clone(),
        ..Default::default()
    };
    let out = em::inject(target, &meta);
    let got = em::extract(&out);
    let date = |t: &Option<Vec<u8>>| t.as_deref().and_then(exif::capture_date);
    assert_eq!(date(&got.exif), date(&carried.exif), "the source's EXIF");
    assert!(
        exif::summarize(got.exif.as_deref().unwrap())
            .unwrap()
            .has_gps
    );
    assert_eq!(
        got.xmp, own.xmp,
        "the target's XMP stays: the source has none"
    );
}

/// IMG-33 (the formats ImageIO cannot rewrite): a WebP or AVIF copy with
/// "keep info" on and "original time" off loses its dates and nothing else.
/// ExifTool reads the written files when DARKLIB_REVIEW_OUT is set.
#[test]
fn strip_dates_removes_dates_only() {
    use darklib::api::metadata::{read_metadata_summary, strip_dates};
    use darklib::engine::metadata::{self as em, exif};
    let src = include_bytes!("fixtures/meta_rich.jpg");
    for (name, target) in [
        (
            "webp",
            Target::Webp {
                quality: 90,
                lossless: false,
            },
        ),
        (
            "avif",
            Target::Avif {
                quality: 60,
                depth: Some(8),
            },
        ),
        ("png", Target::Png),
    ] {
        let dated = codec::transcode(src, target, None, true).unwrap().bytes;
        assert!(
            read_metadata_summary(dated.clone()).has_date,
            "{name}: dated"
        );
        let out = strip_dates(dated).unwrap();
        if let Ok(dir) = std::env::var("DARKLIB_REVIEW_OUT") {
            std::fs::write(format!("{dir}/img33.{name}"), &out).unwrap();
        }
        let s = read_metadata_summary(out.clone());
        assert!(!s.has_date, "{name}: no date");
        assert!(s.has_gps && s.has_camera, "{name}: GPS and camera kept");
        let tiff = em::extract(&out).exif.unwrap();
        assert!(exif::capture_date(&tiff).is_none(), "{name}");
    }
}

#[test]
fn exif_without_dates_keeps_every_other_tag() {
    use darklib::engine::metadata::{self as em, exif};
    let tiff = em::extract(include_bytes!("fixtures/meta_rich.jpg"))
        .exif
        .unwrap();
    let before = exif::summarize(&tiff).unwrap();
    let out = exif::without_dates(&tiff).unwrap();
    let after = exif::summarize(&out).unwrap();
    assert!(before.has_date && !after.has_date);
    assert_eq!(
        (after.has_gps, after.has_camera, after.orientation),
        (true, true, 6)
    );
    assert_eq!(out.len(), tiff.len(), "nothing moved");
}

/// IMG-34: a re-encode that drops the gain map carried the source's
/// gain-map XMP (hdrgm, Container:Directory) into the output, so readers,
/// DarkLib's own inspect among them, looked for a map that is not there.
#[test]
fn dropped_gain_map_takes_its_xmp_along() {
    let src = include_bytes!("fixtures/seine_sdr_gainmap_srgb.jpg");
    assert_eq!(inspect(src).gain_map, Presence::Present);
    for target in [
        Target::Jpeg(90),
        Target::Png,
        Target::Webp {
            quality: 90,
            lossless: false,
        },
    ] {
        let out = codec::transcode(src, target, Some(256), true).unwrap();
        assert_eq!(out.hdr, HdrOutcome::GainMapDropped, "{target:?}");
        assert_ne!(
            inspect(&out.bytes).gain_map,
            Presence::Present,
            "{target:?}: no map claimed"
        );
        let hay = |n: &[u8]| out.bytes.windows(n.len()).any(|w| w == n);
        assert!(
            !hay(b"hdrgm:") && !hay(b"Container:Directory"),
            "{target:?}"
        );
    }
}

/// IMG-36: a grayscale JPEG's Gray profile was carried onto the RGB pixels
/// every output has, a profile readers reject or misapply. A profile whose
/// colour space is not RGB is left out (and reported).
#[test]
fn gray_profile_is_not_put_on_rgb_pixels() {
    use darklib::engine::metadata::{self as em, MetaKind};
    let src = include_bytes!("fixtures/imageio_gray_icc.jpg");
    let icc = em::extract(src).icc.expect("Gray ICC");
    assert_eq!(&icc[16..20], b"GRAY");
    for target in [
        Target::Png,
        Target::Webp {
            quality: 90,
            lossless: true,
        },
        Target::Avif {
            quality: 60,
            depth: Some(8),
        },
        Target::Jpeg(90),
    ] {
        let out = codec::transcode(src, target, None, true).unwrap();
        if let Some(p) = em::extract(&out.bytes).icc {
            assert_eq!(
                &p[16..20],
                b"RGB ",
                "{target:?}: only an RGB profile on RGB pixels"
            );
        }
        assert!(out.dropped.contains(&MetaKind::Icc), "{target:?}: reported");
    }
}

/// IMG-37: EXIF was made fit for new pixels (orientation 1) but the XMP kept
/// tiff:Orientation and the old dimensions, so a reader trusting XMP turned
/// the upright output again. The made sample is meta_rich.jpg with those XMP
/// properties added by ExifTool (built in the test from the fixture's own
/// XMP would need a writer; the bytes are checked in as a fixture).
#[test]
fn xmp_orientation_and_size_do_not_outlive_the_pixels() {
    use darklib::engine::metadata as em;
    let src = include_bytes!("fixtures/exiftool_xmp_orientation.jpg");
    let xmp = em::extract(src).xmp.unwrap();
    let hay = |b: &[u8], n: &[u8]| b.windows(n.len()).any(|w| w == n);
    assert!(hay(&xmp, b"tiff:Orientation"));
    for target in [
        Target::Jpeg(90),
        Target::Png,
        Target::Webp {
            quality: 90,
            lossless: false,
        },
    ] {
        let out = codec::transcode(src, target, None, true).unwrap();
        let xmp = em::extract(&out.bytes).xmp.unwrap_or_default();
        for name in [
            &b"tiff:Orientation"[..],
            b"exif:PixelXDimension",
            b"exif:PixelYDimension",
            b"tiff:ImageWidth",
            b"tiff:ImageLength",
        ] {
            assert!(
                !hay(&xmp, name),
                "{target:?}: {}",
                String::from_utf8_lossy(name)
            );
        }
        assert!(hay(&xmp, b"dc:"), "{target:?}: the rest of the XMP stays");
    }
}

/// IMG-38: the AVIF decode ignored `prem` (premultiplied colour came out
/// darkened), `clap` (the clean aperture was dropped unsaid) and never
/// compared the stream's size with the declared `ispe`.
#[test]
fn avif_premultiplied_alpha_is_undone() {
    // libavif --premultiply of (200,100,50) at alpha 128.
    let d = codec::decode(include_bytes!("fixtures/libavif_premultiplied.avif"), None).unwrap();
    let px = &d.rgba[..4];
    assert!((px[3] as i32 - 128).abs() <= 2, "alpha {px:?}");
    assert!((px[0] as i32 - 200).abs() <= 6, "red {px:?}");
    assert!((px[1] as i32 - 100).abs() <= 6, "green {px:?}");
}

#[test]
fn avif_clean_aperture_is_refused() {
    assert!(codec::decode(include_bytes!("fixtures/libavif_clap.avif"), None).is_err());
}

#[test]
fn avif_ispe_that_lies_is_refused() {
    let mut b = include_bytes!("fixtures/libavif_premultiplied.avif").to_vec();
    let at = b.windows(4).position(|w| w == b"ispe").unwrap();
    // ispe: version/flags (4), width (4), height (4).
    let w = u32::from_be_bytes(b[at + 8..at + 12].try_into().unwrap());
    b[at + 8..at + 12].copy_from_slice(&(w + 7).to_be_bytes());
    assert!(codec::decode(&b, None).is_err());
}

/// IMG-42: the WebP mux rebuilt the file from `meta` alone, so a kind `meta`
/// lacks (here the colour profile) was dropped from the target, unlike the
/// JPEG/PNG rule that such a kind stays.
#[test]
fn webp_inject_keeps_what_the_source_lacks() {
    use darklib::engine::metadata as em;
    let p3 = include_bytes!("fixtures/apple_png_p3_icc.png");
    let target = codec::transcode(
        p3,
        Target::Webp {
            quality: 90,
            lossless: false,
        },
        None,
        true,
    )
    .unwrap()
    .bytes;
    let own_icc = em::extract(&target).icc.expect("target has the P3 profile");
    let exif_only = em::Canonical {
        exif: em::extract(include_bytes!("fixtures/meta_rich.jpg")).exif,
        ..Default::default()
    };
    let out = em::inject(&target, &exif_only);
    assert!(em::extract(&out).exif.is_some(), "EXIF added");
    assert_eq!(
        em::extract(&out).icc,
        Some(own_icc),
        "the target's profile stays"
    );
}

/// IMG-40: extract took the first `colr` in `ipco`, not the primary's: a file
/// listing the tmap's BT.2020/PQ `colr` first had its base tagged with it.
/// `derived_colr_order.avif` is seine_sdr_gainmap_srgb.avif with the first
/// nclx set to 9/16 and the primary's `ipma` pointed at the third (1/13).
#[test]
fn extract_takes_the_primarys_colour() {
    use darklib::engine::metadata as em;
    let b = include_bytes!("fixtures/derived_colr_order.avif");
    assert_eq!(em::isobmff::primary_nclx(b), Some(Some((1, 13))));
    let icc = em::extract(b).icc.expect("a profile synthesised from nclx");
    let srgb = darklib::engine::color::synthesize_from_cicp(1, 13).unwrap();
    assert_eq!(icc, srgb, "the primary's sRGB, not the first colr's PQ");
}

/// IMG-41: the streaming JPEG re-encode drops bytes no MPF entry points at
/// (a Motion Photo's appended video) but carried the XMP that announces the
/// video, so viewers offered a motion photo that is not there. The sample is
/// meta_rich.jpg with GCamera Motion Photo XMP (ExifTool) and a stub MP4 tail.
#[test]
fn reencode_without_the_video_drops_its_xmp() {
    use darklib::engine::metadata as em;
    let src = include_bytes!("fixtures/exiftool_motion_photo.jpg");
    let hay = |b: &[u8], n: &[u8]| b.windows(n.len()).any(|w| w == n);
    assert!(hay(src, b"GCamera:MotionPhoto"));
    let out = darklib::api::codec::jpeg_reencode(src.to_vec(), 80).unwrap();
    assert!(!hay(&out, b"ftypmp42"), "the video is gone");
    let xmp = em::extract(&out).xmp.unwrap_or_default();
    assert!(!hay(&xmp, b"GCamera:MotionPhoto") && !hay(&xmp, b"GCamera:MicroVideo"));
    assert!(em::extract(&out).exif.is_some(), "the rest is carried");
}

/// IMG-43: the JPEG strip kept XMP by prefix, so a packet binding `hdrgm` to
/// another namespace kept arbitrary values. A kept prefix bound to a URI
/// that is not its own drops the packet.
#[test]
fn xmp_strip_checks_the_namespace_not_the_prefix() {
    use darklib::engine::metadata::xmp;
    let forged = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:hdrgm="http://example.com/not-gain-map/" hdrgm:Version="1.0" hdrgm:Home="12 Secret St"/></rdf:RDF></x:xmpmeta>"#;
    let out = xmp::strip_privacy_keeping_hdr(forged);
    assert!(out.is_none_or(|p| !p.windows(9).any(|w| w == b"Secret St")));
    let genuine = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0"/></rdf:RDF></x:xmpmeta>"#;
    assert!(
        xmp::strip_privacy_keeping_hdr(genuine).is_some(),
        "a real gain map stays"
    );
}

/// IMG-44: a sampled viewer tile averaged straight RGBA, so the hidden colour
/// of transparent pixels bled into the edge (a halo). Averaged by alpha, the
/// visible red stays red.
#[test]
fn sampled_tiles_do_not_bleed_transparent_colour() {
    use darklib::engine::codec::region::AvifRegion;
    use darklib::engine::codec::Decoded;
    let (w, h) = (16u32, 8u32);
    let mut rgba = Vec::new();
    for _y in 0..h {
        for x in 0..w {
            // Left half opaque red, right half fully transparent green.
            rgba.extend_from_slice(if x < 8 {
                &[255, 0, 0, 255]
            } else {
                &[0, 255, 0, 0]
            });
        }
    }
    let avif = codec::encode(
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
    let dir = std::path::Path::new(env!("CARGO_TARGET_TMPDIR")).join("img44");
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let region = AvifRegion::open(avif, &dir).unwrap();
    for s in [2u32, 16] {
        let tiles = region.tiles([0, 0, w, h], &[], s).unwrap();
        let t = &tiles[0];
        // The pixel straddling the edge at s=16; at s=2 the column pair 7|8.
        let px = if s == 16 {
            &t.rgba[..4]
        } else {
            &t.rgba[3 * 4..4 * 4]
        };
        assert!(px[1] < 24, "s={s}: no green halo {px:?}");
        if s == 16 {
            assert!(
                (px[0] as i32 - px[3] as i32).abs() < 24,
                "premultiplied red {px:?}"
            );
        }
    }
}
