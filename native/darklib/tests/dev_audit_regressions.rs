//! Regression test for `REV-06` (`H2` / `IMG-58`) documented in
//! `docs/37-DEV-AUDIT-REVIEW.md`.
//!
//! Verified GREEN on commit `57c03850467d691ef0429da2a3029c36660379a0` and RED
//! on current `HEAD` because `heif_alpha::extract_hevc_frames` charges a single
//! `b.len()` budget per grid cell without deduplicating repeated tile IDs.

use darklib::engine::codec::heif_alpha::alpha_stream;

const HEIC_ALPHA: &[u8] = include_bytes!("fixtures/apple_heic_alpha.heic");
const AUX_ALPHA_HEVC: &[u8] = b"urn:mpeg:hevc:2015:auxid:1\0";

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

fn find_second_hvcc(bytes: &[u8]) -> Vec<u8> {
    let first = bytes.windows(4).position(|w| w == b"hvcC").unwrap();
    let second = bytes[first + 4..]
        .windows(4)
        .position(|w| w == b"hvcC")
        .unwrap()
        + first
        + 4;
    let at = second - 4;
    let size = u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap()) as usize;
    bytes[at..at + size].to_vec()
}

/// REV-06 (H2 / IMG-58): A valid HEIF alpha grid whose `dimg` list repeats the
/// same `hvc1` tile item (common for uniform opaque/transparent tiles) must not
/// be rejected when `sum(tile lengths) > file.len()`.
#[test]
fn rev06_heif_alpha_grid_with_deduplicated_tiles_is_accepted() {
    let hvcc = find_second_hvcc(HEIC_ALPHA);
    let alpha_idr = &HEIC_ALPHA[HEIC_ALPHA.len() - 47..];
    // 16x16 = 256 cells referencing one 64x48 tile (tile payload * 256 = 12,032 B >> file size).
    let desc = grid_descriptor(16, 16, 16 * 64, 16 * 48);
    let repeated_tiles = vec![3u16; 256];

    let mut iref_p = Vec::new();
    iref_p.extend_from_slice(&iref_single(b"auxl", 2, &[1]));
    iref_p.extend_from_slice(&iref_single(b"dimg", 2, &repeated_tiles));
    let iref = full_box(b"iref", 0, 0, &iref_p);

    let iprp = iprp_box(
        &[
            ispe_box(16 * 64, 16 * 48), // 1: primary/canvas
            ispe_box(64, 48),           // 2: tile size
            auxc_box(AUX_ALPHA_HEVC),   // 3: alpha auxC
            hvcc,                       // 4: real HEVC hvcC
        ],
        &[(1, &[1]), (2, &[1, 3]), (3, &[2, 4])],
    );

    // Measure mdat payload offset with placeholder iloc of same length.
    let iloc_placeholder = iloc_v1_box(&[(1, 0, 0, 0), (2, 1, 0, desc.len() as u32), (3, 0, 0, 0)]);
    let base_children = vec![
        hdlr_pict(),
        pitm_box(1),
        iinf_box(&[
            infe_box(1, b"hvc1"),
            infe_box(2, b"grid"),
            infe_box(3, b"hvc1"),
        ]),
        iref.clone(),
        iprp.clone(),
        make_box(b"idat", &desc),
        iloc_placeholder,
    ];
    let probe = build_container(b"heic", &base_children, alpha_idr);
    let mdat_data_off = (probe.len() - alpha_idr.len()) as u32;

    let iloc = iloc_v1_box(&[
        (1, 0, mdat_data_off, alpha_idr.len() as u32),
        (2, 1, 0, desc.len() as u32),
        (3, 0, mdat_data_off, alpha_idr.len() as u32),
    ]);
    let mut children = base_children;
    *children.last_mut().unwrap() = iloc;
    let file = build_container(b"heic", &children, alpha_idr);
    assert!(
        256 * alpha_idr.len() > file.len(),
        "test setup must exceed file.len() across repeated cells"
    );

    let stream = alpha_stream(&file)
        .expect("deduplicated valid HEIF alpha grid must not fail H2 budget")
        .expect("HEIF has alpha");
    assert_eq!(stream.frames, 256);
    assert_eq!((stream.width, stream.height), (64, 48));
}
