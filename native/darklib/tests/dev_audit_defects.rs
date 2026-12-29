//! Failing (RED) defect tests for DarkLib pre-existing / incomplete-fix items
//! documented in `docs/37-DEV-AUDIT-REVIEW.md` (`REV-09`, `REV-10`, `REV-23`).
//!
//! True `57c0385 (GREEN) -> HEAD (RED)` regressions live separately in
//! `dev_audit_regressions.rs`. Keep these tests fast, deterministic, and zero-OOM.

use std::path::Path;

use darklib::engine::codec::{self, heif_alpha::alpha_stream, region::AvifRegion};
use darklib::engine::error::DarkError;
use darklib::engine::metadata::isobmff;

const AVIF_PROGRESSIVE: &[u8] = include_bytes!("fixtures/hayn_progressive_64.avif");

const AUX_ALPHA_HEVC: &[u8] = b"urn:mpeg:hevc:2015:auxid:1\0";
const AUX_ALPHA_AVIF: &[u8] = b"urn:mpeg:mpegB:cicp:systems:auxiliary:alpha\0";

fn make_box(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + payload.len());
    out.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
    out.extend_from_slice(typ);
    out.extend_from_slice(payload);
    out
}

fn full_box(typ: &[u8; 4], version: u8, flags: u32, payload: &[u8]) -> Vec<u8> {
    let mut body = Vec::with_capacity(4 + payload.len());
    body.push(version);
    body.extend_from_slice(&flags.to_be_bytes()[1..]);
    body.extend_from_slice(payload);
    make_box(typ, &body)
}

fn ispe_box(w: u32, h: u32) -> Vec<u8> {
    let mut p = Vec::with_capacity(8);
    p.extend_from_slice(&w.to_be_bytes());
    p.extend_from_slice(&h.to_be_bytes());
    full_box(b"ispe", 0, 0, &p)
}

fn auxc_box(urn: &[u8]) -> Vec<u8> {
    full_box(b"auxC", 0, 0, urn)
}

fn infe_box(id: u16, typ: &[u8; 4]) -> Vec<u8> {
    let mut p = Vec::with_capacity(8);
    p.extend_from_slice(&id.to_be_bytes());
    p.extend_from_slice(&0u16.to_be_bytes()); // protection_index
    p.extend_from_slice(typ);
    p.push(0); // empty name
    full_box(b"infe", 2, 0, &p)
}

fn iref_single(typ: &[u8; 4], from: u16, to: &[u16]) -> Vec<u8> {
    let mut p = Vec::with_capacity(4 + to.len() * 2);
    p.extend_from_slice(&from.to_be_bytes());
    p.extend_from_slice(&(to.len() as u16).to_be_bytes());
    for &t in to {
        p.extend_from_slice(&t.to_be_bytes());
    }
    make_box(typ, &p)
}

fn ipma_box(entries: &[(u16, &[u8])]) -> Vec<u8> {
    let mut p = Vec::new();
    p.extend_from_slice(&(entries.len() as u32).to_be_bytes());
    for &(id, props) in entries {
        p.extend_from_slice(&id.to_be_bytes());
        p.push(props.len() as u8);
        for &idx in props {
            p.push(idx);
        }
    }
    full_box(b"ipma", 0, 0, &p)
}

/// `iloc` v1 with 4-byte offset and length fields; items are `(id, method, offset, length)`.
fn iloc_v1_box(items: &[(u16, u8, u32, u32)]) -> Vec<u8> {
    let mut p = Vec::new();
    p.push(0x44); // offset_size=4, length_size=4
    p.push(0x00); // base_offset_size=0, index_size=0
    p.extend_from_slice(&(items.len() as u16).to_be_bytes());
    for &(id, method, offset, length) in items {
        p.extend_from_slice(&id.to_be_bytes());
        p.extend_from_slice(&u16::from(method).to_be_bytes());
        p.extend_from_slice(&0u16.to_be_bytes()); // data_reference_index
        p.extend_from_slice(&1u16.to_be_bytes()); // extent_count
        p.extend_from_slice(&offset.to_be_bytes());
        p.extend_from_slice(&length.to_be_bytes());
    }
    full_box(b"iloc", 1, 0, &p)
}

fn grid_descriptor(rows: u8, cols: u8, w: u32, h: u32) -> Vec<u8> {
    let mut d = Vec::with_capacity(12);
    d.push(0); // version
    d.push(1); // flags: 32-bit width/height
    d.push(rows.checked_sub(1).expect("rows >= 1"));
    d.push(cols.checked_sub(1).expect("cols >= 1"));
    d.extend_from_slice(&w.to_be_bytes());
    d.extend_from_slice(&h.to_be_bytes());
    d
}

fn build_container(brand: &[u8; 4], meta_children: &[Vec<u8>], mdat_payload: &[u8]) -> Vec<u8> {
    let mut ftyp_p = Vec::new();
    ftyp_p.extend_from_slice(brand);
    ftyp_p.extend_from_slice(&0u32.to_be_bytes());
    ftyp_p.extend_from_slice(brand);
    ftyp_p.extend_from_slice(b"mif1");
    let ftyp = make_box(b"ftyp", &ftyp_p);

    let mut meta_p = Vec::new();
    for c in meta_children {
        meta_p.extend_from_slice(c);
    }
    let meta = full_box(b"meta", 0, 0, &meta_p);
    let mdat = make_box(b"mdat", mdat_payload);

    let mut file = Vec::with_capacity(ftyp.len() + meta.len() + mdat.len());
    file.extend_from_slice(&ftyp);
    file.extend_from_slice(&meta);
    file.extend_from_slice(&mdat);
    file
}

fn hdlr_pict() -> Vec<u8> {
    let mut p = Vec::new();
    p.extend_from_slice(&0u32.to_be_bytes()); // pre_defined
    p.extend_from_slice(b"pict");
    p.extend_from_slice(&[0u8; 12]);
    p.push(0);
    full_box(b"hdlr", 0, 0, &p)
}

fn pitm_box(id: u16) -> Vec<u8> {
    full_box(b"pitm", 0, 0, &id.to_be_bytes())
}

fn iinf_box(entries: &[Vec<u8>]) -> Vec<u8> {
    let mut p = Vec::new();
    p.extend_from_slice(&(entries.len() as u16).to_be_bytes());
    for e in entries {
        p.extend_from_slice(e);
    }
    full_box(b"iinf", 0, 0, &p)
}

fn iprp_box(ipco_boxes: &[Vec<u8>], ipma_entries: &[(u16, &[u8])]) -> Vec<u8> {
    let mut ipco_p = Vec::new();
    for b in ipco_boxes {
        ipco_p.extend_from_slice(b);
    }
    let ipco = make_box(b"ipco", &ipco_p);
    let ipma = ipma_box(ipma_entries);
    let mut iprp_p = Vec::with_capacity(ipco.len() + ipma.len());
    iprp_p.extend_from_slice(&ipco);
    iprp_p.extend_from_slice(&ipma);
    make_box(b"iprp", &iprp_p)
}

fn synthetic_hvcc_with_vps_len(vps_len: usize) -> Vec<u8> {
    let mut c = vec![0u8; 23];
    c[21] = 0xFF; // lengthSizeMinusOne = 3 (4-byte NAL lengths)
    c[22] = 1; // numOfArrays = 1
    c.push(0x20); // VPS array
    c.extend_from_slice(&1u16.to_be_bytes()); // numNalus = 1
    c.extend_from_slice(&(vps_len as u16).to_be_bytes());
    c.resize(c.len() + vps_len, 0x40);
    make_box(b"hvcC", &c)
}

fn build_oversized_avif_grid(with_missing_tiles: bool) -> Vec<u8> {
    let desc = grid_descriptor(4, 4, 20_000, 20_000);
    let mut iinf_entries = vec![infe_box(1, b"grid")];
    let mut tile_ids = Vec::with_capacity(16);
    let mut ipma_entries: Vec<(u16, &[u8])> = vec![(1, &[1])];
    let mut iloc_items = vec![(1u16, 1u8, 0u32, desc.len() as u32)];
    for i in 0u16..16 {
        let id = 2 + i;
        tile_ids.push(id);
        iinf_entries.push(infe_box(id, b"av01"));
        ipma_entries.push((id, &[2]));
        let offset = if with_missing_tiles { 99_999 } else { 0 };
        iloc_items.push((id, 0, offset, 100));
    }
    let iref = full_box(b"iref", 0, 0, &iref_single(b"dimg", 1, &tile_ids));
    // Property 1: small primary ispe (64x64)
    // Property 2: tile ispe (5000x5000) -> 4*5000 == 20000 passes cells_fit
    let iprp = iprp_box(&[ispe_box(64, 64), ispe_box(5_000, 5_000)], &ipma_entries);
    let meta_children = vec![
        hdlr_pict(),
        pitm_box(1),
        iinf_box(&iinf_entries),
        iref,
        iprp,
        make_box(b"idat", &desc),
        iloc_v1_box(&iloc_items),
    ];
    build_container(b"avif", &meta_children, &[])
}

/// REV-10 (H2 / IMG-58): `heif_alpha::extract_hevc_frames` appends
/// `hvcc_parameter_sets` on every grid cell without charging `budget`, and
/// `heif_alpha::layout` does not enforce `cells_fit`.
#[test]
fn rev10_heif_alpha_grid_hvcc_amplification_is_refused() {
    // 64x64 = 4096 cells of 1x1 on a 1x1 canvas -> violates cells_fit and amplifies hvcC to ~16 MiB.
    let file = heif_alpha_grid_of_one_tile(64, 64, 1, 1);
    let result = alpha_stream(&file);
    assert!(
        result.is_err() || matches!(result, Ok(Some(ref s)) if s.hevc.len() <= file.len() * 4),
        "expected hvcC amplification to be refused or bounded; file={} bytes, result={:?}",
        file.len(),
        result.map(|o| o.map(|s| s.hevc.len()))
    );
}

/// REV-10: a grid that fits its canvas (255x255 cells of 1x1) still may not
/// repeat one item's 4 KiB parameter sets into a ~250 MiB stream.
#[test]
fn rev10_repeated_parameter_sets_on_a_fitting_grid_are_refused() {
    let file = heif_alpha_grid_of_one_tile(255, 255, 255, 255);
    let result = alpha_stream(&file).map(|o| o.map(|s| s.hevc.len()));
    assert!(
        matches!(result, Err(darklib::engine::error::DarkError::TooLarge)),
        "file={} bytes, result={result:?}",
        file.len()
    );
}

/// An alpha `grid` whose every cell names one 1x1 `hvc1` item with a 4 KiB VPS.
fn heif_alpha_grid_of_one_tile(rows: u8, cols: u8, w: u32, h: u32) -> Vec<u8> {
    let hvcc = synthetic_hvcc_with_vps_len(4000);
    let desc = grid_descriptor(rows, cols, w, h);
    let tiles = vec![3u16; rows as usize * cols as usize];

    let mut iref_p = Vec::new();
    iref_p.extend_from_slice(&iref_single(b"auxl", 2, &[1]));
    iref_p.extend_from_slice(&iref_single(b"dimg", 2, &tiles));
    let iref = full_box(b"iref", 0, 0, &iref_p);

    let iprp = iprp_box(
        &[
            ispe_box(1, 1),           // 1: tile size
            auxc_box(AUX_ALPHA_HEVC), // 2: alpha auxC
            hvcc,                     // 3: 4 KiB VPS
            ispe_box(w, h),           // 4: canvas
        ],
        &[(1, &[4]), (2, &[4, 2]), (3, &[1, 3])],
    );
    let iloc = iloc_v1_box(&[(1, 0, 0, 0), (2, 1, 0, desc.len() as u32), (3, 0, 0, 0)]);
    build_container(
        b"heic",
        &[
            hdlr_pict(),
            pitm_box(1),
            iinf_box(&[
                infe_box(1, b"hvc1"),
                infe_box(2, b"grid"),
                infe_box(3, b"hvc1"),
            ]),
            iref,
            iprp,
            make_box(b"idat", &desc),
            iloc,
        ],
        &[],
    )
}

/// REV-09 (D1 / IMG-59): `avif_damaged` must enforce `MAX_DECODE_PIXELS` on the
/// `grid` descriptor canvas even when `ispe` on the primary grid item is small.
#[test]
fn rev09_avif_damaged_caps_grid_canvas_even_when_ispe_is_small() {
    let file = build_oversized_avif_grid(true);
    assert!(
        !codec::avif_damaged(&file),
        "grid canvas 20000x20000 (400 MP) exceeds MAX_DECODE_PIXELS and must not be judged damaged"
    );
}

/// REV-09 (D1 / IMG-59): `avif_damaged` must cap `PrimaryAlpha::Item` dimensions
/// instead of judging an oversized alpha item past `MAX_DECODE_PIXELS`.
#[test]
fn rev09_avif_damaged_caps_oversized_alpha_item() {
    let primary_id = isobmff::primary_item_id(AVIF_PROGRESSIVE).unwrap();
    let primary_bytes = isobmff::read_item_by_id(AVIF_PROGRESSIVE, primary_id).unwrap();
    let (pw, ph) = isobmff::primary_extent(AVIF_PROGRESSIVE).unwrap();
    let av1c_at = AVIF_PROGRESSIVE
        .windows(4)
        .position(|w| w == b"av1C")
        .unwrap()
        - 4;
    let av1c_size =
        u32::from_be_bytes(AVIF_PROGRESSIVE[av1c_at..av1c_at + 4].try_into().unwrap()) as usize;
    let av1c = AVIF_PROGRESSIVE[av1c_at..av1c_at + av1c_size].to_vec();

    let iref = full_box(b"iref", 0, 0, &iref_single(b"auxl", 2, &[1]));
    let iprp = iprp_box(
        &[
            ispe_box(pw, ph),         // 1: valid primary size
            av1c,                     // 2: primary av1C
            ispe_box(20_000, 20_000), // 3: oversized alpha item (400 MP)
            auxc_box(AUX_ALPHA_AVIF), // 4: alpha auxC
        ],
        &[(1, &[1, 2]), (2, &[3, 4])],
    );
    let iloc_placeholder = iloc_v1_box(&[(1, 0, 0, primary_bytes.len() as u32), (2, 0, 99_999, 1)]);
    let base_children = vec![
        hdlr_pict(),
        pitm_box(1),
        iinf_box(&[infe_box(1, b"av01"), infe_box(2, b"av01")]),
        iref,
        iprp,
        iloc_placeholder,
    ];
    let probe = build_container(b"avif", &base_children, &primary_bytes);
    let mdat_data_off = (probe.len() - primary_bytes.len()) as u32;
    let mut children = base_children;
    *children.last_mut().unwrap() = iloc_v1_box(&[
        (1, 0, mdat_data_off, primary_bytes.len() as u32),
        (2, 0, 99_999, 1),
    ]);
    let file = build_container(b"avif", &children, &primary_bytes);

    assert!(
        !codec::avif_damaged(&file),
        "oversized alpha item (400 MP) must not be judged damaged"
    );
}

/// REV-23: `AvifRegion::open_grid` must refuse a `grid` descriptor whose canvas
/// exceeds `MAX_DECODE_PIXELS` even when the primary `ispe` is small.
#[test]
fn rev23_avif_region_open_grid_refuses_canvas_past_decode_cap() {
    let cache = Path::new(env!("CARGO_TARGET_TMPDIR")).join("dev_audit_rev23");
    std::fs::create_dir_all(&cache).unwrap();
    let file = build_oversized_avif_grid(false);
    let res = AvifRegion::open(file, &cache);
    assert!(
        matches!(res, Err(DarkError::TooLarge)),
        "expected TooLarge for 20000x20000 grid canvas, got {}",
        match res {
            Ok(_) => "Ok(AvifRegion)".to_string(),
            Err(e) => format!("Err({e:?})"),
        }
    );
}
