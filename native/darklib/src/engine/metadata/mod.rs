//! Lossless metadata operations — container surgery, NEVER re-encode (CLAUDE.md
//! §2). Two paths the caller must not confuse (docs/10-DARKLIB.md §4):
//!   • `strip` — remove metadata per a policy (this stage).
//!   • (Stage 1c) `extract` / `inject` / `transplant`.
//!
//! Each format keeps its own surgery in a submodule; this module only sniffs
//! the container and dispatches.

pub(crate) mod carry;
pub mod exif;
mod extract;
mod inject;
mod iptc;
pub mod isobmff;
pub mod jpeg;
mod md5;
pub mod png;
pub mod webp;
pub mod xmp;
mod xmp_carry;

pub use extract::extract;
pub use inject::{inject, inject_reporting, Injected};

use crate::engine::error::{DarkError, Result};
use crate::engine::format::{detect, ImageFormat};

/// Canonical metadata model, the intermediate form every conversion carries
/// metadata through (Hayn metadata model, docs/10-DARKLIB.md): the raw EXIF
/// (TIFF block), XMP, ICC and IPTC blobs kept VERBATIM (no parse→reserialize,
/// so MakerNotes / private boxes survive) plus the unified orientation derived
/// from EXIF (1 = upright). The same in every container: `xmp` is the bare
/// packet (a PNG's `iTXt` unwrapped and inflated), `icc` the raw profile
/// (JPEG's chunks joined, PNG's inflated, a `nclx`/`cICP` made a profile).
/// Produced by [`extract`]; written by [`inject`] through `carry::for_target`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Canonical {
    pub exif: Option<Vec<u8>>,
    pub xmp: Option<Vec<u8>>,
    /// A JPEG's Extended XMP, joined from its segments: the properties that
    /// did not fit the main packet, which names it by GUID.
    pub xmp_extended: Option<Vec<u8>>,
    pub icc: Option<Vec<u8>>,
    /// A JPEG's APP13 payload (Photoshop's image resources, IPTC-IIM among
    /// them), its segments joined.
    pub iptc: Option<Vec<u8>>,
    pub orientation: u16,
}

/// A kind of metadata [`Canonical`] carries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MetaKind {
    Exif,
    Xmp,
    Icc,
    Iptc,
}

/// Whether [`bytes`] hold a video next to the still: a Google / Samsung Motion
/// Photo, by its XMP, Samsung's trailer or a top-level `mpvd` box.
pub fn has_motion_video(bytes: &[u8]) -> bool {
    xmp::mentions_motion_photo(bytes)
        || bytes.windows(16).any(|w| w == b"MotionPhoto_Data")
        || (matches!(detect(bytes), ImageFormat::Avif | ImageFormat::Heic)
            && isobmff::has_top_level(bytes, b"mpvd"))
}

/// What to do with the ICC colour profile when stripping. Removing it blind
/// changes the rendered colours, so the default keeps it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IccPolicy {
    /// Preserve the ICC profile (default — colour-safe).
    Keep,
    /// Remove the ICC profile too (the caller accepts the colour shift, or has
    /// already converted to sRGB).
    Strip,
}

/// What to do with the EXIF orientation tag when stripping. Removing the tag
/// without baking the rotation into the pixels would flip the image, so the
/// only option today is `Keep`. Baking needs a pixel pass and lands with the
/// codec stage (Stage 3+).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OrientationPolicy {
    /// Keep the orientation tag so the image stays upright (default).
    Keep,
}

/// Policy for [`strip`]. The default is colour-safe and upright: keep the ICC
/// profile and the orientation tag, drop everything else (EXIF/GPS, XMP, IPTC,
/// comments, timestamps).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StripPolicy {
    pub icc: IccPolicy,
    pub orientation: OrientationPolicy,
}

impl Default for StripPolicy {
    fn default() -> Self {
        Self {
            icc: IccPolicy::Keep,
            orientation: OrientationPolicy::Keep,
        }
    }
}

/// Strip metadata losslessly per `policy`, dispatching on the detected
/// container. Returns the new bytes (identical pixels, same container).
///
/// Returns [`DarkError::UnsupportedFormat`] for containers without an in-Rust
/// editor yet (AVIF/HEIF land in Stage 1b) — the caller must skip, never
/// degrade by re-encoding.
pub fn strip(bytes: &[u8], policy: StripPolicy) -> Result<Vec<u8>> {
    match detect(bytes) {
        ImageFormat::Jpeg => jpeg::strip(bytes, policy),
        ImageFormat::Png => png::strip(bytes, policy),
        ImageFormat::Webp => webp::strip(bytes, policy),
        // AVIF/HEIF share the ISOBMFF container — EXIF/XMP item surgery.
        ImageFormat::Avif | ImageFormat::Heic => isobmff::strip(bytes, policy),
        _ => Err(DarkError::UnsupportedFormat),
    }
}
