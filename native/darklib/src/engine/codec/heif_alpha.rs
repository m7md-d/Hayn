//! The alpha plane of a HEIF image, for platforms whose HEIF decoder drops it
//! (Hayn IMG-15: Android ignores Apple's alpha auxiliary and returns its
//! colour samples as opaque).
//!
//! DarkLib never decodes HEVC (patents, see the module above). It does the
//! container side in two steps around an HEVC decoder the app already ships:
//! [`alpha_stream`] extracts the alpha item(s) as one Annex-B elementary
//! stream, one frame per tile, which the caller decodes to 8-bit grey; then
//! [`attach_alpha`] assembles those frames, applies the alpha item's own
//! orientation, and writes the plane into the platform's decode of the colour
//! image. Every layout the reader does not answer for is an error, never a
//! guessed plane.

use std::io::Cursor;

use image::{
    codecs::png::{CompressionType, FilterType, PngEncoder},
    ExtendedColorType, ImageEncoder,
};

use super::avif_dav1d::apply_orientation;
use super::{decode, MAX_DECODE_PIXELS};
use crate::engine::error::{DarkError, Result};
use crate::engine::metadata::isobmff::{self, PrimaryAlpha};

/// The alpha plane's coded frames, ready for an HEVC decoder.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AlphaStream {
    /// Annex-B HEVC: each frame's parameter sets, then its picture.
    pub hevc: Vec<u8>,
    /// One frame per tile, in row-major tile order.
    pub frames: u32,
    /// Size of every frame; the decoded grey output is `frames × width × height`
    /// bytes.
    pub width: u32,
    pub height: u32,
}

/// Where the alpha samples go: a single item, or tiles on a grid canvas.
struct Layout {
    tiles: Vec<u32>,
    tile: (u32, u32),
    cols: u32,
    canvas: (u32, u32),
    /// Whose `irot`/`imir` apply to the assembled plane.
    oriented_by: u32,
    /// The colour samples are premultiplied by alpha (`prem` reference).
    premultiplied: bool,
}

fn bad(why: &'static str) -> DarkError {
    DarkError::Malformed(why)
}

fn layout(b: &[u8]) -> Result<Option<Layout>> {
    let primary = isobmff::primary_item_id(b).ok_or(bad("heif: no primary item"))?;
    let (tiles, cols, canvas, oriented_by, alpha_id) =
        match isobmff::primary_alpha(b).ok_or(bad("heif: unreadable alpha graph"))? {
            PrimaryAlpha::None => return Ok(None),
            PrimaryAlpha::Item(alpha) => match isobmff::read_grid(b, alpha) {
                Some(g) => (g.tiles, g.cols, (g.width, g.height), alpha, alpha),
                None => (vec![alpha], 1, (0, 0), alpha, alpha),
            },
            // Each tile of a grid primary has its own alpha item: the
            // primary's grid gives the canvas and its orientation applies.
            PrimaryAlpha::Tiles(ids) => {
                let g = isobmff::read_grid(b, primary).ok_or(bad("heif: no primary grid"))?;
                let first = *ids.first().ok_or(bad("heif: empty grid"))?;
                (ids, g.cols, (g.width, g.height), primary, first)
            }
        };
    let mut tile = None;
    for &id in &tiles {
        if isobmff::item_type(b, id) != Some(*b"hvc1") {
            return Err(bad("heif alpha: tile is not HEVC"));
        }
        let size = ispe(b, id).ok_or(bad("heif alpha: tile without ispe"))?;
        if *tile.get_or_insert(size) != size {
            // One frame size for the decoder's raw output.
            return Err(bad("heif alpha: tiles differ in size"));
        }
    }
    let tile = tile.ok_or(bad("heif alpha: no tiles"))?;
    let canvas = if canvas == (0, 0) { tile } else { canvas };
    let rows = (tiles.len() as u32).div_ceil(cols);
    let (tw, th) = (u64::from(tile.0), u64::from(tile.1));
    let (cw, ch) = (u64::from(canvas.0), u64::from(canvas.1));
    let (c, r) = (u64::from(cols), u64::from(rows));
    // HEIF grids cover the canvas and every row and column reaches into it,
    // as in AVIF's `cells_fit`: no cells past the edge to multiply (REV-10).
    if tw == 0 || th == 0 || tw * c < cw || th * r < ch || tw * (c - 1) >= cw || th * (r - 1) >= ch
    {
        return Err(bad("heif alpha: tiles don't cover the canvas"));
    }
    let total_tile_pixels = (tiles.len() as u64)
        .checked_mul(tile.0 as u64)
        .and_then(|n| n.checked_mul(tile.1 as u64));
    if canvas.0 as u64 * canvas.1 as u64 > MAX_DECODE_PIXELS
        || total_tile_pixels.is_none_or(|n| n > MAX_DECODE_PIXELS)
    {
        return Err(DarkError::TooLarge);
    }
    // Clean-aperture crops are not applied here; refuse rather than misplace.
    for id in [oriented_by, alpha_id, primary] {
        if has_property(b, id, b"clap") {
            return Err(DarkError::UnsupportedFormat);
        }
    }
    let premultiplied =
        isobmff::iref_targets(b, b"prem", primary).is_some_and(|to| to.contains(&alpha_id));
    Ok(Some(Layout {
        tiles,
        tile,
        cols,
        canvas,
        oriented_by,
        premultiplied,
    }))
}

fn ispe(b: &[u8], id: u32) -> Option<(u32, u32)> {
    let p = property(b, id, b"ispe")?;
    Some((
        u32::from_be_bytes(p.get(12..16)?.try_into().ok()?),
        u32::from_be_bytes(p.get(16..20)?.try_into().ok()?),
    ))
}

fn property(b: &[u8], id: u32, typ: &[u8; 4]) -> Option<Vec<u8>> {
    isobmff::item_properties(b, id)?
        .into_iter()
        .find(|p| p.get(4..8) == Some(typ))
}

fn has_property(b: &[u8], id: u32, typ: &[u8; 4]) -> bool {
    property(b, id, typ).is_some()
}

/// The alpha plane of `b`'s primary image as an HEVC stream; `None` when the
/// image has no alpha. Errors on HEIF it cannot read or lay out.
pub fn alpha_stream(b: &[u8]) -> Result<Option<AlphaStream>> {
    let Some(l) = layout(b)? else {
        return Ok(None);
    };
    Ok(Some(AlphaStream {
        hevc: extract_hevc_frames(b, &l.tiles, l.tile)?,
        frames: l.tiles.len() as u32,
        width: l.tile.0,
        height: l.tile.1,
    }))
}

/// One Annex-B frame per grid cell, each `tile` pixels. A tile item the grid
/// names again is read once and its frame copied: the file budget counts
/// distinct items (REV-06). The stream may not outgrow the file plus one byte
/// per pixel it decodes to, which only repeated parameter sets reach (REV-10).
pub(super) fn extract_hevc_frames(b: &[u8], tiles: &[u32], tile: (u32, u32)) -> Result<Vec<u8>> {
    let pixels = tiles.len() as u64 * u64::from(tile.0) * u64::from(tile.1);
    let cap = (b.len() as u64).saturating_add(pixels);
    let mut hevc = Vec::new();
    let mut budget = b.len(); // the distinct tiles together, not each
    let mut frames = std::collections::HashMap::new();
    for &id in tiles {
        let start = hevc.len();
        if let Some(&(from, to)) = frames.get(&id) {
            if (start + to - from) as u64 > cap {
                return Err(DarkError::TooLarge);
            }
            hevc.extend_from_within(from..to);
            continue;
        }
        let hvcc = property(b, id, b"hvcC").ok_or(bad("HEIF: no hvcC"))?;
        let nal_len = hvcc_parameter_sets(&hvcc, &mut hevc)?;
        let data = isobmff::read_item_by_id_within(b, id, &mut budget)
            .ok_or(bad("HEIF: unreadable item"))?;
        length_prefixed_to_annex_b(&data, nal_len, &mut hevc)?;
        if hevc.len() as u64 > cap {
            return Err(DarkError::TooLarge);
        }
        frames.insert(id, (start, hevc.len()));
    }
    Ok(hevc)
}

const START: [u8; 4] = [0, 0, 0, 1];

/// Appends the VPS/SPS/PPS arrays of an `hvcC` box (header included) as
/// Annex-B NAL units; returns the NAL length size of the item data.
fn hvcc_parameter_sets(hvcc: &[u8], out: &mut Vec<u8>) -> Result<usize> {
    let c = hvcc.get(8..).ok_or(bad("hvcC: short"))?;
    let nal_len = (*c.get(21).ok_or(bad("hvcC: short"))? & 3) as usize + 1;
    let arrays = *c.get(22).ok_or(bad("hvcC: short"))?;
    let mut q = 23usize;
    for _ in 0..arrays {
        q += 1; // array_completeness, reserved, NAL unit type
        let n = u16::from_be_bytes([
            *c.get(q).ok_or(bad("hvcC: short"))?,
            *c.get(q + 1).ok_or(bad("hvcC: short"))?,
        ]);
        q += 2;
        for _ in 0..n {
            let len = u16::from_be_bytes([
                *c.get(q).ok_or(bad("hvcC: short"))?,
                *c.get(q + 1).ok_or(bad("hvcC: short"))?,
            ]) as usize;
            q += 2;
            out.extend_from_slice(&START);
            out.extend_from_slice(c.get(q..q + len).ok_or(bad("hvcC: short"))?);
            q += len;
        }
    }
    Ok(nal_len)
}

fn length_prefixed_to_annex_b(data: &[u8], nal_len: usize, out: &mut Vec<u8>) -> Result<()> {
    let mut q = 0usize;
    while q < data.len() {
        let head = data
            .get(q..q + nal_len)
            .ok_or(bad("heif alpha: truncated NAL"))?;
        let len = head.iter().fold(0usize, |n, &x| (n << 8) | x as usize);
        q += nal_len;
        out.extend_from_slice(&START);
        out.extend_from_slice(
            data.get(q..q + len)
                .ok_or(bad("heif alpha: truncated NAL"))?,
        );
        q += len;
    }
    Ok(())
}

/// `base` (the platform's upright decode of `source`, any format DarkLib reads)
/// with `grey` — [`alpha_stream`]'s frames decoded to 8-bit full-range grey —
/// as its alpha, as an RGBA PNG. A base sampled down for a preview gets the
/// plane scaled to it; any other size mismatch is an error.
pub fn attach_alpha(source: &[u8], base: &[u8], grey: &[u8]) -> Result<Vec<u8>> {
    let l = layout(source)?.ok_or(bad("heif: no alpha to attach"))?;
    let (tw, th) = (l.tile.0 as usize, l.tile.1 as usize);
    let expected = l
        .tiles
        .len()
        .checked_mul(tw)
        .and_then(|n| n.checked_mul(th))
        .ok_or(DarkError::TooLarge)?;
    if grey.len() != expected {
        return Err(bad("heif alpha: decoded size mismatch"));
    }
    // Paste the tiles onto the canvas, cropping the right and bottom edges.
    let (cw, ch) = (l.canvas.0 as usize, l.canvas.1 as usize);
    let mut plane = vec![0u8; cw * ch];
    for (i, frame) in grey.chunks_exact(tw * th).enumerate() {
        let (x0, y0) = ((i % l.cols as usize) * tw, (i / l.cols as usize) * th);
        let copy_w = tw.min(cw.saturating_sub(x0));
        for ty in 0..th {
            let y = y0 + ty;
            if y >= ch || copy_w == 0 {
                break;
            }
            plane[y * cw + x0..y * cw + x0 + copy_w]
                .copy_from_slice(&frame[ty * tw..ty * tw + copy_w]);
        }
    }
    let (pw, ph, plane) = match isobmff::item_orientation(source, l.oriented_by) {
        Some((angle, mirror)) => apply_orientation(cw, ch, plane, angle, mirror, 1),
        None => (cw as u32, ch as u32, plane),
    };

    let mut img = decode(base, None)?;
    let plane = if (img.width, img.height) == (pw, ph) {
        plane
    } else if same_shape((pw, ph), (img.width, img.height)) {
        let grey = image::GrayImage::from_raw(pw, ph, plane).ok_or(bad("alpha plane"))?;
        image::imageops::resize(
            &grey,
            img.width,
            img.height,
            image::imageops::FilterType::Triangle,
        )
        .into_raw()
    } else {
        return Err(bad("heif alpha: plane does not match the image"));
    };
    for (px, &a) in img.rgba.as_chunks_mut::<4>().0.iter_mut().zip(&plane) {
        if l.premultiplied && a > 0 && a < 255 {
            for c in &mut px[..3] {
                *c = ((*c as u32 * 255 + a as u32 / 2) / a as u32).min(255) as u8;
            }
        }
        px[3] = a;
    }
    // Fast deflate: about 0.1 s against 2.1 s for a 12 MP image on a desktop
    // (+44% bytes). The result is mostly an intermediate the next engine
    // re-encodes; only a PNG target keeps it as is.
    let mut out = Cursor::new(Vec::new());
    PngEncoder::new_with_quality(&mut out, CompressionType::Fast, FilterType::Adaptive)
        .write_image(&img.rgba, img.width, img.height, ExtendedColorType::Rgba8)
        .map_err(|_| bad("png encode failed"))?;
    Ok(out.into_inner())
}

/// A preview sampled down by a power of two keeps the aspect ratio within a
/// pixel of rounding.
fn same_shape(full: (u32, u32), small: (u32, u32)) -> bool {
    small.0 <= full.0
        && small.1 <= full.1
        && (full.0 as u64 * small.1 as u64).abs_diff(full.1 as u64 * small.0 as u64)
            <= full.0.max(full.1) as u64
}

/// Joins two HEIF grids written by the same tiling (Android's MediaMuxer, Hayn
/// IMG-19): `colour` and `alpha`, whose luma holds the alpha samples. The
/// result has Apple's layout: the alpha grid and its tiles are hidden items,
/// the grid carries `auxC` (`urn:mpeg:hevc:2015:auxid:1`) and an `auxl`
/// reference to the colour grid. Readers take the alpha item's luma only, so a
/// 4:2:0 plane with neutral chroma serves where encoders have no 4:0:0.
///
/// Both inputs must be a primary `grid` of `hvc1` tiles and nothing else, on
/// the same canvas, tile grid and tile size, with the same orientation; any
/// other layout is an error, never a guessed join.
pub fn join_alpha(colour: &[u8], alpha: &[u8]) -> Result<Vec<u8>> {
    let c = grid_file(colour)?;
    let a = grid_file(alpha)?;
    if (c.grid.rows, c.grid.cols, c.grid.width, c.grid.height)
        != (a.grid.rows, a.grid.cols, a.grid.width, a.grid.height)
    {
        return Err(bad("heif alpha join: grids differ"));
    }
    if ispe(colour, c.grid.tiles[0]) != ispe(alpha, a.grid.tiles[0]) {
        return Err(bad("heif alpha join: tiles differ"));
    }
    let transform = |b: &[u8], id: u32| -> Vec<Vec<u8>> {
        isobmff::item_properties(b, id)
            .unwrap_or_default()
            .into_iter()
            .filter(|p| matches!(p.get(4..8), Some(b"irot" | b"imir" | b"clap")))
            .collect()
    };
    if transform(colour, c.primary) != transform(alpha, a.primary) {
        return Err(bad("heif alpha join: orientation differs"));
    }

    // Items renumbered 1..: colour grid, its tiles, alpha grid, its tiles.
    struct Out {
        typ: [u8; 4],
        hidden: bool,
        data: Vec<u8>,
        in_idat: bool,
        props: Vec<Vec<u8>>,
    }
    let mut items: Vec<Out> = Vec::new();
    let mut add = |b: &[u8], file: &GridFile, hidden_grid: bool| -> Result<(u16, Vec<u16>)> {
        let mut ids = Vec::new();
        let mut budget = b.len(); // the grid and all its tiles together
        for &id in std::iter::once(&file.primary).chain(&file.grid.tiles) {
            let grid = id == file.primary;
            items.push(Out {
                typ: if grid { *b"grid" } else { *b"hvc1" },
                hidden: !grid || hidden_grid,
                data: isobmff::read_item_by_id_within(b, id, &mut budget)
                    .ok_or(bad("heif alpha join: unreadable item"))?,
                in_idat: grid,
                props: isobmff::item_properties(b, id)
                    .ok_or(bad("heif alpha join: no properties"))?,
            });
            ids.push(
                u16::try_from(items.len()).map_err(|_| bad("heif alpha join: too many items"))?,
            );
        }
        Ok((ids[0], ids[1..].to_vec()))
    };
    let (colour_grid, colour_tiles) = add(colour, &c, false)?;
    let (alpha_grid, alpha_tiles) = add(alpha, &a, true)?;
    let auxc = {
        let mut p = vec![0u8; 4];
        p.extend_from_slice(b"urn:mpeg:hevc:2015:auxid:1\0");
        isobmff::wrap_box(b"auxC", &p)
    };
    items[alpha_grid as usize - 1].props.push(auxc);

    // One ipco entry per distinct property; transformative ones and the
    // decoder configuration are essential.
    let mut ipco: Vec<Vec<u8>> = Vec::new();
    let mut ipma = Vec::new();
    ipma.extend_from_slice(&(items.len() as u32).to_be_bytes());
    for (i, item) in items.iter().enumerate() {
        ipma.extend_from_slice(&((i + 1) as u16).to_be_bytes());
        ipma.push(u8::try_from(item.props.len()).map_err(|_| bad("heif alpha join: properties"))?);
        for p in &item.props {
            let index = match ipco.iter().position(|q| q == p) {
                Some(k) => k + 1,
                None => {
                    ipco.push(p.clone());
                    ipco.len()
                }
            };
            let index = u8::try_from(index)
                .ok()
                .filter(|&k| k < 0x80)
                .ok_or(bad("heif alpha join: too many properties"))?;
            let essential = matches!(p.get(4..8), Some(b"hvcC" | b"irot" | b"imir" | b"clap"));
            ipma.push(index | if essential { 0x80 } else { 0 });
        }
    }

    let full = |typ: &[u8; 4], version: u8, flags: u32, body: &[u8]| -> Vec<u8> {
        let mut p = ((version as u32) << 24 | flags).to_be_bytes().to_vec();
        p.extend_from_slice(body);
        isobmff::wrap_box(typ, &p)
    };
    let refs = |typ: &[u8; 4], from: u16, to: &[u16]| -> Vec<u8> {
        let mut p = from.to_be_bytes().to_vec();
        p.extend_from_slice(&(to.len() as u16).to_be_bytes());
        for t in to {
            p.extend_from_slice(&t.to_be_bytes());
        }
        isobmff::wrap_box(typ, &p)
    };
    let ftyp = isobmff::wrap_box(b"ftyp", b"heic\0\0\0\0mif1heic");
    let hdlr = full(b"hdlr", 0, 0, b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0");
    let pitm = full(b"pitm", 0, 0, &colour_grid.to_be_bytes());
    let mut iinf = (items.len() as u16).to_be_bytes().to_vec();
    for (i, item) in items.iter().enumerate() {
        let mut infe = ((i + 1) as u16).to_be_bytes().to_vec();
        infe.extend_from_slice(&[0, 0]);
        infe.extend_from_slice(&item.typ);
        infe.push(0);
        iinf.extend(full(b"infe", 2, item.hidden as u32, &infe));
    }
    let iinf = full(b"iinf", 0, 0, &iinf);
    let mut iref = refs(b"dimg", colour_grid, &colour_tiles);
    iref.extend(refs(b"dimg", alpha_grid, &alpha_tiles));
    iref.extend(refs(b"auxl", alpha_grid, &[colour_grid]));
    let iref = full(b"iref", 0, 0, &iref);
    let mut iprp = isobmff::wrap_box(b"ipco", &ipco.concat());
    iprp.extend(full(b"ipma", 0, 0, &ipma));
    let iprp = isobmff::wrap_box(b"iprp", &iprp);
    let mut idat = Vec::new();
    let mut mdat = Vec::new();
    let mut places = Vec::new();
    for item in &items {
        let store = if item.in_idat { &mut idat } else { &mut mdat };
        places.push((item.in_idat, store.len(), item.data.len()));
        store.extend_from_slice(&item.data);
    }
    let idat = isobmff::wrap_box(b"idat", &idat);
    let meta = |mdat_start: usize| -> Result<Vec<u8>> {
        // iloc v1: 4-byte offsets and lengths, no base offset.
        let mut iloc = vec![0x44, 0x00];
        iloc.extend_from_slice(&(places.len() as u16).to_be_bytes());
        for (i, &(in_idat, at, len)) in places.iter().enumerate() {
            let offset = if in_idat { at } else { mdat_start + at };
            iloc.extend_from_slice(&((i + 1) as u16).to_be_bytes());
            iloc.extend_from_slice(&(in_idat as u16).to_be_bytes());
            iloc.extend_from_slice(&[0, 0, 0, 1]); // data reference 0, one extent
            iloc.extend_from_slice(
                &u32::try_from(offset)
                    .map_err(|_| DarkError::TooLarge)?
                    .to_be_bytes(),
            );
            iloc.extend_from_slice(
                &u32::try_from(len)
                    .map_err(|_| DarkError::TooLarge)?
                    .to_be_bytes(),
            );
        }
        let iloc = full(b"iloc", 1, 0, &iloc);
        Ok(full(
            b"meta",
            0,
            0,
            &[&hdlr[..], &pitm, &iinf, &iref, &iprp, &idat, &iloc].concat(),
        ))
    };
    let start = ftyp.len() + meta(0)?.len() + 8;
    let mut out = ftyp;
    out.extend(meta(start)?);
    out.extend(isobmff::wrap_box(b"mdat", &mdat));
    Ok(out)
}

struct GridFile {
    primary: u32,
    grid: isobmff::GridInfo,
}

/// A HEIF holding exactly a primary grid of `hvc1` tiles.
fn grid_file(b: &[u8]) -> Result<GridFile> {
    let primary = isobmff::primary_item_id(b).ok_or(bad("heif: no primary item"))?;
    let grid = isobmff::read_grid(b, primary).ok_or(bad("heif alpha join: not a grid"))?;
    let items = isobmff::items(b).ok_or(bad("heif: unreadable items"))?;
    if items.len() != grid.tiles.len() + 1 {
        return Err(bad("heif alpha join: items besides the grid"));
    }
    for &id in &grid.tiles {
        if isobmff::item_type(b, id) != Some(*b"hvc1") {
            return Err(bad("heif alpha join: tile is not HEVC"));
        }
    }
    if grid.tiles.is_empty() {
        return Err(bad("heif: empty grid"));
    }
    Ok(GridFile { primary, grid })
}
