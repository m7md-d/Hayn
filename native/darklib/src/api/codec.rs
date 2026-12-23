//! FFI surface for the ImageCodec (pixel work). Heavy → async (runs off the
//! Dart isolate on the FRB worker pool — CLAUDE.md §4).
//!
//! Stage 3a: PNG/JPEG transcode (pure-Rust). More formats slot in behind the
//! same call as the codec layer grows.

use crate::engine::codec::heif_alpha::{self, AlphaStream};
use crate::engine::codec::heif_hlg::{self, HlgStream};
use crate::engine::codec::{self, Transcoded};

/// Target encode format for [`transcode`].
pub enum CodecFormat {
    Jpeg,
    Png,
    Webp,
    WebpLossless,
    Avif,
    /// AVIF in less time and a larger file, or the other way (Hayn IMG-74).
    AvifFastest,
    AvifStrongest,
}

/// Decode → optional downscale (long edge ≤ `max_edge`; 0 = keep original size)
/// → encode to `format` at `quality` (1..=100; ignored for PNG). Throws on a
/// container the codec layer can't handle yet. `bit_depth` 8 or 10 is the
/// user's choice for AVIF; anything else keeps the default, 10.
fn target_of(format: CodecFormat, quality: u32, bit_depth: u32) -> codec::Target {
    let q = quality.clamp(1, 100) as u8;
    let depth = match bit_depth {
        8 => Some(8),
        10 => Some(10),
        _ => None,
    };
    match format {
        CodecFormat::Jpeg => codec::Target::Jpeg(q),
        CodecFormat::Png => codec::Target::Png,
        CodecFormat::Webp => codec::Target::Webp {
            quality: q,
            lossless: false,
        },
        CodecFormat::WebpLossless => codec::Target::Webp {
            quality: 100,
            lossless: true,
        },
        CodecFormat::Avif => codec::Target::Avif { quality: q, depth },
        CodecFormat::AvifFastest => codec::Target::AvifAt {
            quality: q,
            depth,
            speed: 10,
        },
        CodecFormat::AvifStrongest => codec::Target::AvifAt {
            quality: q,
            depth,
            speed: 4,
        },
    }
}

/// Opaque, upright PNG of `bytes` over white, for a JPEG of a transparent
/// source. Throws on a container the codec cannot decode, or past the budget.
pub fn flatten_on_white(bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    codec::flatten_on_white(&bytes).map_err(|e| e.to_string())
}

/// Upright 8-bit sRGB PNG from a compatible BT.2020 PQ AVIF.
pub fn tone_map_pq_avif(
    bytes: Vec<u8>,
    max_edge: u32,
    keep_metadata: bool,
) -> Result<Vec<u8>, String> {
    codec::tone_map_pq_avif(&bytes, (max_edge > 0).then_some(max_edge), keep_metadata)
        .map_err(|e| e.to_string())
}

/// Decode → optional downscale → encode at `quality` (1..=100; PNG ignores it).
/// `keep_metadata` carries EXIF/XMP/ICC. The result says what happened to an
/// HDR gain map. Throws `preservation_required:…` for PQ/HLG, which this
/// engine cannot render correctly as SDR, and a plain message for containers
/// the codec layer can't handle. `bit_depth`: 8 or 10 for an AVIF, 0 for the
/// default (10).
pub fn transcode(
    bytes: Vec<u8>,
    format: CodecFormat,
    quality: u32,
    max_edge: u32,
    keep_metadata: bool,
    bit_depth: u32,
) -> Result<Transcoded, String> {
    let edge = if max_edge == 0 { None } else { Some(max_edge) };
    codec::transcode(
        &bytes,
        target_of(format, quality, bit_depth),
        edge,
        keep_metadata,
    )
    .map_err(|e| e.to_string())
}

/// A JPEG re-encoded at `quality` (1..=100) a band of rows at a time, with
/// memory near its compressed size whatever its pixel count (Hayn RUN-01 step
/// 6). libjpeg-turbo's settings with optimal Huffman tables, as Android's
/// `Bitmap.compress` writes; pixels in their stored orientation, every
/// metadata segment carried as it is (the EXIF orientation included) and an
/// MPF gain map kept. Throws `unsupported:<why>` for a progressive, CMYK,
/// 12-bit or arithmetic-coded JPEG (another path takes those), `too_large`
/// past the decode budget, and a plain message for damaged data.
pub fn jpeg_reencode(bytes: Vec<u8>, quality: u32) -> Result<Vec<u8>, String> {
    codec::jpeg_stream::reencode(&bytes, quality.clamp(1, 100) as u8).map_err(|e| e.to_string())
}

/// [`jpeg_reencode`] at the upright size `width`×`height`, its gain map with
/// it. Throws `unsupported:<why>` for a grey JPEG too.
pub fn jpeg_reencode_at(
    bytes: Vec<u8>,
    quality: u32,
    width: u32,
    height: u32,
) -> Result<Vec<u8>, String> {
    codec::jpeg_stream::reencode_at(&bytes, quality.clamp(1, 100) as u8, width, height)
        .map_err(|e| e.to_string())
}

/// The image upright at `width`×`height` as an 8-bit PNG with its metadata and
/// profile (Hayn IMG-78). A JPEG is read by rows; `unsupported:whole_decode`
/// for the rest until `whole` says there is room to decode it whole. Throws
/// `preservation_required:…` for PQ/HLG and `unsupported:profile_not_rgb`.
pub fn resize_to_png(
    bytes: Vec<u8>,
    width: u32,
    height: u32,
    whole: bool,
) -> Result<Vec<u8>, String> {
    codec::shrink::resize_to_png(&bytes, width, height, whole).map_err(|e| e.to_string())
}

/// The PNG file at `path` as JPEG, read a few rows at a time, with the
/// encoder settings of [`jpeg_reencode`]. Opaque images; no metadata.
pub fn jpeg_from_png_file(path: String, quality: u32) -> Result<Vec<u8>, String> {
    codec::png_file_to_jpeg(std::path::Path::new(&path), quality.min(100) as u8)
        .map_err(|e| e.to_string())
}

/// The alpha plane of a HEIF image's primary item as an Annex-B HEVC stream,
/// one frame per tile, for an HEVC decoder outside DarkLib; `None` when the
/// image has no alpha. Throws on HEIF whose alpha it cannot lay out (Hayn
/// IMG-15: Android's HEIF decoder drops the plane).
pub fn heif_alpha_stream(bytes: Vec<u8>) -> Result<Option<AlphaStream>, String> {
    heif_alpha::alpha_stream(&bytes).map_err(|e| e.to_string())
}

/// `base` (the platform's upright decode of `source`) with `grey`, the
/// stream's frames decoded to 8-bit full-range grey, as its alpha: an RGBA
/// PNG. Throws when the plane does not fit the image.
pub fn heif_attach_alpha(source: Vec<u8>, base: Vec<u8>, grey: Vec<u8>) -> Result<Vec<u8>, String> {
    heif_alpha::attach_alpha(&source, &base, &grey).map_err(|e| e.to_string())
}

/// One HEIF from two grids of the same tiling: `colour`, and `alpha` whose
/// luma holds the alpha samples, joined as the colour's alpha auxiliary
/// (Hayn IMG-19: Android's muxer writes no alpha item). Throws when the grids
/// differ or either holds anything else.
pub fn heif_join_alpha(colour: Vec<u8>, alpha: Vec<u8>) -> Result<Vec<u8>, String> {
    heif_alpha::join_alpha(&colour, &alpha).map_err(|e| e.to_string())
}

pub fn heif_hlg_stream(source: Vec<u8>) -> Result<HlgStream, String> {
    heif_hlg::stream(&source).map_err(|e| e.to_string())
}

pub fn heif_assemble_sdr(
    source: Vec<u8>,
    ppm_path: String,
    max_edge: u32,
) -> Result<Vec<u8>, String> {
    let file =
        std::fs::File::open(ppm_path).map_err(|_| "cannot open HEIF SDR frames".to_owned())?;
    let ppm = std::io::BufReader::new(file);
    heif_hlg::assemble(&source, ppm, Some(max_edge)).map_err(|e| e.to_string())
}
