//! Direct Rust defect tests for DarkVid issues documented in
//! `docs/37-DEV-AUDIT-REVIEW.md` (`REV-04`, `REV-17a`, `REV-24`).
//!
//! End-to-end `57c0385 (GREEN) -> HEAD (RED)` proofs for `REV-04` and `REV-17a`
//! live in `test_native/dev_audit_regressions_host_test.dart`; `REV-24` is
//! pre-existing. These tests intentionally fail on current `dev` until fixed.

use std::io::Cursor;

use darkvid::boxes::{u32_at, Node};
use darkvid::{tables, Error};

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(format!(
        "{}/tests/fixtures/{name}",
        env!("CARGO_MANIFEST_DIR")
    ))
    .unwrap()
}

fn first_video_trak(boxes: &mut [Node]) -> &mut Node {
    let moov = boxes.iter_mut().find(|n| &n.typ == b"moov").unwrap();
    moov.children_mut()
        .unwrap()
        .iter_mut()
        .find(|t| {
            &t.typ == b"trak"
                && t.path(&[b"mdia", b"hdlr"])
                    .and_then(Node::payload)
                    .is_some_and(|h| &h[8..12] == b"vide")
        })
        .unwrap()
}

/// REV-04 (T1 / VID-43): Without an `edts`/`elst` box, `darkvid::frame_times`
/// must not drop negative-PTS initial frames (`ctts` v1) and return `N - 1`
/// frames shifted relative to FFprobe; it must defer to FFprobe (`Ok(None)`).
#[test]
fn rev04_frame_times_defers_negative_pts_without_edit_list() {
    let src = fixture("video_x264_bf.mp4");
    let mut boxes = Node::parse_all(&src).unwrap();
    let trak = first_video_trak(&mut boxes);
    let children = trak.children_mut().unwrap();
    // Remove `edts` so no edit list trims frame 0.
    children.retain(|c| &c.typ != b"edts");

    let stbl = children
        .iter_mut()
        .find(|c| &c.typ == b"mdia")
        .unwrap()
        .children_mut()
        .unwrap()
        .iter_mut()
        .find(|c| &c.typ == b"minf")
        .unwrap()
        .children_mut()
        .unwrap()
        .iter_mut()
        .find(|c| &c.typ == b"stbl")
        .unwrap();

    // Read sample count and first duration from stts.
    let stts = stbl.path(&[b"stts"]).unwrap().payload().unwrap();
    let stts_entries = u32_at(stts, 4).unwrap() as usize;
    let mut count = 0u32;
    let mut first_dur = 0u32;
    for i in 0..stts_entries {
        let c = u32_at(stts, 8 + i * 8).unwrap();
        let d = u32_at(stts, 12 + i * 8).unwrap();
        if i == 0 {
            first_dur = d;
        }
        count += c;
    }
    assert!(count >= 2 && first_dur > 0);

    // Replace `ctts` with version 1: sample 0 has pts = -first_dur (< 0),
    // remaining samples have cto = -first_dur so sample 1 has pts == 0.
    let mut ctts = vec![1u8, 0, 0, 0];
    ctts.extend_from_slice(&2u32.to_be_bytes());
    ctts.extend_from_slice(&1u32.to_be_bytes());
    ctts.extend_from_slice(&(-(first_dur as i32)).to_be_bytes());
    ctts.extend_from_slice(&(count - 1).to_be_bytes());
    ctts.extend_from_slice(&(-(first_dur as i32)).to_be_bytes());

    let stbl_children = stbl.children_mut().unwrap();
    stbl_children.retain(|c| &c.typ != b"ctts");
    stbl_children.push(Node::data(b"ctts", ctts));

    let bytes: Vec<u8> = boxes.iter().flat_map(Node::to_bytes).collect();
    let result = darkvid::frame_times(&mut Cursor::new(&bytes)).unwrap();
    assert_eq!(
        result,
        None,
        "negative-PTS initial frame with no edit list must defer to FFprobe, got {:?}",
        result.as_ref().map(|v| (v.len(), v.first().copied()))
    );
}

/// REV-17a (T1 / edit): `edit_map` checks only `media_rate_integer == 1` and
/// ignores `media_rate_fraction`, so a 1.5x edit list (`1 + 0x8000/0x10000`)
/// is treated as 1.0x.
#[test]
fn rev17_edit_map_rejects_fractional_media_rate() {
    let src = fixture("video_x264_bf.mp4");
    let mut boxes = Node::parse_all(&src).unwrap();
    let trak = first_video_trak(&mut boxes);
    let elst = trak
        .children_mut()
        .unwrap()
        .iter_mut()
        .find(|c| &c.typ == b"edts")
        .unwrap()
        .children_mut()
        .unwrap()
        .iter_mut()
        .find(|c| &c.typ == b"elst")
        .unwrap();
    // Keep the fixture's valid v0 entry (seg, media_time, rate_integer=1) and
    // change only media_rate_fraction (bytes 18..20) to 0x8000 (1.5x total).
    let darkvid::boxes::Body::Data(ref mut payload) = elst.body else {
        panic!("expected elst data payload");
    };
    assert_eq!(payload[0], 0);
    assert_eq!(&payload[16..18], &[0, 1]);
    payload[18..20].copy_from_slice(&0x8000u16.to_be_bytes());

    let bytes: Vec<u8> = boxes.iter().flat_map(Node::to_bytes).collect();
    let result = darkvid::frame_times(&mut Cursor::new(&bytes)).unwrap();
    assert_eq!(
        result, None,
        "1.5x media_rate (integer=1, fraction=0x8000) must not be accepted as 1.0x"
    );
}

/// REV-24: `stsc` entry `r + 1` with `first_chunk == 0` underflows `x.0 - 1`
/// and panics in debug builds instead of returning `Error::Malformed`.
#[test]
fn rev24_tables_stsc_zero_first_chunk_in_second_entry_returns_malformed() {
    let mut stts = vec![0u8; 16];
    stts[4..8].copy_from_slice(&1u32.to_be_bytes());
    stts[8..12].copy_from_slice(&2u32.to_be_bytes());
    stts[12..16].copy_from_slice(&1000u32.to_be_bytes());

    let mut stsz = vec![0u8; 12];
    stsz[4..8].copy_from_slice(&16u32.to_be_bytes()); // constant size 16
    stsz[8..12].copy_from_slice(&2u32.to_be_bytes()); // 2 samples

    let mut stsc = vec![0u8; 8 + 2 * 12];
    stsc[4..8].copy_from_slice(&2u32.to_be_bytes());
    // Entry 0: first_chunk=1, samples_per_chunk=1, sdi=1
    stsc[8..12].copy_from_slice(&1u32.to_be_bytes());
    stsc[12..16].copy_from_slice(&1u32.to_be_bytes());
    stsc[16..20].copy_from_slice(&1u32.to_be_bytes());
    // Entry 1: first_chunk=0 (invalid!)
    stsc[20..24].copy_from_slice(&0u32.to_be_bytes());
    stsc[24..28].copy_from_slice(&1u32.to_be_bytes());
    stsc[28..32].copy_from_slice(&1u32.to_be_bytes());

    let mut stco = vec![0u8; 16];
    stco[4..8].copy_from_slice(&2u32.to_be_bytes());
    stco[8..12].copy_from_slice(&100u32.to_be_bytes());
    stco[12..16].copy_from_slice(&116u32.to_be_bytes());

    let stbl = Node::container(
        b"stbl",
        vec![
            Node::data(b"stts", stts),
            Node::data(b"stsz", stsz),
            Node::data(b"stsc", stsc),
            Node::data(b"stco", stco),
        ],
    );

    let res = tables::read(&stbl, &mut { 1000 });
    assert!(
        matches!(res, Err(Error::Malformed(_))),
        "expected Err(Malformed) for stsc first_chunk=0, got {res:?}"
    );
}

/// REV-24: `co64` offset near `u64::MAX` overflows `off += size as u64` and
/// panics in debug builds (wraps silently in release) instead of returning
/// `Error::Malformed`.
#[test]
fn rev24_tables_co64_offset_overflow_returns_malformed() {
    let mut stts = vec![0u8; 16];
    stts[4..8].copy_from_slice(&1u32.to_be_bytes());
    stts[8..12].copy_from_slice(&2u32.to_be_bytes());
    stts[12..16].copy_from_slice(&1000u32.to_be_bytes());

    let mut stsz = vec![0u8; 12];
    stsz[4..8].copy_from_slice(&16u32.to_be_bytes()); // constant size 16
    stsz[8..12].copy_from_slice(&2u32.to_be_bytes()); // 2 samples

    let mut stsc = vec![0u8; 20];
    stsc[4..8].copy_from_slice(&1u32.to_be_bytes());
    stsc[8..12].copy_from_slice(&1u32.to_be_bytes());
    stsc[12..16].copy_from_slice(&2u32.to_be_bytes());
    stsc[16..20].copy_from_slice(&1u32.to_be_bytes());

    let mut co64 = vec![0u8; 16];
    co64[4..8].copy_from_slice(&1u32.to_be_bytes());
    co64[8..16].copy_from_slice(&(u64::MAX - 4).to_be_bytes());

    let stbl = Node::container(
        b"stbl",
        vec![
            Node::data(b"stts", stts),
            Node::data(b"stsz", stsz),
            Node::data(b"stsc", stsc),
            Node::data(b"co64", co64),
        ],
    );

    let res = tables::read(&stbl, &mut { 1000 });
    assert!(
        matches!(res, Err(Error::Malformed(_))),
        "expected Err(Malformed) for co64 offset overflow, got {res:?}"
    );
}
