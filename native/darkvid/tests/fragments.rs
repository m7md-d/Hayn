use std::io::Cursor;

use darkvid::boxes::{header, put_u32, u32_at, Node};
use darkvid::{edit, inspect, EditPlan, Error};

fn words(values: &[u32]) -> Vec<u8> {
    values
        .iter()
        .flat_map(|value| value.to_be_bytes())
        .collect()
}

fn fragments(absolute: bool, invalid_offset: bool, decode_gap: bool) -> Vec<u8> {
    let reference = include_bytes!("fixtures/video_x264_bf.mp4");
    let mut movie = Node::parse_all(reference)
        .unwrap()
        .into_iter()
        .find(|node| &node.typ == b"moov")
        .unwrap();
    let children = movie.children_mut().unwrap();
    children.retain(|node| matches!(&node.typ, b"mvhd" | b"trak"));
    let mut video = children.remove(1);
    children.truncate(1);
    let mvhd = children[0].payload_mut().unwrap();
    put_u32(mvhd, 12, 1000);
    put_u32(mvhd, 16, 0);
    video
        .children_mut()
        .unwrap()
        .retain(|node| &node.typ != b"edts");
    let id = u32_at(video.child(b"tkhd").unwrap().payload().unwrap(), 12).unwrap();
    put_u32(
        video.child_mut(b"tkhd").unwrap().payload_mut().unwrap(),
        20,
        0,
    );
    let mdhd = video
        .path_mut(&[b"mdia", b"mdhd"])
        .unwrap()
        .payload_mut()
        .unwrap();
    put_u32(mdhd, 12, 1000);
    put_u32(mdhd, 16, 0);
    let stbl = video.path_mut(&[b"mdia", b"minf", b"stbl"]).unwrap();
    let tables = stbl.children_mut().unwrap();
    tables.retain(|node| &node.typ == b"stsd");
    for typ in [b"stts", b"stsc", b"stco"] {
        tables.push(Node::data(typ, words(&[0, 0])));
    }
    tables.push(Node::data(b"stsz", words(&[0, 0, 0])));
    children.push(video);
    children.push(Node::container(
        b"mvex",
        vec![Node::data(b"trex", words(&[0, id, 1, 500, 0, 0x10000]))],
    ));

    let mut out = movie.to_bytes();
    for part in 0..2u32 {
        let mut tfhd = words(&[if absolute { 0x11 } else { 0x020010 }, id]);
        if absolute {
            tfhd.extend_from_slice(&(out.len() as u64).to_be_bytes());
        }
        tfhd.extend_from_slice(&4u32.to_be_bytes());
        let dts = part * if decode_gap { 1500 } else { 1000 };
        let tfdt = if absolute {
            words(&[0x01000000, 0, dts])
        } else {
            words(&[0, dts])
        };
        // The first sample of each run is a sync sample. In version 1 the
        // second picture is presented before its decode time.
        let trun = words(&[
            if absolute { 0x01000805 } else { 0x805 },
            2,
            0,
            0,
            0,
            if absolute { (-100i32) as u32 } else { 0 },
        ]);
        let mut moof = Node::container(
            b"moof",
            vec![Node::container(
                b"traf",
                vec![
                    Node::data(b"tfhd", tfhd),
                    Node::data(b"tfdt", tfdt),
                    Node::data(b"trun", trun),
                ],
            )],
        );
        let base = if invalid_offset {
            0
        } else {
            moof.size() as u32 + 8
        };
        put_u32(
            moof.path_mut(&[b"traf", b"trun"])
                .unwrap()
                .payload_mut()
                .unwrap(),
            8,
            base,
        );
        moof.write(&mut out);
        Node::data(b"mdat", vec![part as u8 + 1; 8]).write(&mut out);
    }
    out
}

#[test]
fn reads_both_fragment_addressing_modes_and_trims_across_fragments() {
    for absolute in [false, true] {
        let input = fragments(absolute, false, false);
        let facts = inspect(&mut Cursor::new(&input)).unwrap();
        assert_eq!(
            facts.duration_us,
            if absolute { 1_900_000 } else { 2_000_000 }
        );
        assert_eq!(facts.fps, 2.0);
        let mut out = Vec::new();
        let report = edit(
            &mut Cursor::new(&input),
            &mut out,
            &EditPlan {
                trim: Some((500_000, 1_500_000)),
                ..EditPlan::default()
            },
            &mut |_| true,
        )
        .unwrap();
        assert_eq!((report.start_us, report.end_us), (500_000, 1_500_000));
        if absolute {
            // At 1.4s the fourth sample is shown despite its 1.5s DTS.
            assert!(out.ends_with(&[1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2]));
        } else {
            assert!(out.ends_with(&[1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2]));
        }
        let (_, _, first) = header(&out, 0).unwrap();
        assert_eq!(&header(&out, first).unwrap().0, b"mdat");
        assert_eq!(
            inspect(&mut Cursor::new(out)).unwrap().duration_us,
            1_000_000
        );
    }
}

#[test]
fn rejects_fragment_samples_outside_mdat_and_discontinuous_decode_time() {
    assert!(matches!(
        inspect(&mut Cursor::new(fragments(false, true, false))),
        Err(Error::Malformed(_))
    ));
    assert!(matches!(
        inspect(&mut Cursor::new(fragments(false, false, true))),
        Err(Error::Unsupported(_))
    ));
}

#[test]
fn frame_times_leave_a_fragmented_file_to_a_decoder() {
    // T1: fragments are not read for the frame index.
    let file = fragments(false, false, false);
    assert_eq!(darkvid::frame_times(&mut Cursor::new(&file)).unwrap(), None);
}
