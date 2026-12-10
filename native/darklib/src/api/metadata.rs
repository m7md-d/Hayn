//! FFI surface for metadata operations — a thin wrapper over `crate::engine`.
//!
//! `detect_format` / `describe_format` / `can_strip_lossless` are trivial, so
//! they're `sync`. `strip_metadata` does the byte surgery off the Dart isolate
//! (FRB runs non-`sync` functions on a worker pool — CLAUDE.md §4).
//!
//! `ImageFormat` is reused straight from the engine (no FFI mirror) so the
//! generated Dart enum has a single source of truth.

use crate::engine::format::{detect, FormatDescriptor, ImageFormat};
use crate::engine::metadata as em;

/// What a container can carry + whether DarkLib can strip it losslessly today
/// (`can_strip` drives UI capability gating without a second call).
pub struct FormatInfo {
    pub format: ImageFormat,
    pub supports_exif: bool,
    pub supports_xmp: bool,
    pub supports_icc: bool,
    pub supports_iptc: bool,
    pub hdr_capable: bool,
    pub can_strip: bool,
}

/// Detect the container from leading bytes. Pure + fast → sync.
#[flutter_rust_bridge::frb(sync)]
pub fn detect_format(bytes: Vec<u8>) -> ImageFormat {
    detect(&bytes)
}

/// Describe the container's metadata abilities (capability matrix for the UI).
#[flutter_rust_bridge::frb(sync)]
pub fn describe_format(bytes: Vec<u8>) -> FormatInfo {
    let f = detect(&bytes);
    let d = FormatDescriptor::of(f);
    FormatInfo {
        format: f,
        supports_exif: d.supports_exif,
        supports_xmp: d.supports_xmp,
        supports_icc: d.supports_icc,
        supports_iptc: d.supports_iptc,
        hdr_capable: d.hdr_capable,
        can_strip: can_strip_format(f),
    }
}

/// Whether DarkLib can strip this container's metadata losslessly today.
#[flutter_rust_bridge::frb(sync)]
pub fn can_strip_lossless(bytes: Vec<u8>) -> bool {
    match detect(&bytes) {
        // A sequence or a top-level box outside item surgery (Hayn IMG-31).
        ImageFormat::Avif | ImageFormat::Heic => em::isobmff::items_only(&bytes),
        f => can_strip_format(f),
    }
}

/// Whether [bytes] carry a video next to the still: a Google / Samsung
/// Motion Photo (XMP `GCamera:MotionPhoto` or `MicroVideo`, Samsung's
/// `MotionPhoto_Data` trailer, or a top-level `mpvd` box in HEIF). A
/// re-encode keeps only the still, so a replace in place would delete the
/// video (Hayn EDIT-15). Scans the whole file, so off the Dart isolate.
pub fn has_motion_video(bytes: Vec<u8>) -> bool {
    em::xmp::mentions_motion_photo(&bytes)
        || bytes.windows(16).any(|w| w == b"MotionPhoto_Data")
        || (matches!(detect(&bytes), ImageFormat::Avif | ImageFormat::Heic)
            && em::isobmff::has_top_level(&bytes, b"mpvd"))
}

/// Whether `bytes` are a HEIF/AVIF with a little-endian EXIF: on some
/// Android devices MediaStore then records wrong dimensions (Hayn EDIT-16),
/// which Hayn checks once per device after a save.
pub fn heif_exif_little_endian(bytes: Vec<u8>) -> bool {
    matches!(detect(&bytes), ImageFormat::Avif | ImageFormat::Heic)
        && em::isobmff::exif_little_endian(&bytes)
}

/// `bytes` (a HEIF/AVIF) with its Exif item at offset 0, which Android skips:
/// for a device that read the prefixed form's dimensions wrongly (EDIT-16).
/// Everything else is kept. An error when there is nothing to rewrite or the
/// surgery cannot be done safely.
pub fn heif_exif_offset_zero(bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    if !matches!(detect(&bytes), ImageFormat::Avif | ImageFormat::Heic) {
        return Err("unsupported: not HEIF/AVIF".into());
    }
    em::isobmff::with_exif_form(&bytes, em::isobmff::ExifForm::OffsetZero)
        .ok_or_else(|| "unsupported: exif item not rewritten".into())
}

fn can_strip_format(f: ImageFormat) -> bool {
    matches!(
        f,
        ImageFormat::Jpeg
            | ImageFormat::Png
            | ImageFormat::Webp
            | ImageFormat::Avif
            | ImageFormat::Heic
    )
}

/// Strip metadata losslessly (no re-encode). `strip_icc` also removes the ICC
/// colour profile (default false = colour-safe); the orientation tag is always
/// kept so the image can't flip. Throws on an unsupported container. Runs off
/// the Dart isolate.
pub fn strip_metadata(bytes: Vec<u8>, strip_icc: bool) -> Result<Vec<u8>, String> {
    let policy = em::StripPolicy {
        icc: if strip_icc {
            em::IccPolicy::Strip
        } else {
            em::IccPolicy::Keep
        },
        orientation: em::OrientationPolicy::Keep,
    };
    em::strip(&bytes, policy).map_err(|e| e.to_string())
}

/// `target` with `source`'s capture date (DateTimeOriginal and its offset)
/// as its only EXIF, for an in-place edit on Android with "keep info" off:
/// MediaStore takes DATE_TAKEN from that tag and sets 0 without it, which
/// moves the photo in the timeline (Hayn EDIT-11). `target` must already be
/// stripped and upright: the injected EXIF has no Orientation, so a target
/// that still shows an EXIF orientation is refused rather than turned.
/// `target` unchanged when `source` has no capture date. Runs off the Dart
/// isolate.
pub fn carry_capture_date(source: Vec<u8>, target: Vec<u8>) -> Result<Vec<u8>, String> {
    let Some(when) = em::extract(&source)
        .exif
        .as_deref()
        .and_then(em::exif::capture_date)
    else {
        return Ok(target);
    };
    let format = crate::engine::format::detect(&target);
    let exif_orientation = !matches!(
        format,
        crate::engine::format::ImageFormat::Avif | crate::engine::format::ImageFormat::Heic
    ) && em::extract(&target).orientation > 1;
    if exif_orientation {
        return Err("target carries an EXIF orientation".into());
    }
    let meta = em::Canonical {
        exif: Some(em::exif::capture_date_only(&when)),
        orientation: 1,
        ..Default::default()
    };
    let em::Injected { bytes, dropped } = em::inject_reporting(&target, &meta);
    if dropped.contains(&em::MetaKind::Exif) {
        return Err("the container could not take the capture date".into());
    }
    Ok(bytes)
}

/// `bytes` without date and time tags (EXIF, GPS, XMP), pixels and every
/// other tag kept, for a copy dated "now" (Hayn IMG-33): what ImageIO cannot
/// rewrite (WebP, AVIF from DarkLib) comes here. Orientation stays: for
/// JPEG/PNG/WebP the rewritten EXIF goes back through the container's inject,
/// which writes EXIF for upright pixels, so a file still turned by its EXIF
/// tag is refused. Bytes unchanged when there is no date. Runs off the Dart
/// isolate.
pub fn strip_dates(bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    let meta = em::extract(&bytes);
    let exif = match meta.exif.as_deref() {
        Some(t) => Some(em::exif::without_dates(t).ok_or("unreadable EXIF")?),
        None => None,
    };
    let xmp = match meta.xmp.as_deref() {
        Some(x) => Some(em::xmp::without_dates(x).ok_or("unreadable XMP")?),
        None => None,
    };
    if exif == meta.exif && xmp == meta.xmp {
        return Ok(bytes);
    }
    let isobmff = matches!(detect(&bytes), ImageFormat::Avif | ImageFormat::Heic);
    // The inject writes metadata for a file without a gain map (Hayn IMG-34);
    // these pixels keep theirs, so a gain-map JPEG is not rewritten here.
    if !isobmff && meta.xmp.as_deref().is_some_and(em::xmp::mentions_gain_map) {
        return Err("a gain map the rewrite would orphan".into());
    }
    if !isobmff && meta.orientation > 1 {
        return Err("an EXIF orientation the inject would reset".into());
    }
    let changed = em::Canonical {
        exif,
        xmp,
        orientation: meta.orientation,
        ..Default::default()
    };
    let em::Injected {
        bytes: out,
        dropped,
    } = em::inject_reporting(&bytes, &changed);
    if !dropped.is_empty() {
        return Err(format!("could not rewrite {dropped:?}"));
    }
    Ok(out)
}

/// What metadata an image carries — for the "what will be removed" preview.
/// Works cross-platform (incl. HEIC/AVIF), unlike `package:exif` on Android.
pub struct MetadataSummary {
    pub has_exif: bool,
    pub has_xmp: bool,
    pub has_icc: bool,
    pub has_gps: bool,
    pub has_date: bool,
    pub has_camera: bool,
    /// EXIF orientation (1..=8; 1 = upright).
    pub orientation: u16,
    pub tag_count: u32,
}

/// What [`transplant_metadata`] made: `target` with `source`'s metadata, and
/// the kinds `source` held that `target` could not take (Hayn RV-04): a JPEG
/// segment past 64 KB, IPTC where the container has no place for it, or a
/// layout outside the supported ones, which leaves `target` as it was.
pub struct Transplanted {
    pub bytes: Vec<u8>,
    pub dropped: Vec<em::MetaKind>,
}

/// Copy `source`'s metadata (EXIF/XMP/ICC/IPTC, kept verbatim) into the
/// already-encoded `target` — e.g. carry camera metadata into a hardware
/// encoder's AVIF output, which the platform encoder itself can't do. Lossless
/// container surgery on `target`, never a corrupt file; what it could not
/// carry is reported, not dropped unsaid. Runs off the Dart isolate.
pub fn transplant_metadata(source: Vec<u8>, target: Vec<u8>) -> Transplanted {
    let meta = em::extract(&source);
    let em::Injected { bytes, dropped } = em::inject_reporting(&target, &meta);
    Transplanted { bytes, dropped }
}

/// Copy descriptive metadata after converting the pixel colours. The target
/// keeps its own colour profile because the source's profile no longer applies.
pub fn transplant_descriptive_metadata(source: Vec<u8>, target: Vec<u8>) -> Transplanted {
    let mut meta = em::extract(&source);
    meta.icc = None;
    let em::Injected { bytes, dropped } = em::inject_reporting(&target, &meta);
    Transplanted { bytes, dropped }
}

/// Summarise the metadata present in an image. Cheap container scan → sync.
#[flutter_rust_bridge::frb(sync)]
pub fn read_metadata_summary(bytes: Vec<u8>) -> MetadataSummary {
    let c = em::extract(&bytes);
    let ex = c.exif.as_deref().and_then(em::exif::summarize);
    MetadataSummary {
        has_exif: c.exif.is_some(),
        has_xmp: c.xmp.is_some(),
        has_icc: c.icc.is_some(),
        has_gps: ex.map(|e| e.has_gps).unwrap_or(false),
        has_date: ex.map(|e| e.has_date).unwrap_or(false),
        has_camera: ex.map(|e| e.has_camera).unwrap_or(false),
        orientation: c.orientation,
        tag_count: ex.map(|e| e.tag_count).unwrap_or(0),
    }
}
