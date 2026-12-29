//! Lossless EXIF / XMP strip for ISOBMFF still images (AVIF, HEIF/HEIC).
//!
//! This is the capability Android never had (the Dart path only stripped JPEG/
//! PNG/WebP; HEIC/AVIF needed iOS ImageIO). EXIF and XMP live as *items* inside
//! the `meta` box, with their bytes in `mdat`. Removing them means rewriting
//! `iinf`/`iloc`/`iref` and rebuilding `mdat` — and because `iloc` stores
//! ABSOLUTE file offsets, every surviving item's offset shifts.
//!
//! Rather than patch offsets in place (one slip = a corrupt image — the exact
//! failure we must never ship), we **rebuild with fresh offsets**: copy only the
//! kept items' data into a new `mdat`, recompute their `iloc` offsets, and then
//! **self-validate** the result — re-parse it and byte-compare every kept item
//! (incl. the primary image) against the source. Any mismatch, or any structure
//! outside the supported subset, returns `UnsupportedFormat` so the caller skips
//! the file untouched. The codec payload (AV1/HEVC) is never touched.
//!
//! ICC/orientation in ISOBMFF are stored as item *properties* (`iprp`), not as
//! items, and are handled in the colour/correctness stage — not here.

use std::collections::{HashMap, HashSet};
use std::ops::Range;

use super::StripPolicy;
use crate::engine::error::{DarkError, Result};

/// Strip EXIF + XMP items. `policy` is accepted for interface symmetry but ICC/
/// orientation don't apply to item-level surgery (see module docs).
pub fn strip(b: &[u8], _policy: StripPolicy) -> Result<Vec<u8>> {
    let b = without_samsung_boxes(b).ok_or(DarkError::UnsupportedFormat)?;
    strip_inner(b).ok_or(DarkError::UnsupportedFormat)
}

/// Whether every top-level box is one item surgery accounts for (`ftyp`,
/// `meta`, `mdat`, `free`, `skip`). A sequence's `moov` holds absolute sample
/// offsets and its own `udta` metadata, and a top-level `uuid` can carry XMP
/// (ExifTool writes GPS there): rebuilding `meta`/`mdat` would leave that
/// metadata behind or the samples misplaced, so such files are not stripped
/// (Hayn IMG-31). Malformed box sizes also answer false. What a Samsung phone
/// adds after the image does not count: [`strip`] drops it.
pub fn items_only(b: &[u8]) -> bool {
    without_samsung_boxes(b).is_some()
}

/// `b` without the boxes a Samsung phone writes after the image (Hayn
/// AUD-45): `mpvd`, a Motion Photo's video, and `sefd`, its own metadata.
/// Both go with the rest, as the same data after a JPEG does (IMG-32). None
/// when any other box is outside item surgery ([`items_only`]).
fn without_samsung_boxes(b: &[u8]) -> Option<&[u8]> {
    let mut i = 0usize;
    let mut image_end = None;
    while i < b.len() {
        let head = b.get(i..i + 8)?;
        let size32 = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as usize;
        let size = match size32 {
            0 => b.len() - i,
            1 => {
                let s = b.get(i + 8..i + 16)?;
                usize::try_from(u64::from_be_bytes(s.try_into().ok()?)).ok()?
            }
            n => n,
        };
        if size < 8 {
            return None;
        }
        match &head[4..8] {
            b"mpvd" | b"sefd" => image_end = image_end.or(Some(i)),
            b"ftyp" | b"meta" | b"mdat" | b"free" | b"skip" if image_end.is_none() => {}
            _ => return None,
        }
        i = i.checked_add(size).filter(|&n| n <= b.len())?;
    }
    Some(&b[..image_end.unwrap_or(b.len())])
}

/// Raw EXIF (TIFF block) + XMP packet extracted from an ISOBMFF image.
type ExifXmp = (Option<Vec<u8>>, Option<Vec<u8>>);

/// Extract the raw EXIF (TIFF block) and XMP packet, if present. Reuses the box
/// parser; best-effort and bounds-safe (returns `(None, None)` on anything it
/// can't read).
/// Whether a top-level box of type `typ` is present (a walk that stops at
/// the first malformed size).
pub fn has_top_level(b: &[u8], typ: &[u8; 4]) -> bool {
    let mut i = 0usize;
    while let Some(head) = b.get(i..i + 8) {
        if &head[4..8] == typ {
            return true;
        }
        let size = match u32::from_be_bytes([head[0], head[1], head[2], head[3]]) {
            0 => return false,
            1 => match b.get(i + 8..i + 16).and_then(|s| s.try_into().ok()) {
                Some(s) => match usize::try_from(u64::from_be_bytes(s)) {
                    Ok(v) => v,
                    Err(_) => return false,
                },
                None => return false,
            },
            n => n as usize,
        };
        if size < 8 {
            return false;
        }
        match i.checked_add(size) {
            Some(n) => i = n,
            None => return false,
        }
    }
    false
}

/// How an Exif item holds its TIFF block (Hayn EDIT-16).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExifForm {
    /// exif_tiff_header_offset 6, then `Exif\0\0`, then the TIFF block, as
    /// Apple ImageIO and libheif write it. Android's HEIF extractor reads no
    /// EXIF from offset 0, so this is the form MediaStore takes a DATE_TAKEN
    /// from.
    Prefixed,
    /// exif_tiff_header_offset 0, the TIFF block right after: Android skips
    /// it. For a device whose MediaProvider, once it reads a HEIF's EXIF,
    /// reads `ispe` in that EXIF's byte order: a little-endian block gave
    /// 49167×53259 for 4032×3024 on the Android 15 emulator, while Android 17
    /// (Galaxy S25 Edge) read the same file right (2026-12-01). Hayn finds out
    /// per device (`HeifExifForm`).
    OffsetZero,
}

/// An Exif item's data for the TIFF block `tiff` in `form`.
pub fn exif_item_payload(tiff: &[u8], form: ExifForm) -> Vec<u8> {
    let mut p = Vec::with_capacity(10 + tiff.len());
    match form {
        ExifForm::Prefixed => {
            p.extend_from_slice(&6u32.to_be_bytes());
            p.extend_from_slice(b"Exif\0\0");
        }
        ExifForm::OffsetZero => p.extend_from_slice(&0u32.to_be_bytes()),
    }
    p.extend_from_slice(tiff);
    p
}

/// Whether `b` is a HEIF/AVIF whose EXIF is little-endian (`II`): the case a
/// device may read wrongly once its Exif item is prefixed (EDIT-16).
pub fn exif_little_endian(b: &[u8]) -> bool {
    extract_exif_xmp(b)
        .0
        .is_some_and(|tiff| tiff.starts_with(b"II"))
}

/// `b` with its Exif item rewritten in `form`, everything else kept (the
/// XMP and ICC re-injected as they were). `None` when `b` has no EXIF or the
/// surgery is outside the supported subset.
pub fn with_exif_form(b: &[u8], form: ExifForm) -> Option<Vec<u8>> {
    let (exif, xmp) = extract_exif_xmp(b);
    let exif = exif?;
    let bare = strip(b, super::StripPolicy::default()).ok()?;
    inject_inner(&bare, Some(&exif), xmp.as_deref(), None, form)
}

pub fn extract_exif_xmp(b: &[u8]) -> ExifXmp {
    extract_inner(b).unwrap_or((None, None))
}

fn extract_inner(b: &[u8]) -> Option<ExifXmp> {
    let top = boxes_in(b, 0, b.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mc = boxes_in(b, meta.body + 4, meta.end)?;
    let iinf = *mc.iter().find(|x| x.typ == *b"iinf")?;
    let iloc_box = *mc.iter().find(|x| x.typ == *b"iloc")?;
    let (_v, items) = parse_iinf(b, iinf)?;
    let loc = parse_iloc(b, iloc_box)?;

    let mut exif = None;
    let mut xmp = None;
    let mut budget = b.len();
    for (it, _) in &items {
        let Some(l) = loc.items.iter().find(|x| x.id == it.id) else {
            continue;
        };
        if it.typ == *b"Exif" {
            if let Some(data) = read_item(b, l, &mut budget) {
                // data = u32 exif_tiff_header_offset + the TIFF block.
                if data.len() >= 4 {
                    let off = u32::from_be_bytes([data[0], data[1], data[2], data[3]]) as usize;
                    if let Some(start) = 4usize.checked_add(off) {
                        if start <= data.len() {
                            exif = Some(data[start..].to_vec());
                        }
                    }
                }
            }
        } else if is_xmp(it) {
            if let Some(data) = read_item(b, l, &mut budget) {
                xmp = Some(data);
            }
        }
    }
    Some((exif, xmp))
}

/// Extract an embedded ICC profile — the `colr` item property of type `prof`
/// (or restricted `rICC`) inside `iprp`/`ipco`. Best-effort and bounds-safe.
///
/// nclx (coding-independent code points — the Display-P3 tag iPhone HEIC uses
/// instead of an embedded profile) is intentionally NOT returned here: it isn't
/// an ICC blob, and mapping it to one is a separate colour-management step.
pub fn extract_icc(b: &[u8]) -> Option<Vec<u8>> {
    let top = boxes_in(b, 0, b.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mc = boxes_in(b, meta.body + 4, meta.end)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipco = *boxes_in(b, iprp.body, iprp.end)?
        .iter()
        .find(|x| x.typ == *b"ipco")?;
    for prop in boxes_in(b, ipco.body, ipco.end)? {
        // `colr` is a plain box: colour_type(4) then, for prof/rICC, the profile.
        if prop.typ == *b"colr" {
            let ct = b.get(prop.body..prop.body + 4)?;
            if ct == b"prof" || ct == b"rICC" {
                return b.get(prop.body + 4..prop.end).map(<[u8]>::to_vec);
            }
        }
    }
    None
}

/// Read the nclx colour code points (`colour_primaries`, `transfer_characteristics`)
/// from a `colr`/`nclx` property, if present. Lets a profile-less AVIF/HEIF (e.g.
/// iPhone's Display-P3 HEIC) be given a synthesised ICC on convert. `None` when
/// there is no nclx `colr`.
pub fn extract_nclx(b: &[u8]) -> Option<(u16, u16)> {
    let top = boxes_in(b, 0, b.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mc = boxes_in(b, meta.body + 4, meta.end)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipco = *boxes_in(b, iprp.body, iprp.end)?
        .iter()
        .find(|x| x.typ == *b"ipco")?;
    for prop in boxes_in(b, ipco.body, ipco.end)? {
        if prop.typ == *b"colr" && b.get(prop.body..prop.body + 4)? == b"nclx" {
            // nclx: colour_type(4) + primaries(2) + transfer(2) + matrix(2) + range(1)
            return Some((be_u16(b, prop.body + 4)?, be_u16(b, prop.body + 6)?));
        }
    }
    None
}

/// nclx `(colour_primaries, transfer_characteristics)` associated with the
/// PRIMARY item (a grid falls back to its first tile). Unlike [`extract_nclx`],
/// a `colr` on a gain-map or `tmap` item (which describes the alternate HDR
/// rendition) is never mistaken for the primary's. Outer `None`: the item
/// graph could not be read. Inner `None`: the primary carries no nclx.
pub fn primary_nclx(b: &[u8]) -> Option<Option<(u16, u16)>> {
    let mc = meta_children(b)?;
    let primary = parse_pitm(b, *mc.iter().find(|x| x.typ == *b"pitm")?)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipc = boxes_in(b, iprp.body, iprp.end)?;
    let ipco = *ipc.iter().find(|x| x.typ == *b"ipco")?;
    let ipma = *ipc.iter().find(|x| x.typ == *b"ipma")?;
    let props = boxes_in(b, ipco.body, ipco.end)?;
    let assoc = parse_ipma(b, ipma)?;
    let nclx_of = |id: u32| -> Option<Option<(u16, u16)>> {
        let idxs = assoc.iter().find(|(item, _)| *item == id).map(|(_, i)| i);
        for &idx in idxs.into_iter().flatten() {
            let Some(p) = (idx as usize).checked_sub(1).and_then(|k| props.get(k)) else {
                continue;
            };
            if p.typ == *b"colr" && b.get(p.body..p.body + 4) == Some(b"nclx") {
                return Some(Some((be_u16(b, p.body + 4)?, be_u16(b, p.body + 6)?)));
            }
        }
        Some(None)
    };
    match nclx_of(primary)? {
        Some(found) => Some(Some(found)),
        None if item_type(b, primary) == Some(*b"grid") => {
            let first_tile = *dimg_targets(b, primary)?.first()?;
            nclx_of(first_tile)
        }
        None => Some(None),
    }
}

/// The ICC profile (`colr` `prof`/`rICC`) associated with the PRIMARY item
/// (a grid falls back to its first tile), like [`primary_nclx`]: a profile on
/// a gain-map or `tmap` item is never taken for the base's (Hayn IMG-40).
/// Outer `None`: the item graph could not be read.
pub fn primary_icc(b: &[u8]) -> Option<Option<Vec<u8>>> {
    let primary = primary_item_id(b)?;
    let icc_of = |id: u32| -> Option<Option<Vec<u8>>> {
        let props = item_properties(b, id)?;
        Some(props.into_iter().find_map(|p| {
            let ct = p.get(8..12)?;
            (p.get(4..8) == Some(b"colr") && (ct == b"prof" || ct == b"rICC"))
                .then(|| p[12..].to_vec())
        }))
    };
    match icc_of(primary)? {
        Some(found) => Some(Some(found)),
        None if item_type(b, primary) == Some(*b"grid") => {
            let first_tile = *dimg_targets(b, primary)?.first()?;
            icc_of(first_tile)
        }
        None => Some(None),
    }
}

/// Bits per channel of the primary image: its `pixi`, else the coding
/// configuration (`av1C` high_bitdepth/twelve_bit, `hvcC` bitDepthLumaMinus8)
/// of the item or, for a grid, of its first tile. `None` when none says.
pub fn primary_bit_depth(b: &[u8]) -> Option<u8> {
    let primary = primary_item_id(b)?;
    let depth_of = |id: u32| -> Option<u8> {
        let props = item_properties(b, id)?;
        let typ = |p: &Vec<u8>, t: &[u8; 4]| p.get(4..8) == Some(&t[..]);
        // pixi: FullBox, num_channels, then bits per channel.
        if let Some(p) = props.iter().find(|p| typ(p, b"pixi")) {
            if *p.get(12)? > 0 {
                return p.get(13).copied();
            }
        }
        if let Some(p) = props.iter().find(|p| typ(p, b"av1C")) {
            let flags = *p.get(8 + 2)?;
            return Some(match (flags & 0x40 != 0, flags & 0x20 != 0) {
                (true, true) => 12,
                (true, false) => 10,
                _ => 8,
            });
        }
        let p = props.iter().find(|p| typ(p, b"hvcC"))?;
        Some((p.get(8 + 17)? & 7) + 8)
    };
    depth_of(primary).or_else(|| {
        (item_type(b, primary) == Some(*b"grid"))
            .then(|| dimg_targets(b, primary)?.first().copied())
            .flatten()
            .and_then(depth_of)
    })
}

/// The `meta` box's child boxes — the shared entry point for the item readers.
fn meta_children(b: &[u8]) -> Option<Vec<Bx>> {
    let top = boxes_in(b, 0, b.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    boxes_in(b, meta.body + 4, meta.end)
}

/// The primary item's ID (`pitm`). Read-only and bounds-safe.
pub fn primary_item_id(b: &[u8]) -> Option<u32> {
    let mc = meta_children(b)?;
    parse_pitm(b, *mc.iter().find(|x| x.typ == *b"pitm")?)
}

/// Every item's ID and 4CC type, in `iinf` order.
pub fn items(b: &[u8]) -> Option<Vec<(u32, [u8; 4])>> {
    let mc = meta_children(b)?;
    let (_v, items) = parse_iinf(b, *mc.iter().find(|x| x.typ == *b"iinf")?)?;
    Some(items.iter().map(|(it, _)| (it.id, it.typ)).collect())
}

/// The 4CC item type of item `id` (e.g. `av01`, `grid`, `Exif`).
pub fn item_type(b: &[u8], id: u32) -> Option<[u8; 4]> {
    let mc = meta_children(b)?;
    let (_v, items) = parse_iinf(b, *mc.iter().find(|x| x.typ == *b"iinf")?)?;
    items
        .iter()
        .find(|(it, _)| it.id == id)
        .map(|(it, _)| it.typ)
}

/// Read item `id`'s data, supporting construction_method 0 (absolute file
/// offsets) and 1 (offsets into the `idat` box payload — how grid descriptors
/// are usually stored).
pub fn read_item_by_id(b: &[u8], id: u32) -> Option<Vec<u8>> {
    read_item_by_id_within(b, id, &mut b.len())
}

/// [`read_item_by_id`] spending from `budget`, which a loop over several
/// items (a grid's tiles) shares so that together they read at most that.
pub fn read_item_by_id_within(b: &[u8], id: u32, budget: &mut usize) -> Option<Vec<u8>> {
    let mc = meta_children(b)?;
    let loc = parse_iloc(b, *mc.iter().find(|x| x.typ == *b"iloc")?)?;
    let l = loc.items.iter().find(|x| x.id == id)?;
    match l.method {
        0 => read_item(b, l, budget),
        1 => {
            let idat = *mc.iter().find(|x| x.typ == *b"idat")?;
            gather(b, idat.body..idat.end, l.base_offset, &l.extents, budget)
        }
        _ => None,
    }
}

/// Where the `mdat` box starts that the file ends inside of: an unfinished
/// download or copy, or a wrong size. The other readers here refuse such a
/// file at that box, whether or not an image's own data is all there.
pub fn cut_media_box(b: &[u8]) -> Option<usize> {
    let mut at = 0usize;
    loop {
        let size = be_u32(b, at)?;
        let cut = (b.get(at + 4..at + 8)? == b"mdat").then_some(at);
        let size = match size {
            0 => return None, // to the end of the file, wherever that is
            1 => match b.get(at + 8..at + 16) {
                Some(s) => u64::from_be_bytes(s.try_into().unwrap()),
                None => return cut,
            },
            s => u64::from(s),
        };
        if size < 8 {
            return None;
        }
        match usize::try_from(size).ok().and_then(|s| at.checked_add(s)) {
            Some(end) if end <= b.len() => at = end,
            _ => return cut,
        }
    }
}

/// Whether item `id`'s data lies outside the file, as in an unfinished
/// download. `false` when its location is one [`read_item_by_id`] does not
/// follow: that is not knowing, rather than missing data.
pub fn item_data_missing(b: &[u8], id: u32) -> bool {
    let followed = (|| {
        let mc = meta_children(b)?;
        let loc = parse_iloc(b, *mc.iter().find(|x| x.typ == *b"iloc")?)?;
        Some(loc.items.iter().find(|x| x.id == id)?.method <= 1)
    })();
    followed == Some(true) && read_item_by_id(b, id).is_none()
}

/// Extract item `id`'s coded AV1 bytes — `None` unless it is an `av01` item
/// (HEVC-coded HEIC is never software-decoded — patents, CLAUDE.md §5).
pub fn extract_item_av1(b: &[u8], id: u32) -> Option<Vec<u8>> {
    (item_type(b, id)? == *b"av01").then_some(())?;
    read_item_by_id(b, id)
}

/// Extract the primary item's coded AV1 bytes (the still picture's temporal
/// unit), ready to hand to a decoder. `None` when the primary isn't a plain
/// `av01` item — a `grid` primary is read via [`read_grid`] instead.
pub fn extract_primary_av1(b: &[u8]) -> Option<Vec<u8>> {
    extract_item_av1(b, primary_item_id(b)?)
}

/// An ImageGrid derived item (ISO 23008-12): the output canvas size and the tile
/// items composing it. Large AVIF/HEIFs are commonly stored this way.
pub struct GridInfo {
    pub rows: u32,
    pub cols: u32,
    pub width: u32,
    pub height: u32,
    /// Tile item IDs in row-major order (the `dimg` reference order).
    pub tiles: Vec<u32>,
}

/// Read item `id` as an ImageGrid: parse its descriptor (stored via `idat` or
/// `mdat`) and its `dimg` tile references. `None` if the item isn't a `grid`,
/// the descriptor is malformed, or the tile count doesn't match rows×cols.
pub fn read_grid(b: &[u8], id: u32) -> Option<GridInfo> {
    if item_type(b, id)? != *b"grid" {
        return None;
    }
    let d = read_item_by_id(b, id)?;
    if *d.first()? != 0 {
        return None; // version 0 only
    }
    let flags = *d.get(1)?;
    let rows = *d.get(2)? as u32 + 1;
    let cols = *d.get(3)? as u32 + 1;
    let (width, height) = if flags & 1 == 1 {
        (be_u32(&d, 4)?, be_u32(&d, 8)?)
    } else {
        (be_u16(&d, 4)? as u32, be_u16(&d, 6)? as u32)
    };
    let tiles = dimg_targets(b, id)?;
    if tiles.len() != rows.checked_mul(cols)? as usize {
        return None;
    }
    Some(GridInfo {
        rows,
        cols,
        width,
        height,
        tiles,
    })
}

/// The `dimg` (derived-image) reference targets of item `from`, in reference
/// order — for a grid, its tiles row-major.
fn dimg_targets(b: &[u8], from: u32) -> Option<Vec<u32>> {
    iref_targets(b, b"dimg", from)
}

/// The targets of item `from`'s `typ` reference (`dimg`, `auxl`, `prem`…), in
/// reference order. `None` when there is no such reference or `iref` is
/// unreadable.
pub fn iref_targets(b: &[u8], typ: &[u8; 4], from: u32) -> Option<Vec<u32>> {
    let mc = meta_children(b)?;
    let iref = *mc.iter().find(|x| x.typ == *b"iref")?;
    let version = *b.get(iref.body)?;
    let id_bytes = if version == 0 { 2 } else { 4 };
    for child in boxes_in(b, iref.body + 4, iref.end)? {
        if child.typ != *typ {
            continue;
        }
        let mut q = child.body;
        let from_id = read_id(b, q, id_bytes)?;
        q += id_bytes;
        let count = be_u16(b, q)? as usize;
        q += 2;
        if from_id != from {
            continue;
        }
        let mut tos = Vec::with_capacity(count);
        for _ in 0..count {
            tos.push(read_id(b, q, id_bytes)?);
            q += id_bytes;
        }
        return Some(tos);
    }
    None
}

/// The first `av1C` property's RAW box bytes (header included) — for re-embedding
/// an encoded tile's config verbatim when building a grid container.
pub fn av1c_raw(b: &[u8]) -> Option<Vec<u8>> {
    let mc = meta_children(b)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipco = *boxes_in(b, iprp.body, iprp.end)?
        .iter()
        .find(|x| x.typ == *b"ipco")?;
    boxes_in(b, ipco.body, ipco.end)?
        .iter()
        .find(|p| p.typ == *b"av1C")
        .and_then(|p| b.get(p.start..p.end).map(<[u8]>::to_vec))
}

/// `pixi` body (channel count + bits per channel) matching a raw `av1C` box: the
/// encoder chooses the AV1 depth (ravif may pick 10-bit for 8-bit input), so a
/// fixed 8 contradicts the stream (IMG-09). `None` for a malformed box.
pub fn pixi_for_av1c(av1c_box: &[u8]) -> Option<Vec<u8>> {
    // Box header (8) then: marker|version, profile|level, then the flags byte:
    // tier(7) high_bitdepth(6) twelve_bit(5) monochrome(4) subsampling(3..0).
    if av1c_box.get(4..8)? != b"av1C" {
        return None;
    }
    let flags = *av1c_box.get(8 + 2)?;
    let depth = match (flags & 0x40 != 0, flags & 0x20 != 0) {
        (false, _) => 8,
        (true, false) => 10,
        (true, true) => 12,
    };
    let channels = if flags & 0x10 != 0 { 1 } else { 3 };
    let mut body = vec![depth; channels as usize + 1];
    body[0] = channels;
    Some(body)
}

/// Geometry of a grid AVIF to build: `rows`×`cols` tiles of `tile_w`×`tile_h`,
/// displayed as a `width`×`height` canvas (right/bottom tiles cropped).
pub struct GridSpec {
    pub rows: u32,
    pub cols: u32,
    pub tile_w: u32,
    pub tile_h: u32,
    pub width: u32,
    pub height: u32,
}

/// Build a complete grid AVIF from already-encoded AV1 tile payloads (row-major)
/// and the tiles' shared `av1C` box (verbatim from any tile's own encode — all
/// tiles share one config since they share dimensions and settings). Produces
/// ftyp/meta(hdlr,pitm,iinf,iref dimg,iprp,idat,iloc)/mdat with the descriptor in
/// `idat`, hidden tile items, and essential `av1C` + `ispe`/`pixi` properties —
/// the same shape platform encoders write. `None` on impossible geometry.
pub fn build_grid_avif(spec: &GridSpec, av1c_box: &[u8], tiles: &[Vec<u8>]) -> Option<Vec<u8>> {
    let n = tiles.len();
    if n == 0
        || n != spec.rows.checked_mul(spec.cols)? as usize
        || n > 0xFFFE // item IDs 2..=n+1 must fit u16
        || spec.rows > 256
        || spec.cols > 256
        || spec.width == 0
        || spec.height == 0
    {
        return None;
    }

    // Grid descriptor (version 0, flags 1 → 32-bit canvas fields), kept in idat.
    let mut desc = vec![0u8, 1, (spec.rows - 1) as u8, (spec.cols - 1) as u8];
    desc.extend_from_slice(&spec.width.to_be_bytes());
    desc.extend_from_slice(&spec.height.to_be_bytes());
    let idat = wrap_box(b"idat", &desc);

    let fullbox = |typ: &[u8; 4], version: u8, flags: [u8; 3], body: &[u8]| -> Vec<u8> {
        let mut p = vec![version, flags[0], flags[1], flags[2]];
        p.extend_from_slice(body);
        wrap_box(typ, &p)
    };

    let mut hdlr_body = vec![0u8; 4]; // pre_defined
    hdlr_body.extend_from_slice(b"pict");
    hdlr_body.extend_from_slice(&[0u8; 12]); // reserved
    hdlr_body.push(0); // empty name
    let hdlr = fullbox(b"hdlr", 0, [0, 0, 0], &hdlr_body);
    let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());

    // iinf: the grid (id 1, visible) + the tiles (ids 2.., hidden — flags bit 0).
    let infe = |id: u16, typ: &[u8; 4], hidden: bool| -> Vec<u8> {
        let mut body = id.to_be_bytes().to_vec();
        body.extend_from_slice(&0u16.to_be_bytes()); // protection index
        body.extend_from_slice(typ);
        body.push(0); // empty item_name
        fullbox(b"infe", 2, [0, 0, u8::from(hidden)], &body)
    };
    let mut iinf_body = ((n + 1) as u16).to_be_bytes().to_vec();
    iinf_body.extend_from_slice(&infe(1, b"grid", false));
    for i in 0..n {
        iinf_body.extend_from_slice(&infe((i + 2) as u16, b"av01", true));
    }
    let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);

    // iref: dimg — the grid derives from its tiles, row-major.
    let mut dimg = 1u16.to_be_bytes().to_vec();
    dimg.extend_from_slice(&(n as u16).to_be_bytes());
    for i in 0..n {
        dimg.extend_from_slice(&((i + 2) as u16).to_be_bytes());
    }
    let iref = fullbox(b"iref", 0, [0, 0, 0], &wrap_box(b"dimg", &dimg));

    // iprp: ipco = [1: av1C (verbatim), 2: ispe tile, 3: ispe canvas, 4: pixi];
    // ipma = tiles → av1C(essential) + ispe-tile + pixi, grid → ispe-canvas + pixi.
    let ispe = |w: u32, h: u32| -> Vec<u8> {
        let mut body = w.to_be_bytes().to_vec();
        body.extend_from_slice(&h.to_be_bytes());
        fullbox(b"ispe", 0, [0, 0, 0], &body)
    };
    let pixi = fullbox(b"pixi", 0, [0, 0, 0], &pixi_for_av1c(av1c_box)?);
    let ipco = wrap_box(
        b"ipco",
        &[
            av1c_box.to_vec(),
            ispe(spec.tile_w, spec.tile_h),
            ispe(spec.width, spec.height),
            pixi,
        ]
        .concat(),
    );
    let mut ipma_body = ((n + 1) as u32).to_be_bytes().to_vec();
    ipma_body.extend_from_slice(&1u16.to_be_bytes()); // grid item
    ipma_body.extend_from_slice(&[2, 3, 4]); // ispe-canvas + pixi (non-essential)
    for i in 0..n {
        ipma_body.extend_from_slice(&((i + 2) as u16).to_be_bytes());
        ipma_body.extend_from_slice(&[3, 0x80 | 1, 2, 4]); // av1C essential
    }
    let ipma = fullbox(b"ipma", 0, [0, 0, 0], &ipma_body);
    let iprp = wrap_box(b"iprp", &[ipco, ipma].concat());

    // iloc (two passes — offsets are u32 so lengths don't shift): the grid
    // descriptor via construction_method 1 (idat), tiles at absolute offsets.
    let build_iloc = |tile_offsets: &[u32]| -> Vec<u8> {
        let mut body = vec![0x44, 0x00]; // offset_size 4, length_size 4
        body.extend_from_slice(&((n + 1) as u16).to_be_bytes());
        body.extend_from_slice(&1u16.to_be_bytes()); // item 1: the grid
        body.extend_from_slice(&1u16.to_be_bytes()); // method 1 (idat)
        body.extend_from_slice(&0u16.to_be_bytes()); // data_ref
        body.extend_from_slice(&1u16.to_be_bytes()); // one extent
        body.extend_from_slice(&0u32.to_be_bytes());
        body.extend_from_slice(&(desc.len() as u32).to_be_bytes());
        for (i, t) in tiles.iter().enumerate() {
            body.extend_from_slice(&((i + 2) as u16).to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes()); // method 0
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&tile_offsets.get(i).copied().unwrap_or(0).to_be_bytes());
            body.extend_from_slice(&(t.len() as u32).to_be_bytes());
        }
        fullbox(b"iloc", 1, [0, 0, 0], &body)
    };
    let build_meta = |iloc: &[u8]| -> Vec<u8> {
        let mut mp = vec![0, 0, 0, 0];
        for bx in [&hdlr, &pitm, &iinf, &iref, &iprp, &idat] {
            mp.extend_from_slice(bx);
        }
        mp.extend_from_slice(iloc);
        wrap_box(b"meta", &mp)
    };

    let mut ftyp = b"avif".to_vec();
    ftyp.extend_from_slice(&0u32.to_be_bytes()); // minor version
    ftyp.extend_from_slice(b"avifmif1miaf");
    let ftyp = wrap_box(b"ftyp", &ftyp);

    let meta_len = build_meta(&build_iloc(&vec![0; n])).len();
    let mut offsets = Vec::with_capacity(n);
    let mut at = (ftyp.len() + meta_len + 8) as u32; // + mdat header
    for t in tiles {
        offsets.push(at);
        at = at.checked_add(u32::try_from(t.len()).ok()?)?;
    }
    let mdat: Vec<u8> = tiles.iter().flat_map(|t| t.iter().copied()).collect();
    Some(
        [
            ftyp,
            build_meta(&build_iloc(&offsets)),
            wrap_box(b"mdat", &mdat),
        ]
        .concat(),
    )
}

/// An ISO 21496-1 tone-map (HDR gain map) structure read from an AVIF: the
/// `tmap` derived item's metadata payload and the gain-map image item it
/// combines with the base.
pub struct TmapInfo {
    /// The 21496-1 gain-map metadata blob (the `tmap` item's data) — carried
    /// VERBATIM through a convert; it describes the mapping curve, not the
    /// coded pixels.
    pub payload: Vec<u8>,
    /// The gain-map image item (`av01`) to decode/re-encode.
    pub gainmap_id: u32,
    /// The `tmap` item's own properties except `ispe` (e.g. `pixi`, `colr`,
    /// `clli` of the HDR alternate), raw boxes to carry verbatim.
    pub alt_props: Vec<Vec<u8>>,
}

/// Output size of the primary item, read without decoding: its `ispe`
/// property (for a grid, the canvas), else a grid descriptor's output size.
/// `None` when neither is there.
pub fn primary_extent(b: &[u8]) -> Option<(u32, u32)> {
    let primary = primary_item_id(b)?;
    item_extent(b, primary).or_else(|| read_grid(b, primary).map(|g| (g.width, g.height)))
}

/// The primary item's size as shown: its `clap` where it has one in whole
/// pixels (an iPhone codes an odd size as the even one above and crops it so),
/// else [`primary_extent`].
pub(crate) fn shown_extent(b: &[u8]) -> Option<(u32, u32)> {
    let whole = |p: &[u8], at| (be_u32(p, at + 4) == Some(1)).then(|| be_u32(p, at))?;
    primary_item_id(b)
        .and_then(|id| item_properties(b, id))
        .and_then(|props| props.into_iter().find(|p| p.get(4..8) == Some(b"clap")))
        .and_then(|clap| Some((whole(&clap, 8)?, whole(&clap, 16)?)))
        .or_else(|| primary_extent(b))
}

pub(crate) fn item_extent(b: &[u8], id: u32) -> Option<(u32, u32)> {
    let ispe = item_properties(b, id)?
        .into_iter()
        .find(|p| p.get(4..8) == Some(b"ispe"))?;
    Some((be_u32(&ispe, 12)?, be_u32(&ispe, 16)?))
}

/// Every item's `ispe` size from one parse of `ipma`, for a grid's tiles that
/// [`item_extent`] would each parse it again for (REV-09).
pub(crate) fn item_extents(b: &[u8]) -> Option<HashMap<u32, (u32, u32)>> {
    let mc = meta_children(b)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipc = boxes_in(b, iprp.body, iprp.end)?;
    let ipco = *ipc.iter().find(|x| x.typ == *b"ipco")?;
    let ipma = *ipc.iter().find(|x| x.typ == *b"ipma")?;
    let props = boxes_in(b, ipco.body, ipco.end)?;
    let mut sizes = HashMap::new();
    for (item, idxs) in parse_ipma(b, ipma)? {
        let ispe = idxs
            .iter()
            .filter_map(|&i| (i as usize).checked_sub(1).and_then(|k| props.get(k)))
            .find(|p| p.typ == *b"ispe");
        if let Some(p) = ispe {
            let p = b.get(p.start..p.end)?;
            // The first entry for an item wins, as in `item_properties`.
            sizes
                .entry(item)
                .or_insert((be_u32(p, 12)?, be_u32(p, 16)?));
        }
    }
    Some(sizes)
}

/// Raw property boxes associated with item `id` via `ipma`, in order.
pub fn item_properties(b: &[u8], id: u32) -> Option<Vec<Vec<u8>>> {
    let mc = meta_children(b)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipc = boxes_in(b, iprp.body, iprp.end)?;
    let ipco = *ipc.iter().find(|x| x.typ == *b"ipco")?;
    let ipma = *ipc.iter().find(|x| x.typ == *b"ipma")?;
    let props = boxes_in(b, ipco.body, ipco.end)?;
    let idxs = parse_ipma(b, ipma)?
        .into_iter()
        .find(|(item, _)| *item == id)
        .map(|(_, i)| i)
        .unwrap_or_default();
    idxs.iter()
        .filter_map(|&i| (i as usize).checked_sub(1).and_then(|k| props.get(k)))
        .map(|p| b.get(p.start..p.end).map(<[u8]>::to_vec))
        .collect()
}

/// Read the ISO 21496-1 `tmap` structure, if present: a `tmap` item whose `dimg`
/// references are `[base, gain-map]`. This is the flavour AVIF HDR files carry
/// (Android Ultra HDR / libavif); Apple's `auxC` HEIC flavour is hardware-decode
/// territory. Read-only and bounds-safe.
pub fn read_tmap(b: &[u8]) -> Option<TmapInfo> {
    let mc = meta_children(b)?;
    let (_v, items) = parse_iinf(b, *mc.iter().find(|x| x.typ == *b"iinf")?)?;
    let tmap_id = items.iter().find(|(it, _)| it.typ == *b"tmap")?.0.id;
    let refs = dimg_targets(b, tmap_id)?;
    if refs.len() != 2 {
        return None; // tmap derives from exactly [base, gain map]
    }
    let primary = primary_item_id(b)?;
    let gainmap_id = if refs[0] == primary { refs[1] } else { refs[0] };
    Some(TmapInfo {
        payload: read_item_by_id(b, tmap_id)?,
        gainmap_id,
        alt_props: item_properties(b, tmap_id)?
            .into_iter()
            .filter(|p| p.get(4..8) != Some(b"ispe"))
            .collect(),
    })
}

/// One coded AV1 image for [`build_hdr_avif`]: the frame payload, its raw `av1C`
/// box (verbatim from its own encode) and its pixel dimensions.
pub struct CodedItem {
    pub payload: Vec<u8>,
    pub av1c_box: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

/// Build a complete HDR AVIF from scratch: a base (SDR) image, its gain map, the
/// ISO 21496-1 `tmap` metadata, and the metadata blobs to carry (EXIF/XMP/ICC).
/// Layout: item 1 = base (`pitm`), 2 = gain map (hidden), 3 = `tmap` derived item
/// (`dimg` → [1, 2], in an `altr` group with the base so SDR-only readers fall
/// back cleanly), then optional Exif/XMP items with `cdsc` refs. Building from
/// scratch — every byte is ours — avoids surgery on a pre-existing structure.
pub fn build_hdr_avif(
    base: &CodedItem,
    gainmap: &CodedItem,
    tmap_payload: &[u8],
    tmap_props: &[Vec<u8>],
    meta: &super::Canonical,
) -> Option<Vec<u8>> {
    let fullbox = |typ: &[u8; 4], body: &[u8]| -> Vec<u8> {
        let mut p = vec![0u8, 0, 0, 0];
        p.extend_from_slice(body);
        wrap_box(typ, &p)
    };

    // Items 1..=3 fixed; EXIF/XMP get the next ids. Payload order in mdat:
    // base, gainmap, tmap, exif?, xmp?.
    let exif_payload = meta
        .exif
        .as_deref()
        .map(|t| exif_item_payload(t, ExifForm::Prefixed));
    let mut mdat_items: Vec<(u32, &[u8])> =
        vec![(1, &base.payload), (2, &gainmap.payload), (3, tmap_payload)];
    let mut next_id = 4u32;
    let exif_id = exif_payload.as_ref().map(|p| {
        mdat_items.push((next_id, p));
        next_id += 1;
        next_id - 1
    });
    let xmp_id = meta.xmp.as_ref().map(|x| {
        mdat_items.push((next_id, x));
        next_id += 1;
        next_id - 1
    });
    let n = mdat_items.len();

    let hdlr = {
        let mut body = vec![0u8; 4];
        body.extend_from_slice(b"pict");
        body.extend_from_slice(&[0u8; 12]);
        body.push(0);
        fullbox(b"hdlr", &body)
    };
    let pitm = fullbox(b"pitm", &1u16.to_be_bytes());

    let mut iinf_body = (n as u16).to_be_bytes().to_vec();
    iinf_body.extend_from_slice(&build_infe(1, b"av01", None)?);
    iinf_body.extend_from_slice(&{
        // The gain map is an input to the derived item, not for solo display.
        let mut infe = build_infe(2, b"av01", None)?;
        let flags_at = 8 + 3; // box header (8) + version byte → last flag byte
        *infe.get_mut(flags_at)? |= 1; // hidden
        infe
    });
    iinf_body.extend_from_slice(&build_infe(3, b"tmap", None)?);
    if let Some(id) = exif_id {
        iinf_body.extend_from_slice(&build_infe(id, b"Exif", None)?);
    }
    if let Some(id) = xmp_id {
        iinf_body.extend_from_slice(&build_infe(id, b"mime", Some("application/rdf+xml"))?);
    }
    let iinf = fullbox(b"iinf", &iinf_body);

    // iref: dimg tmap→[base, gm]; cdsc exif/xmp→base.
    let mut refs = Vec::new();
    let mut dimg = 3u16.to_be_bytes().to_vec();
    dimg.extend_from_slice(&2u16.to_be_bytes());
    dimg.extend_from_slice(&1u16.to_be_bytes());
    dimg.extend_from_slice(&2u16.to_be_bytes());
    refs.extend_from_slice(&wrap_box(b"dimg", &dimg));
    for id in [exif_id, xmp_id].into_iter().flatten() {
        let mut cdsc = (id as u16).to_be_bytes().to_vec();
        cdsc.extend_from_slice(&1u16.to_be_bytes());
        cdsc.extend_from_slice(&1u16.to_be_bytes());
        refs.extend_from_slice(&wrap_box(b"cdsc", &cdsc));
    }
    let iref = fullbox(b"iref", &refs);

    // grpl/altr: the tmap is the preferred alternative to the base, so HDR-aware
    // readers render it and SDR readers keep the base.
    let grpl = {
        // Entity group ids share the item id space: take the next free one.
        let mut altr = next_id.to_be_bytes().to_vec(); // group_id
        altr.extend_from_slice(&2u32.to_be_bytes()); // two entities
        altr.extend_from_slice(&3u32.to_be_bytes()); // tmap first (preferred)
        altr.extend_from_slice(&1u32.to_be_bytes());
        wrap_box(b"grpl", &fullbox(b"altr", &altr))
    };

    // iprp: [1 av1C base, 2 ispe base, 3 pixi base, 4 av1C gm, 5 ispe gm,
    // 6 pixi gm, then the tmap's alternate properties, then colr ICC?]. Each
    // pixi follows its own av1C (IMG-09).
    let ispe = |w: u32, h: u32| -> Vec<u8> {
        let mut body = w.to_be_bytes().to_vec();
        body.extend_from_slice(&h.to_be_bytes());
        fullbox(b"ispe", &body)
    };
    let mut ipco_body = [
        base.av1c_box.clone(),
        ispe(base.width, base.height),
        fullbox(b"pixi", &pixi_for_av1c(&base.av1c_box)?),
        gainmap.av1c_box.clone(),
        ispe(gainmap.width, gainmap.height),
        fullbox(b"pixi", &pixi_for_av1c(&gainmap.av1c_box)?),
    ]
    .concat();
    let mut tmap_idx = vec![2u8]; // canvas-sized ispe, shared with the base
    for (k, prop) in tmap_props.iter().enumerate() {
        ipco_body.extend_from_slice(prop);
        tmap_idx.push(u8::try_from(7 + k).ok().filter(|i| *i < 0x80)?);
    }
    let icc_idx = if let Some(icc) = &meta.icc {
        let mut colr = b"prof".to_vec();
        colr.extend_from_slice(icc);
        ipco_body.extend_from_slice(&wrap_box(b"colr", &colr));
        Some(
            u8::try_from(7 + tmap_props.len())
                .ok()
                .filter(|i| *i < 0x80)?,
        )
    } else {
        None
    };
    let ipco = wrap_box(b"ipco", &ipco_body);
    let mut ipma_body = 3u32.to_be_bytes().to_vec(); // base, gm, tmap entries
    ipma_body.extend_from_slice(&1u16.to_be_bytes()); // base
    let mut base_props = vec![0x80 | 1, 2, 3];
    base_props.extend(icc_idx);
    ipma_body.push(base_props.len() as u8);
    ipma_body.extend_from_slice(&base_props);
    ipma_body.extend_from_slice(&2u16.to_be_bytes()); // gain map
    ipma_body.extend_from_slice(&[3, 0x80 | 4, 5, 6]);
    ipma_body.extend_from_slice(&3u16.to_be_bytes()); // tmap (canvas-sized)
    ipma_body.push(tmap_idx.len() as u8);
    ipma_body.extend_from_slice(&tmap_idx);
    let ipma = fullbox(b"ipma", &ipma_body);
    let iprp = wrap_box(b"iprp", &[ipco, ipma].concat());

    // iloc, two passes (u32 offsets keep lengths stable): everything in mdat.
    let build_iloc = |offsets: &[u32]| -> Vec<u8> {
        let mut body = vec![0x44, 0x00];
        body.extend_from_slice(&(n as u16).to_be_bytes());
        for (i, (id, payload)) in mdat_items.iter().enumerate() {
            body.extend_from_slice(&(*id as u16).to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes()); // method 0
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&offsets.get(i).copied().unwrap_or(0).to_be_bytes());
            body.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        }
        let mut p = vec![1u8, 0, 0, 0]; // iloc version 1
        p.extend_from_slice(&body);
        wrap_box(b"iloc", &p)
    };
    let build_meta = |iloc: &[u8]| -> Vec<u8> {
        let mut mp = vec![0, 0, 0, 0];
        for bx in [&hdlr, &pitm, &iinf, &iref, &grpl, &iprp] {
            mp.extend_from_slice(bx);
        }
        mp.extend_from_slice(iloc);
        wrap_box(b"meta", &mp)
    };

    let mut ftyp = b"avif".to_vec();
    ftyp.extend_from_slice(&0u32.to_be_bytes());
    // `tmap` brand: readers only apply the gain map when it is declared.
    ftyp.extend_from_slice(b"avifmif1miaftmap");
    let ftyp = wrap_box(b"ftyp", &ftyp);

    let meta_len = build_meta(&build_iloc(&vec![0; n])).len();
    let mut offsets = Vec::with_capacity(n);
    let mut at = (ftyp.len() + meta_len + 8) as u32;
    for (_, payload) in &mdat_items {
        offsets.push(at);
        at = at.checked_add(u32::try_from(payload.len()).ok()?)?;
    }
    let mdat: Vec<u8> = mdat_items
        .iter()
        .flat_map(|(_, p)| p.iter().copied())
        .collect();
    Some(
        [
            ftyp,
            build_meta(&build_iloc(&offsets)),
            wrap_box(b"mdat", &mdat),
        ]
        .concat(),
    )
}

/// The AV1 config OBUs (sequence header) associated with item `id` via its
/// `ipma`→`av1C` property — per-item, so a tile or alpha item gets ITS config,
/// never another item's. `None` when the item has no `av1C` association.
pub fn av1c_for_item(b: &[u8], id: u32) -> Option<Vec<u8>> {
    let mc = meta_children(b)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipc = boxes_in(b, iprp.body, iprp.end)?;
    let ipco = *ipc.iter().find(|x| x.typ == *b"ipco")?;
    let ipma = *ipc.iter().find(|x| x.typ == *b"ipma")?;
    let props = boxes_in(b, ipco.body, ipco.end)?;
    let idxs = parse_ipma(b, ipma)?.into_iter().find(|(i, _)| *i == id)?.1;
    for idx in idxs {
        let Some(p) = idx.checked_sub(1).and_then(|i| props.get(i as usize)) else {
            continue;
        };
        if p.typ == *b"av1C" {
            return b.get(p.body + 4..p.end).map(<[u8]>::to_vec);
        }
    }
    None
}

/// Extract the AV1 configuration OBUs (the sequence header) from the first `av1C`
/// property in `iprp`/`ipco`. AVIF keeps the sequence header here and the frame
/// OBUs in the item data; prepending these makes the stream self-contained for a
/// decoder. `None` when absent. (A single still has one `av1C`; an alpha-aux image
/// adds a second — the alpha item's own data carries its sequence header.)
pub fn extract_av1c_config_obus(b: &[u8]) -> Option<Vec<u8>> {
    let top = boxes_in(b, 0, b.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mc = boxes_in(b, meta.body + 4, meta.end)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipco = *boxes_in(b, iprp.body, iprp.end)?
        .iter()
        .find(|x| x.typ == *b"ipco")?;
    for prop in boxes_in(b, ipco.body, ipco.end)? {
        if prop.typ == *b"av1C" {
            // av1C: marker+version(1) + seq_profile/level(1) + flags(1) + delay(1),
            // then the configOBUs (the sequence header).
            return b.get(prop.body + 4..prop.end).map(<[u8]>::to_vec);
        }
    }
    None
}

/// Where the primary image's alpha plane lives.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PrimaryAlpha {
    None,
    /// One alpha item (an `av01`, or itself a grid) for the whole primary.
    Item(u32),
    /// A grid primary whose tiles each carry their own alpha item, in tile
    /// order (allowed by the spec; libavif's `color_grid_alpha_nogrid.avif`).
    Tiles(Vec<u32>),
}

/// The primary image's alpha: an item whose `auxC` aux type is an alpha URN
/// (AV1's `urn:mpeg:mpegB:cicp:systems:auxiliary:alpha` or HEVC's
/// `urn:mpeg:hevc:2015:auxid:1`, which Apple writes) tied by an `auxl`
/// reference to the primary item, or to every tile of a grid primary. An alpha
/// plane of some other item (a thumbnail) does not count, and a gain map is
/// never mistaken for alpha. `None` when the item graph is unreadable, or only
/// some tiles carry alpha.
pub fn primary_alpha(b: &[u8]) -> Option<PrimaryAlpha> {
    const ALPHA_URNS: [&[u8]; 2] = [
        b"urn:mpeg:mpegB:cicp:systems:auxiliary:alpha",
        b"urn:mpeg:hevc:2015:auxid:1",
    ];
    let mc = meta_children(b)?;
    let primary = parse_pitm(b, *mc.iter().find(|x| x.typ == *b"pitm")?)?;
    // No property boxes means no `auxC`, hence no alpha; a box that is there
    // but does not parse is unreadable.
    let Some(iprp) = mc.iter().find(|x| x.typ == *b"iprp") else {
        return Some(PrimaryAlpha::None);
    };
    let ipc = boxes_in(b, iprp.body, iprp.end)?;
    let (Some(ipco), Some(ipma)) = (
        ipc.iter().find(|x| x.typ == *b"ipco"),
        ipc.iter().find(|x| x.typ == *b"ipma"),
    ) else {
        return Some(PrimaryAlpha::None);
    };
    let (ipco, ipma) = (*ipco, *ipma);
    let mut alpha_props = Vec::new();
    for (i, prop) in boxes_in(b, ipco.body, ipco.end)?.iter().enumerate() {
        if prop.typ == *b"auxC" {
            // FullBox(4) then a null-terminated aux_type URN.
            let urn = b.get(prop.body + 4..prop.end)?;
            let urn = &urn[..urn.iter().position(|&c| c == 0).unwrap_or(urn.len())];
            if ALPHA_URNS.contains(&urn) {
                alpha_props.push((i + 1) as u16);
            }
        }
    }
    let alpha_items: Vec<u32> = parse_ipma(b, ipma)?
        .into_iter()
        .filter(|(_, idxs)| idxs.iter().any(|i| alpha_props.contains(i)))
        .map(|(id, _)| id)
        .collect();
    if alpha_items.is_empty() {
        return Some(PrimaryAlpha::None);
    }
    let Some(iref) = mc.iter().find(|x| x.typ == *b"iref") else {
        return Some(PrimaryAlpha::None);
    };
    let version = *b.get(iref.body)?;
    let id_bytes = if version == 0 { 2 } else { 4 };
    let mut links = Vec::new(); // (alpha item, the item it belongs to)
    for child in boxes_in(b, iref.body + 4, iref.end)? {
        if child.typ != *b"auxl" {
            continue;
        }
        let mut q = child.body;
        let from = read_id(b, q, id_bytes)?;
        q += id_bytes;
        let count = be_u16(b, q)? as usize;
        q += 2;
        for _ in 0..count {
            let to = read_id(b, q, id_bytes)?;
            q += id_bytes;
            if alpha_items.contains(&from) {
                links.push((from, to));
            }
        }
    }
    let alpha_of = |item: u32| links.iter().find(|(_, to)| *to == item).map(|(a, _)| *a);
    if let Some(a) = alpha_of(primary) {
        return Some(PrimaryAlpha::Item(a));
    }
    if item_type(b, primary) == Some(*b"grid") {
        let per_tile: Vec<Option<u32>> = dimg_targets(b, primary)?
            .into_iter()
            .map(alpha_of)
            .collect();
        if per_tile.iter().all(Option::is_none) {
            return Some(PrimaryAlpha::None);
        }
        // Alpha on some tiles only: not a layout this reader answers for.
        return per_tile
            .into_iter()
            .collect::<Option<Vec<u32>>>()
            .map(PrimaryAlpha::Tiles);
    }
    Some(PrimaryAlpha::None)
}

/// [`primary_alpha`] as yes/no; `None` when it cannot answer.
pub fn alpha_presence(b: &[u8]) -> Option<bool> {
    primary_alpha(b).map(|a| a != PrimaryAlpha::None)
}

/// Parse `ipma` into `(item_id, [1-based ipco property indices])` pairs.
fn parse_ipma(b: &[u8], ipma: Bx) -> Option<Vec<(u32, Vec<u16>)>> {
    let version = *b.get(ipma.body)?;
    let wide = (*b.get(ipma.body + 3)? & 1) == 1; // flags bit 0 → 15-bit indices
    let id_size = if version < 1 { 2 } else { 4 };
    let mut q = ipma.body + 4;
    let entry_count = be_u32(b, q)?;
    q += 4;
    let mut out = Vec::with_capacity(entry_count.min(4096) as usize);
    for _ in 0..entry_count {
        let item_id = read_id(b, q, id_size)?;
        q += id_size;
        let assoc_count = *b.get(q)?;
        q += 1;
        let mut idxs = Vec::with_capacity(assoc_count as usize);
        for _ in 0..assoc_count {
            let idx = if wide {
                let v = be_u16(b, q)?;
                q += 2;
                v & 0x7FFF
            } else {
                let v = *b.get(q)? as u16;
                q += 1;
                v & 0x7F
            };
            idxs.push(idx);
        }
        out.push((item_id, idxs));
    }
    Some(out)
}

/// Read the primary image's orientation transform from its `irot`/`imir` item
/// properties: `(angle, mirror)` where `angle` is 0..=3 (×90° counter-clockwise)
/// and `mirror` is `Some(0)` = flip top↔bottom, `Some(1)` = flip left↔right. These
/// are AVIF/HEIF's native orientation mechanism (distinct from EXIF orientation).
/// `None` when the primary carries neither. Read-only and bounds-safe.
pub fn read_orientation(b: &[u8]) -> Option<(u8, Option<u8>)> {
    item_orientation(b, primary_item_id(b)?)
}

/// The EXIF orientation (1..=8) equal to rotating by `angle`×90°
/// counter-clockwise, then mirroring (`irot` then `imir`, the HEIF order).
pub fn exif_orientation(angle: u8, mirror: Option<u8>) -> u8 {
    match (angle & 3, mirror) {
        (0, None) => 1,
        (0, Some(0)) => 4,
        (0, Some(_)) => 2,
        (1, None) => 8,
        (1, Some(0)) => 5,
        (1, Some(_)) => 7,
        (2, None) => 3,
        (2, Some(0)) => 2,
        (2, Some(_)) => 4,
        (3, None) => 6,
        (3, Some(0)) => 7,
        _ => 5, // (3, left↔right)
    }
}

/// [`read_orientation`] for any item `id` (an alpha auxiliary carries its own).
pub fn item_orientation(b: &[u8], primary: u32) -> Option<(u8, Option<u8>)> {
    let mc = meta_children(b)?;
    let iprp = *mc.iter().find(|x| x.typ == *b"iprp")?;
    let ipc = boxes_in(b, iprp.body, iprp.end)?;
    let ipco = *ipc.iter().find(|x| x.typ == *b"ipco")?;
    let ipma = *ipc.iter().find(|x| x.typ == *b"ipma")?;
    let props = boxes_in(b, ipco.body, ipco.end)?;
    let idxs = parse_ipma(b, ipma)?
        .into_iter()
        .find(|(id, _)| *id == primary)
        .map(|(_, i)| i)?;

    let mut angle = 0u8;
    let mut mirror = None;
    for idx in idxs {
        let Some(p) = props.get((idx as usize).checked_sub(1)?) else {
            continue;
        };
        if p.typ == *b"irot" {
            angle = *b.get(p.body)? & 0x03;
        } else if p.typ == *b"imir" {
            mirror = Some(*b.get(p.body)? & 0x01);
        }
    }
    (angle != 0 || mirror.is_some()).then_some((angle, mirror))
}

/// Whether this ISOBMFF still carries an HDR gain map — either an ISO 21496-1
/// `tmap` (tone-map) derived item, or an auxiliary image whose `auxC` URN names
/// a gain map (e.g. Apple's `…:hdrgainmap`). Read-only; the gain map is a
/// first-class auxiliary asset that container ops must never silently drop.
pub fn has_gainmap(b: &[u8]) -> bool {
    gainmap_inner(b).unwrap_or(false)
}

/// [`has_gainmap`] that keeps an unreadable container distinct: `None` when the
/// item graph could not be read, so a caller never treats it as SDR.
pub fn gainmap_presence(b: &[u8]) -> Option<bool> {
    gainmap_inner(b)
}

fn gainmap_inner(b: &[u8]) -> Option<bool> {
    let top = boxes_in(b, 0, b.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mc = boxes_in(b, meta.body + 4, meta.end)?;
    // ISO 21496-1: the gain map is a `tmap` derived item.
    if let Some(iinf) = mc.iter().find(|x| x.typ == *b"iinf") {
        if let Some((_, items)) = parse_iinf(b, *iinf) {
            if items.iter().any(|(it, _)| it.typ == *b"tmap") {
                return Some(true);
            }
        }
    }
    // Apple/aux gain map: an `auxC` property whose URN names a gain map.
    if let Some(iprp) = mc.iter().find(|x| x.typ == *b"iprp") {
        if let Some(ipco) = boxes_in(b, iprp.body, iprp.end)?
            .iter()
            .find(|x| x.typ == *b"ipco")
        {
            for prop in boxes_in(b, ipco.body, ipco.end)? {
                if prop.typ == *b"auxC" {
                    // FullBox(4) then a null-terminated aux_type URN.
                    let urn = b.get(prop.body + 4..prop.end)?;
                    let end = urn.iter().position(|&c| c == 0).unwrap_or(urn.len());
                    if contains_ascii_ci(&urn[..end], b"gainmap") {
                        return Some(true);
                    }
                }
            }
        }
    }
    Some(false)
}

fn contains_ascii_ci(haystack: &[u8], needle: &[u8]) -> bool {
    needle.len() <= haystack.len()
        && haystack
            .windows(needle.len())
            .any(|w| w.eq_ignore_ascii_case(needle))
}

// ── big-endian readers ──────────────────────────────────────────────────────

fn be_u16(b: &[u8], o: usize) -> Option<u16> {
    b.get(o..o + 2).map(|s| u16::from_be_bytes([s[0], s[1]]))
}
fn be_u32(b: &[u8], o: usize) -> Option<u32> {
    b.get(o..o + 4)
        .map(|s| u32::from_be_bytes([s[0], s[1], s[2], s[3]]))
}
fn be_u64(b: &[u8], o: usize) -> Option<u64> {
    b.get(o..o + 8)
        .map(|s| u64::from_be_bytes(s.try_into().unwrap()))
}
/// Read an `n`-byte big-endian uint (n ∈ {0,4,8}); returns (value, next offset).
fn read_uint(b: &[u8], o: usize, n: usize) -> Option<(u64, usize)> {
    match n {
        0 => Some((0, o)),
        4 => be_u32(b, o).map(|v| (v as u64, o + 4)),
        8 => be_u64(b, o).map(|v| (v, o + 8)),
        _ => None,
    }
}
fn write_uint(out: &mut Vec<u8>, v: u64, n: usize) {
    match n {
        4 => out.extend_from_slice(&(v as u32).to_be_bytes()),
        8 => out.extend_from_slice(&v.to_be_bytes()),
        _ => {}
    }
}

// ── box model ───────────────────────────────────────────────────────────────

#[derive(Clone, Copy)]
struct Bx {
    typ: [u8; 4],
    start: usize, // box start (the size field)
    body: usize,  // payload start
    end: usize,   // box end (exclusive)
}

fn read_box(b: &[u8], pos: usize) -> Option<Bx> {
    if pos + 8 > b.len() {
        return None;
    }
    let size32 = be_u32(b, pos)? as usize;
    let typ = [b[pos + 4], b[pos + 5], b[pos + 6], b[pos + 7]];
    let (size, body) = if size32 == 1 {
        (be_u64(b, pos + 8)? as usize, pos + 16)
    } else if size32 == 0 {
        (b.len() - pos, pos + 8)
    } else {
        (size32, pos + 8)
    };
    let end = pos.checked_add(size)?;
    if end > b.len() || body > end {
        return None;
    }
    Some(Bx {
        typ,
        start: pos,
        body,
        end,
    })
}

fn boxes_in(b: &[u8], start: usize, end: usize) -> Option<Vec<Bx>> {
    let mut v = Vec::new();
    let mut p = start;
    while p < end {
        let bx = read_box(b, p)?;
        if bx.end <= p || bx.end > end {
            return None;
        }
        v.push(bx);
        p = bx.end;
    }
    Some(v)
}

pub(crate) fn wrap_box(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(8 + payload.len());
    v.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
    v.extend_from_slice(typ);
    v.extend_from_slice(payload);
    v
}

// ── parsed structures ───────────────────────────────────────────────────────

struct Item {
    id: u32,
    typ: [u8; 4],
    content_type: Option<String>,
}

struct Extent {
    offset: u64,
    length: u64,
}

struct Loc {
    id: u32,
    method: u8,
    data_ref: u16,
    base_offset: u64,
    extents: Vec<Extent>,
    /// Byte span of this item's record inside the source `iloc` payload, so the
    /// in-place path can copy kept entries verbatim (offsets untouched).
    entry: (usize, usize),
}

struct Iloc {
    version: u8,
    offset_size: usize,
    length_size: usize,
    base_offset_size: usize,
    index_size: usize,
    items: Vec<Loc>,
}

fn parse_iinf(b: &[u8], iinf: Bx) -> Option<(u8, Vec<(Item, Bx)>)> {
    let p = iinf.body;
    let version = *b.get(p)?;
    let mut q = p + 4; // version + flags
    let count = if version == 0 {
        let c = be_u16(b, q)? as usize;
        q += 2;
        c
    } else {
        let c = be_u32(b, q)? as usize;
        q += 4;
        c
    };
    let infes = boxes_in(b, q, iinf.end)?;
    if infes.len() != count {
        return None;
    }
    let mut items = Vec::with_capacity(count);
    for ib in infes {
        if ib.typ != *b"infe" {
            return None;
        }
        items.push((parse_infe(b, ib)?, ib));
    }
    Some((version, items))
}

fn parse_infe(b: &[u8], infe: Bx) -> Option<Item> {
    let p = infe.body;
    let version = *b.get(p)?;
    let mut q = p + 4; // version + flags
    let id = match version {
        2 => {
            let v = be_u16(b, q)? as u32;
            q += 2;
            v
        }
        3 => {
            let v = be_u32(b, q)?;
            q += 4;
            v
        }
        _ => return None, // pre-v2 infe unsupported → bail
    };
    q += 2; // item_protection_index
    let typ = [*b.get(q)?, *b.get(q + 1)?, *b.get(q + 2)?, *b.get(q + 3)?];
    q += 4;
    // item_name (null-terminated)
    let name = b.get(q..infe.end)?;
    let name_len = name.iter().position(|&c| c == 0)?;
    q += name_len + 1;
    let content_type = if typ == *b"mime" {
        let ct = b.get(q..infe.end)?;
        let ct_len = ct.iter().position(|&c| c == 0).unwrap_or(ct.len());
        Some(String::from_utf8_lossy(&ct[..ct_len]).into_owned())
    } else {
        None
    };
    Some(Item {
        id,
        typ,
        content_type,
    })
}

fn parse_iloc(b: &[u8], iloc: Bx) -> Option<Iloc> {
    let p = iloc.body;
    let version = *b.get(p)?;
    let mut q = p + 4;
    let byte0 = *b.get(q)?;
    let byte1 = *b.get(q + 1)?;
    q += 2;
    let offset_size = (byte0 >> 4) as usize;
    let length_size = (byte0 & 0x0F) as usize;
    let base_offset_size = (byte1 >> 4) as usize;
    let index_size = (byte1 & 0x0F) as usize;
    let item_count = if version < 2 {
        let c = be_u16(b, q)? as usize;
        q += 2;
        c
    } else {
        let c = be_u32(b, q)? as usize;
        q += 4;
        c
    };
    let min_entry = (if version < 2 { 2 } else { 4 })
        + (if version == 1 || version == 2 { 2 } else { 0 })
        + 2
        + base_offset_size
        + 2;
    let avail = iloc.end.saturating_sub(q);
    if item_count > avail / min_entry {
        return None;
    }
    let mut items = Vec::with_capacity(item_count.min(4096));
    // Extents across the whole box: a non-empty extent takes at least 4 bytes,
    // so a real box never holds more than a quarter of its size. Empty ones
    // (all field sizes 0) take none and would otherwise grow without bound.
    let mut extents_left = iloc.end.saturating_sub(iloc.body) / 4;
    for _ in 0..item_count {
        let entry_start = q;
        let id = if version < 2 {
            let v = be_u16(b, q)? as u32;
            q += 2;
            v
        } else {
            let v = be_u32(b, q)?;
            q += 4;
            v
        };
        let method = if version == 1 || version == 2 {
            let v = be_u16(b, q)?;
            q += 2;
            (v & 0x0F) as u8
        } else {
            0
        };
        let data_ref = be_u16(b, q)?;
        q += 2;
        let (base_offset, nq) = read_uint(b, q, base_offset_size)?;
        q = nq;
        let extent_count = be_u16(b, q)? as usize;
        q += 2;
        let ext_bytes = (if version == 1 || version == 2 {
            index_size
        } else {
            0
        }) + offset_size
            + length_size;
        if ext_bytes > 0 && extent_count > iloc.end.saturating_sub(q) / ext_bytes {
            return None;
        }
        extents_left = extents_left.checked_sub(extent_count)?;
        let mut extents = Vec::with_capacity(extent_count.min(64));
        for _ in 0..extent_count {
            if (version == 1 || version == 2) && index_size > 0 {
                let (_idx, nq) = read_uint(b, q, index_size)?;
                q = nq;
            }
            let (offset, nq) = read_uint(b, q, offset_size)?;
            q = nq;
            let (length, nq) = read_uint(b, q, length_size)?;
            q = nq;
            extents.push(Extent { offset, length });
        }
        items.push(Loc {
            id,
            method,
            data_ref,
            base_offset,
            extents,
            entry: (entry_start, q),
        });
    }
    Some(Iloc {
        version,
        offset_size,
        length_size,
        base_offset_size,
        index_size,
        items,
    })
}

fn is_xmp(it: &Item) -> bool {
    it.typ == *b"mime"
        && it
            .content_type
            .as_deref()
            .map(|c| c.starts_with("application/rdf+xml"))
            .unwrap_or(false)
}

fn is_victim(it: &Item) -> bool {
    it.typ == *b"Exif" || is_xmp(it)
}

/// A construction-method-0 item: offsets are file positions.
fn read_item(file: &[u8], it: &Loc, budget: &mut usize) -> Option<Vec<u8>> {
    gather(file, 0..file.len(), it.base_offset, &it.extents, budget)
}

/// An item's bytes, extents in order, each inside `region` (offsets relative
/// to its start). Repeated or overlapping extents can claim far more than the
/// file holds, so the sum must fit the region and what is left of `budget`
/// (shared by one operation's reads) before anything is allocated.
fn gather(
    file: &[u8],
    region: Range<usize>,
    base: u64,
    extents: &[Extent],
    budget: &mut usize,
) -> Option<Vec<u8>> {
    let span = |e: &Extent| extent_span(file, &region, base, e);
    let mut total = 0usize;
    for e in extents {
        total = total.checked_add(span(e)?.len())?;
    }
    if total > region.len() || total > *budget {
        return None;
    }
    *budget -= total;
    let mut d = Vec::with_capacity(total);
    for e in extents {
        d.extend_from_slice(&file[span(e)?]);
    }
    Some(d)
}

/// Where extent `e` lies in `file`: inside `region`, offsets relative to its
/// start, every sum checked.
fn extent_span(file: &[u8], region: &Range<usize>, base: u64, e: &Extent) -> Option<Range<usize>> {
    let off = region
        .start
        .checked_add(usize::try_from(base.checked_add(e.offset)?).ok()?)?;
    let end = off.checked_add(usize::try_from(e.length).ok()?)?;
    (end <= region.end && end <= file.len()).then_some(off..end)
}

/// Bytes the items' extents copy into a rebuilt `mdat`. Repeated extents can
/// claim more than the file holds, which a rebuilt file never needs: refuse
/// before copying anything.
fn copied_total<'a>(b: &[u8], items: impl Iterator<Item = &'a Loc>) -> Option<usize> {
    let mut total = 0usize;
    for it in items {
        for e in &it.extents {
            total = total.checked_add(usize::try_from(e.length).ok()?)?;
        }
    }
    (total <= b.len()).then_some(total)
}

// ── serialisers ─────────────────────────────────────────────────────────────

fn rebuild_iinf(
    b: &[u8],
    iinf: Bx,
    items: &[(Item, Bx)],
    victims: &HashSet<u32>,
) -> Option<Vec<u8>> {
    let p = iinf.body;
    let version = *b.get(p)?;
    let mut payload = b.get(p..p + 4)?.to_vec(); // version + flags
    let kept: Vec<&(Item, Bx)> = items
        .iter()
        .filter(|(it, _)| !victims.contains(&it.id))
        .collect();
    if version == 0 {
        payload.extend_from_slice(&(kept.len() as u16).to_be_bytes());
    } else {
        payload.extend_from_slice(&(kept.len() as u32).to_be_bytes());
    }
    for (_, bx) in kept {
        payload.extend_from_slice(b.get(bx.start..bx.end)?);
    }
    Some(wrap_box(b"iinf", &payload))
}

fn serialize_iloc(b: &[u8], iloc: Bx, src: &Iloc, new_items: &[Loc]) -> Option<Vec<u8>> {
    let p = iloc.body;
    let mut payload = b.get(p..p + 4)?.to_vec(); // version + flags
    payload.push(((src.offset_size as u8) << 4) | (src.length_size as u8 & 0x0F));
    payload.push(((src.base_offset_size as u8) << 4) | (src.index_size as u8 & 0x0F));
    if src.version < 2 {
        payload.extend_from_slice(&(new_items.len() as u16).to_be_bytes());
    } else {
        payload.extend_from_slice(&(new_items.len() as u32).to_be_bytes());
    }
    for it in new_items {
        if src.version < 2 {
            payload.extend_from_slice(&(it.id as u16).to_be_bytes());
        } else {
            payload.extend_from_slice(&it.id.to_be_bytes());
        }
        if src.version == 1 || src.version == 2 {
            payload.extend_from_slice(&((it.method as u16) & 0x0F).to_be_bytes());
        }
        payload.extend_from_slice(&it.data_ref.to_be_bytes());
        write_uint(&mut payload, it.base_offset, src.base_offset_size);
        payload.extend_from_slice(&(it.extents.len() as u16).to_be_bytes());
        for e in &it.extents {
            // index_size == 0 is enforced by the caller, so no extent index.
            write_uint(&mut payload, e.offset, src.offset_size);
            write_uint(&mut payload, e.length, src.length_size);
        }
    }
    Some(wrap_box(b"iloc", &payload))
}

fn read_id(b: &[u8], o: usize, n: usize) -> Option<u32> {
    match n {
        2 => be_u16(b, o).map(|v| v as u32),
        4 => be_u32(b, o),
        _ => None,
    }
}
fn write_id(out: &mut Vec<u8>, v: u32, n: usize) {
    match n {
        2 => out.extend_from_slice(&(v as u16).to_be_bytes()),
        4 => out.extend_from_slice(&v.to_be_bytes()),
        _ => {}
    }
}

fn rewrite_iref(b: &[u8], iref: Bx, victims: &HashSet<u32>) -> Option<Vec<u8>> {
    let p = iref.body;
    let version = *b.get(p)?;
    let id_bytes = if version == 0 { 2 } else { 4 };
    let mut children = Vec::new();
    for child in boxes_in(b, p + 4, iref.end)? {
        let mut cq = child.body;
        let from_id = read_id(b, cq, id_bytes)?;
        cq += id_bytes;
        let count = be_u16(b, cq)? as usize;
        cq += 2;
        let mut tos = Vec::with_capacity(count);
        for _ in 0..count {
            tos.push(read_id(b, cq, id_bytes)?);
            cq += id_bytes;
        }
        if victims.contains(&from_id) {
            continue; // drop the whole reference (e.g. an EXIF item's `cdsc`)
        }
        let kept: Vec<u32> = tos.into_iter().filter(|t| !victims.contains(t)).collect();
        if kept.is_empty() {
            continue;
        }
        let mut cbody = Vec::new();
        write_id(&mut cbody, from_id, id_bytes);
        cbody.extend_from_slice(&(kept.len() as u16).to_be_bytes());
        for t in kept {
            write_id(&mut cbody, t, id_bytes);
        }
        children.extend_from_slice(&wrap_box(&child.typ, &cbody));
    }
    let mut payload = b.get(p..p + 4)?.to_vec(); // version + flags
    payload.extend_from_slice(&children);
    Some(wrap_box(b"iref", &payload))
}

// ── the rebuild ─────────────────────────────────────────────────────────────

/// Two-tier strip. Tier 1 (`strip_compact`) rebuilds with fresh offsets and
/// reclaims the freed bytes, but only for the conservative single-`mdat`,
/// `construction_method == 0` subset. Anything outside it (multiple `mdat`,
/// `idat`-backed grid items, etc. — common in real Samsung HEIC) falls through
/// to tier 2 (`strip_in_place`), which never moves a kept byte: it zero-fills the
/// EXIF/XMP payloads, delists them, and pads `meta` back to its original size so
/// every surviving absolute offset stays valid. Both self-validate.
fn strip_inner(b: &[u8]) -> Option<Vec<u8>> {
    strip_compact(b).or_else(|| strip_in_place(b))
}

fn strip_compact(b: &[u8]) -> Option<Vec<u8>> {
    let top = boxes_in(b, 0, b.len())?;
    if top.iter().filter(|x| x.typ == *b"mdat").count() != 1 {
        return None;
    }
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mdat = *top.iter().find(|x| x.typ == *b"mdat")?;
    if meta.start > mdat.start {
        return None; // we assume meta precedes mdat (offsets into mdat)
    }

    let meta_children = boxes_in(b, meta.body + 4, meta.end)?;
    let iinf = *meta_children.iter().find(|x| x.typ == *b"iinf")?;
    let iloc_box = *meta_children.iter().find(|x| x.typ == *b"iloc")?;

    let (_iinf_ver, items) = parse_iinf(b, iinf)?;
    let loc = parse_iloc(b, iloc_box)?;

    let victims: HashSet<u32> = items
        .iter()
        .filter(|(it, _)| is_victim(it))
        .map(|(it, _)| it.id)
        .collect();
    if victims.is_empty() {
        return Some(b.to_vec()); // already clean — nothing to strip
    }

    // Supported subset only; anything else bails (the caller skips, untouched).
    if !matches!(loc.offset_size, 4 | 8) || !matches!(loc.length_size, 4 | 8) {
        return None;
    }
    if loc.index_size != 0 {
        return None;
    }
    for it in &loc.items {
        if it.method != 0 || it.data_ref != 0 {
            return None;
        }
    }

    let new_iinf = rebuild_iinf(b, iinf, &items, &victims)?;
    let iref_box = meta_children.iter().find(|x| x.typ == *b"iref").copied();
    let new_iref = match iref_box {
        Some(ir) => Some(rewrite_iref(b, ir, &victims)?),
        None => None,
    };

    // iloc length is value-independent (field sizes are fixed), so measure it
    // with placeholder offsets to get the new `meta` size, then place data.
    let placeholder: Vec<Loc> = loc
        .items
        .iter()
        .filter(|it| !victims.contains(&it.id))
        .map(|it| Loc {
            id: it.id,
            method: it.method,
            data_ref: it.data_ref,
            base_offset: 0,
            extents: it
                .extents
                .iter()
                .map(|e| Extent {
                    offset: 0,
                    length: e.length,
                })
                .collect(),
            entry: (0, 0),
        })
        .collect();
    let new_iloc_len = serialize_iloc(b, iloc_box, &loc, &placeholder)?.len();

    let meta_children_len: usize = meta_children
        .iter()
        .map(|c| match &c.typ {
            b"iinf" => new_iinf.len(),
            b"iloc" => new_iloc_len,
            b"iref" => new_iref.as_ref().map(|v| v.len()).unwrap_or(0),
            _ => c.end - c.start,
        })
        .sum();
    let meta_new_size = 8 + 4 + meta_children_len; // 32-bit header + ver/flags

    // mdat payload start = size of everything assembled before mdat + its header.
    let mut prefix = 0usize;
    for x in &top {
        if x.start >= mdat.start {
            break;
        }
        prefix += if x.typ == *b"meta" {
            meta_new_size
        } else {
            x.end - x.start
        };
    }
    let mdat_payload_start = prefix + 8;

    // Copy kept items' data into the new mdat, assigning fresh absolute offsets.
    let total = copied_total(b, loc.items.iter().filter(|it| !victims.contains(&it.id)))?;
    let mut new_mdat = Vec::with_capacity(total);
    let mut new_locs: Vec<Loc> = Vec::with_capacity(placeholder.len());
    for it in &loc.items {
        if victims.contains(&it.id) {
            continue;
        }
        let mut new_ext = Vec::with_capacity(it.extents.len());
        for e in &it.extents {
            let src_off = usize::try_from(it.base_offset.checked_add(e.offset)?).ok()?;
            let src_len = usize::try_from(e.length).ok()?;
            let src_end = src_off.checked_add(src_len)?;
            let data = b.get(src_off..src_end)?;
            let new_off = mdat_payload_start + new_mdat.len();
            new_mdat.extend_from_slice(data);
            new_ext.push(Extent {
                offset: new_off as u64,
                length: e.length,
            });
        }
        new_locs.push(Loc {
            id: it.id,
            method: it.method,
            data_ref: it.data_ref,
            base_offset: 0,
            extents: new_ext,
            entry: (0, 0),
        });
    }
    let new_iloc = serialize_iloc(b, iloc_box, &loc, &new_locs)?;
    if new_iloc.len() != new_iloc_len {
        return None; // length model disagreed — refuse rather than risk bad offsets
    }

    // Reassemble meta (verbatim children except iinf/iloc/iref).
    let mut meta_payload = Vec::with_capacity(4 + meta_children_len);
    meta_payload.extend_from_slice(b.get(meta.body..meta.body + 4)?);
    for c in &meta_children {
        match &c.typ {
            b"iinf" => meta_payload.extend_from_slice(&new_iinf),
            b"iloc" => meta_payload.extend_from_slice(&new_iloc),
            b"iref" => {
                if let Some(ir) = &new_iref {
                    meta_payload.extend_from_slice(ir);
                }
            }
            _ => meta_payload.extend_from_slice(b.get(c.start..c.end)?),
        }
    }
    let meta_box = wrap_box(b"meta", &meta_payload);

    // Assemble the file in source order, substituting meta + mdat.
    let mut out = Vec::with_capacity(b.len());
    for x in &top {
        if x.typ == *b"meta" {
            out.extend_from_slice(&meta_box);
        } else if x.typ == *b"mdat" {
            out.extend_from_slice(&wrap_box(b"mdat", &new_mdat));
        } else {
            out.extend_from_slice(b.get(x.start..x.end)?);
        }
    }

    validate(b, &loc, &victims, &out)?;
    Some(out)
}

/// Re-parse the output and prove the surgery was lossless for everything kept:
/// no EXIF/XMP item remains, and every surviving item's bytes equal the source.
///
/// Offsets are resolved as absolute file positions, which is only true for
/// `construction_method == 0`. Items with another method (e.g. an `idat`-
/// backed grid item) are copied verbatim by both strip paths, so they're proven
/// unchanged by construction and skipped here rather than mis-read.
///
/// Both paths keep each item's extents one to one, so they are compared pair
/// by pair, in place. A pair already proven is not read again: items that share
/// data (kept by the in-place path) cost nothing more, while distinct reads
/// together stay within the source's size.
fn validate(src: &[u8], src_loc: &Iloc, victims: &HashSet<u32>, out: &[u8]) -> Option<()> {
    let top = boxes_in(out, 0, out.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mc = boxes_in(out, meta.body + 4, meta.end)?;
    let iinf = *mc.iter().find(|x| x.typ == *b"iinf")?;
    let iloc = *mc.iter().find(|x| x.typ == *b"iloc")?;

    let (_v, items) = parse_iinf(out, iinf)?;
    if items.iter().any(|(it, _)| is_victim(it)) {
        return None; // a metadata item survived
    }
    let out_loc = parse_iloc(out, iloc)?;
    let mut proven = HashSet::new();
    let mut budget = src.len();
    for src_item in &src_loc.items {
        if victims.contains(&src_item.id) || src_item.method != 0 {
            continue;
        }
        let out_item = out_loc.items.iter().find(|x| x.id == src_item.id)?;
        if out_item.extents.len() != src_item.extents.len() {
            return None;
        }
        for (se, oe) in src_item.extents.iter().zip(&out_item.extents) {
            let s = extent_span(src, &(0..src.len()), src_item.base_offset, se)?;
            let o = extent_span(out, &(0..out.len()), out_item.base_offset, oe)?;
            if s.len() != o.len() {
                return None;
            }
            if !proven.insert((s.clone(), o.clone())) {
                continue;
            }
            budget = budget.checked_sub(s.len())?;
            if src[s] != out[o] {
                return None; // a kept item's bytes changed — refuse
            }
        }
    }
    Some(())
}

// ── tier 2: in-place zero-fill (general) ─────────────────────────────────────

/// Strip EXIF/XMP without moving any kept byte. Works for the structures tier 1
/// refuses (multiple `mdat`, `idat` grids, base offsets): zero the victim
/// payloads in place, drop their `iinf`/`iloc`/`iref` records, and absorb the
/// space the records freed with a `free` box so `meta` keeps its exact size —
/// leaving every surviving absolute offset valid. Bails (→ caller skips the file
/// untouched) on anything it can't locate safely.
fn strip_in_place(b: &[u8]) -> Option<Vec<u8>> {
    let top = boxes_in(b, 0, b.len())?;
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let meta_children = boxes_in(b, meta.body + 4, meta.end)?;
    let iinf = *meta_children.iter().find(|x| x.typ == *b"iinf")?;
    let iloc_box = *meta_children.iter().find(|x| x.typ == *b"iloc")?;

    let (_iinf_ver, items) = parse_iinf(b, iinf)?;
    let loc = parse_iloc(b, iloc_box)?;

    let victims: HashSet<u32> = items
        .iter()
        .filter(|(it, _)| is_victim(it))
        .map(|(it, _)| it.id)
        .collect();
    if victims.is_empty() {
        return Some(b.to_vec()); // already clean
    }

    // Locate every victim's payload as an absolute file range. We can only do
    // that for construction_method 0 (file/mdat offsets); a victim stored via
    // idat/item offset is rare and unsafe to locate here → bail.
    let mut zero_ranges: Vec<(usize, usize)> = Vec::new();
    for vloc in loc.items.iter().filter(|it| victims.contains(&it.id)) {
        if vloc.method != 0 {
            return None;
        }
        for e in &vloc.extents {
            let off = vloc.base_offset.checked_add(e.offset)? as usize;
            let end = off.checked_add(e.length as usize)?;
            if end > b.len() {
                return None;
            }
            zero_ranges.push((off, end));
        }
    }

    // Rebuild the three boxes that name the victims, copying kept records
    // verbatim (no offset rewrite — kept payloads don't move).
    let new_iinf = rebuild_iinf(b, iinf, &items, &victims)?;
    let new_iloc = rebuild_iloc_drop(b, iloc_box, &loc, &victims)?;
    let new_iref = match meta_children.iter().find(|x| x.typ == *b"iref") {
        Some(ir) => Some(rewrite_iref(b, *ir, &victims)?),
        None => None,
    };

    let mut children = Vec::with_capacity(meta.end - meta.body);
    for c in &meta_children {
        match &c.typ {
            b"iinf" => children.extend_from_slice(&new_iinf),
            b"iloc" => children.extend_from_slice(&new_iloc),
            b"iref" => {
                if let Some(ir) = &new_iref {
                    children.extend_from_slice(ir);
                }
            }
            _ => children.extend_from_slice(b.get(c.start..c.end)?),
        }
    }

    // Pad `meta` back to its original size so nothing after it moves. The dropped
    // records are always larger than a box header, so the delta fits a `free`.
    let orig_children_len = meta.end - (meta.body + 4);
    if children.len() > orig_children_len {
        return None; // unexpected growth — refuse
    }
    let delta = orig_children_len - children.len();
    if delta != 0 {
        if delta < 8 {
            return None; // can't represent as a box; refuse rather than shift
        }
        children.extend_from_slice(&(delta as u32).to_be_bytes());
        children.extend_from_slice(b"free");
        children.resize(children.len() + (delta - 8), 0);
    }

    let mut meta_payload = b.get(meta.body..meta.body + 4)?.to_vec(); // ver/flags
    meta_payload.extend_from_slice(&children);
    let new_meta = wrap_box(b"meta", &meta_payload);
    if new_meta.len() != meta.end - meta.start {
        return None; // size model disagreed — refuse
    }

    let mut out = b.to_vec();
    out[meta.start..meta.end].copy_from_slice(&new_meta);
    for (s, e) in zero_ranges {
        out[s..e].fill(0);
    }

    validate(b, &loc, &victims, &out)?;
    Some(out)
}

/// Re-serialise `iloc` with the victim items removed, copying every kept item's
/// record byte-for-byte (offsets unchanged — the in-place path moves nothing).
fn rebuild_iloc_drop(b: &[u8], iloc: Bx, src: &Iloc, victims: &HashSet<u32>) -> Option<Vec<u8>> {
    let p = iloc.body;
    let mut payload = b.get(p..p + 6)?.to_vec(); // ver/flags + the two size bytes
    let kept: Vec<&Loc> = src
        .items
        .iter()
        .filter(|it| !victims.contains(&it.id))
        .collect();
    if src.version < 2 {
        payload.extend_from_slice(&(kept.len() as u16).to_be_bytes());
    } else {
        payload.extend_from_slice(&(kept.len() as u32).to_be_bytes());
    }
    for it in kept {
        payload.extend_from_slice(b.get(it.entry.0..it.entry.1)?);
    }
    Some(wrap_box(b"iloc", &payload))
}

// ── inject: ADD EXIF / XMP items (the inverse of strip) ──────────────────────

/// Add `Exif` / XMP items and/or an ICC profile to an ISOBMFF still (AVIF/HEIF)
/// so metadata survives a re-encode. `exif` is the raw TIFF block (the caller
/// normalises orientation), `xmp` the bare packet, `icc` a raw profile (added as
/// a `colr`/`prof` property + an `ipma` association). This mirrors
/// `strip_compact`'s rebuild: because `iloc` holds ABSOLUTE offsets, `meta` (a
/// larger `iinf`/`iloc`/`iref`/`iprp`) and `mdat` (existing items copied, then
/// the new payloads) are rebuilt with fresh offsets, then self-validated. Outside
/// the supported subset (single `mdat`, method-0 items) the input is returned
/// unchanged — never a corrupt file.
pub fn inject(b: &[u8], exif: Option<&[u8]>, xmp: Option<&[u8]>, icc: Option<&[u8]>) -> Vec<u8> {
    try_inject(b, exif, xmp, icc).unwrap_or_else(|| b.to_vec())
}

/// [`inject`], or `None` outside the supported subset.
pub fn try_inject(
    b: &[u8],
    exif: Option<&[u8]>,
    xmp: Option<&[u8]>,
    icc: Option<&[u8]>,
) -> Option<Vec<u8>> {
    if exif.is_none() && xmp.is_none() && icc.is_none() {
        return Some(b.to_vec());
    }
    inject_inner(b, exif, xmp, icc, ExifForm::Prefixed)
}

fn parse_pitm(b: &[u8], pitm: Bx) -> Option<u32> {
    let p = pitm.body;
    if *b.get(p)? == 0 {
        be_u16(b, p + 4).map(u32::from)
    } else {
        be_u32(b, p + 4)
    }
}

/// A version-2 `infe` (item info entry): u16 id, no protection, 4-byte type, an
/// empty item name, and (for `mime`) a null-terminated content type.
fn build_infe(id: u32, item_type: &[u8; 4], content_type: Option<&str>) -> Option<Vec<u8>> {
    if id > 0xFFFF {
        return None; // a version-2 infe stores the id as u16
    }
    let mut p = vec![2u8, 0, 0, 0]; // version 2 + flags
    p.extend_from_slice(&(id as u16).to_be_bytes());
    p.extend_from_slice(&0u16.to_be_bytes()); // item_protection_index
    p.extend_from_slice(item_type);
    p.push(0); // item_name = "" (null-terminated)
    if let Some(ct) = content_type {
        p.extend_from_slice(ct.as_bytes());
        p.push(0);
    }
    Some(wrap_box(b"infe", &p))
}

/// `iinf` with the existing `infe` entries (verbatim) plus the new ones.
fn build_iinf_add(
    b: &[u8],
    iinf: Bx,
    items: &[(Item, Bx)],
    new_infes: &[Vec<u8>],
) -> Option<Vec<u8>> {
    let p = iinf.body;
    let mut payload = b.get(p..p + 4)?.to_vec(); // version + flags
    let count = items.len() + new_infes.len();
    if *b.get(p)? == 0 {
        payload.extend_from_slice(&(count as u16).to_be_bytes());
    } else {
        payload.extend_from_slice(&(count as u32).to_be_bytes());
    }
    for (_, bx) in items {
        payload.extend_from_slice(b.get(bx.start..bx.end)?);
    }
    for infe in new_infes {
        payload.extend_from_slice(infe);
    }
    Some(wrap_box(b"iinf", &payload))
}

/// `iref` with the existing references (verbatim) plus a `cdsc` (content
/// describes) for each new (from_item → primary) pair. Matches the existing
/// box's id width, or version 0 (u16) when creating one from scratch.
fn build_iref(b: &[u8], existing: Option<Bx>, new_refs: &[(u32, u32)]) -> Option<Vec<u8>> {
    let version = match existing {
        Some(ir) => *b.get(ir.body)?,
        None => 0,
    };
    let id_bytes = if version == 0 { 2 } else { 4 };
    if id_bytes == 2 && new_refs.iter().any(|&(f, t)| f > 0xFFFF || t > 0xFFFF) {
        return None;
    }
    let mut children = Vec::new();
    if let Some(ir) = existing {
        for child in boxes_in(b, ir.body + 4, ir.end)? {
            children.extend_from_slice(b.get(child.start..child.end)?);
        }
    }
    for &(from, to) in new_refs {
        let mut cbody = Vec::new();
        write_id(&mut cbody, from, id_bytes);
        cbody.extend_from_slice(&1u16.to_be_bytes()); // reference_count
        write_id(&mut cbody, to, id_bytes);
        children.extend_from_slice(&wrap_box(b"cdsc", &cbody));
    }
    let mut payload = vec![version, 0, 0, 0];
    payload.extend_from_slice(&children);
    Some(wrap_box(b"iref", &payload))
}

/// `iprp` with an ICC `colr`/`prof` property appended to `ipco` and `ipma`
/// associations linking it to each of `targets`. Existing properties keep
/// their indices (the new one is appended). Single-`ipma` files only (the
/// common case).
fn build_iprp_add_icc(b: &[u8], iprp: Bx, targets: &[u32], icc: &[u8]) -> Option<Vec<u8>> {
    let children = boxes_in(b, iprp.body, iprp.end)?;
    let ipco = *children.iter().find(|x| x.typ == *b"ipco")?;
    let (new_ipco, index) = build_ipco_add_colr(b, ipco, icc)?;
    let mut payload = Vec::new();
    for c in &children {
        match &c.typ {
            b"ipco" => payload.extend_from_slice(&new_ipco),
            b"ipma" => payload.extend_from_slice(&build_ipma_add(b, *c, targets, index)?),
            _ => payload.extend_from_slice(b.get(c.start..c.end)?),
        }
    }
    Some(wrap_box(b"iprp", &payload))
}

/// Append a `colr`/`prof` (ICC) property to `ipco`; returns (new ipco, its
/// 1-based property index).
fn build_ipco_add_colr(b: &[u8], ipco: Bx, icc: &[u8]) -> Option<(Vec<u8>, u16)> {
    let index = boxes_in(b, ipco.body, ipco.end)?.len() + 1;
    if index > 0x7FFF {
        return None; // beyond the widest ipma association index
    }
    let mut payload = b.get(ipco.body..ipco.end)?.to_vec(); // properties verbatim
    let mut colr = b"prof".to_vec();
    colr.extend_from_slice(icc);
    payload.extend_from_slice(&wrap_box(b"colr", &colr));
    Some((wrap_box(b"ipco", &payload), index as u16))
}

/// Append a non-essential association (`prop_index`) to the entry of each of
/// `targets` in `ipma`, copying every other entry verbatim. Bails if one of
/// them has no entry.
fn build_ipma_add(b: &[u8], ipma: Bx, targets: &[u32], prop_index: u16) -> Option<Vec<u8>> {
    let p = ipma.body;
    let version = *b.get(p)?;
    let wide = *b.get(p + 3)? & 1 == 1; // flags bit 0 → 15-bit indices (2 bytes)
    let id_size = if version >= 1 { 4 } else { 2 };
    if (!wide && prop_index > 0x7F) || (wide && prop_index > 0x7FFF) {
        return None;
    }
    let mut q = p + 4;
    let entry_count = be_u32(b, q)?;
    q += 4;
    let mut entries = Vec::new();
    let mut found = 0;
    for _ in 0..entry_count {
        let id = read_id(b, q, id_size)?;
        entries.extend_from_slice(b.get(q..q + id_size)?);
        q += id_size;
        let assoc_count = *b.get(q)? as usize;
        q += 1;
        let bytes = assoc_count * if wide { 2 } else { 1 };
        let assoc = b.get(q..q + bytes)?;
        q += bytes;
        if targets.contains(&id) {
            if assoc_count >= 0xFF {
                return None; // can't widen the u8 association count
            }
            found += 1;
            entries.push((assoc_count + 1) as u8);
            entries.extend_from_slice(assoc);
            // essential bit clear (descriptive property): high bit stays 0.
            if wide {
                entries.extend_from_slice(&(prop_index & 0x7FFF).to_be_bytes());
            } else {
                entries.push(prop_index as u8 & 0x7F);
            }
        } else {
            entries.push(assoc_count as u8);
            entries.extend_from_slice(assoc);
        }
    }
    if found != targets.len() {
        return None;
    }
    let mut payload = b.get(p..p + 4)?.to_vec(); // version + flags
    payload.extend_from_slice(&entry_count.to_be_bytes());
    payload.extend_from_slice(&entries);
    Some(wrap_box(b"ipma", &payload))
}

fn inject_inner(
    b: &[u8],
    exif: Option<&[u8]>,
    xmp: Option<&[u8]>,
    icc: Option<&[u8]>,
    form: ExifForm,
) -> Option<Vec<u8>> {
    let top = boxes_in(b, 0, b.len())?;
    if top.iter().filter(|x| x.typ == *b"mdat").count() != 1 {
        return None;
    }
    // Either order: MediaMuxer writes mdat before meta. The new mdat's start
    // is computed from the output's own preceding boxes below.
    let meta = *top.iter().find(|x| x.typ == *b"meta")?;
    let mdat = *top.iter().find(|x| x.typ == *b"mdat")?;

    let meta_children = boxes_in(b, meta.body + 4, meta.end)?;
    let iinf = *meta_children.iter().find(|x| x.typ == *b"iinf")?;
    let iloc_box = *meta_children.iter().find(|x| x.typ == *b"iloc")?;
    let pitm = *meta_children.iter().find(|x| x.typ == *b"pitm")?;
    let iref_box = meta_children.iter().find(|x| x.typ == *b"iref").copied();
    let iprp_box = meta_children.iter().find(|x| x.typ == *b"iprp").copied();

    let (_iinf_ver, items) = parse_iinf(b, iinf)?;
    let loc = parse_iloc(b, iloc_box)?;
    let primary = parse_pitm(b, pitm)?;

    // Supported subset: fixed-size offsets; items in the file (method 0) or in
    // `idat` (method 1: a grid descriptor, as MediaMuxer writes it). `idat`
    // is copied verbatim and its offsets are relative to it, so method-1
    // entries keep their values; only method-0 data moves.
    if !matches!(loc.offset_size, 4 | 8) || !matches!(loc.length_size, 4 | 8) {
        return None;
    }
    if loc.index_size != 0 {
        return None;
    }
    let has_idat = meta_children.iter().any(|x| x.typ == *b"idat");
    if loc
        .items
        .iter()
        .any(|it| !(it.method == 0 || it.method == 1 && has_idat) || it.data_ref != 0)
    {
        return None;
    }

    // Add only a kind not already present (a fresh encode has none of them).
    let has_exif = items.iter().any(|(it, _)| it.typ == *b"Exif");
    let has_xmp = items.iter().any(|(it, _)| is_xmp(it));
    let add_exif = exif.filter(|_| !has_exif);
    let add_xmp = xmp.filter(|_| !has_xmp);
    let add_icc = icc.filter(|_| extract_icc(b).is_none());
    if add_exif.is_none() && add_xmp.is_none() && add_icc.is_none() {
        return Some(b.to_vec()); // nothing to add
    }

    // Item IDs and entity group IDs share the same namespace in ISOBMFF (IMG-10).
    let grpl_max = meta_children
        .iter()
        .find(|x| x.typ == *b"grpl")
        .and_then(|g| boxes_in(b, g.body, g.end))
        .into_iter()
        .flatten()
        .filter_map(|child| be_u32(b, child.body + 4))
        .max()
        .unwrap_or(0);
    let mut next_id = loc
        .items
        .iter()
        .map(|it| it.id)
        .chain(items.iter().map(|(it, _)| it.id))
        .chain(std::iter::once(grpl_max))
        .max()
        .unwrap_or(0);
    let mut new_infes: Vec<Vec<u8>> = Vec::new();
    let mut new_payloads: Vec<(u32, Vec<u8>)> = Vec::new();
    let mut new_refs: Vec<(u32, u32)> = Vec::new();

    if let Some(tiff) = add_exif {
        next_id += 1;
        new_infes.push(build_infe(next_id, b"Exif", None)?);
        new_payloads.push((next_id, exif_item_payload(tiff, form)));
        new_refs.push((next_id, primary));
    }
    if let Some(packet) = add_xmp {
        next_id += 1;
        new_infes.push(build_infe(next_id, b"mime", Some("application/rdf+xml"))?);
        new_payloads.push((next_id, packet.to_vec()));
        new_refs.push((next_id, primary));
    }
    if loc.version < 2 && next_id > 0xFFFF {
        return None; // iloc v<2 stores ids as u16
    }

    let new_iinf = build_iinf_add(b, iinf, &items, &new_infes)?;
    let had_iref = iref_box.is_some();
    // Only build an iref when there are references to write (an ICC-only inject
    // adds no items, so it must not synthesise an empty iref).
    let new_iref = if new_refs.is_empty() && !had_iref {
        None
    } else {
        Some(build_iref(b, iref_box, &new_refs)?)
    };
    let new_iprp = match add_icc {
        Some(profile) => {
            // A grid's tiles name their colours too: Android reads a grid's
            // colour information from its first tile (AOSP ItemTable), and
            // Apple associates the profile with every tile as well.
            let mut targets = vec![primary];
            if item_type(b, primary) == Some(*b"grid") {
                targets.extend(dimg_targets(b, primary)?);
            }
            targets.sort_unstable();
            targets.dedup();
            Some(build_iprp_add_icc(b, iprp_box?, &targets, profile)?)
        }
        None => None,
    };

    // iloc length is offset-value-independent, so model `meta`'s new size with a
    // placeholder carrying the full (existing + new) item set, then place data.
    let placeholder: Vec<Loc> = loc
        .items
        .iter()
        .map(|it| Loc {
            id: it.id,
            method: it.method,
            data_ref: it.data_ref,
            base_offset: 0,
            extents: it
                .extents
                .iter()
                .map(|e| Extent {
                    offset: 0,
                    length: e.length,
                })
                .collect(),
            entry: (0, 0),
        })
        .chain(new_payloads.iter().map(|(id, payload)| Loc {
            id: *id,
            method: 0,
            data_ref: 0,
            base_offset: 0,
            extents: vec![Extent {
                offset: 0,
                length: payload.len() as u64,
            }],
            entry: (0, 0),
        }))
        .collect();
    let new_iloc_len = serialize_iloc(b, iloc_box, &loc, &placeholder)?.len();

    let mut meta_children_len: usize = meta_children
        .iter()
        .map(|c| match &c.typ {
            b"iinf" => new_iinf.len(),
            b"iloc" => new_iloc_len,
            b"iref" => new_iref.as_ref().map_or(c.end - c.start, |v| v.len()),
            b"iprp" => new_iprp.as_ref().map_or(c.end - c.start, |v| v.len()),
            _ => c.end - c.start,
        })
        .sum();
    if !had_iref {
        if let Some(ir) = &new_iref {
            meta_children_len += ir.len(); // appended below
        }
    }
    let meta_new_size = 8 + 4 + meta_children_len; // header + ver/flags

    // mdat payload start = bytes of everything before mdat in the OUTPUT + header.
    let mut prefix = 0usize;
    for x in &top {
        if x.start >= mdat.start {
            break;
        }
        prefix += if x.typ == *b"meta" {
            meta_new_size
        } else {
            x.end - x.start
        };
    }
    let mdat_payload_start = prefix + 8;

    // New mdat: existing items copied with fresh offsets, then the new payloads.
    let total = copied_total(b, loc.items.iter().filter(|it| it.method != 1))?;
    let mut new_mdat = Vec::with_capacity(total);
    let mut new_locs: Vec<Loc> = Vec::with_capacity(loc.items.len() + new_payloads.len());
    for it in &loc.items {
        if it.method == 1 {
            new_locs.push(Loc {
                id: it.id,
                method: 1,
                data_ref: 0,
                base_offset: it.base_offset,
                extents: it
                    .extents
                    .iter()
                    .map(|e| Extent {
                        offset: e.offset,
                        length: e.length,
                    })
                    .collect(),
                entry: (0, 0),
            });
            continue;
        }
        let mut new_ext = Vec::with_capacity(it.extents.len());
        for e in &it.extents {
            let src_off = usize::try_from(it.base_offset.checked_add(e.offset)?).ok()?;
            let src_len = usize::try_from(e.length).ok()?;
            let src_end = src_off.checked_add(src_len)?;
            let data = b.get(src_off..src_end)?;
            let new_off = mdat_payload_start + new_mdat.len();
            new_mdat.extend_from_slice(data);
            new_ext.push(Extent {
                offset: new_off as u64,
                length: e.length,
            });
        }
        new_locs.push(Loc {
            id: it.id,
            method: 0,
            data_ref: 0,
            base_offset: 0,
            extents: new_ext,
            entry: (0, 0),
        });
    }
    for (id, payload) in &new_payloads {
        let new_off = mdat_payload_start + new_mdat.len();
        new_mdat.extend_from_slice(payload);
        new_locs.push(Loc {
            id: *id,
            method: 0,
            data_ref: 0,
            base_offset: 0,
            extents: vec![Extent {
                offset: new_off as u64,
                length: payload.len() as u64,
            }],
            entry: (0, 0),
        });
    }
    let new_iloc = serialize_iloc(b, iloc_box, &loc, &new_locs)?;
    if new_iloc.len() != new_iloc_len {
        return None; // length model disagreed — refuse rather than risk offsets
    }

    // Reassemble meta (verbatim children except iinf/iloc/iref; append iref if new).
    let mut meta_payload = Vec::with_capacity(4 + meta_children_len);
    meta_payload.extend_from_slice(b.get(meta.body..meta.body + 4)?);
    for c in &meta_children {
        match &c.typ {
            b"iinf" => meta_payload.extend_from_slice(&new_iinf),
            b"iloc" => meta_payload.extend_from_slice(&new_iloc),
            b"iref" => {
                if let Some(ir) = &new_iref {
                    meta_payload.extend_from_slice(ir);
                }
            }
            b"iprp" => match &new_iprp {
                Some(ip) => meta_payload.extend_from_slice(ip),
                None => meta_payload.extend_from_slice(b.get(c.start..c.end)?),
            },
            _ => meta_payload.extend_from_slice(b.get(c.start..c.end)?),
        }
    }
    if !had_iref {
        if let Some(ir) = &new_iref {
            meta_payload.extend_from_slice(ir);
        }
    }
    let meta_box = wrap_box(b"meta", &meta_payload);
    if meta_box.len() != meta_new_size {
        return None; // size model disagreed — refuse
    }

    // Assemble the file in source order, substituting meta + mdat.
    let mut out = Vec::with_capacity(b.len() + new_mdat.len());
    for x in &top {
        if x.typ == *b"meta" {
            out.extend_from_slice(&meta_box);
        } else if x.typ == *b"mdat" {
            out.extend_from_slice(&wrap_box(b"mdat", &new_mdat));
        } else {
            out.extend_from_slice(b.get(x.start..x.end)?);
        }
    }

    validate_inject(
        b,
        &loc,
        &out,
        add_exif.is_some(),
        add_xmp.is_some(),
        add_icc.is_some(),
    )?;
    Some(out)
}

/// Prove the add-item surgery was safe: every pre-existing item's bytes are
/// byte-identical (the AV1/HEVC payload never moved logically), and the metadata
/// we added re-extracts cleanly.
///
/// The surgery keeps each item's extents one to one, so they are compared pair
/// by pair, in place, as in [`validate`]: both `iloc`s are parsed once, a pair
/// already proven is not read again, and distinct reads stay within the
/// source's size (REV-10: a fresh full read per item let repeated `idat`
/// extents multiply the work).
fn validate_inject(
    src: &[u8],
    src_loc: &Iloc,
    out: &[u8],
    want_exif: bool,
    want_xmp: bool,
    want_icc: bool,
) -> Option<()> {
    let idat = |b: &[u8]| -> Option<Range<usize>> {
        let mc = meta_children(b)?;
        Some(
            mc.iter()
                .find(|x| x.typ == *b"idat")
                .map_or(0..0, |x| x.body..x.end),
        )
    };
    let (src_idat, out_idat) = (idat(src)?, idat(out)?);
    let out_loc = parse_iloc(
        out,
        *meta_children(out)?.iter().find(|x| x.typ == *b"iloc")?,
    )?;
    let mut proven = HashSet::new();
    let mut budget = src.len();
    // Method 0 (moved into the new mdat) and method 1 (idat, kept in place).
    for src_item in &src_loc.items {
        let out_item = out_loc.items.iter().find(|x| x.id == src_item.id)?;
        let (sr, or) = match (src_item.method, out_item.method) {
            (0, 0) => (0..src.len(), 0..out.len()),
            (1, 1) => (src_idat.clone(), out_idat.clone()),
            _ => return None,
        };
        if out_item.extents.len() != src_item.extents.len() {
            return None;
        }
        for (se, oe) in src_item.extents.iter().zip(&out_item.extents) {
            let s = extent_span(src, &sr, src_item.base_offset, se)?;
            let o = extent_span(out, &or, out_item.base_offset, oe)?;
            if s.len() != o.len() {
                return None;
            }
            if !proven.insert((s.clone(), o.clone())) {
                continue;
            }
            budget = budget.checked_sub(s.len())?;
            if src[s] != out[o] {
                return None; // a pre-existing item's bytes changed — refuse
            }
        }
    }
    let (exif, xmp) = extract_exif_xmp(out);
    if (want_exif && exif.is_none()) || (want_xmp && xmp.is_none()) {
        return None; // the metadata we added isn't readable back — refuse
    }
    if want_icc && extract_icc(out).is_none() {
        return None; // the ICC property we added isn't readable back — refuse
    }
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fullbox(typ: &[u8; 4], version: u8, flags: [u8; 3], body: &[u8]) -> Vec<u8> {
        let mut p = vec![version, flags[0], flags[1], flags[2]];
        p.extend_from_slice(body);
        wrap_box(typ, &p)
    }

    fn infe(id: u16, typ: &[u8; 4]) -> Vec<u8> {
        let mut body = Vec::new();
        body.extend_from_slice(&id.to_be_bytes());
        body.extend_from_slice(&0u16.to_be_bytes()); // protection index
        body.extend_from_slice(typ);
        body.push(0); // empty item_name
        fullbox(b"infe", 2, [0, 0, 0], &body)
    }

    /// Build a minimal but well-formed HEIF: one `av01` image item (id 1) and
    /// one `Exif` item (id 2), data in `mdat`, linked by an `iref cdsc`.
    fn sample_heif(av01: &[u8], exif: &[u8]) -> Vec<u8> {
        // hdlr
        let mut hdlr_body = vec![0, 0, 0, 0];
        hdlr_body.extend_from_slice(b"pict");
        hdlr_body.extend_from_slice(&[0; 12]);
        hdlr_body.push(0);
        let hdlr = fullbox(b"hdlr", 0, [0, 0, 0], &hdlr_body);
        // pitm -> id 1
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        // iinf with two infe
        let mut iinf_body = Vec::new();
        iinf_body.extend_from_slice(&2u16.to_be_bytes()); // count
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        iinf_body.extend_from_slice(&infe(2, b"Exif"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        // iref cdsc: from 2 -> 1
        let mut cdsc = Vec::new();
        cdsc.extend_from_slice(&2u16.to_be_bytes());
        cdsc.extend_from_slice(&1u16.to_be_bytes()); // count
        cdsc.extend_from_slice(&1u16.to_be_bytes()); // to
        let cdsc_box = wrap_box(b"cdsc", &cdsc);
        let iref = fullbox(b"iref", 0, [0, 0, 0], &cdsc_box);

        // iloc v1, offset_size=4, length_size=4, base=0, index=0. Offsets are
        // patched once the prefix length is known.
        let build_iloc = |o1: u32, o2: u32| -> Vec<u8> {
            let mut body = Vec::new();
            body.push(0x44); // offset_size=4, length_size=4
            body.push(0x00); // base_offset_size=0, index_size=0
            body.extend_from_slice(&2u16.to_be_bytes()); // item count
            for (id, off, len) in [(1u16, o1, av01.len() as u32), (2u16, o2, exif.len() as u32)] {
                body.extend_from_slice(&id.to_be_bytes());
                body.extend_from_slice(&0u16.to_be_bytes()); // method 0 (v1)
                body.extend_from_slice(&0u16.to_be_bytes()); // data_ref
                body.extend_from_slice(&1u16.to_be_bytes()); // extent count
                body.extend_from_slice(&off.to_be_bytes());
                body.extend_from_slice(&len.to_be_bytes());
            }
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };

        let assemble = |iloc: &[u8]| -> Vec<u8> {
            let mut meta_payload = vec![0, 0, 0, 0]; // meta ver/flags
            meta_payload.extend_from_slice(&hdlr);
            meta_payload.extend_from_slice(&pitm);
            meta_payload.extend_from_slice(&iinf);
            meta_payload.extend_from_slice(&iref);
            meta_payload.extend_from_slice(iloc);
            let meta = wrap_box(b"meta", &meta_payload);
            let ftyp = wrap_box(b"ftyp", b"heic\0\0\0\0mif1heic");
            let mut mdat_data = Vec::new();
            mdat_data.extend_from_slice(av01);
            mdat_data.extend_from_slice(exif);
            let mdat = wrap_box(b"mdat", &mdat_data);
            let mut f = Vec::new();
            f.extend_from_slice(&ftyp);
            f.extend_from_slice(&meta);
            f.extend_from_slice(&mdat);
            f
        };

        // First pass with placeholder offsets to learn the prefix length, then
        // fix the real absolute offsets (iloc size is offset-value independent).
        let probe = assemble(&build_iloc(0, 0));
        let mdat_payload = probe.len() - (av01.len() + exif.len());
        let o1 = mdat_payload as u32;
        let o2 = (mdat_payload + av01.len()) as u32;
        assemble(&build_iloc(o1, o2))
    }

    fn contains(hay: &[u8], needle: &[u8]) -> bool {
        hay.windows(needle.len()).any(|w| w == needle)
    }

    /// A minimal HEIF with ONLY the primary `av01` image item (id 1), no EXIF/XMP
    /// and no `iref` — the shape a fresh encoder emits, and the input to `inject`.
    fn sample_heif_image_only(av01: &[u8]) -> Vec<u8> {
        let hdlr = fullbox(
            b"hdlr",
            0,
            [0, 0, 0],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let mut iinf_body = 1u16.to_be_bytes().to_vec(); // count
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        let build_iloc = |o1: u32| {
            let mut body = vec![0x44, 0x00]; // offset_size=4, length_size=4
            body.extend_from_slice(&1u16.to_be_bytes()); // item count
            body.extend_from_slice(&1u16.to_be_bytes()); // id
            body.extend_from_slice(&0u16.to_be_bytes()); // method 0 (v1)
            body.extend_from_slice(&0u16.to_be_bytes()); // data_ref
            body.extend_from_slice(&1u16.to_be_bytes()); // extent count
            body.extend_from_slice(&o1.to_be_bytes());
            body.extend_from_slice(&(av01.len() as u32).to_be_bytes());
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };
        let assemble = |iloc: &[u8]| {
            let mut mp = vec![0, 0, 0, 0];
            mp.extend_from_slice(&hdlr);
            mp.extend_from_slice(&pitm);
            mp.extend_from_slice(&iinf);
            mp.extend_from_slice(iloc);
            let meta = wrap_box(b"meta", &mp);
            let ftyp = wrap_box(b"ftyp", b"mif1\0\0\0\0mif1heic");
            let mdat = wrap_box(b"mdat", av01);
            [ftyp, meta, mdat].concat()
        };
        let probe = assemble(&build_iloc(0));
        let base = probe.len() - av01.len();
        assemble(&build_iloc(base as u32))
    }

    #[test]
    fn inject_adds_exif_and_xmp_items_to_image_only_heif() {
        let av01 = [0xC0u8, 0xC1, 0xC2, 0xC3, 0xC4, 0xC5];
        let file = sample_heif_image_only(&av01);
        assert_eq!(extract_exif_xmp(&file), (None, None), "starts clean");

        let tiff = b"II\x2a\x00\x08\x00\x00\x00".to_vec();
        let xmp = b"<x:xmpmeta>hi</x:xmpmeta>".to_vec();
        let out = inject(&file, Some(&tiff), Some(&xmp), None);

        let (gx, gxmp) = extract_exif_xmp(&out);
        assert_eq!(gx.as_deref(), Some(tiff.as_slice()), "EXIF carried");
        assert_eq!(gxmp.as_deref(), Some(xmp.as_slice()), "XMP carried");
        assert!(contains(&out, &av01), "image payload byte-identical");
        assert!(out.len() > file.len(), "file grew");
        // Still a single-mdat ISOBMFF with a cdsc link for the new items.
        let top = boxes_in(&out, 0, out.len()).unwrap();
        assert_eq!(top.iter().filter(|x| x.typ == *b"mdat").count(), 1);
        assert!(contains(&out, b"cdsc"), "iref cdsc created");
    }

    #[test]
    fn inject_noop_without_metadata() {
        let file = sample_heif_image_only(&[1, 2, 3, 4, 5, 6]);
        assert_eq!(inject(&file, None, None, None), file);
    }

    #[test]
    fn inject_icc_without_iprp_is_safe_noop() {
        // The image-only sample has no `iprp` to host a colr property, so an
        // ICC inject must return the input unchanged rather than corrupt it.
        let file = sample_heif_image_only(&[9, 8, 7, 6]);
        assert_eq!(inject(&file, None, None, Some(b"icc-bytes")), file);
    }

    #[test]
    fn inject_skips_a_kind_already_present() {
        // sample_heif already has an Exif item → re-injecting EXIF is a no-op.
        let av01 = [0x55u8; 6];
        let mut exif = b"Exif\0\0".to_vec();
        exif.extend_from_slice(b"II\x2a\x00\x08\x00\x00\x00");
        let file = sample_heif(&av01, &exif);
        let out = inject(&file, Some(b"II\x2a\x00\x08\x00\x00\x00"), None, None);
        assert_eq!(out, file, "existing EXIF item not duplicated");
    }

    #[test]
    fn extract_icc_reads_colr_prof() {
        let icc = b"icc-profile-bytes".to_vec();
        let mut colr_body = b"prof".to_vec();
        colr_body.extend_from_slice(&icc);
        let ipco = wrap_box(b"ipco", &wrap_box(b"colr", &colr_body));
        let iprp = wrap_box(b"iprp", &ipco);
        let mut mp = vec![0, 0, 0, 0];
        mp.extend_from_slice(&iprp);
        let file = [
            wrap_box(b"ftyp", b"mif1\0\0\0\0mif1avif"),
            wrap_box(b"meta", &mp),
        ]
        .concat();
        assert_eq!(extract_icc(&file).as_deref(), Some(icc.as_slice()));
    }

    #[test]
    fn extract_icc_ignores_nclx_and_absent() {
        // nclx carries code points, not a profile → None.
        let nclx = wrap_box(b"colr", b"nclx\0\x01\0\x0d\0\x06\x80");
        let ipco = wrap_box(b"ipco", &nclx);
        let iprp = wrap_box(b"iprp", &ipco);
        let mut mp = vec![0, 0, 0, 0];
        mp.extend_from_slice(&iprp);
        let file = [
            wrap_box(b"ftyp", b"mif1\0\0\0\0mif1avif"),
            wrap_box(b"meta", &mp),
        ]
        .concat();
        assert_eq!(extract_icc(&file), None);
        // No iprp at all → None (never panics).
        assert_eq!(extract_icc(&sample_heif_image_only(&[1, 2, 3, 4])), None);
    }

    #[test]
    fn extract_nclx_reads_code_points() {
        let mut nclx = b"nclx".to_vec();
        nclx.extend_from_slice(&12u16.to_be_bytes()); // primaries: Display P3
        nclx.extend_from_slice(&13u16.to_be_bytes()); // transfer: sRGB
        nclx.extend_from_slice(&1u16.to_be_bytes()); // matrix
        nclx.push(0x80); // full range
        let ipco = wrap_box(b"ipco", &wrap_box(b"colr", &nclx));
        let iprp = wrap_box(b"iprp", &ipco);
        let mut mp = vec![0, 0, 0, 0];
        mp.extend_from_slice(&iprp);
        let file = [
            wrap_box(b"ftyp", b"mif1\0\0\0\0mif1avif"),
            wrap_box(b"meta", &mp),
        ]
        .concat();
        assert_eq!(extract_nclx(&file), Some((12, 13)));
        // A `prof` colr carries no nclx code points.
        let prof = wrap_box(
            b"iprp",
            &wrap_box(b"ipco", &wrap_box(b"colr", b"profICCDATA")),
        );
        let mut mp2 = vec![0, 0, 0, 0];
        mp2.extend_from_slice(&prof);
        let f2 = [
            wrap_box(b"ftyp", b"mif1\0\0\0\0mif1avif"),
            wrap_box(b"meta", &mp2),
        ]
        .concat();
        assert_eq!(extract_nclx(&f2), None);
    }

    #[test]
    fn has_gainmap_detects_tmap_and_auxc() {
        // ISO 21496-1: a `tmap` derived item.
        let mut iinf_body = 2u16.to_be_bytes().to_vec();
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        iinf_body.extend_from_slice(&infe(2, b"tmap"));
        let mut mp = vec![0, 0, 0, 0];
        mp.extend_from_slice(&fullbox(b"iinf", 0, [0, 0, 0], &iinf_body));
        let tmap_file = [
            wrap_box(b"ftyp", b"mif1\0\0\0\0mif1avif"),
            wrap_box(b"meta", &mp),
        ]
        .concat();
        assert!(has_gainmap(&tmap_file), "tmap item → gain map");

        // Apple aux: an `auxC` URN naming a gain map.
        let mut auxc = vec![0, 0, 0, 0]; // version + flags
        auxc.extend_from_slice(b"urn:com:apple:photo:2020:aux:hdrgainmap\0");
        let iprp = wrap_box(b"iprp", &wrap_box(b"ipco", &wrap_box(b"auxC", &auxc)));
        let mut mp2 = vec![0, 0, 0, 0];
        mp2.extend_from_slice(&iprp);
        let aux_file = [
            wrap_box(b"ftyp", b"mif1\0\0\0\0mif1heic"),
            wrap_box(b"meta", &mp2),
        ]
        .concat();
        assert!(has_gainmap(&aux_file), "auxC hdrgainmap URN → gain map");

        // A plain image-only HEIF has no gain map.
        assert!(!has_gainmap(&sample_heif_image_only(&[1, 2, 3, 4])));
    }

    /// A minimal HEIF with three method-0 items: primary `av01`, a `tmap` gain
    /// map, and an `Exif` item — to prove a privacy strip keeps the gain map.
    fn sample_heif_with_tmap(av01: &[u8], tmap: &[u8], exif: &[u8]) -> Vec<u8> {
        let hdlr = fullbox(
            b"hdlr",
            0,
            [0, 0, 0],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let mut iinf_body = 3u16.to_be_bytes().to_vec();
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        iinf_body.extend_from_slice(&infe(2, b"tmap"));
        iinf_body.extend_from_slice(&infe(3, b"Exif"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        let build_iloc = |o1: u32, o2: u32, o3: u32| {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&3u16.to_be_bytes());
            for (id, off, len) in [
                (1u16, o1, av01.len() as u32),
                (2, o2, tmap.len() as u32),
                (3, o3, exif.len() as u32),
            ] {
                body.extend_from_slice(&id.to_be_bytes());
                body.extend_from_slice(&0u16.to_be_bytes()); // method 0 (v1)
                body.extend_from_slice(&0u16.to_be_bytes());
                body.extend_from_slice(&1u16.to_be_bytes());
                body.extend_from_slice(&off.to_be_bytes());
                body.extend_from_slice(&len.to_be_bytes());
            }
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };
        let assemble = |iloc: &[u8]| {
            let mut mp = vec![0, 0, 0, 0];
            mp.extend_from_slice(&hdlr);
            mp.extend_from_slice(&pitm);
            mp.extend_from_slice(&iinf);
            mp.extend_from_slice(iloc);
            let meta = wrap_box(b"meta", &mp);
            let ftyp = wrap_box(b"ftyp", b"mif1\0\0\0\0mif1avif");
            let mut md = av01.to_vec();
            md.extend_from_slice(tmap);
            md.extend_from_slice(exif);
            [ftyp, meta, wrap_box(b"mdat", &md)].concat()
        };
        let base = assemble(&build_iloc(0, 0, 0)).len() - (av01.len() + tmap.len() + exif.len());
        assemble(&build_iloc(
            base as u32,
            (base + av01.len()) as u32,
            (base + av01.len() + tmap.len()) as u32,
        ))
    }

    #[test]
    fn strip_preserves_the_gain_map() {
        let av01 = [0xA0u8, 0xA1, 0xA2, 0xA3];
        let tmap = b"GAINMAP-PIXELS".to_vec();
        let mut exif = b"Exif\0\0".to_vec();
        exif.extend_from_slice(b"GPS-secret");
        let file = sample_heif_with_tmap(&av01, &tmap, &exif);
        assert!(has_gainmap(&file));

        let out = strip(&file, StripPolicy::default()).unwrap();
        assert!(!contains(&out, b"GPS-secret"), "EXIF stripped");
        assert!(contains(&out, b"GAINMAP-PIXELS"), "gain-map payload kept");
        assert!(has_gainmap(&out), "gain-map item survives the strip");
    }

    #[test]
    fn strips_a_samsung_photo_with_its_own_boxes_after_the_image() {
        // AUD-45: refused for the boxes a Galaxy writes after the image.
        let image = sample_heif(b"AV01", b"II*\0GPSLOCATION");
        let boxes = [
            wrap_box(b"mpvd", b"VIDEO WITH ITS PLACE"),
            wrap_box(b"sefd", b"Image_UTC_Data"),
        ]
        .concat();
        let samsung = [&image[..], &boxes].concat();
        let clean = strip(&image, StripPolicy::default()).unwrap();
        assert_eq!(strip(&samsung, StripPolicy::default()).unwrap(), clean);
        assert!(items_only(&samsung));
        // Image data after them, or a box of another kind, is still refused.
        for after in [wrap_box(b"mdat", b"x"), wrap_box(b"uuid", &[0; 16])] {
            let odd = [&samsung[..], &after].concat();
            assert!(strip(&odd, StripPolicy::default()).is_err());
            assert!(!items_only(&odd));
        }
    }

    #[test]
    fn strips_exif_keeps_image_payload() {
        let av01 = [0xA0u8, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7];
        let mut exif = b"Exif\0\0".to_vec();
        exif.extend_from_slice(b"GPS-secret-location-data");
        let file = sample_heif(&av01, &exif);
        assert!(contains(&file, b"GPS-secret-location-data"));

        let out = strip(&file, StripPolicy::default()).unwrap();
        assert!(
            !contains(&out, b"GPS-secret-location-data"),
            "EXIF payload gone"
        );
        assert!(!contains(&out, b"Exif"), "Exif item declaration gone");
        assert!(contains(&out, &av01), "image payload byte-identical");
        assert!(out.len() < file.len(), "file shrank");

        // Only the image item (id 1, av01) remains.
        let top = boxes_in(&out, 0, out.len()).unwrap();
        let meta = *top.iter().find(|x| x.typ == *b"meta").unwrap();
        let mc = boxes_in(&out, meta.body + 4, meta.end).unwrap();
        let iinf = *mc.iter().find(|x| x.typ == *b"iinf").unwrap();
        let (_v, items) = parse_iinf(&out, iinf).unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].0.typ, *b"av01");
    }

    #[test]
    fn strips_xmp_item() {
        let av01 = [0x10u8, 0x11, 0x12, 0x13];
        // An XMP item is a `mime` infe with content_type application/rdf+xml.
        let mut iinf_body = Vec::new();
        iinf_body.extend_from_slice(&2u16.to_be_bytes());
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        let mut mime_body = Vec::new();
        mime_body.extend_from_slice(&2u16.to_be_bytes()); // id
        mime_body.extend_from_slice(&0u16.to_be_bytes());
        mime_body.extend_from_slice(b"mime");
        mime_body.push(0); // item_name
        mime_body.extend_from_slice(b"application/rdf+xml\0");
        iinf_body.extend_from_slice(&fullbox(b"infe", 2, [0, 0, 0], &mime_body));

        // Reuse the EXIF sample plumbing by swapping the iinf via a fresh build.
        // Simpler: build directly here.
        let xmp = b"<x:xmpmeta>secret-xmp</x:xmpmeta>".to_vec();
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        let hdlr = fullbox(
            b"hdlr",
            0,
            [0, 0, 0],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let build_iloc = |o1: u32, o2: u32| {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&2u16.to_be_bytes());
            for (id, off, len) in [(1u16, o1, av01.len() as u32), (2u16, o2, xmp.len() as u32)] {
                body.extend_from_slice(&id.to_be_bytes());
                body.extend_from_slice(&0u16.to_be_bytes());
                body.extend_from_slice(&0u16.to_be_bytes());
                body.extend_from_slice(&1u16.to_be_bytes());
                body.extend_from_slice(&off.to_be_bytes());
                body.extend_from_slice(&len.to_be_bytes());
            }
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };
        let assemble = |iloc: &[u8]| {
            let mut mp = vec![0, 0, 0, 0];
            mp.extend_from_slice(&hdlr);
            mp.extend_from_slice(&pitm);
            mp.extend_from_slice(&iinf);
            mp.extend_from_slice(iloc);
            let meta = wrap_box(b"meta", &mp);
            let ftyp = wrap_box(b"ftyp", b"mif1\0\0\0\0mif1heic");
            let mut md = av01.to_vec();
            md.extend_from_slice(&xmp);
            let mdat = wrap_box(b"mdat", &md);
            [ftyp, meta, mdat].concat()
        };
        let probe = assemble(&build_iloc(0, 0));
        let base = probe.len() - (av01.len() + xmp.len());
        let file = assemble(&build_iloc(base as u32, (base + av01.len()) as u32));

        let out = strip(&file, StripPolicy::default()).unwrap();
        assert!(!contains(&out, b"secret-xmp"), "XMP gone");
        assert!(contains(&out, &av01), "image intact");
    }

    #[test]
    fn no_metadata_is_returned_unchanged() {
        // A file whose only item is the image → nothing to strip.
        let av01 = [1u8, 2, 3, 4, 5];
        let hdlr = fullbox(
            b"hdlr",
            0,
            [0, 0, 0],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let mut iinf_body = Vec::new();
        iinf_body.extend_from_slice(&1u16.to_be_bytes());
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        let build = |o: u32| {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&o.to_be_bytes());
            body.extend_from_slice(&(av01.len() as u32).to_be_bytes());
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };
        let assemble = |iloc: &[u8]| {
            let mut mp = vec![0, 0, 0, 0];
            mp.extend_from_slice(&hdlr);
            mp.extend_from_slice(&pitm);
            mp.extend_from_slice(&iinf);
            mp.extend_from_slice(iloc);
            let meta = wrap_box(b"meta", &mp);
            let ftyp = wrap_box(b"ftyp", b"avif\0\0\0\0avifmif1");
            let mdat = wrap_box(b"mdat", &av01);
            [ftyp, meta, mdat].concat()
        };
        let probe = assemble(&build(0));
        let base = probe.len() - av01.len();
        let file = assemble(&build(base as u32));
        let out = strip(&file, StripPolicy::default()).unwrap();
        assert_eq!(out, file, "clean file returned unchanged");
    }

    #[test]
    fn malformed_bails() {
        let junk = vec![0u8; 40];
        assert!(strip(&junk, StripPolicy::default()).is_err());
    }

    // ── tier 2 (in-place) — structures tier 1 refuses ────────────────────────

    /// Two `mdat` boxes (image in one, EXIF in the other) — tier 1 bails on the
    /// `mdat`-count guard, tier 2 zero-strips in place at the original size.
    #[test]
    fn in_place_strips_across_multiple_mdat() {
        let av01 = [0xA0u8, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7];
        let exif = b"Exif\0\0tiff-GPS-secret-2".to_vec();

        let hdlr = fullbox(
            b"hdlr",
            0,
            [0, 0, 0],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let mut iinf_body = Vec::new();
        iinf_body.extend_from_slice(&2u16.to_be_bytes());
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        iinf_body.extend_from_slice(&infe(2, b"Exif"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        let mut cdsc = Vec::new();
        cdsc.extend_from_slice(&2u16.to_be_bytes());
        cdsc.extend_from_slice(&1u16.to_be_bytes());
        cdsc.extend_from_slice(&1u16.to_be_bytes());
        let iref = fullbox(b"iref", 0, [0, 0, 0], &wrap_box(b"cdsc", &cdsc));

        let build_iloc = |o1: u32, o2: u32| -> Vec<u8> {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&2u16.to_be_bytes());
            for (id, off, len) in [(1u16, o1, av01.len() as u32), (2u16, o2, exif.len() as u32)] {
                body.extend_from_slice(&id.to_be_bytes());
                body.extend_from_slice(&0u16.to_be_bytes()); // method 0
                body.extend_from_slice(&0u16.to_be_bytes()); // data_ref
                body.extend_from_slice(&1u16.to_be_bytes()); // extent count
                body.extend_from_slice(&off.to_be_bytes());
                body.extend_from_slice(&len.to_be_bytes());
            }
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };

        let ftyp = wrap_box(b"ftyp", b"heic\0\0\0\0mif1heic");
        let build_meta = |iloc: &[u8]| -> Vec<u8> {
            let mut mp = vec![0, 0, 0, 0];
            mp.extend_from_slice(&hdlr);
            mp.extend_from_slice(&pitm);
            mp.extend_from_slice(&iinf);
            mp.extend_from_slice(&iref);
            mp.extend_from_slice(iloc);
            wrap_box(b"meta", &mp)
        };
        let assemble = |iloc: &[u8]| -> Vec<u8> {
            [
                ftyp.clone(),
                build_meta(iloc),
                wrap_box(b"mdat", &av01),
                wrap_box(b"mdat", &exif),
            ]
            .concat()
        };

        let meta_len = build_meta(&build_iloc(0, 0)).len();
        let o1 = (ftyp.len() + meta_len + 8) as u32; // av01 in mdat #1
        let o2 = o1 + av01.len() as u32 + 8; // exif in mdat #2
        let file = assemble(&build_iloc(o1, o2));
        assert!(contains(&file, b"GPS-secret-2"));

        let out = strip(&file, StripPolicy::default()).unwrap();
        assert!(!contains(&out, b"GPS-secret-2"), "EXIF payload zeroed");
        assert!(!contains(&out, b"Exif"), "EXIF item delisted");
        assert!(contains(&out, &av01), "image payload intact");
        assert_eq!(out.len(), file.len(), "in-place keeps the file size");

        let top = boxes_in(&out, 0, out.len()).unwrap();
        assert_eq!(top.iter().filter(|x| x.typ == *b"mdat").count(), 2);
        let meta = *top.iter().find(|x| x.typ == *b"meta").unwrap();
        let mc = boxes_in(&out, meta.body + 4, meta.end).unwrap();
        let iinf = *mc.iter().find(|x| x.typ == *b"iinf").unwrap();
        let (_v, items) = parse_iinf(&out, iinf).unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].0.typ, *b"av01");
    }

    /// A `grid` primary backed by `idat` (construction_method 1) plus an `av01`
    /// tile and an `Exif` item — the typical Samsung HEIC shape. Tier 1 bails on
    /// the method-0-only guard; tier 2 zero-strips EXIF, leaves the grid (idat)
    /// and the tile byte-identical.
    #[test]
    fn in_place_strips_with_idat_grid_item() {
        let tile = [0x10u8, 0x11, 0x12, 0x13, 0x14, 0x15];
        let exif = b"Exif\0\0tiff-GPS-here-data".to_vec();
        let grid = b"GRID-DESC-bytes".to_vec();

        let hdlr = fullbox(
            b"hdlr",
            0,
            [0, 0, 0],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let mut iinf_body = Vec::new();
        iinf_body.extend_from_slice(&3u16.to_be_bytes());
        iinf_body.extend_from_slice(&infe(1, b"grid"));
        iinf_body.extend_from_slice(&infe(2, b"Exif"));
        iinf_body.extend_from_slice(&infe(3, b"av01"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);

        let mut dimg = Vec::new(); // grid (1) → tile (3)
        dimg.extend_from_slice(&1u16.to_be_bytes());
        dimg.extend_from_slice(&1u16.to_be_bytes());
        dimg.extend_from_slice(&3u16.to_be_bytes());
        let mut cdsc = Vec::new(); // exif (2) describes grid (1)
        cdsc.extend_from_slice(&2u16.to_be_bytes());
        cdsc.extend_from_slice(&1u16.to_be_bytes());
        cdsc.extend_from_slice(&1u16.to_be_bytes());
        let iref = fullbox(
            b"iref",
            0,
            [0, 0, 0],
            &[wrap_box(b"dimg", &dimg), wrap_box(b"cdsc", &cdsc)].concat(),
        );
        let idat = wrap_box(b"idat", &grid);

        let build_iloc = |o_tile: u32, o_exif: u32| -> Vec<u8> {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&3u16.to_be_bytes());
            // item 1: grid, method 1 (offset into idat)
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes()); // method 1
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&0u32.to_be_bytes());
            body.extend_from_slice(&(grid.len() as u32).to_be_bytes());
            // item 3: av01 tile, method 0
            body.extend_from_slice(&3u16.to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&o_tile.to_be_bytes());
            body.extend_from_slice(&(tile.len() as u32).to_be_bytes());
            // item 2: exif, method 0
            body.extend_from_slice(&2u16.to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&o_exif.to_be_bytes());
            body.extend_from_slice(&(exif.len() as u32).to_be_bytes());
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };

        let ftyp = wrap_box(b"ftyp", b"heic\0\0\0\0mif1heic");
        let build_meta = |iloc: &[u8]| -> Vec<u8> {
            let mut mp = vec![0, 0, 0, 0];
            mp.extend_from_slice(&hdlr);
            mp.extend_from_slice(&pitm);
            mp.extend_from_slice(&iinf);
            mp.extend_from_slice(&iref);
            mp.extend_from_slice(&idat);
            mp.extend_from_slice(iloc);
            wrap_box(b"meta", &mp)
        };
        let assemble = |iloc: &[u8]| -> Vec<u8> {
            let mut md = tile.to_vec();
            md.extend_from_slice(&exif);
            [ftyp.clone(), build_meta(iloc), wrap_box(b"mdat", &md)].concat()
        };

        let meta_len = build_meta(&build_iloc(0, 0)).len();
        let o_tile = (ftyp.len() + meta_len + 8) as u32;
        let o_exif = o_tile + tile.len() as u32;
        let file = assemble(&build_iloc(o_tile, o_exif));
        assert!(contains(&file, b"GPS-here"));

        let out = strip(&file, StripPolicy::default()).unwrap();
        assert!(!contains(&out, b"GPS-here"), "EXIF payload zeroed");
        assert!(contains(&out, b"GRID-DESC"), "idat grid descriptor intact");
        assert!(contains(&out, &tile), "tile payload intact");
        assert_eq!(out.len(), file.len(), "in-place keeps the file size");

        let top = boxes_in(&out, 0, out.len()).unwrap();
        let meta = *top.iter().find(|x| x.typ == *b"meta").unwrap();
        let mc = boxes_in(&out, meta.body + 4, meta.end).unwrap();
        let iinf = *mc.iter().find(|x| x.typ == *b"iinf").unwrap();
        let (_v, items) = parse_iinf(&out, iinf).unwrap();
        assert_eq!(items.len(), 2);
        assert!(items.iter().any(|(it, _)| it.typ == *b"grid"));
        assert!(items.iter().any(|(it, _)| it.typ == *b"av01"));
        assert!(!items.iter().any(|(it, _)| it.typ == *b"Exif"));
    }

    #[test]
    fn reads_irot_imir_orientation() {
        // Synthetic meta: pitm(item 1) + iprp{ ipco[irot=1, imir=1], ipma[item1→1,2] }.
        let mut ipco_payload = wrap_box(b"irot", &[0x01]); // angle 1 (90° CCW)
        ipco_payload.extend_from_slice(&wrap_box(b"imir", &[0x01])); // mirror mode 1
        let ipco = wrap_box(b"ipco", &ipco_payload);
        // ipma v0: v+flags, entry_count=1, item_id=1, assoc_count=2, idx 1 + idx 2.
        let ipma = wrap_box(b"ipma", &[0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 2, 0x01, 0x02]);
        let mut iprp_payload = ipco;
        iprp_payload.extend_from_slice(&ipma);
        let pitm = wrap_box(b"pitm", &[0, 0, 0, 0, 0, 1]); // v0, item_id 1
        let mut meta_payload = vec![0, 0, 0, 0]; // meta FullBox version+flags
        meta_payload.extend_from_slice(&pitm);
        meta_payload.extend_from_slice(&wrap_box(b"iprp", &iprp_payload));
        let meta = wrap_box(b"meta", &meta_payload);

        assert_eq!(read_orientation(&meta), Some((1, Some(1))));

        // A primary with no transform property → None.
        let bare_ipma = wrap_box(b"ipma", &[0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0]);
        let bare_iprp = wrap_box(b"iprp", &[wrap_box(b"ipco", &[]), bare_ipma].concat());
        let mut bare = vec![0, 0, 0, 0];
        bare.extend_from_slice(&wrap_box(b"pitm", &[0, 0, 0, 0, 0, 1]));
        bare.extend_from_slice(&bare_iprp);
        assert_eq!(read_orientation(&wrap_box(b"meta", &bare)), None);
    }

    #[test]
    fn read_grid_parses_descriptor_and_dimg() {
        // grid item 1 (descriptor in idat, 32-bit fields), tiles 2 and 3.
        let mut desc = vec![0u8, 1, 1, 0]; // version 0, flags 1 (u32), 2 rows, 1 col
        desc.extend_from_slice(&100u32.to_be_bytes()); // output width
        desc.extend_from_slice(&200u32.to_be_bytes()); // output height
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let mut iinf_body = 3u16.to_be_bytes().to_vec();
        iinf_body.extend_from_slice(&infe(1, b"grid"));
        iinf_body.extend_from_slice(&infe(2, b"av01"));
        iinf_body.extend_from_slice(&infe(3, b"av01"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        let mut dimg = Vec::new(); // grid (1) → tiles (2, 3)
        dimg.extend_from_slice(&1u16.to_be_bytes());
        dimg.extend_from_slice(&2u16.to_be_bytes());
        dimg.extend_from_slice(&2u16.to_be_bytes());
        dimg.extend_from_slice(&3u16.to_be_bytes());
        let iref = fullbox(b"iref", 0, [0, 0, 0], &wrap_box(b"dimg", &dimg));
        let idat = wrap_box(b"idat", &desc);
        let mut iloc_body = vec![0x44, 0x00];
        iloc_body.extend_from_slice(&1u16.to_be_bytes()); // one entry (the grid)
        iloc_body.extend_from_slice(&1u16.to_be_bytes()); // item 1
        iloc_body.extend_from_slice(&1u16.to_be_bytes()); // method 1 (idat)
        iloc_body.extend_from_slice(&0u16.to_be_bytes()); // data_ref
        iloc_body.extend_from_slice(&1u16.to_be_bytes()); // one extent
        iloc_body.extend_from_slice(&0u32.to_be_bytes());
        iloc_body.extend_from_slice(&(desc.len() as u32).to_be_bytes());
        let iloc = fullbox(b"iloc", 1, [0, 0, 0], &iloc_body);

        let mut mp = vec![0, 0, 0, 0];
        for bx in [&pitm, &iinf, &iref, &idat, &iloc] {
            mp.extend_from_slice(bx);
        }
        let file = wrap_box(b"meta", &mp);

        let g = read_grid(&file, 1).expect("grid parses");
        assert_eq!((g.rows, g.cols), (2, 1));
        assert_eq!((g.width, g.height), (100, 200));
        assert_eq!(g.tiles, vec![2, 3]);
        assert!(read_grid(&file, 2).is_none(), "an av01 item is not a grid");
        assert_eq!(primary_item_id(&file), Some(1));
        assert_eq!(item_type(&file, 3), Some(*b"av01"));
    }

    /// End-to-end ImageGrid decode (lives here to reuse the container fixture
    /// helpers): a real AVIF whose primary is a 1×2 grid of ravif-encoded tiles
    /// (left red, right blue), with the canvas cropping the right tile — decoded
    /// through `engine::codec::decode`, tiles assembled and cropped correctly.
    #[test]
    fn grid_avif_decodes_assembled_and_cropped() {
        use crate::engine::codec::{decode as full_decode, encode, Decoded, Target};

        // Two real self-contained tile streams (av1C config + frame OBUs).
        let tile_stream = |rgba: [u8; 4]| -> Vec<u8> {
            let px: Vec<u8> = std::iter::repeat_n(rgba, 16 * 16).flatten().collect();
            let avif = encode(
                &Decoded {
                    width: 16,
                    height: 16,
                    rgba: px,
                },
                Target::Avif {
                    quality: 90,
                    depth: None,
                },
            )
            .unwrap();
            let mut s = extract_av1c_config_obus(&avif).expect("tile av1C");
            s.extend_from_slice(&extract_primary_av1(&avif).expect("tile obus"));
            s
        };
        let red = tile_stream([220, 30, 30, 255]);
        let blue = tile_stream([30, 30, 220, 255]);

        // Grid descriptor: 1 row × 2 cols, output 24×16 (crops the right tile).
        let mut desc = vec![0u8, 0, 0, 1];
        desc.extend_from_slice(&24u16.to_be_bytes());
        desc.extend_from_slice(&16u16.to_be_bytes());

        let hdlr = fullbox(
            b"hdlr",
            0,
            [0, 0, 0],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0, 0, 0], &1u16.to_be_bytes());
        let mut iinf_body = 3u16.to_be_bytes().to_vec();
        iinf_body.extend_from_slice(&infe(1, b"grid"));
        iinf_body.extend_from_slice(&infe(2, b"av01"));
        iinf_body.extend_from_slice(&infe(3, b"av01"));
        let iinf = fullbox(b"iinf", 0, [0, 0, 0], &iinf_body);
        let mut dimg = Vec::new();
        dimg.extend_from_slice(&1u16.to_be_bytes());
        dimg.extend_from_slice(&2u16.to_be_bytes());
        dimg.extend_from_slice(&2u16.to_be_bytes());
        dimg.extend_from_slice(&3u16.to_be_bytes());
        let iref = fullbox(b"iref", 0, [0, 0, 0], &wrap_box(b"dimg", &dimg));
        let idat = wrap_box(b"idat", &desc);

        let build_iloc = |o_red: u32, o_blue: u32| -> Vec<u8> {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&3u16.to_be_bytes());
            // item 1: grid descriptor, method 1 (idat)
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&0u16.to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&0u32.to_be_bytes());
            body.extend_from_slice(&(desc.len() as u32).to_be_bytes());
            // items 2 + 3: tiles, method 0 (absolute file offsets)
            for (id, off, len) in [(2u16, o_red, red.len()), (3u16, o_blue, blue.len())] {
                body.extend_from_slice(&id.to_be_bytes());
                body.extend_from_slice(&0u16.to_be_bytes());
                body.extend_from_slice(&0u16.to_be_bytes());
                body.extend_from_slice(&1u16.to_be_bytes());
                body.extend_from_slice(&off.to_be_bytes());
                body.extend_from_slice(&(len as u32).to_be_bytes());
            }
            fullbox(b"iloc", 1, [0, 0, 0], &body)
        };

        let ftyp = wrap_box(b"ftyp", b"avif\0\0\0\0avifmif1");
        let build_meta = |iloc: &[u8]| -> Vec<u8> {
            let mut mp = vec![0, 0, 0, 0];
            for bx in [&hdlr, &pitm, &iinf, &iref, &idat] {
                mp.extend_from_slice(bx);
            }
            mp.extend_from_slice(iloc);
            wrap_box(b"meta", &mp)
        };
        let meta_len = build_meta(&build_iloc(0, 0)).len();
        let o_red = (ftyp.len() + meta_len + 8) as u32;
        let o_blue = o_red + red.len() as u32;
        let file = [
            ftyp.clone(),
            build_meta(&build_iloc(o_red, o_blue)),
            wrap_box(b"mdat", &[red.clone(), blue.clone()].concat()),
        ]
        .concat();

        assert_eq!(
            crate::engine::format::detect(&file),
            crate::engine::format::ImageFormat::Avif
        );
        let d = full_decode(&file, None).expect("grid AVIF decodes");
        assert_eq!((d.width, d.height), (24, 16), "grid canvas size (cropped)");
        let px = |x: usize, y: usize| -> [u8; 3] {
            let o = (y * 24 + x) * 4;
            [d.rgba[o], d.rgba[o + 1], d.rgba[o + 2]]
        };
        let left = px(4, 8);
        let right = px(20, 8);
        assert!(
            left[0] > 150 && left[2] < 100,
            "left tile is red, got {left:?}"
        );
        assert!(
            right[2] > 150 && right[0] < 100,
            "right (cropped) tile is blue, got {right:?}"
        );
    }

    // ── H1/H2 (docs/perf-audit-handoff.md): bounded iloc and item reads ─────

    /// An `iloc` of `version` with field sizes `sizes` (offset/length,
    /// base/index nibbles) and `records`, each (id, extent_count, extent bytes),
    /// parsed on its own.
    fn iloc_of(version: u8, sizes: [u8; 2], records: &[(u32, u16, &[u8])]) -> Option<Iloc> {
        let mut body = sizes.to_vec();
        if version < 2 {
            body.extend_from_slice(&(records.len() as u16).to_be_bytes());
        } else {
            body.extend_from_slice(&(records.len() as u32).to_be_bytes());
        }
        for (id, count, ext) in records {
            if version < 2 {
                body.extend_from_slice(&(*id as u16).to_be_bytes());
            } else {
                body.extend_from_slice(&id.to_be_bytes());
            }
            if version > 0 {
                body.extend_from_slice(&0u16.to_be_bytes()); // method 0
            }
            body.extend_from_slice(&0u16.to_be_bytes()); // data_ref
            body.extend_from_slice(&count.to_be_bytes());
            body.extend_from_slice(ext);
        }
        let f = fullbox(b"iloc", version, [0, 0, 0], &body);
        parse_iloc(&f, boxes_in(&f, 0, f.len())?[0])
    }

    fn extent_total(loc: &Iloc) -> usize {
        loc.items.iter().map(|i| i.extents.len()).sum()
    }

    #[test]
    fn iloc_zero_width_extents_are_bounded_in_every_version() {
        for version in 0..=2u8 {
            // A real implicit-field item: one empty extent, kept.
            let one = iloc_of(version, [0, 0], &[(1, 1, &[]), (2, 1, &[])]).unwrap();
            assert_eq!(extent_total(&one), 2, "v{version}");
            // One record claiming 65535 empty extents: refused, nothing grown.
            assert!(iloc_of(version, [0, 0], &[(1, u16::MAX, &[])]).is_none());
        }
    }

    #[test]
    fn iloc_extent_budget_is_shared_across_records() {
        // v1 with zero sizes: 8 payload bytes + 8 per record, so 10 records
        // leave a budget of (8 + 80) / 4 = 22 extents for the whole box.
        let box_of = |counts: &[u16]| {
            let records: Vec<(u32, u16, &[u8])> = counts
                .iter()
                .enumerate()
                .map(|(i, &c)| (i as u32 + 1, c, &[][..]))
                .collect();
            iloc_of(1, [0, 0], &records)
        };
        assert_eq!(extent_total(&box_of(&[2; 10]).unwrap()), 20);
        // Each record is far under the budget; together they pass it.
        assert!(box_of(&[3; 10]).is_none());
        // At the limit exactly, and one past it.
        let mut at = [2u16; 10];
        at[9] = 4;
        assert_eq!(extent_total(&box_of(&at).unwrap()), 22);
        at[9] = 5;
        assert!(box_of(&at).is_none());
        // A real multi-extent item with 4-byte fields still parses.
        let ext: Vec<u8> = [8u32, 4, 16, 4]
            .iter()
            .flat_map(|v| v.to_be_bytes())
            .collect();
        let loc = iloc_of(2, [0x44, 0], &[(7, 2, &ext)]).unwrap();
        assert_eq!(loc.items[0].extents.len(), 2);
        assert_eq!(loc.items[0].extents[1].offset, 16);
    }

    #[test]
    fn iloc_truncated_extent_field_bails() {
        // offset_size=4, length_size=4, one extent, only 6 of its 8 bytes.
        assert!(iloc_of(1, [0x44, 0], &[(1, 1, &[0, 0, 0, 8, 0, 0])]).is_none());
    }

    fn ext(offset: u64, length: u64) -> Extent {
        Extent { offset, length }
    }

    #[test]
    fn gather_keeps_extent_order_and_allows_overlap_within_the_region() {
        let file: Vec<u8> = (0..32u8).collect();
        let mut budget = file.len();
        let adjacent = [ext(4, 2), ext(6, 2), ext(0, 1)];
        let d = gather(&file, 0..file.len(), 0, &adjacent, &mut budget).unwrap();
        assert_eq!(d, [4, 5, 6, 7, 0]);
        assert_eq!(budget, file.len() - 5, "spent what it read");
        // Repeated and overlapping extents are not banned while the sum fits.
        let mut budget = file.len();
        let overlap = [ext(0, 16), ext(8, 16)];
        let d = gather(&file, 0..file.len(), 0, &overlap, &mut budget).unwrap();
        assert_eq!(d.len(), 32);
        assert_eq!(&d[16..], &file[8..24]);
    }

    #[test]
    fn gather_refuses_a_sum_past_the_region_before_allocating() {
        let file = vec![7u8; 64];
        let region = 16..48; // an `idat` payload of 32 bytes
        let at_limit = [ext(0, 16), ext(0, 16)];
        let mut budget = file.len();
        assert_eq!(
            gather(&file, region.clone(), 0, &at_limit, &mut budget)
                .unwrap()
                .len(),
            32
        );
        let over = [ext(0, 16), ext(0, 17)];
        let mut budget = file.len();
        assert!(gather(&file, region.clone(), 0, &over, &mut budget).is_none());
        assert_eq!(budget, file.len(), "nothing spent on a refusal");
        // Thousands of whole-region repeats: refused, no partial result.
        let repeats: Vec<Extent> = (0..10_000).map(|_| ext(0, 32)).collect();
        assert!(gather(&file, region.clone(), 0, &repeats, &mut file.len()).is_none());
        // Inside the file, but past the end of `idat`.
        assert!(gather(&file, region.clone(), 0, &[ext(30, 4)], &mut file.len()).is_none());
        // base + offset overflows.
        assert!(gather(&file, 0..64, u64::MAX, &[ext(1, 1)], &mut file.len()).is_none());
        assert!(gather(&file, region, 0, &[ext(u64::MAX, 1)], &mut file.len()).is_none());
    }

    #[test]
    fn gather_budget_is_shared_by_one_operations_reads() {
        let file = vec![1u8; 10];
        let mut budget = file.len();
        assert!(gather(&file, 0..10, 0, &[ext(0, 6)], &mut budget).is_some());
        assert!(gather(&file, 0..10, 0, &[ext(0, 6)], &mut budget).is_none());
        assert!(gather(&file, 0..10, 0, &[ext(0, 4)], &mut budget).is_some());
        assert_eq!(budget, 0);
    }

    #[test]
    fn read_item_by_id_refuses_repeated_extents_in_both_methods() {
        // meta { iloc v1: item 1 method 0, item 2 method 1; idat }.
        // Item 1 (method 0) repeats one extent over the whole file; item 2
        // (method 1) repeats one over the whole `idat` payload.
        let file_with = |count: u16| -> Vec<u8> {
            let idat = wrap_box(b"idat", &[9u8; 8]);
            let build = |whole: u32| {
                let mut body = vec![0x44, 0x00];
                body.extend_from_slice(&2u16.to_be_bytes());
                for (id, method, len) in [(1u16, 0u16, whole), (2, 1, 8)] {
                    body.extend_from_slice(&id.to_be_bytes());
                    body.extend_from_slice(&method.to_be_bytes());
                    body.extend_from_slice(&0u16.to_be_bytes());
                    body.extend_from_slice(&count.to_be_bytes());
                    for _ in 0..count {
                        body.extend_from_slice(&0u32.to_be_bytes());
                        body.extend_from_slice(&len.to_be_bytes());
                    }
                }
                let iloc = fullbox(b"iloc", 1, [0, 0, 0], &body);
                let mut mp = vec![0, 0, 0, 0];
                mp.extend_from_slice(&iloc);
                mp.extend_from_slice(&idat);
                wrap_box(b"meta", &mp)
            };
            build(build(0).len() as u32)
        };
        let one = file_with(1);
        assert_eq!(read_item_by_id(&one, 1).unwrap(), one);
        assert_eq!(read_item_by_id(&one, 2).unwrap(), [9u8; 8]);
        // A loop over several items shares one budget: item 1 is the whole
        // file, so nothing is left for item 2.
        let mut budget = one.len();
        assert!(read_item_by_id_within(&one, 1, &mut budget).is_some());
        assert!(read_item_by_id_within(&one, 2, &mut budget).is_none());
        // Twice over: more than the file, and more than `idat`. Refused.
        let twice = file_with(2);
        assert!(read_item_by_id(&twice, 1).is_none());
        assert!(read_item_by_id(&twice, 2).is_none());
    }

    /// [`sample_heif`] with the image item's data given as `extents`, each
    /// (offset into its data, length).
    fn heif_with_image_extents(av01: &[u8], exif: &[u8], extents: &[(u32, u32)]) -> Vec<u8> {
        let hdlr = fullbox(
            b"hdlr",
            0,
            [0; 3],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0; 3], &1u16.to_be_bytes());
        let mut iinf_body = 2u16.to_be_bytes().to_vec();
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        iinf_body.extend_from_slice(&infe(2, b"Exif"));
        let iinf = fullbox(b"iinf", 0, [0; 3], &iinf_body);
        let build = |start: u32| {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&2u16.to_be_bytes());
            let exif_ext = [(av01.len() as u32, exif.len() as u32)];
            for (id, ext) in [(1u16, extents), (2, &exif_ext[..])] {
                body.extend_from_slice(&id.to_be_bytes());
                body.extend_from_slice(&[0, 0, 0, 0]); // method 0, data_ref 0
                body.extend_from_slice(&(ext.len() as u16).to_be_bytes());
                for &(off, len) in ext {
                    body.extend_from_slice(&(start + off).to_be_bytes());
                    body.extend_from_slice(&len.to_be_bytes());
                }
            }
            let mut mp = vec![0, 0, 0, 0];
            for bx in [&hdlr, &pitm, &iinf, &fullbox(b"iloc", 1, [0; 3], &body)] {
                mp.extend_from_slice(bx);
            }
            let mut f = wrap_box(b"ftyp", b"avif\0\0\0\0mif1avif");
            f.extend_from_slice(&wrap_box(b"meta", &mp));
            f.extend_from_slice(&wrap_box(b"mdat", &[av01, exif].concat()));
            f
        };
        let probe = build(0);
        build((probe.len() - av01.len() - exif.len()) as u32)
    }

    #[test]
    fn strip_keeps_items_that_share_data_through_the_in_place_path() {
        let av01: Vec<u8> = (0..4096u32).map(|i| (i % 251) as u8).collect();
        let exif = b"\0\0\0\0MM\0*SECRET-GPS";
        // The image's data twice over: more than the whole file, so the
        // compact rebuild refuses, and the in-place path keeps it as it is.
        let f = heif_with_image_extents(&av01, exif, &[(0, 4096), (0, 4096)]);
        assert!(2 * av01.len() > f.len());
        assert!(strip_compact(&f).is_none());
        let out = strip(&f, StripPolicy::default()).unwrap();
        assert_ne!(out, f, "never the original as a clean file");
        assert!(!contains(&out, b"SECRET-GPS"));
        // The image's bytes stay where they were; reading the item whole
        // would ask for more than the file, which H2 refuses.
        let at = f.windows(av01.len()).position(|w| w == av01).unwrap();
        assert_eq!(&out[at..at + av01.len()], &av01[..]);
        assert!(read_item_by_id(&out, 1).is_none());
    }

    #[test]
    fn strip_refuses_distinct_reads_past_the_file_in_both_paths() {
        let av01 = vec![3u8; 4096];
        let exif = b"\0\0\0\0MM\0*SECRET-GPS";
        // Overlapping but distinct extents: together three times the file.
        let f = heif_with_image_extents(&av01, exif, &[(0, 4096), (1, 4095), (2, 4094)]);
        assert!(strip_compact(&f).is_none());
        assert!(strip_in_place(&f).is_none());
        assert!(
            strip(&f, StripPolicy::default()).is_err(),
            "an error, not the original"
        );
    }

    #[test]
    fn inject_refuses_repeated_extents_past_the_file() {
        let av01 = vec![3u8; 4096];
        // XMP is added (the sample already has its Exif item).
        let xmp: &[u8] = b"<x:xmpmeta xmlns:x='adobe:ns:meta/'/>";
        let add = |f: &[u8]| try_inject(f, None, Some(xmp), None);
        let ok = heif_with_image_extents(&av01, b"\0\0\0\0MM\0*", &[(0, 4096)]);
        assert!(add(&ok).is_some_and(|out| contains(&out, xmp)));
        let over = heif_with_image_extents(&av01, b"\0\0\0\0MM\0*", &[(0, 4096), (0, 4096)]);
        assert!(add(&over).is_none());
    }

    /// An `av01` primary in `mdat` plus one `idat` item (method 1) per extent
    /// of `idat_extents`, each (offset, length) into a 4 KiB `idat`.
    fn heif_with_idat_items(idat_extents: &[(u32, u32)]) -> Vec<u8> {
        let av01 = [7u8; 64];
        let hdlr = fullbox(
            b"hdlr",
            0,
            [0; 3],
            b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0",
        );
        let pitm = fullbox(b"pitm", 0, [0; 3], &1u16.to_be_bytes());
        let n = idat_extents.len() as u16;
        let mut iinf_body = (n + 1).to_be_bytes().to_vec();
        iinf_body.extend_from_slice(&infe(1, b"av01"));
        for i in 0..n {
            iinf_body.extend_from_slice(&infe(2 + i, b"mime"));
        }
        let iinf = fullbox(b"iinf", 0, [0; 3], &iinf_body);
        let idat_payload: Vec<u8> = (0..4096u32).map(|i| (i % 253) as u8).collect();
        let build = |start: u32| {
            let mut body = vec![0x44, 0x00];
            body.extend_from_slice(&(n + 1).to_be_bytes());
            body.extend_from_slice(&1u16.to_be_bytes());
            body.extend_from_slice(&[0, 0, 0, 0, 0, 1]); // method 0, data_ref 0, 1 extent
            body.extend_from_slice(&start.to_be_bytes());
            body.extend_from_slice(&(av01.len() as u32).to_be_bytes());
            for (i, &(off, len)) in idat_extents.iter().enumerate() {
                body.extend_from_slice(&(2 + i as u16).to_be_bytes());
                body.extend_from_slice(&[0, 1, 0, 0, 0, 1]); // method 1, data_ref 0, 1 extent
                body.extend_from_slice(&off.to_be_bytes());
                body.extend_from_slice(&len.to_be_bytes());
            }
            let mut mp = vec![0, 0, 0, 0];
            for bx in [&hdlr, &pitm, &iinf, &fullbox(b"iloc", 1, [0; 3], &body)] {
                mp.extend_from_slice(bx);
            }
            mp.extend_from_slice(&wrap_box(b"idat", &idat_payload));
            let mut f = wrap_box(b"ftyp", b"avif\0\0\0\0mif1avif");
            f.extend_from_slice(&wrap_box(b"meta", &mp));
            f.extend_from_slice(&wrap_box(b"mdat", &av01));
            f
        };
        let probe = build(0);
        build((probe.len() - av01.len()) as u32)
    }

    #[test]
    fn inject_compares_shared_idat_data_once() {
        let xmp: &[u8] = b"<x:xmpmeta xmlns:x='adobe:ns:meta/'/>";
        // 2000 items over the same 4 KiB: shared, not 8 MB to compare (REV-10).
        let f = heif_with_idat_items(&vec![(0, 4096); 2000]);
        let out = try_inject(&f, None, Some(xmp), None).expect("shared idat data is kept");
        assert!(contains(&out, xmp));
        assert_eq!(
            read_item_by_id(&out, 2001).unwrap(),
            read_item_by_id(&f, 2001).unwrap()
        );
    }

    #[test]
    fn inject_refuses_distinct_idat_reads_past_the_file() {
        let xmp: &[u8] = b"<x:xmpmeta xmlns:x='adobe:ns:meta/'/>";
        // Overlapping but distinct spans of one idat: together past the file.
        let f = heif_with_idat_items(&[(0, 4096), (1, 4095), (2, 4094)]);
        assert!(3 * 4094 > f.len());
        assert!(try_inject(&f, None, Some(xmp), None).is_none());
    }
}
