//! AUD-60: a baseline JPEG may store Y, Cb and Cr in a scan each. With chroma
//! subsampled, zune-jpeg 0.5.15 lost the colour and showed the picture green.

use darklib::engine::codec::decode;

/// The two files hold the same coefficients (`jpegtran` only reordered them),
/// so they are the same picture to the pixel.
#[test]
fn separate_scans_show_the_picture_of_the_interleaved_file() {
    let one = decode(include_bytes!("fixtures/jpeg_420_interleaved.jpg"), None).unwrap();
    let each = decode(include_bytes!("fixtures/jpeg_420_separate_scans.jpg"), None).unwrap();
    assert_eq!((each.width, each.height), (99, 67));
    assert!(each.rgba == one.rgba, "the pixels differ");
}
