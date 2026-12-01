//! Hayn EDIT-11: an in-place edit on Android with "keep info" off must still
//! carry the capture date, or MediaStore sets DATE_TAKEN to 0 (docs/25 §3).
//! The stripped output gets DateTimeOriginal (and its offset) back as its only
//! EXIF; GPS, camera and every other tag stay removed.

use darklib::api::metadata::{carry_capture_date, read_metadata_summary, strip_metadata};
use darklib::engine::codec::{self, Target};
use darklib::engine::metadata::{self as em, exif};

/// An upright re-encode of the fixture with every tag but orientation 1
/// removed: what a crop hands to the carry.
fn upright_stripped(target: Target) -> Vec<u8> {
    let encoded = codec::transcode(RICH, target, None, false).unwrap().bytes;
    strip_metadata(encoded, false).unwrap()
}

const RICH: &[u8] = include_bytes!("fixtures/meta_rich.jpg");

#[test]
fn stripped_output_gets_only_the_capture_date_back() {
    let source_date = em::extract(RICH)
        .exif
        .as_deref()
        .and_then(exif::capture_date)
        .expect("fixture has DateTimeOriginal");
    let before = read_metadata_summary(RICH.to_vec());
    assert!(
        before.has_gps && before.has_camera,
        "fixture carries GPS and camera"
    );

    for target in [
        Target::Jpeg(90),
        Target::Png,
        Target::Webp {
            quality: 90,
            lossless: false,
        },
        Target::Avif {
            quality: 60,
            depth: Some(8),
        },
    ] {
        let stripped = upright_stripped(target);
        assert!(em::extract(&stripped)
            .exif
            .as_deref()
            .and_then(exif::capture_date)
            .is_none());

        let out = carry_capture_date(RICH.to_vec(), stripped).unwrap();
        let after = read_metadata_summary(out.clone());
        assert!(after.has_date, "{target:?}: capture date back");
        assert!(!after.has_gps, "{target:?}: no GPS");
        assert!(!after.has_camera, "{target:?}: no camera");
        let tiff = em::extract(&out).exif.expect("an EXIF block");
        assert_eq!(
            exif::capture_date(&tiff),
            Some(source_date.clone()),
            "{target:?}"
        );
        assert_eq!(em::extract(&out).orientation, 1, "{target:?}: upright");
    }
}

#[test]
fn capture_date_block_round_trips_with_offset() {
    let when = exif::CaptureDate {
        date: b"2024:01:06 18:07:18".to_vec(),
        offset: Some(b"+03:00".to_vec()),
        subsec: Some(b"361".to_vec()),
    };
    let tiff = exif::capture_date_only(&when);
    assert_eq!(exif::capture_date(&tiff), Some(when));
    let s = exif::summarize(&tiff).unwrap();
    assert!(s.has_date && !s.has_gps && !s.has_camera);
    assert_eq!(s.orientation, 1);
}

#[test]
fn a_target_still_turned_by_exif_is_refused() {
    // The fixture stripped (no re-encode) keeps its Orientation 6: the
    // date-only EXIF would replace it and turn the picture.
    let turned = strip_metadata(RICH.to_vec(), false).unwrap();
    assert!(em::extract(&turned).orientation > 1);
    assert!(carry_capture_date(RICH.to_vec(), turned).is_err());
}

#[test]
fn no_capture_date_leaves_the_target_as_it_was() {
    let target = upright_stripped(Target::Jpeg(90));
    let plain = target.clone();
    assert_eq!(
        carry_capture_date(plain.clone(), target.clone()).unwrap(),
        target
    );
}

/// EDIT-16: the fractions of a second go with the date (ExifTool wrote them).
#[test]
fn subseconds_are_carried() {
    const SUBSEC: &[u8] = include_bytes!("fixtures/exiftool_subsec.jpg");
    let source = em::extract(SUBSEC)
        .exif
        .and_then(|t| exif::capture_date(&t));
    assert_eq!(
        source.as_ref().and_then(|d| d.subsec.clone()),
        Some(b"361".to_vec())
    );
    let out = carry_capture_date(SUBSEC.to_vec(), upright_stripped(Target::Jpeg(80))).unwrap();
    let tiff = em::extract(&out).exif.expect("an EXIF block");
    assert_eq!(exif::capture_date(&tiff), source);
}
