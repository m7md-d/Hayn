//! Hayn EDIT-16: how DarkLib writes the EXIF item of a HEIF/AVIF so that
//! Android's MediaStore reads it right.
//! - Android reads no EXIF from an item with exif_tiff_header_offset 0, so the
//!   item gets offset 6 and `Exif\0\0` first, as Apple ImageIO and libheif
//!   write it (the same file then gave its DATE_TAKEN).
//! - On the Android 15 emulator, MediaProvider then read `ispe` in the EXIF's
//!   byte order: a little-endian block gave 49167×53259 for 4032×3024. Android
//!   17 (Galaxy S25 Edge) read it right. Hayn checks per device after a save
//!   and rewrites to offset 0 where it is wrong (`heif_exif_offset_zero`).

use darklib::api::metadata::{
    carry_capture_date, heif_exif_little_endian, heif_exif_offset_zero, read_metadata_summary,
    transplant_metadata,
};
use darklib::engine::metadata::{self as em, exif, isobmff};

const RICH: &[u8] = include_bytes!("fixtures/meta_rich.jpg"); // EXIF MM
const HEIC: &[u8] = include_bytes!("fixtures/libheif_p3_nclx.heic");
const AVIF: &[u8] = include_bytes!("fixtures/libavif_clap.avif");

fn has(b: &[u8], needle: &[u8]) -> bool {
    b.windows(needle.len()).any(|w| w == needle)
}

/// A little-endian EXIF block with a capture date (as many Android cameras
/// write it), built by DarkLib's reader-independent layout below.
fn le_tiff() -> Vec<u8> {
    // II, IFD0 at 8 with one entry: DateTime (0x0132) ASCII 20 at offset 26.
    let mut t = b"II\x2a\x00\x08\x00\x00\x00\x01\x00".to_vec();
    t.extend_from_slice(&0x0132u16.to_le_bytes());
    t.extend_from_slice(&2u16.to_le_bytes());
    t.extend_from_slice(&20u32.to_le_bytes());
    t.extend_from_slice(&26u32.to_le_bytes());
    t.extend_from_slice(&0u32.to_le_bytes());
    t.extend_from_slice(b"2024:05:06 07:08:09\0");
    t
}

#[test]
fn the_exif_item_has_the_exif_prefix() {
    for target in [HEIC, AVIF] {
        let out = transplant_metadata(RICH.to_vec(), target.to_vec()).bytes;
        assert!(has(&out, b"\0\0\0\x06Exif\0\0MM\0\x2a"));
        let (tiff, _) = isobmff::extract_exif_xmp(&out);
        assert!(tiff.expect("exif read back").starts_with(b"MM"));
        assert!(read_metadata_summary(out.clone()).has_date);
        assert!(!heif_exif_little_endian(out));
    }
}

#[test]
fn a_little_endian_block_is_prefixed_too_and_can_go_to_offset_zero() {
    let tiff = le_tiff();
    for target in [HEIC, AVIF] {
        let out = isobmff::try_inject(target, Some(&tiff), Some(b"<x:xmpmeta/>"), None).unwrap();
        assert!(has(&out, b"\0\0\0\x06Exif\0\0II\x2a\0"));
        assert!(heif_exif_little_endian(out.clone()));

        let zero = heif_exif_offset_zero(out.clone()).unwrap();
        assert!(!has(&zero, b"Exif\0\0II"), "no prefix left");
        assert!(has(&zero, &[&[0u8, 0, 0, 0][..], &tiff[..4]].concat()));
        // The same EXIF and XMP, read back by DarkLib's own reader.
        assert_eq!(
            isobmff::extract_exif_xmp(&zero),
            isobmff::extract_exif_xmp(&out)
        );
        assert_eq!(
            isobmff::primary_extent(&zero),
            isobmff::primary_extent(&out),
            "same picture"
        );
    }
    assert!(
        heif_exif_offset_zero(RICH.to_vec()).is_err(),
        "JPEG: nothing to do"
    );
}

#[test]
fn the_carried_capture_date_is_big_endian_with_the_prefix() {
    let bare = em::strip(HEIC, em::StripPolicy::default()).unwrap();
    let out = carry_capture_date(RICH.to_vec(), bare).unwrap();
    assert!(has(&out, b"\0\0\0\x06Exif\0\0MM\0\x2a"));
    let tiff = isobmff::extract_exif_xmp(&out).0.expect("exif");
    assert!(exif::capture_date(&tiff).is_some());
}
