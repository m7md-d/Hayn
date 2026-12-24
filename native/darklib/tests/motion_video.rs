//! Hayn EDIT-15: "replace original" must not delete the video of a Motion
//! Photo, so DarkLib says whether a still carries one.

use darklib::api::metadata::has_motion_video;

const MOTION: &[u8] = include_bytes!("fixtures/exiftool_motion_photo.jpg");
const PLAIN: &[u8] = include_bytes!("fixtures/meta_rich.jpg");
const HEIC: &[u8] = include_bytes!("fixtures/apple_heic_10bit_p3.heic");

#[test]
fn google_motion_photo_xmp_is_found() {
    assert!(has_motion_video(MOTION.to_vec()));
}

#[test]
fn plain_stills_have_none() {
    assert!(!has_motion_video(PLAIN.to_vec()));
    assert!(!has_motion_video(HEIC.to_vec()));
}

#[test]
fn samsung_trailer_is_found() {
    let mut b = PLAIN.to_vec();
    b.extend_from_slice(b"\0\0MotionPhoto_Data\0\0\0\0");
    assert!(has_motion_video(b));
}

#[test]
fn heif_mpvd_box_is_found_at_top_level_only() {
    let mut b = HEIC.to_vec();
    b.extend_from_slice(&[0, 0, 0, 16]);
    b.extend_from_slice(b"mpvd");
    b.extend_from_slice(&[0; 8]);
    assert!(has_motion_video(b));
}

/// AUD-10: a crop or a conversion keeps the still alone, but its XMP went on
/// announcing the video.
#[test]
fn a_transplant_onto_a_still_drops_the_xmp_naming_the_video() {
    use darklib::api::metadata::transplant_metadata;
    for target in [PLAIN, HEIC] {
        let out = transplant_metadata(MOTION.to_vec(), target.to_vec());
        assert!(!has_motion_video(out.bytes.clone()));
        assert!(out.dropped.is_empty(), "{:?}", out.dropped);
        let meta = darklib::engine::metadata::extract(&out.bytes);
        assert!(
            meta.exif.is_some() && meta.xmp.is_some(),
            "the rest is carried"
        );
    }
    // A target that still has its video keeps saying so.
    let kept = transplant_metadata(MOTION.to_vec(), MOTION.to_vec());
    assert!(has_motion_video(kept.bytes));
}
