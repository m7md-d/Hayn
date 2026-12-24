//! AVIF → RGBA decode via rav1d (the pure-Rust dav1d port) — Stage 5.
//!
//! AV1 is royalty-free, so DarkLib decodes it in-process: one uniform path on
//! every platform, and frame-accurate for the animation features to come. (HEVC-
//! coded HEIC is NOT decoded here — its patents bar a bundled software decoder,
//! CLAUDE.md §5 — that stays a hardware path.) We drive rav1d through its dav1d
//! C-ABI entry points (all `pub`), using rav1d's own `#[repr(C)]` types so there
//! is no hand-mirrored struct to drift out of layout. The whole unsafe lifecycle
//! lives in one place; any failure returns an error so the caller can fall back
//! to a platform decoder during migration — we never hand back a torn buffer.

use std::collections::HashSet;
use std::mem::MaybeUninit;
use std::ptr::{copy_nonoverlapping, NonNull};

use rav1d::include::dav1d::data::Dav1dData;
use rav1d::include::dav1d::dav1d::{Dav1dContext, Dav1dSettings};
use rav1d::include::dav1d::picture::Dav1dPicture;
use rav1d::src::lib::{
    dav1d_close, dav1d_data_create, dav1d_data_unref, dav1d_default_settings, dav1d_get_picture,
    dav1d_open, dav1d_picture_unref, dav1d_send_data,
};

use crate::engine::error::{DarkError, Result};
use crate::engine::metadata::isobmff::{self, PrimaryAlpha};

mod pq;
use pq::Colour as PqColour;

#[derive(Clone, Copy)]
enum Render<'a> {
    Rgba8,
    // Match the 4-byte pixel stride of the band/grid code. Only the first
    // two bytes are used, as a full-range u16 in little-endian order.
    Alpha16,
    Pq(PqColour, Option<AlphaPlane<'a>>),
}

#[derive(Clone, Copy)]
struct AlphaPlane<'a> {
    pixels: &'a [u8],
    width: usize,
    height: usize,
    x: usize,
    y: usize,
}

impl AlphaPlane<'_> {
    fn at(self, x: usize, y: usize) -> f32 {
        let (x, y) = (self.x + x, self.y + y);
        if x >= self.width || y >= self.height {
            // Coded grid tiles can extend beyond the displayed canvas.
            return 0.0;
        }
        let index = (y * self.width + x) * 4;
        f32::from(u16::from_le_bytes([
            self.pixels[index],
            self.pixels[index + 1],
        ])) / 65535.0
    }
}

/// `ERANGE`, the same on Darwin, Linux and Android.
const ERANGE: i32 = 34;

fn fail() -> DarkError {
    DarkError::Malformed("avif decode failed")
}

/// Decode an AVIF still to 8-bit `(width, height, rgba)` — a plain `av01`
/// primary or an ImageGrid (tiled) one, plus the alpha auxiliary and the
/// `irot`/`imir` orientation transform.
pub fn decode(bytes: &[u8]) -> Result<(u32, u32, Vec<u8>)> {
    decode_still(bytes, false)
}

pub(super) fn decode_pq(bytes: &[u8]) -> Result<(u32, u32, Vec<u8>)> {
    decode_still(bytes, true)
}

fn decode_still(bytes: &[u8], tone_map_pq: bool) -> Result<(u32, u32, Vec<u8>)> {
    let primary =
        isobmff::primary_item_id(bytes).ok_or(DarkError::Malformed("avif: no primary item"))?;
    // A clean aperture crops the decoded image; applying it is not done here,
    // so refuse rather than return the uncropped picture unsaid (as the HEIF
    // alpha path does; Hayn IMG-38).
    let has = |id: u32, typ: &[u8; 4]| {
        isobmff::item_properties(bytes, id)
            .is_some_and(|ps| ps.iter().any(|p| p.get(4..8) == Some(&typ[..])))
    };
    if has(primary, b"clap") {
        return Err(DarkError::UnsupportedFormat);
    }
    let pq = if tone_map_pq {
        let grid = isobmff::read_grid(bytes, primary);
        let colour = match (
            PqColour::of_item(bytes, primary)?,
            grid.as_ref().and_then(|g| g.tiles.first()),
        ) {
            (Some(colour), _) => Some(colour),
            (None, Some(&first_tile)) => PqColour::of_item(bytes, first_tile)?,
            (None, None) => None,
        }
        .ok_or(DarkError::Unsupported(
            "AVIF has no BT.2020 PQ colour information",
        ))?;
        Some(colour)
    } else {
        None
    };
    // Transparency: AVIF stores alpha as a separate monochrome auxiliary image
    // for the primary (an av01 item, or a grid of them), or one per tile of a
    // grid primary. Its luma becomes the alpha channel. A declared alpha that
    // fails to decode or does not match the image is an error: returning the
    // image opaque would silently drop its transparency (Hayn IMG-02).
    let alpha_items = isobmff::primary_alpha(bytes)
        .ok_or(DarkError::Malformed("avif: alpha references unreadable"))?;
    let prem = isobmff::iref_targets(bytes, b"prem", primary).unwrap_or_default();
    let premultiplied = match &alpha_items {
        PrimaryAlpha::None => false,
        PrimaryAlpha::Item(id) => prem.contains(id),
        PrimaryAlpha::Tiles(ids) => ids.iter().any(|id| prem.contains(id)),
    };
    if tone_map_pq && !prem.is_empty() && !premultiplied {
        return Err(DarkError::Malformed("PQ AVIF prem references other items"));
    }
    let pq_prem = tone_map_pq && premultiplied;
    let alpha_render = if pq_prem {
        Render::Alpha16
    } else {
        Render::Rgba8
    };
    let alpha = match alpha_items {
        PrimaryAlpha::None => None,
        PrimaryAlpha::Item(id) => Some(decode_item_rendered(bytes, id, 0, alpha_render)?),
        PrimaryAlpha::Tiles(ids) => {
            let grid = isobmff::read_grid(bytes, primary)
                .ok_or(DarkError::Malformed("avif: per-tile alpha without a grid"))?;
            Some(assemble_grid(bytes, &grid, &ids, alpha_render)?)
        }
    };
    let alpha_plane = if pq_prem {
        alpha.as_ref().map(|(w, h, pixels)| AlphaPlane {
            pixels,
            width: *w as usize,
            height: *h as usize,
            x: 0,
            y: 0,
        })
    } else {
        None
    };
    let render = pq.map_or(Render::Rgba8, |colour| Render::Pq(colour, alpha_plane));
    let (w, h, mut rgba) = decode_item_rendered(bytes, primary, 0, render)?;
    // The declared size is what the budget was checked against (IMG-38).
    if isobmff::primary_extent(bytes).is_some_and(|extent| extent != (w, h)) {
        return Err(DarkError::Malformed("avif: decoded size differs from ispe"));
    }
    if let Some((aw, ah, argba)) = alpha {
        if (aw, ah) != (w, h) {
            return Err(DarkError::Malformed(
                "avif: alpha size differs from the image",
            ));
        }
        // `prem`: the colour was multiplied by alpha before coding (IMG-38).
        for (pixel, alpha) in rgba
            .as_chunks_mut::<4>()
            .0
            .iter_mut()
            .zip(argba.as_chunks::<4>().0)
        {
            let a = if pq_prem {
                to_u8(f32::from(u16::from_le_bytes([alpha[0], alpha[1]])) / 65535.0)
            } else {
                alpha[0]
            };
            if !tone_map_pq && premultiplied && a > 0 && a < 255 {
                for c in &mut pixel[..3] {
                    *c = ((*c as u32 * 255 + a as u32 / 2) / a as u32).min(255) as u8;
                }
            }
            pixel[3] = a;
        }
    }

    // AVIF stores orientation as irot/imir item properties (not EXIF). Bake the
    // transform into the pixels here so the output is upright and the re-encode
    // writes no orientation tag — matching how every other format is handled.
    if let Some((angle, mirror)) = isobmff::read_orientation(bytes) {
        return Ok(apply_orientation(
            w as usize, h as usize, rgba, angle, mirror, 4,
        ));
    }
    Ok((w, h, rgba))
}

/// Whether the picture data of an AVIF is damaged: the AV1 decoder refuses an
/// item of the image or its alpha, or the file ends before it. ImageIO gives
/// a black picture for such a file without an error (Hayn IMG-55). Colour,
/// HDR and layouts `decode` refuses do not count, only the coded data; what
/// cannot be judged (no image items, past the decode budget) is `false`.
/// Rows are dropped as they come: the peak is one decoded item.
pub fn is_damaged(bytes: &[u8]) -> bool {
    // Judge the items, not the box around them: one that ends past the file
    // is read to the file's end. Item offsets count from the file's start, so
    // they stay true.
    if let Some(at) = isobmff::cut_media_box(bytes) {
        let mut open_ended = bytes.to_vec();
        open_ended[at..at + 4].fill(0);
        return is_damaged(&open_ended);
    }
    let Some(primary) = isobmff::primary_item_id(bytes) else {
        return false;
    };
    if isobmff::primary_extent(bytes)
        .is_none_or(|(w, h)| u64::from(w) * u64::from(h) > super::MAX_DECODE_PIXELS)
    {
        return false;
    }
    let mut items = vec![primary];
    match isobmff::primary_alpha(bytes) {
        // An alpha plane past the decode cap is too large, as the primary
        // above, not damaged; reading it would decode it whole (REV-09).
        Some(PrimaryAlpha::Item(id)) => {
            if isobmff::item_extent(bytes, id)
                .is_some_and(|(w, h)| u64::from(w) * u64::from(h) <= super::MAX_DECODE_PIXELS)
            {
                items.push(id);
            }
        }
        // Per-tile alpha is judged with a grid whose cells fit, at their size.
        Some(PrimaryAlpha::Tiles(ids)) => {
            let cell =
                isobmff::read_grid(bytes, primary).and_then(|g| grid_cell(bytes, &g, &g.tiles));
            if cell.is_some()
                && ids
                    .iter()
                    .all(|&id| isobmff::item_extent(bytes, id) == cell)
            {
                items.extend(ids);
            }
        }
        Some(PrimaryAlpha::None) | None => {}
    }
    let mut judged = HashSet::new(); // a tile repeated in the grid is one item
    items.into_iter().any(|id| {
        isobmff::item_data_missing(bytes, id)
            || match isobmff::read_grid(bytes, id) {
                // Cells that do not fit the canvas are a layout `decode`
                // refuses, not damaged data; decoding them all could take
                // thousands of tiles past the canvas.
                Some(grid) => {
                    u64::from(grid.width) * u64::from(grid.height) <= super::MAX_DECODE_PIXELS
                        && grid_cell(bytes, &grid, &grid.tiles).is_some()
                        && grid
                            .tiles
                            .iter()
                            .any(|&tile| judged.insert(tile) && item_damaged(bytes, tile))
                }
                // A grid whose own descriptor does not read.
                None if isobmff::item_type(bytes, id) == Some(*b"grid") => true,
                None => judged.insert(id) && item_damaged(bytes, id),
            }
    })
}

fn item_damaged(bytes: &[u8], id: u32) -> bool {
    isobmff::item_data_missing(bytes, id)
        || decode_item_rows(bytes, id, decoder_threads(), &mut |_, _| Ok(())) == Err(fail())
}

/// Whether cells of `cell` size fit grid `g` as libavif requires: they cover
/// the canvas, and the last row and column still reach into it. So the tiles
/// together are at most about the canvas plus a row and a column of cells,
/// however many repeat one item.
fn cells_fit(g: &isobmff::GridInfo, cell: (u32, u32)) -> bool {
    let (tw, th) = (u64::from(cell.0), u64::from(cell.1));
    let (cw, ch) = (u64::from(g.width), u64::from(g.height));
    let (cols, rows) = (u64::from(g.cols), u64::from(g.rows));
    tw > 0
        && th > 0
        && tw * cols >= cw
        && th * rows >= ch
        && tw * (cols - 1) < cw
        && th * (rows - 1) < ch
}

/// The cell size of grid `g` from its `tiles`' `ispe`, when they all state
/// the same one and it fits the canvas ([`cells_fit`]).
fn grid_cell(bytes: &[u8], g: &isobmff::GridInfo, tiles: &[u32]) -> Option<(u32, u32)> {
    let sizes = isobmff::item_extents(bytes)?;
    let cell = *sizes.get(tiles.first()?)?;
    (cells_fit(g, cell) && tiles.iter().all(|t| sizes.get(t) == Some(&cell))).then_some(cell)
}

/// Cap on a grid canvas (pixels): 256 MP ≈ 1 GiB of RGBA. Covers every real
/// camera (Samsung's 200 MP included) while refusing a malicious descriptor that
/// claims a multi-gigabyte canvas.
const MAX_GRID_PIXELS: u64 = 256 * 1024 * 1024;

/// Decode one item to RGBA: an `av01` item directly, or a `grid` derived item by
/// decoding its tiles one at a time and assembling them onto the canvas (peak
/// memory ≈ canvas + one tile — the memory-bounded answer to huge images).
/// `pub(super)` so the codec can decode auxiliary items (e.g. an HDR gain map).
pub(super) fn decode_item(bytes: &[u8], id: u32, depth: u8) -> Result<(u32, u32, Vec<u8>)> {
    decode_item_rendered(bytes, id, depth, Render::Rgba8)
}

fn decode_item_rendered(
    bytes: &[u8],
    id: u32,
    depth: u8,
    render: Render<'_>,
) -> Result<(u32, u32, Vec<u8>)> {
    if depth == 0 {
        if let Some(grid) = isobmff::read_grid(bytes, id) {
            return assemble_grid(bytes, &grid, &grid.tiles, render);
        }
    }
    let mut rgba = Vec::new();
    let (w, h) = decode_rendered_rows(bytes, id, decoder_threads(), render, &mut |_, band| {
        rgba.extend_from_slice(band);
        Ok(())
    })?;
    Ok((w, h, rgba))
}

/// One `av01` item (not a grid) decoded with `threads` decoder threads, its
/// rows handed to `sink` in order a band at a time: `sink(first_row, band)`,
/// the band being whole rows of 8-bit RGBA. A caller that stores the rows
/// elsewhere never holds the image twice.
pub(super) fn decode_item_rows(
    bytes: &[u8],
    id: u32,
    threads: usize,
    sink: &mut RowSink<'_>,
) -> Result<(u32, u32)> {
    decode_rendered_rows(bytes, id, threads, Render::Rgba8, sink)
}

fn decode_rendered_rows(
    bytes: &[u8],
    id: u32,
    threads: usize,
    render: Render<'_>,
    sink: &mut RowSink<'_>,
) -> Result<(u32, u32)> {
    let mut extent = None;
    let ispe = isobmff::item_extent(bytes, id);
    if let Render::Pq(expected, _) = render {
        if PqColour::of_item(bytes, id)?.is_some_and(|colour| colour != expected) {
            return Err(DarkError::Unsupported("inconsistent PQ AVIF tile colour"));
        }
    }
    if !matches!(render, Render::Rgba8) {
        let size = ispe.ok_or(DarkError::Malformed("missing AVIF item size"))?;
        let area = u64::from(size.0) * u64::from(size.1);
        if area == 0 || area > super::MAX_DECODE_PIXELS {
            return Err(DarkError::TooLarge);
        }
        extent = Some(size);
    }
    // Per-item av1C config (a tile/alpha item must get ITS sequence header, never
    // another item's); the primary may fall back to the file's first av1C. Some
    // encoders also repeat the sequence header in the item data — harmless.
    let mut stream = isobmff::av1c_for_item(bytes, id)
        .or_else(|| {
            (Some(id) == isobmff::primary_item_id(bytes))
                .then(|| isobmff::extract_av1c_config_obus(bytes))
                .flatten()
        })
        .unwrap_or_default();
    let item = isobmff::extract_item_av1(bytes, id)
        .ok_or(DarkError::Malformed("avif: item is not AV1"))?;
    stream.extend_from_slice(&item);
    let colour = ContainerColour::of_item(bytes, id);
    let (limit, from_ispe) = frame_limit(ispe);
    let decoded = decode_obus(&stream, threads, render, colour, limit, sink).map_err(|e| {
        match e {
            // The stream's frame is bigger than the size its item states.
            DarkError::TooLarge if from_ispe => {
                DarkError::Malformed("AVIF frame larger than its ispe")
            }
            e => e,
        }
    })?;
    if extent.is_some_and(|expected| expected != decoded) {
        return Err(DarkError::Malformed("AVIF item size differs from ispe"));
    }
    Ok(decoded)
}

/// The pixels rav1d may allocate for an item's frame, which it checks against
/// the frame header before allocating (D1): the item's own size when it states
/// a usable one (`true`), else the decoder's cap. Without it rav1d has no limit
/// on 64-bit, and the size was only checked once the picture existed.
fn frame_limit(ispe: Option<(u32, u32)>) -> (u32, bool) {
    // MAX_DECODE_PIXELS (2^28) fits a u32.
    let cap = super::MAX_DECODE_PIXELS as u32;
    match ispe.map(|(w, h)| u64::from(w) * u64::from(h)) {
        Some(area) if (1..=super::MAX_DECODE_PIXELS).contains(&area) => (area as u32, true),
        _ => (cap, false),
    }
}

/// Receives decoded rows: `(first_row, band)`, the band whole rows of RGBA.
pub(super) type RowSink<'a> = dyn FnMut(usize, &[u8]) -> Result<()> + 'a;

/// Decoder threads for one picture: AV1 decodes tiles, loop filters and
/// rows in parallel. Up to 4 (on a Galaxy S25 Edge a 12 MP still went from
/// 820 to 375 ms, a 1024 px grid tile from 80 to 36 ms, 2026-10-03).
pub(super) fn decoder_threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1)
        .min(4)
}

/// Decode `tiles` (one per cell of `g`, row-major) and paste them onto `g`'s
/// canvas, cropping the right/bottom tiles to it (the grid's output size is
/// authoritative). The tiles are `g`'s own, or its tiles' alpha items.
fn assemble_grid(
    bytes: &[u8],
    g: &isobmff::GridInfo,
    tiles: &[u32],
    render: Render<'_>,
) -> Result<(u32, u32, Vec<u8>)> {
    if tiles.len() != g.tiles.len() {
        return Err(DarkError::Malformed("avif grid: wrong tile count"));
    }
    let (cw, ch) = (g.width as usize, g.height as usize);
    if cw == 0 || ch == 0 || (cw as u64) * (ch as u64) > MAX_GRID_PIXELS {
        return Err(DarkError::Malformed("avif grid: bad canvas size"));
    }
    let mut canvas = vec![0u8; cw * ch * 4];
    let (mut tw, mut th) = (0usize, 0usize);
    for (i, &tile_id) in tiles.iter().enumerate() {
        let (x0, y0) = ((i % g.cols as usize) * tw, (i / g.cols as usize) * th);
        let tile_render = match render {
            Render::Pq(colour, Some(alpha)) => Render::Pq(
                colour,
                Some(AlphaPlane {
                    x: x0,
                    y: y0,
                    ..alpha
                }),
            ),
            _ => render,
        };
        let (w, h, px) = decode_item_rendered(bytes, tile_id, 1, tile_render)?;
        let (w, h) = (w as usize, h as usize);
        if i == 0 {
            (tw, th) = (w, h);
            // Tiles must cover the canvas (short tiles would leave black
            // bands) and reach into it: no cell is decoded past it.
            if tw == 0 || th == 0 || tw * (g.cols as usize) < cw || th * (g.rows as usize) < ch {
                return Err(DarkError::Malformed("avif grid: tiles don't cover canvas"));
            }
            if !cells_fit(g, (w as u32, h as u32)) {
                return Err(DarkError::Malformed(
                    "avif grid: tiles reach past the canvas",
                ));
            }
        } else if (w, h) != (tw, th) {
            return Err(DarkError::Malformed("avif grid: tile size mismatch"));
        }
        for ty in 0..th {
            let y = y0 + ty;
            if y >= ch {
                break;
            }
            let copy_w = tw.min(cw.saturating_sub(x0));
            if copy_w == 0 {
                break;
            }
            let s = ty * tw * 4;
            let d = (y * cw + x0) * 4;
            canvas[d..d + copy_w * 4].copy_from_slice(&px[s..s + copy_w * 4]);
        }
    }
    Ok((cw as u32, ch as u32, canvas))
}

/// Decode one still from its OBUs; rows go to `sink` (see [`RowSink`]).
fn decode_obus(
    obus: &[u8],
    threads: usize,
    render: Render<'_>,
    colour: Option<ContainerColour>,
    pixel_limit: u32,
    sink: &mut RowSink<'_>,
) -> Result<(u32, u32)> {
    // SAFETY: the context/data/picture lifecycle is fully created, used and freed
    // inside this call; every pointer originates from rav1d and stays in scope.
    unsafe {
        let mut settings = MaybeUninit::<Dav1dSettings>::zeroed();
        dav1d_default_settings(NonNull::new(settings.as_mut_ptr()).unwrap());
        let mut settings = settings.assume_init();
        settings.n_threads = threads.clamp(1, 16) as _;
        settings.max_frame_delay = 1; // one still: no frame threading

        // A layered image (progressive AVIF) is its last spatial layer; the
        // default hands out every layer, the coarsest first (Hayn IMG-56).
        settings.all_layers = 0;
        settings.frame_size_limit = pixel_limit;

        let mut ctx: Option<Dav1dContext> = None;
        if dav1d_open(NonNull::new(&mut ctx), NonNull::new(&mut settings)).0 != 0 {
            return Err(fail());
        }
        let out = decode_with_ctx(ctx, obus, threads, render, colour, sink);
        dav1d_close(NonNull::new(&mut ctx));
        out
    }
}

unsafe fn decode_with_ctx(
    ctx: Option<Dav1dContext>,
    obus: &[u8],
    threads: usize,
    render: Render<'_>,
    colour: Option<ContainerColour>,
    sink: &mut RowSink<'_>,
) -> Result<(u32, u32)> {
    // Copy the OBU stream into a dav1d-owned buffer, then feed the whole temporal
    // unit. For a single self-contained still, one send + one get suffices.
    let mut data = MaybeUninit::<Dav1dData>::zeroed();
    let dst = dav1d_data_create(NonNull::new(data.as_mut_ptr()), obus.len());
    if dst.is_null() {
        return Err(fail());
    }
    copy_nonoverlapping(obus.as_ptr(), dst, obus.len());
    let mut data = data.assume_init();
    let sent = dav1d_send_data(ctx, NonNull::new(&mut data));

    // With one frame context a single call reads to the end of the data, and
    // of a layered image gives the last layer found there.
    let mut pic = Dav1dPicture::default();
    let got = dav1d_get_picture(ctx, NonNull::new(&mut pic));
    let result = if got.0 == 0 {
        let rows = if last_layer(&pic) {
            picture_rows(&pic, threads, render, colour, sink)
        } else if sent.0 == -ERANGE {
            // A coarser layer came out because a later one was too large.
            Err(DarkError::TooLarge)
        } else {
            Err(fail())
        };
        dav1d_picture_unref(NonNull::new(&mut pic));
        rows
    } else if sent.0 == -ERANGE || got.0 == -ERANGE {
        // Only `frame_size_limit` answers ERANGE: too large, not damaged.
        Err(DarkError::TooLarge)
    } else {
        Err(fail())
    };
    dav1d_data_unref(NonNull::new(&mut data)); // no-op once send consumed it
    result
}

/// Whether `pic` is the last spatial layer its sequence header announces (bits
/// 8 up of the operating point list them). With that layer's data lost the
/// decoder gives a coarser one and no error.
unsafe fn last_layer(pic: &Dav1dPicture) -> bool {
    let (Some(seq), Some(frame)) = (pic.seq_hdr, pic.frame_hdr) else {
        return true;
    };
    let layers = seq.as_ref().operating_points[0].idc >> 8;
    layers == 0 || i64::from(frame.as_ref().spatial_id) == i64::from(layers.ilog2())
}

/// Rows converted per band: about 4 MB of RGBA for a 4032 px wide image.
const BAND_ROWS: usize = 256;

/// Convert a decoded `Dav1dPicture` (planar YUV, 8/10/12-bit) to packed 8-bit
/// RGBA, applying the matrix coefficients + range of the container's `colour`,
/// else of the sequence header, [`BAND_ROWS`] rows at a time handed to `sink`,
/// each band split across up to `threads` threads. PQ is mapped before quantizing to 8 bits.
/// Alpha is set opaque here; the callers composite the separate AVIF alpha
/// auxiliary item.
unsafe fn picture_rows(
    pic: &Dav1dPicture,
    threads: usize,
    render: Render<'_>,
    colour: Option<ContainerColour>,
    sink: &mut RowSink<'_>,
) -> Result<(u32, u32)> {
    let (w, h) = (pic.p.w, pic.p.h);
    if w <= 0 || h <= 0 {
        return Err(fail());
    }
    if (w as u64)
        .checked_mul(h as u64)
        .is_none_or(|n| n > super::MAX_DECODE_PIXELS)
    {
        return Err(DarkError::TooLarge);
    }
    let bpc = pic.p.bpc;
    if !(8..=12).contains(&bpc) {
        return Err(fail());
    }
    let bpc = bpc as u8;
    let (w, h) = (w as usize, h as usize);

    // Colour conversion parameters from the sequence header (defaults: BT.601,
    // full range — the common still-image case if a header is somehow absent).
    let (primaries, mtrx, full) = match pic.seq_hdr {
        Some(sh) => {
            let sh = sh.as_ref();
            if let Render::Pq(colour, _) = render {
                let (mtrx, full) =
                    colour.check_stream(sh.pri, sh.trc, sh.mtrx, sh.color_range != 0, bpc)?;
                (sh.pri, mtrx, full)
            } else {
                (sh.pri, sh.mtrx, sh.color_range != 0)
            }
        }
        None if !matches!(render, Render::Rgba8) => return Err(fail()),
        None => (1, 6, true),
    };
    // The container governs (ISO/IEC 23000-22; libavif and ImageIO agree):
    // libavif 1.3.0 leaves the stream's colour out (Hayn IMG-57). PQ settled
    // the two above.
    let (primaries, mtrx, full) = match (render, colour) {
        (Render::Rgba8, Some(c)) => (c.primaries, c.matrix, c.full_range),
        _ => (primaries, mtrx, full),
    };
    let (kr, kb) = if pic.p.layout == 0 {
        (0.0, 0.0) // one plane: nothing to combine
    } else {
        kr_kb(mtrx, primaries)?
    };

    // Chroma subsampling shift per layout (0=I400, 1=I420, 2=I422, 3=I444).
    let layout = pic.p.layout;
    let has_chroma = layout != 0;
    if has_chroma && matches!(render, Render::Alpha16) {
        return Err(DarkError::Malformed("AVIF alpha item is not monochrome"));
    }
    let (sub_x, sub_y) = match layout {
        1 => (1usize, 1usize),
        2 => (1, 0),
        _ => (0, 0),
    };

    let yp = pic.data[0].ok_or_else(fail)?.as_ptr() as *const u8;
    let (up, vp, cstride) = if has_chroma {
        (
            pic.data[1].ok_or_else(fail)?.as_ptr() as *const u8,
            pic.data[2].ok_or_else(fail)?.as_ptr() as *const u8,
            pic.stride[1],
        )
    } else {
        (std::ptr::null(), std::ptr::null(), 0)
    };
    let planes = Planes {
        y: yp,
        u: up,
        v: vp,
        ystride: pic.stride[0],
        cstride,
        w,
        bpc,
        deep: bpc > 8, // planes are little-endian u16 samples
        maxv: ((1u32 << bpc) - 1) as f32,
        full,
        identity: mtrx == 0, // MC identity: the planes ARE G, B, R
        ycgco: mtrx == 8,
        has_chroma,
        sub_x,
        sub_y,
        kr,
        kb,
    };

    let threads = threads.max(1);
    let mut band = vec![0u8; w * BAND_ROWS.min(h) * 4];
    let mut y0 = 0;
    while y0 < h {
        let rows = BAND_ROWS.min(h - y0);
        let out = &mut band[..w * rows * 4];
        // Whole rows per thread, at least 16 so small bands stay on one.
        let per = rows.div_ceil(threads).max(16);
        if threads == 1 || rows <= per {
            planes.rows(y0, out, render);
        } else {
            std::thread::scope(|scope| {
                for (i, part) in out.chunks_mut(per * w * 4).enumerate() {
                    let planes = &planes;
                    scope.spawn(move || planes.rows(y0 + i * per, part, render));
                }
            });
        }
        sink(y0, out)?;
        y0 += rows;
    }
    Ok((w as u32, h as u32))
}

/// A decoded picture's planes and the conversion of its samples to RGBA.
struct Planes {
    y: *const u8,
    u: *const u8,
    v: *const u8,
    ystride: isize,
    cstride: isize,
    w: usize,
    bpc: u8,
    deep: bool,
    maxv: f32,
    full: bool,
    identity: bool,
    ycgco: bool,
    has_chroma: bool,
    sub_x: usize,
    sub_y: usize,
    kr: f32,
    kb: f32,
}

// SAFETY: the planes are only read, while the picture they point into stays
// referenced (until `picture_rows` returns, after the scoped threads end).
unsafe impl Sync for Planes {}

impl Planes {
    /// Rows `y0..` into `out` (whole rows of RGBA).
    fn rows(&self, y0: usize, out: &mut [u8], render: Render<'_>) {
        let (w, bpc, maxv, full, deep) = (self.w, self.bpc, self.maxv, self.full, self.deep);
        let tone_mapper = matches!(render, Render::Pq(..)).then(pq::ToneMapper::shared);
        let kg = 1.0 - self.kr - self.kb;
        let common =
            matches!(render, Render::Rgba8) && self.has_chroma && !self.identity && !self.ycgco;
        for (dy, row) in out.chunks_exact_mut(w * 4).enumerate() {
            let y = y0 + dy;
            // SAFETY: `y` is a row of the picture and `x < w`, so every read is
            // inside the plane (chroma rows and columns are shifted down).
            unsafe {
                let yrow = self.y.offset(y as isize * self.ystride);
                let crow = (y >> self.sub_y) as isize * self.cstride;
                if common {
                    let planes = [yrow, self.u.offset(crow), self.v.offset(crow)];
                    match (deep, self.sub_x) {
                        (false, 0) => self.ycbcr_row::<false, 0>(planes, row),
                        (false, _) => self.ycbcr_row::<false, 1>(planes, row),
                        (true, 0) => self.ycbcr_row::<true, 0>(planes, row),
                        (true, _) => self.ycbcr_row::<true, 1>(planes, row),
                    }
                    continue;
                }
                for x in 0..w {
                    let yv = sample(yrow, x, deep);
                    let pixel = &mut row[x * 4..x * 4 + 4];
                    if matches!(render, Render::Alpha16) {
                        let alpha = norm_luma(yv, maxv, full, bpc);
                        let bits = (alpha.clamp(0.0, 1.0) * 65535.0).round() as u16;
                        pixel[..2].copy_from_slice(&bits.to_le_bytes());
                        continue;
                    }
                    let rgb = if !self.has_chroma {
                        [norm_luma(yv, maxv, full, bpc); 3]
                    } else {
                        let cx = x >> self.sub_x;
                        let uv = sample(self.u.offset(crow), cx, deep);
                        let vv = sample(self.v.offset(crow), cx, deep);
                        if self.identity {
                            // MC identity: planes are G, B, R at `bpc` bits.
                            [vv as f32 / maxv, yv as f32 / maxv, uv as f32 / maxv]
                        } else {
                            let yn = norm_luma(yv, maxv, full, bpc);
                            let cbn = norm_chroma(uv, maxv, full, bpc);
                            let crn = norm_chroma(vv, maxv, full, bpc);
                            if self.ycgco {
                                // U is Cg and V is Co.
                                let t = yn - cbn;
                                [t + crn, yn + cbn, t - crn]
                            } else {
                                let r = yn + 2.0 * (1.0 - self.kr) * crn;
                                let b = yn + 2.0 * (1.0 - self.kb) * cbn;
                                let g = (yn - self.kr * r - self.kb * b) / kg;
                                [r, g, b]
                            }
                        }
                    };
                    // AVIF associates alpha with RGB code values. Recover
                    // the straight values before the nonlinear PQ EOTF.
                    let rgb = if let Render::Pq(_, Some(alpha)) = render {
                        let a = alpha.at(x, y);
                        if a > 0.0 {
                            rgb.map(|v| v / a)
                        } else {
                            [0.0; 3]
                        }
                    } else {
                        rgb
                    };
                    let [r, g, b] = match tone_mapper {
                        Some(mapper) => mapper.to_srgb(rgb),
                        None => rgb.map(to_u8),
                    };
                    pixel.copy_from_slice(&[r, g, b, 255]);
                }
            }
        }
    }

    /// `rows` for what nearly every photo is: YCbCr with no transfer to undo.
    /// The arithmetic is the general loop's, in steps the compiler vectorizes.
    ///
    /// # Safety
    /// `planes` point to rows of Y, U and V that hold the picture's width.
    unsafe fn ycbcr_row<const DEEP: bool, const SUB_X: usize>(
        &self,
        [y, u, v]: [*const u8; 3],
        out: &mut [u8],
    ) {
        const N: usize = 16;
        let (maxv, full, bpc) = (self.maxv, self.full, self.bpc);
        let kg = 1.0 - self.kr - self.kb;
        for (step, out) in out.chunks_mut(N * 4).enumerate() {
            let (first, count) = (step * N, out.len() / 4);
            let (mut yn, mut cbn, mut crn) = ([0.0; N], [0.0; N], [0.0; N]);
            for (i, yn) in yn[..count].iter_mut().enumerate() {
                *yn = norm_luma(sample(y, first + i, DEEP), maxv, full, bpc);
            }
            for (i, (cbn, crn)) in cbn.iter_mut().zip(&mut crn).take(count).enumerate() {
                let cx = (first + i) >> SUB_X;
                *cbn = norm_chroma(sample(u, cx, DEEP), maxv, full, bpc);
                *crn = norm_chroma(sample(v, cx, DEEP), maxv, full, bpc);
            }
            let mut rgba = [255; N * 4];
            for (i, pixel) in rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                let r = yn[i] + 2.0 * (1.0 - self.kr) * crn[i];
                let b = yn[i] + 2.0 * (1.0 - self.kb) * cbn[i];
                let g = (yn[i] - self.kr * r - self.kb * b) / kg;
                [pixel[0], pixel[1], pixel[2]] = [r, g, b].map(to_u8);
            }
            out.copy_from_slice(&rgba[..count * 4]);
        }
    }
}

/// Read one sample at column `i` from a row pointer: a byte for 8-bit sources, a
/// little-endian `u16` for deep (10/12-bit) ones. Plane bases are 64-aligned and
/// strides are even, so the `u16` read is aligned.
unsafe fn sample(row: *const u8, i: usize, deep: bool) -> u32 {
    if deep {
        *(row as *const u16).add(i) as u32
    } else {
        *row.add(i) as u32
    }
}

/// Normalise a luma sample to `[0,1]` (full range) or studio range.
fn norm_luma(s: u32, maxv: f32, full: bool, bpc: u8) -> f32 {
    if full {
        s as f32 / maxv
    } else {
        let lo = (16u32 << (bpc - 8)) as f32;
        let range = (219u32 << (bpc - 8)) as f32;
        (s as f32 - lo) / range
    }
}

/// Normalise a chroma sample to roughly `[-0.5, 0.5]` around its mid-point.
fn norm_chroma(s: u32, maxv: f32, full: bool, bpc: u8) -> f32 {
    let center = (1u32 << (bpc - 1)) as f32;
    if full {
        (s as f32 - center) / maxv
    } else {
        let range = (224u32 << (bpc - 8)) as f32;
        (s as f32 - center) / range
    }
}

fn to_u8(v: f32) -> u8 {
    (v * 255.0 + 0.5).clamp(0.0, 255.0) as u8
}

/// Luma weights of red and blue for CICP matrix coefficients (ITU-T H.273).
/// One this does not convert is an error, for another decoder to take, rather
/// than a picture in wrong colours.
fn kr_kb(matrix: u32, primaries: u32) -> Result<(f32, f32)> {
    Ok(match matrix {
        0 | 8 => (0.0, 0.0), // GBR and YCgCo do not use them
        1 => (0.2126, 0.0722),
        4 => (0.30, 0.11),
        7 => (0.212, 0.087),
        9 => (0.2627, 0.0593),
        // BT.601, and the default where nothing is said.
        2 | 3 | 5 | 6 => (0.299, 0.114),
        // Derived from the primaries.
        12 => match primaries {
            1 => (0.2126, 0.0722),
            9 => (0.2627, 0.0593),
            12 => (0.2290, 0.0793),
            _ => return Err(DarkError::UnsupportedFormat),
        },
        _ => return Err(DarkError::UnsupportedFormat),
    })
}

/// The colour an image item's `nclx` states, for turning samples into RGB.
#[derive(Clone, Copy)]
struct ContainerColour {
    primaries: u32,
    matrix: u32,
    full_range: bool,
}

impl ContainerColour {
    /// A tile of the primary's grid takes the grid's. `None` without an
    /// `nclx`, and for an alpha item, which has no colour.
    fn of_item(bytes: &[u8], id: u32) -> Option<Self> {
        let of = |id: u32| {
            let props = isobmff::item_properties(bytes, id)?;
            if props.iter().any(|p| p.get(4..8) == Some(b"auxC")) {
                return None;
            }
            props.iter().find_map(|p| match p.get(4..19)? {
                [b'c', b'o', b'l', b'r', b'n', b'c', b'l', b'x', p0, p1, _, _, m0, m1, range] => {
                    Some(Self {
                        primaries: u32::from(u16::from_be_bytes([*p0, *p1])),
                        matrix: u32::from(u16::from_be_bytes([*m0, *m1])),
                        full_range: range & 0x80 != 0,
                    })
                }
                _ => None,
            })
        };
        let primary = isobmff::primary_item_id(bytes)?;
        let in_grid = id != primary
            && isobmff::read_grid(bytes, primary).is_some_and(|g| g.tiles.contains(&id));
        in_grid.then(|| of(primary)).flatten().or_else(|| of(id))
    }
}

/// Rotate a `w×h` buffer of `bpp`-byte pixels by `angle`×90° counter-clockwise
/// (1/2/3), returning `(new_w, new_h, pixels)`.
pub(super) fn rotate(
    w: usize,
    h: usize,
    src: &[u8],
    angle: u8,
    bpp: usize,
) -> (usize, usize, Vec<u8>) {
    let mut dst = vec![0u8; src.len()];
    match angle {
        2 => {
            // 180°: reverse pixel order.
            let n = w * h;
            for i in 0..n {
                let (s, d) = (i * bpp, (n - 1 - i) * bpp);
                dst[d..d + bpp].copy_from_slice(&src[s..s + bpp]);
            }
            (w, h, dst)
        }
        1 | 3 => {
            // 90° CCW (1) or CW (3); the destination is h×w.
            for y in 0..h {
                for x in 0..w {
                    let s = (y * w + x) * bpp;
                    let (dx, dy) = if angle == 1 {
                        (y, w - 1 - x) // counter-clockwise
                    } else {
                        (h - 1 - y, x) // clockwise (= 270° CCW)
                    };
                    let d = (dy * h + dx) * bpp; // dst width = h
                    dst[d..d + bpp].copy_from_slice(&src[s..s + bpp]);
                }
            }
            (h, w, dst)
        }
        _ => (w, h, src.to_vec()),
    }
}

/// Mirror a `w×h` buffer of `bpp`-byte pixels in place: `horizontal` flips
/// left↔right, otherwise top↔bottom.
pub(super) fn flip(w: usize, h: usize, px: &mut [u8], horizontal: bool, bpp: usize) {
    if horizontal {
        for y in 0..h {
            for x in 0..w / 2 {
                let (a, b) = ((y * w + x) * bpp, (y * w + (w - 1 - x)) * bpp);
                for k in 0..bpp {
                    px.swap(a + k, b + k);
                }
            }
        }
    } else {
        for y in 0..h / 2 {
            for x in 0..w {
                let (a, b) = ((y * w + x) * bpp, ((h - 1 - y) * w + x) * bpp);
                for k in 0..bpp {
                    px.swap(a + k, b + k);
                }
            }
        }
    }
}

/// Apply the AVIF/HEIF orientation transform (irot `angle`×90° CCW, then imir)
/// to a buffer of `bpp`-byte pixels, returning the new dimensions and pixels.
pub(super) fn apply_orientation(
    w: usize,
    h: usize,
    px: Vec<u8>,
    angle: u8,
    mirror: Option<u8>,
    bpp: usize,
) -> (u32, u32, Vec<u8>) {
    let (w, h, mut px) = rotate(w, h, &px, angle, bpp);
    if let Some(mode) = mirror {
        flip(w, h, &mut px, mode == 1, bpp); // mode 1 = left↔right, 0 = top↔bottom
    }
    (w as u32, h as u32, px)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A 2×1 RGBA image: pixel0 = A(1,1,1), pixel1 = B(2,2,2).
    fn ab() -> Vec<u8> {
        vec![1, 1, 1, 255, 2, 2, 2, 255]
    }

    #[test]
    fn rotate_ccw_90() {
        // [A B] → column [B; A] (1 wide, 2 tall).
        let (w, h, px) = rotate(2, 1, &ab(), 1, 4);
        assert_eq!((w, h), (1, 2));
        assert_eq!(&px[0..4], &[2, 2, 2, 255]); // top = B
        assert_eq!(&px[4..8], &[1, 1, 1, 255]); // bottom = A
    }

    #[test]
    fn rotate_cw_90() {
        // [A B] → column [A; B].
        let (w, h, px) = rotate(2, 1, &ab(), 3, 4);
        assert_eq!((w, h), (1, 2));
        assert_eq!(&px[0..4], &[1, 1, 1, 255]);
        assert_eq!(&px[4..8], &[2, 2, 2, 255]);
    }

    #[test]
    fn rotate_180() {
        let (w, h, px) = rotate(2, 1, &ab(), 2, 4);
        assert_eq!((w, h), (2, 1));
        assert_eq!(&px[0..4], &[2, 2, 2, 255]); // B then A
        assert_eq!(&px[4..8], &[1, 1, 1, 255]);
    }

    #[test]
    fn flip_horizontal() {
        let mut px = ab();
        flip(2, 1, &mut px, true, 4);
        assert_eq!(&px[0..4], &[2, 2, 2, 255]); // B A
        assert_eq!(&px[4..8], &[1, 1, 1, 255]);
    }

    #[test]
    fn flip_vertical() {
        // column [A; B] flipped top↔bottom → [B; A].
        let mut px = vec![1, 1, 1, 255, 2, 2, 2, 255];
        flip(1, 2, &mut px, false, 4);
        assert_eq!(&px[0..4], &[2, 2, 2, 255]);
        assert_eq!(&px[4..8], &[1, 1, 1, 255]);
    }

    // ── D1 (docs/perf-audit-handoff.md): rav1d's frame limit ────────────────

    const PREMULTIPLIED: &[u8] =
        include_bytes!("../../../tests/fixtures/libavif_premultiplied.avif");
    const GRID_ALPHA: &[u8] =
        include_bytes!("../../../tests/fixtures/color_grid_alpha_nogrid.avif");

    /// Offsets of every `ispe` box's width field.
    fn ispe_fields(b: &[u8]) -> Vec<usize> {
        b.windows(4)
            .enumerate()
            .filter(|(_, w)| *w == b"ispe")
            .map(|(at, _)| at + 8)
            .collect()
    }

    fn set_ispe(b: &mut [u8], field: usize, w: u32, h: u32) {
        b[field..field + 4].copy_from_slice(&w.to_be_bytes());
        b[field + 4..field + 8].copy_from_slice(&h.to_be_bytes());
    }

    fn rows(b: &[u8], id: u32) -> Result<(u32, u32)> {
        decode_item_rows(b, id, 1, &mut |_, _| Ok(()))
    }

    #[test]
    fn frame_limit_is_the_item_size_or_the_cap() {
        let cap = super::super::MAX_DECODE_PIXELS as u32;
        assert_eq!(frame_limit(Some((64, 32))), (2048, true));
        assert_eq!(frame_limit(None), (cap, false), "no ispe: the cap");
        assert_eq!(frame_limit(Some((0, 32))), (cap, false));
        assert_eq!(frame_limit(Some((16384, 16384))), (cap, true), "at the cap");
        assert_eq!(frame_limit(Some((16384, 16385))), (cap, false), "past it");
        assert_eq!(frame_limit(Some((u32::MAX, u32::MAX))), (cap, false));
    }

    #[test]
    fn a_frame_bigger_than_its_ispe_is_refused_by_rav1d() {
        let primary = isobmff::primary_item_id(PREMULTIPLIED).unwrap();
        let (w, h) = rows(PREMULTIPLIED, primary).unwrap();
        // The colour item's ispe says 1×1: rav1d refuses the frame header,
        // so no picture is made (before, the 8-bit path decoded it whole).
        let mut small = PREMULTIPLIED.to_vec();
        let colour = ispe_fields(&small)[0];
        set_ispe(&mut small, colour, 1, 1);
        assert_eq!(
            rows(&small, primary),
            Err(DarkError::Malformed("AVIF frame larger than its ispe"))
        );
        // The reverse, an ispe bigger than the frame, decodes as before.
        let mut big = PREMULTIPLIED.to_vec();
        set_ispe(&mut big, colour, w * 2, h * 2);
        assert_eq!(rows(&big, primary), Ok((w, h)));
    }

    #[test]
    fn the_alpha_item_has_its_own_limit() {
        let Some(PrimaryAlpha::Item(alpha)) = isobmff::primary_alpha(PREMULTIPLIED) else {
            panic!("the sample has one alpha item");
        };
        assert!(rows(PREMULTIPLIED, alpha).is_ok());
        // The alpha item is decoded on its own, against its own (here shared)
        // ispe: shrunk, its frame is refused too.
        let mut b = PREMULTIPLIED.to_vec();
        for f in ispe_fields(PREMULTIPLIED) {
            set_ispe(&mut b, f, 1, 1);
        }
        assert_eq!(
            rows(&b, alpha),
            Err(DarkError::Malformed("AVIF frame larger than its ispe"))
        );
    }

    #[test]
    fn each_grid_tile_is_limited_by_its_size() {
        let primary = isobmff::primary_item_id(GRID_ALPHA).unwrap();
        let grid = isobmff::read_grid(GRID_ALPHA, primary).unwrap();
        let tile = grid.tiles[0];
        let (tw, th) = rows(GRID_ALPHA, tile).unwrap();
        // A tile exactly its size decodes; one pixel smaller in each way is refused.
        let mut b = GRID_ALPHA.to_vec();
        let tile_ispe: Vec<usize> = ispe_fields(&b)
            .into_iter()
            .filter(|&f| b[f..f + 8] == [tw.to_be_bytes(), th.to_be_bytes()].concat()[..])
            .collect();
        assert!(!tile_ispe.is_empty());
        for &f in &tile_ispe {
            set_ispe(&mut b, f, tw - 1, th);
        }
        assert_eq!(
            rows(&b, tile),
            Err(DarkError::Malformed("AVIF frame larger than its ispe"))
        );
    }

    #[test]
    fn past_the_cap_is_too_large_not_damaged() {
        let primary = isobmff::primary_item_id(PREMULTIPLIED).unwrap();
        let mut stream = isobmff::av1c_for_item(PREMULTIPLIED, primary).unwrap_or_default();
        stream.extend_from_slice(&isobmff::extract_item_av1(PREMULTIPLIED, primary).unwrap());
        // A limit of one pixel stands in for the cap.
        let out = decode_obus(&stream, 1, Render::Rgba8, None, 1, &mut |_, _| Ok(()));
        assert_eq!(out, Err(DarkError::TooLarge));
        assert_ne!(out, Err(fail()), "is_damaged reads only fail() as damage");
    }

    const PROGRESSIVE: &[u8] = include_bytes!("../../../tests/fixtures/hayn_progressive_64.avif");
    const SOFA_GRID: &[u8] = include_bytes!("../../../tests/fixtures/sofa_grid1x5_420.avif");

    #[test]
    fn an_ispe_mismatch_is_refused_but_not_called_damaged() {
        // libavif 1.4.2 (avifdec) reads both files, at the ispe's size, so
        // neither is damaged data; DarkLib's decode refuses the layout.
        let mut small = PREMULTIPLIED.to_vec();
        for f in ispe_fields(PREMULTIPLIED) {
            set_ispe(&mut small, f, 1, 1);
        }
        assert!(!is_damaged(&small));
        assert!(decode(&small).is_err());
        assert!(!is_damaged(PREMULTIPLIED));
    }

    #[test]
    fn a_layer_refused_for_size_is_too_large_not_damaged() {
        let primary = isobmff::primary_item_id(PROGRESSIVE).unwrap();
        let mut stream = isobmff::av1c_for_item(PROGRESSIVE, primary).unwrap_or_default();
        stream.extend_from_slice(&isobmff::extract_item_av1(PROGRESSIVE, primary).unwrap());
        let decode_at =
            |limit| decode_obus(&stream, 1, Render::Rgba8, None, limit, &mut |_, _| Ok(()));
        assert_eq!(decode_at(64 * 64), Ok((64, 64)), "the last layer");
        // Room for the 32×32 first layer only: rav1d gives that layer, which
        // is never shown, and the refusal is size, not damage.
        assert_eq!(decode_at(64 * 64 - 1), Err(DarkError::TooLarge));
        assert_eq!(decode_at(32 * 32 - 1), Err(DarkError::TooLarge));
    }

    /// `g` with its grid descriptor's canvas set to `w`×`h`.
    fn with_canvas(b: &[u8], w: u32, h: u32) -> Vec<u8> {
        let primary = isobmff::primary_item_id(b).unwrap();
        let d = isobmff::read_item_by_id(b, primary).unwrap();
        let at = b.windows(d.len()).position(|x| x == d).unwrap();
        let mut out = b.to_vec();
        if d[1] & 1 == 0 {
            out[at + 4..at + 6].copy_from_slice(&(w as u16).to_be_bytes());
            out[at + 6..at + 8].copy_from_slice(&(h as u16).to_be_bytes());
        } else {
            out[at + 4..at + 8].copy_from_slice(&w.to_be_bytes());
            out[at + 8..at + 12].copy_from_slice(&h.to_be_bytes());
        }
        out
    }

    #[test]
    fn cells_must_reach_into_the_canvas() {
        let g = |cols, rows, width, height| isobmff::GridInfo {
            rows,
            cols,
            width,
            height,
            tiles: vec![],
        };
        assert!(cells_fit(&g(2, 2, 100, 100), (50, 50)));
        assert!(
            cells_fit(&g(2, 2, 99, 99), (50, 50)),
            "the last cells cropped"
        );
        assert!(
            !cells_fit(&g(2, 2, 101, 100), (50, 50)),
            "short of the canvas"
        );
        assert!(!cells_fit(&g(3, 1, 100, 50), (50, 50)), "a column past it");
        // 256×256 cells repeating one item over a one-pixel canvas.
        assert!(!cells_fit(&g(256, 256, 1, 1), (64, 64)));
        assert!(!cells_fit(&g(1, 1, 64, 64), (0, 64)));
    }

    #[test]
    fn a_grid_with_cells_past_its_canvas_is_refused_before_decoding_them() {
        let primary = isobmff::primary_item_id(SOFA_GRID).unwrap();
        let grid = isobmff::read_grid(SOFA_GRID, primary).unwrap();
        let cell = grid_cell(SOFA_GRID, &grid, &grid.tiles).expect("a sound grid fits");
        assert!(!is_damaged(SOFA_GRID));
        // The canvas one row of cells shorter: the last row lies past it.
        let (cols, rows) = (grid.cols, grid.rows);
        assert!(rows > 1 || cols > 1);
        let (w, h) = if rows > 1 {
            (grid.width, cell.1 * (rows - 1))
        } else {
            (cell.0 * (cols - 1), grid.height)
        };
        let past = with_canvas(SOFA_GRID, w, h);
        let g = isobmff::read_grid(&past, primary).unwrap();
        assert_eq!(grid_cell(&past, &g, &g.tiles), None);
        assert_eq!(
            decode(&past).map(|_| ()),
            Err(DarkError::Malformed(
                "avif grid: tiles reach past the canvas"
            ))
        );
        assert!(!is_damaged(&past), "a layout, not damaged data");
    }
}
