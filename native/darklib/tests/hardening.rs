//! Regression tests for malformed-input hardening, privacy stripping, PNG
//! colour-chunk precedence, and container format detection (Batch 1 audit fixes).

use darklib::engine::format::{detect, ImageFormat};
use darklib::engine::metadata::{self, exif, isobmff, IccPolicy, MetaKind, StripPolicy};

fn wrap_box(typ: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let mut out = ((body.len() + 8) as u32).to_be_bytes().to_vec();
    out.extend_from_slice(typ);
    out.extend_from_slice(body);
    out
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

#[test]
fn iloc_v2_huge_item_count_is_rejected_without_oom() {
    let ftyp = wrap_box(b"ftyp", b"avif\0\0\0\0mif1avif");
    let mut iloc_body = vec![
        2, 0, 0, 0, // version=2, flags=0
        0x44, 0x00, // offset_size=4, length_size=4, base=0, index=0
    ];
    iloc_body.extend_from_slice(&0xFFFF_FFFFu32.to_be_bytes());
    let iloc = wrap_box(b"iloc", &iloc_body);
    let mut meta_body = vec![0, 0, 0, 0];
    meta_body.extend_from_slice(&iloc);
    let meta = wrap_box(b"meta", &meta_body);

    let mut file = ftyp;
    file.extend_from_slice(&meta);

    assert!(isobmff::read_item_by_id(&file, 1).is_none());
    let _ = metadata::extract(&file);
    assert!(metadata::strip(&file, StripPolicy::default()).is_err());
}

#[test]
fn cyclic_interop_ifd_in_exif_terminates() {
    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"II*\0");
    tiff.extend_from_slice(&8u32.to_le_bytes());
    // IFD0 at 8: ExifIFDPointer (0x8769) -> 32, next_ifd -> IFD1 at 56.
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&0x8769u16.to_le_bytes());
    tiff.extend_from_slice(&4u16.to_le_bytes());
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&32u32.to_le_bytes());
    tiff.extend_from_slice(&56u32.to_le_bytes());
    tiff.resize(32, 0);
    // Exif IFD at 32: self-cyclic Interop IFD pointer (0xA005 -> 32).
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&0xA005u16.to_le_bytes());
    tiff.extend_from_slice(&4u16.to_le_bytes());
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&32u32.to_le_bytes());
    tiff.extend_from_slice(&0u32.to_le_bytes());
    tiff.resize(56, 0);
    // IFD1 at 56.
    tiff.extend_from_slice(&1u16.to_le_bytes());
    tiff.extend_from_slice(&0x0112u16.to_le_bytes());
    tiff.extend_from_slice(&3u16.to_le_bytes());
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&1u32.to_le_bytes());
    tiff.extend_from_slice(&0u32.to_le_bytes());

    let cleaned = exif::without_thumbnail(&tiff);
    assert_eq!(&cleaned[22..26], &[0, 0, 0, 0]);
}

#[test]
fn jpeg_strip_handles_compact_exif_growth_without_underflow() {
    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"MM\0*");
    tiff.extend_from_slice(&8u32.to_be_bytes());
    tiff.extend_from_slice(&1u16.to_be_bytes());
    tiff.extend_from_slice(&0x0112u16.to_be_bytes());
    tiff.extend_from_slice(&3u16.to_be_bytes());
    tiff.extend_from_slice(&1u32.to_be_bytes());
    tiff.extend_from_slice(&6u16.to_be_bytes());
    tiff.extend_from_slice(&0u16.to_be_bytes());
    assert_eq!(tiff.len(), 22);

    let mut payload = b"Exif\0\0".to_vec();
    payload.extend_from_slice(&tiff);
    let mut jpg = vec![0xFF, 0xD8, 0xFF, 0xE1];
    jpg.extend_from_slice(&((payload.len() + 2) as u16).to_be_bytes());
    jpg.extend_from_slice(&payload);
    jpg.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x02, 0x00, 0xFF, 0xD9]);

    let stripped = metadata::strip(
        &jpg,
        StripPolicy {
            icc: IccPolicy::Keep,
            ..StripPolicy::default()
        },
    )
    .expect("compact EXIF strip must not underflow");
    assert_eq!(metadata::extract(&stripped).orientation, 6);
}

#[test]
fn png_inject_icc_removes_stale_cicp_and_srgb() {
    let mut img = image::RgbImage::new(2, 2);
    img.put_pixel(0, 0, image::Rgb([200, 50, 50]));
    let mut raw_png = Vec::new();
    image::DynamicImage::ImageRgb8(img)
        .write_to(
            &mut std::io::Cursor::new(&mut raw_png),
            image::ImageFormat::Png,
        )
        .unwrap();

    fn chunk(typ: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut out = (data.len() as u32).to_be_bytes().to_vec();
        out.extend_from_slice(typ);
        out.extend_from_slice(data);
        let mut crc_in = Vec::with_capacity(4 + data.len());
        crc_in.extend_from_slice(typ);
        crc_in.extend_from_slice(data);
        out.extend_from_slice(&crc32(&crc_in).to_be_bytes());
        out
    }
    let mut png_with_cicp = raw_png[..33].to_vec();
    png_with_cicp.extend_from_slice(&chunk(b"cICP", &[1, 13, 0, 1]));
    png_with_cicp.extend_from_slice(&chunk(b"sRGB", &[0]));
    png_with_cicp.extend_from_slice(&raw_png[33..]);

    let fake_icc = b"TEST_P3_PROFILE_PAYLOAD_1234567890".to_vec();
    let meta = metadata::Canonical {
        icc: Some(fake_icc.clone()),
        ..Default::default()
    };
    let injected = metadata::inject(&png_with_cicp, &meta);
    assert!(
        !injected.windows(4).any(|w| w == b"cICP"),
        "stale cICP must be removed when iCCP is injected"
    );
    assert!(
        !injected.windows(4).any(|w| w == b"sRGB"),
        "stale sRGB must be removed when iCCP is injected"
    );
    let extracted = metadata::extract(&injected);
    assert_eq!(extracted.icc.as_deref(), Some(fake_icc.as_slice()));
}

#[test]
fn detect_recognizes_mif1_avif_compatible_brand() {
    let ftyp_avif = wrap_box(b"ftyp", b"mif1\0\0\0\0miafavif");
    assert_eq!(detect(&ftyp_avif), ImageFormat::Avif);

    let ftyp_heic = wrap_box(b"ftyp", b"mif1\0\0\0\0miafheic");
    assert_eq!(detect(&ftyp_heic), ImageFormat::Heic);

    let ftyp_hevx = wrap_box(b"ftyp", b"hevx\0\0\0\0mif1");
    assert_eq!(detect(&ftyp_hevx), ImageFormat::Heic);
}

#[test]
fn unparseable_iptc_is_reported_dropped_on_non_jpeg() {
    let mut img = image::RgbImage::new(2, 2);
    img.put_pixel(0, 0, image::Rgb([10, 20, 30]));
    let mut png = Vec::new();
    image::DynamicImage::ImageRgb8(img)
        .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .unwrap();

    let meta = metadata::Canonical {
        iptc: Some(b"not-valid-photoshop-app13".to_vec()),
        ..Default::default()
    };
    let injected = metadata::inject_reporting(&png, &meta);
    assert!(
        injected.dropped.contains(&MetaKind::Iptc),
        "unparseable IPTC must be reported dropped on non-JPEG targets"
    );
}
