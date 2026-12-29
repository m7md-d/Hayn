//! Outputs past 4 GB: 64-bit chunk offsets (`co64`) and a 64-bit `mdat`
//! size. The source is virtual (a movie header over zero-filled samples)
//! and the output is counted, not stored, so no gigabytes touch the disk.

use std::io::{self, Read, Seek, SeekFrom, Write};

use darkvid::boxes::{u32_at, u64_at, Node};
use darkvid::{edit, EditPlan};

/// 48 samples of 100 MB: 4.8 GB of media at 1 s each.
const SAMPLES: u32 = 48;
const SIZE: u32 = 100_000_000;

fn full(version: u8, body: &[u8]) -> Vec<u8> {
    let mut v = vec![version, 0, 0, 0];
    v.extend_from_slice(body);
    v
}

fn be(vals: &[u32]) -> Vec<u8> {
    vals.iter().flat_map(|v| v.to_be_bytes()).collect()
}

/// One `avc1` entry, 320x240, without a decoder configuration.
fn stsd() -> Vec<u8> {
    let mut fixed = vec![0u8; 78];
    fixed[7] = 1; // data reference index
    fixed[24..26].copy_from_slice(&320u16.to_be_bytes());
    fixed[26..28].copy_from_slice(&240u16.to_be_bytes());
    full(
        0,
        &[be(&[1]), Node::data(b"avc1", fixed).to_bytes()].concat(),
    )
}

/// ftyp + moov of one video track whose samples start at `data_at`.
fn header(data_at: u64) -> Vec<u8> {
    let mut stco = (SAMPLES).to_be_bytes().to_vec();
    for i in 0..SAMPLES as u64 {
        stco.extend_from_slice(&(data_at + i * SIZE as u64).to_be_bytes());
    }
    let mut stsz = be(&[0, SAMPLES]);
    stsz.extend(be(&vec![SIZE; SAMPLES as usize]));
    let stbl = Node::container(
        b"stbl",
        vec![
            Node::data(b"stsd", stsd()),
            Node::data(b"stts", full(0, &be(&[1, SAMPLES, 1000]))),
            Node::data(b"stsz", full(0, &stsz)),
            Node::data(b"stsc", full(0, &be(&[1, 1, 1, 1]))),
            Node::data(b"co64", full(0, &stco)),
        ],
    );
    let mut tkhd = full(0, &be(&[0, 0, 1, 0, SAMPLES * 1000, 0, 0, 0, 0]));
    // matrix (identity) and size
    tkhd.extend(be(&[
        0x10000,
        0,
        0,
        0,
        0x10000,
        0,
        0,
        0,
        0x4000_0000,
        320 << 16,
        240 << 16,
    ]));
    let mut hdlr = full(0, &be(&[0]));
    hdlr.extend_from_slice(b"vide");
    hdlr.extend_from_slice(&[0; 13]);
    let trak = Node::container(
        b"trak",
        vec![
            Node::data(b"tkhd", tkhd),
            Node::container(
                b"mdia",
                vec![
                    Node::data(b"mdhd", full(0, &be(&[0, 0, 1000, SAMPLES * 1000, 0]))),
                    Node::data(b"hdlr", hdlr),
                    Node::container(b"minf", vec![stbl]),
                ],
            ),
        ],
    );
    let mut mvhd = full(0, &be(&[0, 0, 1000, SAMPLES * 1000]));
    mvhd.extend_from_slice(&[0; 80]);
    let moov = Node::container(b"moov", vec![Node::data(b"mvhd", mvhd), trak]);
    let mut out = Node::data(b"ftyp", b"isom\0\0\0\0isom".to_vec()).to_bytes();
    out.extend(moov.to_bytes());
    out
}

/// The header bytes, then a 64-bit `mdat` of zeros.
struct Virtual {
    head: Vec<u8>,
    len: u64,
    pos: u64,
}

impl Read for Virtual {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = (buf.len() as u64).min(self.len.saturating_sub(self.pos)) as usize;
        let at = self.pos as usize;
        let from_head = self.head.len().saturating_sub(at).min(n);
        buf[..from_head].copy_from_slice(
            &self.head[at.min(self.head.len())..at.min(self.head.len()) + from_head],
        );
        buf[from_head..n].fill(0);
        self.pos += n as u64;
        Ok(n)
    }
}

impl Seek for Virtual {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        self.pos = match to {
            SeekFrom::Start(p) => p,
            SeekFrom::End(d) => (self.len as i64 + d) as u64,
            SeekFrom::Current(d) => (self.pos as i64 + d) as u64,
        };
        Ok(self.pos)
    }
}

/// Keeps the first 1 MB and counts the rest.
#[derive(Default)]
struct Head {
    kept: Vec<u8>,
    total: u64,
}

impl Write for Head {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        let room = (1usize << 20).saturating_sub(self.kept.len()).min(b.len());
        self.kept.extend_from_slice(&b[..room]);
        self.total += b.len() as u64;
        Ok(b.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[test]
fn a_trim_past_4_gb_writes_64_bit_offsets() {
    // Lay out: header, then mdat (16-byte header) with the samples.
    let probe = header(0).len() as u64;
    let head = {
        let mut h = header(probe + 16);
        let total = SAMPLES as u64 * SIZE as u64 + 16;
        h.extend_from_slice(&1u32.to_be_bytes());
        h.extend_from_slice(b"mdat");
        h.extend_from_slice(&total.to_be_bytes());
        h
    };
    let len = head.len() as u64 + SAMPLES as u64 * SIZE as u64;
    let mut src = Virtual { head, len, pos: 0 };
    let mut dst = Head::default();
    // Keep 1 s .. 46 s: 45 samples, 4.5 GB.
    let plan = EditPlan {
        trim: Some((1_000_000, 46_000_000)),
        crop: None,
        cover: None,
    };
    let r = edit(&mut src, &mut dst, &plan, &mut |_| true).unwrap();
    assert_eq!((r.start_us, r.end_us), (1_000_000, 46_000_000));
    assert_eq!(r.bytes, dst.total);

    // moov, then a 64-bit mdat holding exactly the kept samples.
    let b = &dst.kept;
    let mut p = 0;
    let mut moov = None;
    let mut mdat = None;
    while p + 8 <= b.len() && mdat.is_none() {
        let (t, _, s) = match darkvid::boxes::header(b, p) {
            Ok(h) => h,
            Err(_) => {
                // mdat runs past the kept bytes: read its header by hand.
                assert_eq!(&b[p + 4..p + 8], b"mdat");
                assert_eq!(u32_at(b, p), Some(1), "64-bit size");
                mdat = Some((p, u64_at(b, p + 8).unwrap()));
                break;
            }
        };
        if &t == b"moov" {
            moov = Some(Node::parse_box(&b[p..p + s]).unwrap());
        }
        p += s;
    }
    let (mdat_at, mdat_size) = mdat.unwrap();
    assert_eq!(mdat_size, 45 * SIZE as u64 + 16);
    assert_eq!(dst.total, mdat_at as u64 + mdat_size);
    let moov = moov.unwrap();
    let stbl = moov.path(&[b"trak", b"mdia", b"minf", b"stbl"]).unwrap();
    assert!(stbl.child(b"stco").is_none());
    let co64 = stbl.child(b"co64").unwrap().payload().unwrap();
    assert_eq!(u32_at(co64, 4), Some(45));
    let first = u64_at(co64, 8).unwrap();
    assert_eq!(first, mdat_at as u64 + 16);
    let last = u64_at(co64, 8 + 44 * 8).unwrap();
    assert_eq!(last, first + 44 * SIZE as u64);
    assert!(last > u32::MAX as u64);
}

#[test]
fn a_cancel_stops_a_long_run_within_one_buffer() {
    // C1: one contiguous run of 4.5 GB. Before, the cancel was asked only
    // after the whole run was copied.
    let probe = header(0).len() as u64;
    let head = {
        let mut h = header(probe + 16);
        let total = SAMPLES as u64 * SIZE as u64 + 16;
        h.extend_from_slice(&1u32.to_be_bytes());
        h.extend_from_slice(b"mdat");
        h.extend_from_slice(&total.to_be_bytes());
        h
    };
    let len = head.len() as u64 + SAMPLES as u64 * SIZE as u64;
    let mut src = Virtual { head, len, pos: 0 };
    let mut dst = Head::default();
    let plan = EditPlan {
        trim: Some((1_000_000, 46_000_000)),
        crop: None,
        cover: None,
    };
    let mut calls = 0;
    let r = edit(&mut src, &mut dst, &plan, &mut |_| {
        calls += 1;
        calls < 3
    });
    assert_eq!(r.unwrap_err(), darkvid::Error::Cancelled);
    assert_eq!(calls, 3, "no call after the cancel");
    // The header, then two 1 MiB buffers (the first call is before writing).
    assert!(dst.total < 3 << 20, "{} bytes written", dst.total);
}

#[test]
fn a_cancel_before_writing_writes_nothing() {
    let src = header(0);
    let len = src.len() as u64;
    let mut dst = Head::default();
    let r = edit(
        &mut Virtual {
            head: src,
            len,
            pos: 0,
        },
        &mut dst,
        &EditPlan {
            trim: Some((1_000_000, 2_000_000)),
            crop: None,
            cover: None,
        },
        &mut |_| false,
    );
    assert_eq!(r.unwrap_err(), darkvid::Error::Cancelled);
    assert_eq!(dst.total, 0);
}
