//! Metadata EXTRACTION — locate the raw EXIF / XMP / ICC / IPTC blobs in each
//! container and assemble a [`Canonical`]. Best-effort and fully bounds-safe: a
//! blob that's absent or unparseable is simply `None`. The blobs are kept
//! verbatim (no parse→reserialize) so a later `transplant`/`inject` can't drop
//! MakerNotes or private boxes.

use super::carry::XMP_EXT_SIG;
use super::{exif, isobmff, xmp_carry, Canonical};
use crate::engine::format::{detect, ImageFormat};

const XMP_SIG: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";

/// Extract the canonical metadata from any supported container.
pub fn extract(b: &[u8]) -> Canonical {
    let mut c = match detect(b) {
        ImageFormat::Jpeg => jpeg(b),
        ImageFormat::Png => png(b),
        ImageFormat::Webp => webp(b),
        ImageFormat::Avif | ImageFormat::Heic => {
            let (exif, xmp) = isobmff::extract_exif_xmp(b);
            // Prefer an embedded profile; otherwise synthesise one from the nclx
            // code points so a profile-less P3 HEIC keeps its gamut on convert.
            // The primary's own `colr` (Hayn IMG-40); the first in `ipco` only
            // when the item graph cannot be read.
            let icc = isobmff::primary_icc(b)
                .unwrap_or_else(|| isobmff::extract_icc(b))
                .or_else(|| {
                    isobmff::primary_nclx(b)
                        .unwrap_or_else(|| isobmff::extract_nclx(b))
                        .and_then(|(p, t)| crate::engine::color::synthesize_from_cicp(p, t))
                });
            Canonical {
                exif,
                xmp,
                icc,
                ..Default::default()
            }
        }
        _ => Canonical::default(),
    };
    c.orientation = c
        .exif
        .as_deref()
        .and_then(exif::summarize)
        .map(|s| s.orientation)
        .unwrap_or(1);
    c
}

fn jpeg(b: &[u8]) -> Canonical {
    let mut c = Canonical::default();
    if b.len() < 4 || b[0] != 0xFF || b[1] != 0xD8 {
        return c;
    }
    let mut icc: Vec<(u8, u8, &[u8])> = Vec::new();
    // Extended XMP segments: GUID, full length, offset, data.
    let mut extended: Vec<(&[u8], u32, u32, &[u8])> = Vec::new();
    let mut i = 2usize;
    while i + 4 <= b.len() {
        if b[i] != 0xFF {
            break;
        }
        let mut marker = b[i + 1];
        while marker == 0xFF && i + 2 < b.len() {
            i += 1;
            marker = b[i + 1];
        }
        if marker == 0xDA || marker == 0xD9 {
            break; // start of scan / end of image
        }
        if i + 4 > b.len() {
            break;
        }
        let len = ((b[i + 2] as usize) << 8) | (b[i + 3] as usize);
        let seg_end = i + 2 + len;
        if len < 2 || seg_end > b.len() {
            break;
        }
        let payload = &b[i + 4..seg_end];
        match marker {
            0xE1 => {
                if let Some(rest) = payload.strip_prefix(b"Exif\0\0".as_slice()) {
                    c.exif.get_or_insert_with(|| rest.to_vec());
                } else if let Some(rest) = payload.strip_prefix(XMP_SIG) {
                    c.xmp.get_or_insert_with(|| rest.to_vec());
                } else if let Some(rest) = payload.strip_prefix(XMP_EXT_SIG) {
                    if rest.len() >= 40 {
                        let n = u32::from_be_bytes([rest[32], rest[33], rest[34], rest[35]]);
                        let at = u32::from_be_bytes([rest[36], rest[37], rest[38], rest[39]]);
                        extended.push((&rest[..32], n, at, &rest[40..]));
                    }
                }
            }
            0xE2 => {
                // ICC_PROFILE\0 + seq(1) + count(1) + chunk.
                if payload.len() > 14 && payload.starts_with(b"ICC_PROFILE\0".as_slice()) {
                    icc.push((payload[12], payload[13], &payload[14..]));
                }
            }
            0xED => match &mut c.iptc {
                // Photoshop continues resources too large for one segment in
                // the next, each behind its own signature.
                Some(iptc) => {
                    if let Some(rest) = payload.strip_prefix(PHOTOSHOP_SIG) {
                        iptc.extend_from_slice(rest);
                    }
                }
                None => c.iptc = Some(payload.to_vec()),
            },
            _ => {}
        }
        i = seg_end;
    }
    c.icc = icc_profile(icc);
    c.xmp_extended = c
        .xmp
        .as_deref()
        .and_then(xmp_carry::extended_guid)
        .and_then(|guid| extended_xmp(&extended, guid.as_bytes()));
    c
}

/// The APP13 signature of Photoshop's image resources.
const PHOTOSHOP_SIG: &[u8] = b"Photoshop 3.0\0";

/// The Extended XMP the main packet names by `guid`, joined from its
/// segments by offset: every byte of the stated length once, else none (a
/// gap, an overlap or a disagreeing length is not a packet to guess at).
fn extended_xmp(segments: &[(&[u8], u32, u32, &[u8])], guid: &[u8]) -> Option<Vec<u8>> {
    let mut parts: Vec<_> = segments.iter().filter(|s| s.0 == guid).collect();
    let total = parts.first()?.1 as usize;
    parts.sort_by_key(|s| s.2);
    let mut out = Vec::with_capacity(total.min(1 << 24));
    for &&(_, n, at, data) in &parts {
        if n as usize != total || at as usize != out.len() {
            return None;
        }
        out.extend_from_slice(data);
    }
    (out.len() == total).then_some(out)
}

/// The profile from its APP2 chunks, joined by their numbers (Hayn RV-04):
/// every chunk of the same count, numbered 1 to count, each once. Anything
/// else is no profile, rather than one read in the wrong order or with a gap.
fn icc_profile(mut chunks: Vec<(u8, u8, &[u8])>) -> Option<Vec<u8>> {
    let count = chunks.first()?.1;
    chunks.sort_by_key(|&(seq, _, _)| seq);
    let numbered = chunks.len() == count as usize
        && chunks
            .iter()
            .enumerate()
            .all(|(k, &(seq, n, _))| n == count && seq as usize == k + 1);
    numbered.then(|| {
        chunks
            .iter()
            .flat_map(|&(_, _, data)| data)
            .copied()
            .collect()
    })
}

fn png(b: &[u8]) -> Canonical {
    let mut c = Canonical::default();
    const SIG: [u8; 8] = [137, 80, 78, 71, 13, 10, 26, 10];
    if b.len() < 8 || b[..8] != SIG {
        return c;
    }
    let mut i = 8usize;
    while i + 8 <= b.len() {
        let len = ((b[i] as usize) << 24)
            | ((b[i + 1] as usize) << 16)
            | ((b[i + 2] as usize) << 8)
            | (b[i + 3] as usize);
        let kind = &b[i + 4..i + 8];
        let chunk_end = i + 12 + len;
        if chunk_end > b.len() {
            break;
        }
        let data = &b[i + 8..i + 8 + len];
        if kind == b"eXIf" {
            c.exif.get_or_insert_with(|| data.to_vec());
        } else if kind == b"cICP" && data.len() >= 4 {
            // PNG gives cICP precedence over iCCP; an SDR one becomes a matrix
            // profile, as for an AVIF nclx, so a cICP-only P3 PNG keeps its
            // gamut on convert (Hayn IMG-08).
            if let Some(profile) =
                crate::engine::color::synthesize_from_cicp(data[0] as u16, data[1] as u16)
            {
                c.icc = Some(profile);
            }
        } else if kind == b"iCCP" {
            // Decompress to the raw ICC so Canonical.icc is the uniform
            // uncompressed profile across every container (JPEG/WebP store it
            // raw; only PNG's iCCP is zlib-compressed).
            if let Some(profile) = decode_iccp(data) {
                c.icc.get_or_insert(profile);
            }
        } else if kind == b"iTXt" && data.starts_with(b"XML:com.adobe.xmp\0".as_slice()) {
            if let Some(packet) = itxt_text(data) {
                c.xmp.get_or_insert(packet);
            }
        }
        if kind == b"IEND" {
            break;
        }
        i = chunk_end;
    }
    c
}

fn webp(b: &[u8]) -> Canonical {
    let mut c = Canonical::default();
    if b.len() < 16 || &b[0..4] != b"RIFF" || &b[8..12] != b"WEBP" {
        return c;
    }
    let mut i = 12usize;
    while i + 8 <= b.len() {
        let fourcc = &b[i..i + 4];
        let size = (b[i + 4] as usize)
            | ((b[i + 5] as usize) << 8)
            | ((b[i + 6] as usize) << 16)
            | ((b[i + 7] as usize) << 24);
        let padded = size + (size & 1);
        let chunk_end = i + 8 + padded;
        if chunk_end > b.len() {
            break;
        }
        let data = &b[i + 8..i + 8 + size];
        if fourcc == b"EXIF" {
            let tiff = data.strip_prefix(b"Exif\0\0".as_slice()).unwrap_or(data);
            c.exif.get_or_insert_with(|| tiff.to_vec());
        } else if fourcc == b"XMP " {
            c.xmp.get_or_insert_with(|| data.to_vec());
        } else if fourcc == b"ICCP" {
            c.icc.get_or_insert_with(|| data.to_vec());
        }
        i = chunk_end;
    }
    c
}

/// The text of an `iTXt` chunk: keyword, compression flag and method,
/// language tag and translated keyword (each null-terminated), then the text,
/// inflated when the flag says so. `None` for a chunk that does not parse.
fn itxt_text(data: &[u8]) -> Option<Vec<u8>> {
    let key = data.iter().position(|&b| b == 0)?;
    let (flag, method) = (*data.get(key + 1)?, *data.get(key + 2)?);
    let rest = data.get(key + 3..)?;
    let lang = rest.iter().position(|&b| b == 0)?;
    let rest = &rest[lang + 1..];
    let translated = rest.iter().position(|&b| b == 0)?;
    let text = &rest[translated + 1..];
    match (flag, method) {
        (0, _) => Some(text.to_vec()),
        (1, 0) => miniz_oxide::inflate::decompress_to_vec_zlib_with_limit(text, 64 << 20).ok(),
        _ => None,
    }
}

/// Decompress a PNG `iCCP` chunk to the raw ICC profile. Layout: profile name
/// (1..=79 bytes, null-terminated) + compression method (1 byte, must be 0 =
/// zlib) + the zlib-compressed profile. Returns `None` on a malformed or
/// non-zlib chunk (best-effort — the profile is then simply absent).
fn decode_iccp(data: &[u8]) -> Option<Vec<u8>> {
    let nul = data.iter().position(|&b| b == 0)?;
    if *data.get(nul + 1)? != 0 {
        return None; // only compression method 0 (zlib) is defined
    }
    let compressed = data.get(nul + 2..)?;
    miniz_oxide::inflate::decompress_to_vec_zlib_with_limit(compressed, 64 << 20).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seg(out: &mut Vec<u8>, marker: u8, payload: &[u8]) {
        out.push(0xFF);
        out.push(marker);
        out.extend_from_slice(&((payload.len() + 2) as u16).to_be_bytes());
        out.extend_from_slice(payload);
    }

    #[test]
    fn extracts_jpeg_exif_xmp_icc() {
        let mut j = vec![0xFF, 0xD8];
        let mut exif = b"Exif\0\0".to_vec();
        exif.extend_from_slice(b"II\x2a\x00\x08\x00\x00\x00"); // tiny TIFF header
        seg(&mut j, 0xE1, &exif);
        let mut xmp = XMP_SIG.to_vec();
        xmp.extend_from_slice(b"<x:xmpmeta/>");
        seg(&mut j, 0xE1, &xmp);
        let mut icc = b"ICC_PROFILE\0\x01\x01".to_vec();
        icc.extend_from_slice(b"icc-bytes");
        seg(&mut j, 0xE2, &icc);
        j.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x02, 0xAA, 0xFF, 0xD9]);

        let c = extract(&j);
        assert!(c.exif.as_deref().unwrap().starts_with(b"II"));
        assert_eq!(c.xmp.as_deref(), Some(b"<x:xmpmeta/>".as_slice()));
        assert_eq!(c.icc.as_deref(), Some(b"icc-bytes".as_slice()));
    }

    #[test]
    fn extracts_webp_exif_strips_prefix() {
        let mut chunks = Vec::new();
        chunks.extend_from_slice(b"VP8X");
        chunks.extend_from_slice(&10u32.to_le_bytes());
        chunks.extend_from_slice(&[0x08, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        let mut exif_chunk = b"Exif\0\0".to_vec();
        exif_chunk.extend_from_slice(b"MM\x00\x2a\x00\x00\x00\x08");
        chunks.extend_from_slice(b"EXIF");
        chunks.extend_from_slice(&(exif_chunk.len() as u32).to_le_bytes());
        chunks.extend_from_slice(&exif_chunk);
        if exif_chunk.len() & 1 == 1 {
            chunks.push(0);
        }

        let mut f = Vec::new();
        f.extend_from_slice(b"RIFF");
        f.extend_from_slice(&((4 + chunks.len()) as u32).to_le_bytes());
        f.extend_from_slice(b"WEBP");
        f.extend_from_slice(&chunks);

        let c = extract(&f);
        assert_eq!(
            c.exif.as_deref(),
            Some(b"MM\x00\x2a\x00\x00\x00\x08".as_slice())
        );
    }

    #[test]
    fn avif_nclx_gets_a_synthesized_icc() {
        fn boxx(t: &[u8; 4], body: &[u8]) -> Vec<u8> {
            let mut v = ((8 + body.len()) as u32).to_be_bytes().to_vec();
            v.extend_from_slice(t);
            v.extend_from_slice(body);
            v
        }
        let mut nclx = b"nclx".to_vec();
        nclx.extend_from_slice(&12u16.to_be_bytes()); // Display P3 primaries
        nclx.extend_from_slice(&13u16.to_be_bytes()); // sRGB transfer
        nclx.extend_from_slice(&1u16.to_be_bytes()); // matrix
        nclx.push(0x80);
        let iprp = boxx(b"iprp", &boxx(b"ipco", &boxx(b"colr", &nclx)));
        let mut meta_body = vec![0, 0, 0, 0];
        meta_body.extend_from_slice(&iprp);
        let file = [
            boxx(b"ftyp", b"avif\0\0\0\0avif"),
            boxx(b"meta", &meta_body),
        ]
        .concat();

        // No embedded profile, but the nclx code points yield a synthesised ICC.
        let icc = extract(&file).icc.expect("nclx → synthesised ICC");
        assert_eq!(&icc[36..40], b"acsp", "a valid ICC profile");
    }

    fn jpeg_with_icc_chunks(chunks: &[(u8, u8, &[u8])]) -> Vec<u8> {
        let mut j = vec![0xFF, 0xD8];
        for &(seq, count, data) in chunks {
            let mut p = b"ICC_PROFILE\0".to_vec();
            p.extend_from_slice(&[seq, count]);
            p.extend_from_slice(data);
            seg(&mut j, 0xE2, &p);
        }
        j.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x02, 0xAA, 0xFF, 0xD9]);
        j
    }

    /// ICC chunks are joined by their numbers, not as they come; a gap, a
    /// repeat or a disagreeing count is no profile (Hayn RV-04).
    #[test]
    fn jpeg_icc_chunks_join_by_number() {
        let out_of_order = jpeg_with_icc_chunks(&[(2, 2, b"-two"), (1, 2, b"one")]);
        assert_eq!(
            extract(&out_of_order).icc.as_deref(),
            Some(b"one-two".as_slice())
        );
        for bad in [
            jpeg_with_icc_chunks(&[(1, 3, b"a"), (3, 3, b"c")]),
            jpeg_with_icc_chunks(&[(1, 2, b"a"), (1, 2, b"a")]),
            jpeg_with_icc_chunks(&[(1, 2, b"a"), (2, 3, b"b")]),
            jpeg_with_icc_chunks(&[(0, 1, b"a")]),
        ] {
            assert_eq!(extract(&bad).icc, None);
        }
    }
}
