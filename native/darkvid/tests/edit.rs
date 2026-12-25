//! Lossless video trim and crop (docs/27-VIDEO-RESEARCH.md). The fixtures
//! are frame-numbered videos made by tool/video_research/make_fixtures.sh;
//! what independent players show of the outputs is checked by
//! tool/video_research/check_edit.sh (ffmpeg and AVFoundation), not here.

use std::io::Cursor;

use darkvid::boxes::{u32_at, Node};
use darkvid::compress::{crop_plan, Encoders, VideoCodec};
use darkvid::sps::{self, Codec};
use darkvid::tables;
use darkvid::Error;
use darkvid::{edit, inspect, CropMethod, CropRequest, EditPlan};

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(format!(
        "{}/tests/fixtures/{name}",
        env!("CARGO_MANIFEST_DIR")
    ))
    .unwrap()
}

fn run(src: &[u8], plan: &EditPlan) -> (Vec<u8>, darkvid::EditReport) {
    let mut out = Vec::new();
    let report = edit(&mut Cursor::new(src), &mut out, plan, &mut |_| true).unwrap();
    assert_eq!(report.bytes, out.len() as u64);
    (out, report)
}

/// Top-level boxes: (type, offset, size).
fn top(b: &[u8]) -> Vec<([u8; 4], usize, usize)> {
    let mut v = Vec::new();
    let mut p = 0;
    while p < b.len() {
        let (t, _, s) = darkvid::boxes::header(b, p).unwrap();
        v.push((t, p, s));
        p += s;
    }
    v
}

fn moov(b: &[u8]) -> Node {
    let (_, p, s) = top(b).into_iter().find(|t| &t.0 == b"moov").unwrap();
    Node::parse_box(&b[p..p + s]).unwrap()
}

fn traks(m: &Node) -> Vec<&Node> {
    m.children().iter().filter(|c| &c.typ == b"trak").collect()
}

fn handler(t: &Node) -> [u8; 4] {
    t.path(&[b"mdia", b"hdlr"]).unwrap().payload().unwrap()[8..12]
        .try_into()
        .unwrap()
}

fn video(m: &Node) -> &Node {
    traks(m)
        .into_iter()
        .find(|t| &handler(t) == b"vide")
        .unwrap()
}

fn samples(t: &Node) -> tables::Tables {
    tables::read(t.path(&[b"mdia", b"minf", b"stbl"]).unwrap(), &mut {
        u64::MAX
    })
    .unwrap()
}

fn sample_bytes<'a>(file: &'a [u8], s: &tables::Sample) -> &'a [u8] {
    &file[s.offset as usize..s.offset as usize + s.size as usize]
}

/// (segment, media_time) entries of a track's edit list.
fn elst(t: &Node) -> Vec<(i64, i64)> {
    let p = t.path(&[b"edts", b"elst"]).unwrap().payload().unwrap();
    assert_eq!(p[0], 0, "version 0 for small values");
    (0..u32_at(p, 4).unwrap() as usize)
        .map(|i| {
            (
                u32_at(p, 8 + i * 12).unwrap() as i64,
                u32_at(p, 12 + i * 12).unwrap() as i32 as i64,
            )
        })
        .collect()
}

fn timescale(b: &[u8]) -> u32 {
    if b[0] == 1 {
        u32_at(b, 20).unwrap()
    } else {
        u32_at(b, 12).unwrap()
    }
}

fn mdhd_ts(t: &Node) -> u32 {
    timescale(t.path(&[b"mdia", b"mdhd"]).unwrap().payload().unwrap())
}

const HDR_ENCODERS: Encoders = Encoders {
    avc: true,
    hevc: true,
    hevc_10bit: true,
};

#[test]
fn crop_keeps_pq_when_container_transfer_is_unspecified_or_absent() {
    let original = fixture("hevc_pq_colr_unspecified.mp4");
    let colr = original.windows(8).position(|b| b == b"colrnclx").unwrap();
    assert_eq!(original[colr + 10..colr + 12], [0, 2]);
    let mut absent = original.clone();
    absent[colr..colr + 4].copy_from_slice(b"free");

    for input in [original, absent] {
        let mut info = inspect(&mut Cursor::new(input)).unwrap();
        assert_eq!(info.transfer, 16);
        assert!(info.ten_bit && !info.dolby_vision);
        info.width = 320;
        info.height = 224;
        let (codec, plan) = crop_plan(&info, &HDR_ENCODERS).unwrap();
        assert_eq!(codec, VideoCodec::Hevc);
        assert!(plan.hdr);
    }
}

#[test]
fn explicit_container_transfer_keeps_its_precedence() {
    let mut input = fixture("hevc_pq_colr_unspecified.mp4");
    let colr = input.windows(8).position(|b| b == b"colrnclx").unwrap();
    for (transfer, hdr) in [(1, false), (16, true), (18, true)] {
        input[colr + 11] = transfer;
        let info = inspect(&mut Cursor::new(&input)).unwrap();
        assert_eq!(info.transfer, transfer);
        let (_, plan) = crop_plan(&info, &HDR_ENCODERS).unwrap();
        assert_eq!(plan.hdr, hdr);
    }
}

/// REV-03: PQ signalled only in the H.264 SPS VUI (no `colr`), as FFprobe
/// reads it; a stream that signals nothing is 2; with no SPS to read the
/// transfer is not known (0), not SDR.
#[test]
fn transfer_comes_from_the_h264_sps_and_is_unknown_when_unread() {
    let pq = fixture("avc_pq_no_colr.mp4");
    assert!(!pq.windows(4).any(|b| b == b"colr"));
    assert_eq!(inspect(&mut Cursor::new(&pq)).unwrap().transfer, 16);
    let sdr = inspect(&mut Cursor::new(fixture("video_x264_bf.mp4"))).unwrap();
    assert_eq!(sdr.transfer, 2);
    let mut unread = pq.clone();
    let avcc = unread.windows(4).position(|b| b == b"avcC").unwrap();
    unread[avcc..avcc + 4].copy_from_slice(b"free");
    assert_eq!(inspect(&mut Cursor::new(&unread)).unwrap().transfer, 0);
}

#[test]
fn sdr_still_gets_an_sdr_crop_plan_with_hdr_encoders() {
    for name in ["video_x264_bf.mp4", "video_vt_hevc_rot90.mov"] {
        let info = inspect(&mut Cursor::new(fixture(name))).unwrap();
        let (_, plan) = crop_plan(&info, &HDR_ENCODERS).unwrap();
        assert!(!plan.hdr, "{name}");
    }
}

#[test]
fn inspect_limits_an_overstated_movie_duration_to_playable_tracks() {
    let mut src = fixture("video_x264_bf.mp4");
    let mut original = inspect(&mut Cursor::new(&src)).unwrap();
    assert!(!original.needs_duration_limit);
    let (_, offset, size) = top(&src).into_iter().find(|t| &t.0 == b"moov").unwrap();
    let (_, header, _) = darkvid::boxes::header(&src[offset..offset + size], 0).unwrap();
    let payload = offset + header;
    let mut mvhd = payload;
    while mvhd < offset + size {
        let (typ, header, len) = darkvid::boxes::header(&src, mvhd).unwrap();
        if &typ == b"mvhd" {
            mvhd += header;
            break;
        }
        mvhd += len;
    }
    assert_eq!(src[mvhd], 0);
    let duration = u32_at(&src, mvhd + 16).unwrap();
    src[mvhd + 16..mvhd + 20].copy_from_slice(&(duration * 2).to_be_bytes());

    original.needs_duration_limit = true;
    assert_eq!(inspect(&mut Cursor::new(src)).unwrap(), original);
}

#[test]
fn inspect_reports_the_picture_as_shown() {
    let x = inspect(&mut Cursor::new(fixture("video_x264_bf.mp4"))).unwrap();
    assert_eq!((x.width, x.height, x.rotation), (320, 240, 0));
    assert_eq!(x.codec, "avc1");
    assert!(x.has_audio);
    assert_eq!(x.crop_step, 2);
    assert_eq!(x.frame_us, 33_333);
    assert!((x.fps - 30.0).abs() < 0.01, "{}", x.fps);
    assert!(
        x.video_bitrate > 1_000 && (20_000..48_000).contains(&x.audio_bitrate),
        "{} {}",
        x.video_bitrate,
        x.audio_bitrate
    );
    assert!(!x.ten_bit && !x.dolby_vision);
    assert!(
        (x.duration_us - 3_000_000).abs() < 30_000,
        "{}",
        x.duration_us
    );

    let h = inspect(&mut Cursor::new(fixture("video_vt_hevc_rot90.mov"))).unwrap();
    assert_eq!((h.width, h.height), (240, 320), "portrait as shown");
    assert_eq!(h.rotation, 90);
    assert_eq!(h.codec, "hvc1");
}

#[test]
fn trim_keeps_the_gop_and_hides_it_with_the_edit_list() {
    let src = fixture("video_x264_bf.mp4");
    let plan = EditPlan {
        trim: Some((1_250_000, 2_000_000)),
        crop: None,
        cover: None,
    };
    let (out, report) = run(&src, &plan);
    assert_eq!((report.start_us, report.end_us), (1_250_000, 2_000_000));
    assert_eq!(report.dropped_tracks, 0);

    // moov before mdat, and the result is itself editable.
    let order: Vec<[u8; 4]> = top(&out).iter().map(|t| t.0).collect();
    assert_eq!(order, vec![*b"ftyp", *b"moov", *b"mdat"]);
    let again = inspect(&mut Cursor::new(&out)).unwrap();
    assert!(
        (again.duration_us - 750_000).abs() <= 1_000,
        "{}",
        again.duration_us
    );

    let (m_in, m_out) = (moov(&src), moov(&out));
    let (v_in, v_out) = (video(&m_in), video(&m_out));
    let (t_in, t_out) = (samples(v_in), samples(v_out));
    // The kept video starts at the keyframe before 1.25 s (frame 30, the
    // keyframe at 1.0 s), so it decodes; every byte is the source's.
    assert!(t_out.samples[0].sync);
    let first_in = t_in
        .samples
        .iter()
        .position(|s| sample_bytes(&src, s) == sample_bytes(&out, &t_out.samples[0]))
        .unwrap();
    assert_eq!(first_in, 30);
    for (i, s) in t_out.samples.iter().enumerate() {
        assert_eq!(
            sample_bytes(&out, s),
            sample_bytes(&src, &t_in.samples[first_in + i])
        );
        assert_eq!(
            s.cto,
            t_in.samples[first_in + i].cto,
            "composition offsets kept"
        );
    }
    // Frames 37..59 are shown (1.25 s = frame 37.5 → the frame at 1.233 s is
    // still on screen); the edit list starts at 1.25 s exactly.
    let ts = mdhd_ts(v_out) as i64;
    let mvhd = m_out.child(b"mvhd").unwrap().payload().unwrap();
    let movie_ts = timescale(mvhd) as i64;
    let e = elst(v_out);
    assert_eq!(e.len(), 1);
    assert_eq!(e[0].0, movie_ts * 3 / 4, "750 ms shown");
    // The edit starts at the source's media time for 1.25 s, rebased to
    // the first kept sample.
    let src_media_start = elst(v_in)[0].1;
    assert_eq!(e[0].1 + t_in.samples[30].dts, src_media_start + ts * 5 / 4);

    // Audio: the packets around the interval and one before, shown from 1.25 s.
    let a_out = traks(&m_out)
        .into_iter()
        .find(|t| &handler(t) == b"soun")
        .unwrap();
    let a = samples(a_out);
    let ae = elst(a_out);
    let ats = mdhd_ts(a_out) as i64;
    assert_eq!(ae.len(), 1);
    assert_eq!(ae[0].0, movie_ts * 3 / 4);
    let covered = a.samples.iter().map(|s| s.dur as i64).sum::<i64>() - ae[0].1;
    assert!(covered >= ats * 3 / 4, "audio covers the interval");
    assert!(
        ae[0].1 >= 1024,
        "a packet of pre-roll is kept before the start"
    );
}

#[test]
fn trim_before_an_open_gop_keeps_the_frames_that_lead_it() {
    // AUD-44: the frames shown just before a keyframe are stored after it and
    // need the GOP before. AUD-43: the sound is PCM.
    let src = fixture("video_x265_opengop_pcm.mov");
    let m_in = moov(&src);
    let t_in = samples(video(&m_in));
    let key = (1..).find(|&i| t_in.samples[i].sync).unwrap();
    let shown = |i: usize| t_in.samples[i].pts() - elst(video(&m_in))[0].1;
    assert!(shown(key + 1) < shown(key), "a frame leads the keyframe");
    let ts = mdhd_ts(video(&m_in)) as i64;
    for (at, first) in [(shown(key + 1), 0), (shown(key), key)] {
        let start = (at * 1_000_000 + ts - 1) / ts;
        let (out, _) = run(
            &src,
            &EditPlan {
                trim: Some((start, 2_500_000)),
                crop: None,
                cover: None,
            },
        );
        let m = moov(&out);
        let kept = samples(video(&m));
        assert_eq!(
            sample_bytes(&out, &kept.samples[0]),
            sample_bytes(&src, &t_in.samples[first]),
        );
        let sound = traks(&m)
            .into_iter()
            .find(|t| &handler(t) == b"soun")
            .unwrap();
        let (rows, edit) = (samples(sound), elst(sound));
        assert_eq!(rows.pcm, Some(2));
        let kept: i64 = rows.samples.iter().map(|s| s.dur as i64).sum();
        assert!(edit[0].1 < 2048 && kept - edit[0].1 >= (2_500_000 - start) * 8 / 1000);
    }
}

#[test]
fn trim_end_is_exact_and_durations_match() {
    let src = fixture("video_x264_bf.mp4");
    let (out, report) = run(
        &src,
        &EditPlan {
            trim: Some((0, 1_500_000)),
            crop: None,
            cover: None,
        },
    );
    assert_eq!((report.start_us, report.end_us), (0, 1_500_000));
    let m = moov(&out);
    let movie_ts = timescale(m.child(b"mvhd").unwrap().payload().unwrap()) as i64;
    for t in traks(&m) {
        let e = elst(t);
        assert_eq!(e.last().unwrap().0, movie_ts * 3 / 2);
    }
    // B-frames: the samples needed to show 1.5 s go past frame 45 in decode
    // order; nothing after the next keyframe's group is kept.
    let n = samples(video(&m)).samples.len();
    assert!((45..60).contains(&n), "{n}");
}

/// The app cuts at frame times rounded to a microsecond, and an MP4 of
/// FFmpeg's counts its edits in milliseconds: whichever way both round, the
/// cut shows from the frame asked for to the one before the end.
#[test]
fn a_cut_at_a_frame_shows_neither_the_one_before_nor_an_extra_one() {
    let src = fixture("video_x264_ms.mp4");
    let source = moov(&src);
    let mvhd = source.child(b"mvhd").and_then(Node::payload).unwrap();
    assert_eq!(timescale(mvhd), 1000);
    let track = video(&source);
    let (_, origin) = elst(track)[0];
    let mut pts: Vec<i64> = samples(track).samples.iter().map(|s| s.pts()).collect();
    pts.sort_unstable();
    let ts = i64::from(mdhd_ts(track));
    let us = |i: usize| ((pts[i] - origin) * 2_000_000 + ts).div_euclid(ts * 2);
    for i in 1..pts.len() - 8 {
        let plan = EditPlan {
            trim: Some((us(i), us(i + 7))),
            ..Default::default()
        };
        let (out, _) = run(&src, &plan);
        let m = moov(&out);
        let t = video(&m);
        let (length, from) = *elst(t).last().unwrap();
        let to = from + length * ts / 1000;
        let s = samples(t).samples;
        assert!(s.iter().any(|s| s.pts() == from), "starts on a frame");
        let shown = s
            .iter()
            .filter(|s| s.pts() < to && s.pts() + s.dur as i64 > from);
        let mut shown: Vec<&[u8]> = shown.map(|s| sample_bytes(&out, s)).collect();
        shown.sort_unstable();
        let all = samples(track).samples;
        let wanted = all.iter().filter(|s| pts[i..i + 7].contains(&s.pts()));
        let mut wanted: Vec<&[u8]> = wanted.map(|s| sample_bytes(&src, s)).collect();
        wanted.sort_unstable();
        assert!(shown == wanted, "frame {i}: {} shown", shown.len());
    }
}

#[test]
fn trim_past_the_end_is_clamped_and_outside_is_refused() {
    let src = fixture("video_x264_bf.mp4");
    let (_, report) = run(
        &src,
        &EditPlan {
            trim: Some((2_000_000, 60_000_000)),
            crop: None,
            cover: None,
        },
    );
    assert_eq!(report.start_us, 2_000_000);
    assert!((report.end_us - 3_000_000).abs() < 30_000);
    let err = edit(
        &mut Cursor::new(&src),
        &mut Vec::new(),
        &EditPlan {
            trim: Some((10_000_000, 11_000_000)),
            crop: None,
            cover: None,
        },
        &mut |_| true,
    );
    assert!(matches!(err, Err(Error::Unsupported(_))), "{err:?}");
}

#[test]
fn clean_aperture_crop_leaves_the_stream_alone() {
    let src = fixture("video_x264_bf.mp4");
    let crop = CropRequest {
        x: 100,
        y: 20,
        w: 160,
        h: 120,
        method: CropMethod::CleanAperture,
    };
    let (out, report) = run(
        &src,
        &EditPlan {
            trim: None,
            crop: Some(crop),
            cover: None,
        },
    );
    assert_eq!(report.crop, Some((100, 20, 160, 120)));
    assert_eq!((report.width, report.height), (160, 120));
    let m = moov(&out);
    let v = video(&m);
    let stsd = v
        .path(&[b"mdia", b"minf", b"stbl", b"stsd"])
        .unwrap()
        .payload()
        .unwrap();
    let entry = &stsd[8 + 8..];
    let kids = Node::parse_all(&entry[78..]).unwrap();
    let clap = kids
        .iter()
        .find(|k| &k.typ == b"clap")
        .unwrap()
        .payload()
        .unwrap();
    let f = |i: usize| {
        (
            u32_at(clap, i * 8).unwrap() as i32,
            u32_at(clap, i * 8 + 4).unwrap() as i32,
        )
    };
    assert_eq!(f(0), (160, 1));
    assert_eq!(f(1), (120, 1));
    // Centre offsets: (100 + 80) - 160 = 20 and (20 + 60) - 120 = -40.
    assert_eq!(f(2), (40, 2));
    assert_eq!(f(3), (-80, 2));
    // The SPS window is untouched (no double crop).
    let avcc = kids
        .iter()
        .find(|k| &k.typ == b"avcC")
        .unwrap()
        .payload()
        .unwrap();
    let n = u16::from_be_bytes([avcc[6], avcc[7]]) as usize;
    let w = sps::read_window(Codec::Avc, &avcc[8..8 + n]).unwrap();
    assert_eq!((w.width(), w.height()), (320, 240));
    // Track size follows the aperture; every sample byte is the source's.
    let tk = v.child(b"tkhd").unwrap().payload().unwrap();
    assert_eq!(
        (u32_at(tk, 76).unwrap() >> 16, u32_at(tk, 80).unwrap() >> 16),
        (160, 120)
    );
    let (a, b) = (samples(video(&moov(&src))), samples(v));
    assert_eq!(a.samples.len(), b.samples.len());
    for (x, y) in a.samples.iter().zip(&b.samples) {
        assert_eq!(sample_bytes(&src, x), sample_bytes(&out, y));
    }
    // Cropping the crop composes.
    let again = CropRequest {
        x: 10,
        y: 10,
        w: 100,
        h: 80,
        method: CropMethod::CleanAperture,
    };
    let (out2, r2) = run(
        &out,
        &EditPlan {
            trim: None,
            crop: Some(again),
            cover: None,
        },
    );
    assert_eq!((r2.width, r2.height), (100, 80));
    let i2 = inspect(&mut Cursor::new(&out2)).unwrap();
    assert_eq!((i2.width, i2.height), (100, 80));
}

#[test]
fn parameter_set_crop_on_a_rotated_movie() {
    let src = fixture("video_vt_hevc_rot90.mov");
    // Displayed 240x320 (portrait): keep the left 120 columns and the top
    // 200 rows. Stored 320x240 turned 90° clockwise, so displayed x is
    // stored y measured from the bottom... the engine maps it; the result
    // must show 120x200 and the window must cut the stored picture.
    let crop = CropRequest {
        x: 0,
        y: 0,
        w: 120,
        h: 200,
        method: CropMethod::ParameterSets,
    };
    let (out, report) = run(
        &src,
        &EditPlan {
            trim: None,
            crop: Some(crop),
            cover: None,
        },
    );
    assert_eq!(report.crop, Some((0, 0, 120, 200)));
    let info = inspect(&mut Cursor::new(&out)).unwrap();
    assert_eq!((info.width, info.height, info.rotation), (120, 200, 90));

    let m = moov(&out);
    let v = video(&m);
    let stsd = v
        .path(&[b"mdia", b"minf", b"stbl", b"stsd"])
        .unwrap()
        .payload()
        .unwrap();
    let entry = &stsd[16..];
    // The container takes the cropped (stored) size: Android's MediaStore
    // and gallery size the video from the entry, and stretched the crop
    // when it kept the full size (VID-01).
    assert_eq!(
        (
            u16::from_be_bytes([entry[24], entry[25]]),
            u16::from_be_bytes([entry[26], entry[27]])
        ),
        (200, 120)
    );
    let kids = Node::parse_all(&entry[78..]).unwrap();
    assert!(
        kids.iter().all(|k| &k.typ != b"clap"),
        "no clean aperture with a window"
    );
    let hvcc = kids
        .iter()
        .find(|k| &k.typ == b"hvcC")
        .unwrap()
        .payload()
        .unwrap();
    let mut p = 23;
    let mut window = None;
    for _ in 0..hvcc[22] {
        let typ = hvcc[p] & 0x3f;
        let n = u16::from_be_bytes([hvcc[p + 1], hvcc[p + 2]]);
        p += 3;
        for _ in 0..n {
            let l = u16::from_be_bytes([hvcc[p], hvcc[p + 1]]) as usize;
            if typ == 33 {
                window = Some(sps::read_window(Codec::Hevc, &hvcc[p + 2..p + 2 + l]).unwrap());
            }
            p += 2 + l;
        }
    }
    let w = window.unwrap();
    assert_eq!((w.width(), w.height()), (200, 120));
    // Turned 90° clockwise, the displayed top-left is the stored bottom-left:
    // the left 120 displayed columns are the bottom 120 stored rows, the top
    // 200 displayed rows the left 200 stored columns.
    assert_eq!((w.left, w.top, w.right, w.bottom), (0, 120, 120, 0));
    // Track header: the cropped stored size, and the rotation's translation
    // follows the new stored height when the source had one.
    let tk = v.child(b"tkhd").unwrap().payload().unwrap();
    assert_eq!(
        (u32_at(tk, 76).unwrap() >> 16, u32_at(tk, 80).unwrap() >> 16),
        (200, 120)
    );
    let tx_in = u32_at(
        video(&moov(&src))
            .child(b"tkhd")
            .unwrap()
            .payload()
            .unwrap(),
        64,
    )
    .unwrap() as i32
        >> 16;
    let tx = u32_at(tk, 64).unwrap() as i32 >> 16;
    if tx_in != 0 {
        assert_eq!(tx, 120);
    }
    // Cropping again composes inside the window.
    let again = CropRequest {
        x: 20,
        y: 0,
        w: 100,
        h: 100,
        method: CropMethod::ParameterSets,
    };
    let (out2, _) = run(
        &out,
        &EditPlan {
            trim: None,
            crop: Some(again),
            cover: None,
        },
    );
    let i2 = inspect(&mut Cursor::new(&out2)).unwrap();
    assert_eq!((i2.width, i2.height), (100, 100));
    // A clean aperture on top of a window is refused (one method per file).
    let clap = CropRequest {
        x: 0,
        y: 0,
        w: 50,
        h: 50,
        method: CropMethod::CleanAperture,
    };
    assert!(edit(
        &mut Cursor::new(&out),
        &mut Vec::new(),
        &EditPlan {
            trim: None,
            crop: Some(clap),
            cover: None
        },
        &mut |_| true
    )
    .is_err());
}

#[test]
fn parameter_set_crop_snaps_to_the_chroma_step() {
    let src = fixture("video_x264_bf.mp4");
    let crop = CropRequest {
        x: 3,
        y: 5,
        w: 101,
        h: 77,
        method: CropMethod::ParameterSets,
    };
    let (_, report) = run(
        &src,
        &EditPlan {
            trim: None,
            crop: Some(crop),
            cover: None,
        },
    );
    // Inward to even edges: 4..104 and 6..82.
    assert_eq!(report.crop, Some((4, 6, 100, 76)));
}

#[test]
fn trim_and_crop_together() {
    let src = fixture("video_vt_hevc_rot90.mov");
    let crop = CropRequest {
        x: 20,
        y: 40,
        w: 200,
        h: 200,
        method: CropMethod::CleanAperture,
    };
    let (out, report) = run(
        &src,
        &EditPlan {
            trim: Some((500_000, 2_500_000)),
            crop: Some(crop),
            cover: None,
        },
    );
    assert_eq!((report.width, report.height), (200, 200));
    let info = inspect(&mut Cursor::new(&out)).unwrap();
    assert_eq!((info.width, info.height), (200, 200));
    assert!((info.duration_us - 2_000_000).abs() <= 1_000);
}

#[test]
fn cancel_and_bad_requests() {
    let src = fixture("video_x264_bf.mp4");
    let cancelled = edit(
        &mut Cursor::new(&src),
        &mut Vec::new(),
        &EditPlan {
            trim: Some((0, 1_000_000)),
            crop: None,
            cover: None,
        },
        &mut |_| false,
    );
    assert_eq!(cancelled.unwrap_err(), Error::Cancelled);
    let outside = CropRequest {
        x: 300,
        y: 0,
        w: 100,
        h: 100,
        method: CropMethod::CleanAperture,
    };
    assert!(edit(
        &mut Cursor::new(&src),
        &mut Vec::new(),
        &EditPlan {
            trim: None,
            crop: Some(outside),
            cover: None
        },
        &mut |_| true
    )
    .is_err());
    assert!(edit(
        &mut Cursor::new(&src),
        &mut Vec::new(),
        &EditPlan::default(),
        &mut |_| true
    )
    .is_err());
    // Not an MP4.
    assert!(inspect(&mut Cursor::new(b"\xff\xd8\xff\xe0 not a video".to_vec())).is_err());
}

#[test]
fn parameter_set_crop_states_square_pixels() {
    // A Samsung camera file has no `pasp`; without one Android's
    // MediaMetadataRetriever sizes the frame from the full-width `tkhd` and
    // stretches the crop (VID-01). Stand-in: the fixture with its `pasp`
    // turned into `free`.
    let mut src = fixture("video_x264_bf.mp4");
    let at = src.windows(4).position(|w| w == b"pasp").unwrap();
    src[at..at + 4].copy_from_slice(b"free");
    let crop = CropRequest {
        x: 80,
        y: 0,
        w: 160,
        h: 240,
        method: CropMethod::ParameterSets,
    };
    let (out, _) = run(
        &src,
        &EditPlan {
            trim: None,
            crop: Some(crop),
            cover: None,
        },
    );
    let m = moov(&out);
    let stsd = video(&m)
        .path(&[b"mdia", b"minf", b"stbl", b"stsd"])
        .unwrap()
        .payload()
        .unwrap();
    let kids = Node::parse_all(&stsd[16 + 78..]).unwrap();
    let pasp = kids.iter().find(|k| &k.typ == b"pasp").expect("pasp added");
    assert_eq!(pasp.payload().unwrap(), &[0, 0, 0, 1, 0, 0, 0, 1]);
    // A clean-aperture crop leaves the entry's boxes as they were.
    let clap = CropRequest {
        method: CropMethod::CleanAperture,
        ..crop
    };
    let (out, _) = run(
        &src,
        &EditPlan {
            trim: None,
            crop: Some(clap),
            cover: None,
        },
    );
    let m = moov(&out);
    let stsd = video(&m)
        .path(&[b"mdia", b"minf", b"stbl", b"stsd"])
        .unwrap()
        .payload()
        .unwrap();
    let kids = Node::parse_all(&stsd[16 + 78..]).unwrap();
    assert!(kids.iter().all(|k| &k.typ != b"pasp"));
}

#[test]
fn cover_is_embedded_and_replaced() {
    // VID-02: Samsung Gallery takes an embedded cover as the thumbnail.
    let src = fixture("video_x264_bf.mp4");
    let jpeg = vec![0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 0xff, 0xd9];
    let plan = EditPlan {
        trim: Some((0, 1_000_000)),
        crop: None,
        cover: Some(jpeg.clone()),
    };
    let (out, report) = run(&src, &plan);
    assert!(report.cover);
    let covers = |b: &[u8]| -> Vec<Vec<u8>> {
        let m = moov(b);
        let udta = Node::parse_all(m.child(b"udta").unwrap().payload().unwrap()).unwrap();
        let meta = udta.iter().find(|k| &k.typ == b"meta").unwrap();
        let p = meta.payload().unwrap();
        let kids = Node::parse_all(&p[4..]).unwrap();
        let hdlr = kids.iter().find(|k| &k.typ == b"hdlr").unwrap();
        assert_eq!(&hdlr.payload().unwrap()[8..12], b"mdir");
        let ilst = kids.iter().find(|k| &k.typ == b"ilst").unwrap();
        Node::parse_all(ilst.payload().unwrap())
            .unwrap()
            .iter()
            .filter(|i| &i.typ == b"covr")
            .map(|c| {
                let data = Node::parse_all(c.payload().unwrap()).unwrap();
                let d = data[0].payload().unwrap();
                assert_eq!(&d[..4], &[0, 0, 0, 13], "JPEG type");
                d[8..].to_vec()
            })
            .collect()
    };
    assert_eq!(covers(&out), vec![jpeg]);
    // Editing again with another cover replaces it, not adds a second.
    let other = vec![0xff, 0xd8, 9, 9, 0xff, 0xd9];
    let (out2, _) = run(
        &out,
        &EditPlan {
            trim: None,
            crop: Some(CropRequest {
                x: 0,
                y: 0,
                w: 160,
                h: 240,
                method: CropMethod::ParameterSets,
            }),
            cover: Some(other.clone()),
        },
    );
    assert_eq!(covers(&out2), vec![other]);
}

/// V2: what `inspect` gathers without rows is what the rows give, on files
/// from x264 (B-frames), VideoToolbox and the PQ sample, every track.
#[test]
fn inspect_facts_match_the_rows() {
    for name in [
        "video_x264_bf.mp4",
        "video_vt_hevc_rot90.mov",
        "hevc_pq_colr_unspecified.mp4",
    ] {
        let file = fixture(name);
        let m = moov(&file);
        for t in traks(&m) {
            let stbl = t.path(&[b"mdia", b"minf", b"stbl"]).unwrap();
            let rows = tables::read(stbl, &mut { u64::MAX }).unwrap();
            let facts = tables::facts(stbl, &mut { u64::MAX }).unwrap();
            let of_rows = tables::Facts::of(&rows.samples);
            assert_eq!(
                tables::Facts {
                    group_rows: 0,
                    ..facts
                },
                of_rows,
                "{name}"
            );
            assert!(facts.count > 0, "{name}");
            // The groupings' rows the editor builds, counted without them (VID-48).
            let groups = rows.groupings.len() as u64 + u64::from(rows.dropped_groups);
            assert_eq!(facts.group_rows, groups * facts.count as u64, "{name}");
        }
    }
}

// T1: presentation times from the tables, as ffprobe decodes them
// (tool/video_research/check_frame_times.py compares a wider corpus).
#[test]
fn frame_times_follow_presentation_order_and_the_edit_list() {
    // B-frames: decode order differs, presentation is every 1/30 s.
    let src = fixture("video_x264_bf.mp4");
    let times = darkvid::frame_times(&mut Cursor::new(&src))
        .unwrap()
        .unwrap();
    assert_eq!(times.len(), 90);
    for (i, t) in times.iter().enumerate() {
        assert!((t - i as i64 * 1_000_000 / 30).abs() <= 1, "frame {i}: {t}");
    }
    // A trim hides frames before its media time and past its length; the
    // first shown is at 0.
    let (out, report) = run(
        &src,
        &EditPlan {
            trim: Some((1_000_000, 2_000_000)),
            crop: None,
            cover: None,
        },
    );
    let trimmed = darkvid::frame_times(&mut Cursor::new(&out))
        .unwrap()
        .unwrap();
    assert_eq!(trimmed[0], 0);
    assert_eq!(trimmed.len(), 30, "{report:?}");
    assert!(trimmed.windows(2).all(|w| w[0] < w[1]));
}

#[test]
fn frame_times_leave_a_delayed_track_to_a_decoder() {
    // An empty edit moves ffmpeg's start: not settled by the tables.
    let src = fixture("video_x264_bf.mp4");
    let mut boxes = Node::parse_all(&src).unwrap();
    let moov = boxes.iter_mut().find(|n| &n.typ == b"moov").unwrap();
    let trak = moov
        .children_mut()
        .unwrap()
        .iter_mut()
        .find(|t| &t.typ == b"trak")
        .unwrap();
    let mut elst = vec![0u8, 0, 0, 0, 0, 0, 0, 2];
    elst.extend_from_slice(&500u32.to_be_bytes()); // empty, 0.5 s at 1000
    elst.extend_from_slice(&(-1i32).to_be_bytes());
    elst.extend_from_slice(&[0, 1, 0, 0]);
    elst.extend_from_slice(&3000u32.to_be_bytes());
    elst.extend_from_slice(&0u32.to_be_bytes());
    elst.extend_from_slice(&[0, 1, 0, 0]);
    let children = trak.children_mut().unwrap();
    children.retain(|c| &c.typ != b"edts");
    children.insert(1, Node::container(b"edts", vec![Node::data(b"elst", elst)]));
    let bytes: Vec<u8> = boxes.iter().flat_map(Node::to_bytes).collect();
    assert_eq!(
        darkvid::frame_times(&mut Cursor::new(&bytes)).unwrap(),
        None
    );
}

// ─── VID-50: what only the editor refuses does not stop `inspect` ─────────

/// AUD-63: FFmpeg reads a video that names no matrix as BT.601, and drops the
/// one only the container names from HEVC; players read both as BT.709.
#[test]
fn bt709_the_stream_does_not_say_is_found() {
    let unsaid = |b: &[u8]| darkvid::unsaid_bt709(&mut Cursor::new(b)).unwrap();
    // `name` at `size`, its `colr` with `matrix` or without one.
    let with = |name: &str, size: (u16, u16), matrix: Option<u8>| {
        let src = fixture(name);
        let mut m = moov(&src);
        let traks = m.children_mut().unwrap().iter_mut();
        let trak = traks
            .filter(|t| &t.typ == b"trak")
            .find(|t| &handler(t) == b"vide");
        let stsd = trak
            .unwrap()
            .path_mut(&[b"mdia", b"minf", b"stbl", b"stsd"]);
        let stsd = stsd.unwrap().payload_mut().unwrap();
        let mut entry = stsd.split_off(8);
        entry[32..34].copy_from_slice(&size.0.to_be_bytes());
        entry[34..36].copy_from_slice(&size.1.to_be_bytes());
        let mut children = Node::parse_all(&entry[86..]).unwrap();
        children.retain(|c| &c.typ != b"colr");
        if let Some(matrix) = matrix {
            let nclx = [b"nclx".as_slice(), &[0, 1, 0, 1, 0, matrix, 0]].concat();
            children.push(Node::data(b"colr", nclx));
        }
        entry.truncate(86);
        entry.extend(children.iter().flat_map(Node::to_bytes));
        let len = entry.len() as u32;
        entry[..4].copy_from_slice(&len.to_be_bytes());
        stsd.extend(entry);
        with_moov(&src, &m)
    };
    let (hd, sd) = ((1280, 720), (720, 576));
    for name in ["video_x264_ms.mp4", "video_vt_hevc_rot90.mov"] {
        assert_eq!(unsaid(&with(name, hd, None)), Some(true), "{name}");
        assert_eq!(unsaid(&with(name, hd, Some(2))), Some(true), "{name}");
        assert_eq!(unsaid(&with(name, (720, 1280), None)), Some(true));
        assert_eq!(unsaid(&with(name, sd, None)), Some(false), "{name}");
        assert_eq!(unsaid(&with(name, sd, Some(1))), Some(true), "{name}");
        assert_eq!(unsaid(&with(name, hd, Some(6))), Some(false), "{name}");
    }
    // The stream says BT.2020: that stands whatever the container leaves out.
    let pq = "hevc_pq_colr_unspecified.mp4";
    assert_eq!(unsaid(&with(pq, hd, None)), Some(false));
}

/// AUD-62: Media3 writes a picture that starts after the sound with an empty
/// edit, and a movie header as long as the picture alone. The gap counts, or
/// an encode of such a video is refused as too short.
#[test]
fn the_gap_before_a_late_picture_is_part_of_the_duration() {
    let src = fixture("video_x264_ms.mp4");
    assert_eq!(
        inspect(&mut Cursor::new(&src)).unwrap().duration_us,
        1_000_000
    );
    let mut m = moov(&src);
    let trak = m.child_mut(b"trak").unwrap();
    let edts = trak.child_mut(b"edts").unwrap();
    let elst = edts.child_mut(b"elst").unwrap().payload_mut().unwrap();
    let gap = [&500u32.to_be_bytes()[..], &[0xff; 4], &[0, 1, 0, 0]].concat();
    elst.splice(8..8, gap);
    elst[7] = 2;
    let late = with_moov(&src, &m);
    let facts = inspect(&mut Cursor::new(&late)).unwrap();
    assert_eq!(facts.duration_us, 1_500_000);

    // And a cut to that end keeps the picture to its last frame (AUD-65).
    let cut = |trim| {
        let (out, report) = run(
            &late,
            &EditPlan {
                trim: Some(trim),
                ..Default::default()
            },
        );
        let frames = samples(video(&moov(&out))).samples.len();
        (report.start_us, report.end_us, frames)
    };
    let frames = samples(video(&moov(&src))).samples.len();
    assert_eq!(cut((0, 1_500_000)), (0, 1_500_000, frames));
    assert_eq!(cut((200_000, 1_500_000)), (200_000, 1_500_000, frames));
    assert_eq!(cut((200_000, 1_200_000)).1, 1_200_000);
}

/// `b` with its `moov` (the last box in these fixtures) replaced by `m`.
fn with_moov(b: &[u8], m: &Node) -> Vec<u8> {
    let (_, p, s) = top(b).into_iter().find(|t| &t.0 == b"moov").unwrap();
    assert_eq!(p + s, b.len(), "moov last: sample offsets stay");
    let mut out = b[..p].to_vec();
    out.extend(m.to_bytes());
    out
}

fn video_mut(m: &mut Node) -> &mut Node {
    m.children_mut()
        .unwrap()
        .iter_mut()
        .find(|t| &t.typ == b"trak" && &handler(t) == b"vide")
        .unwrap()
}

/// Apple's software H.264 encoder (the iOS simulator's; AVAssetWriter on
/// macOS 27 with hardware off) writes `stps` for the picture after a filler
/// frame. Its marks are read, and a trim renumbers them for the samples it
/// keeps (fixture: tests/fixtures/README.md).
#[test]
fn vid50_partial_sync_samples_are_read_and_renumbered() {
    let src = fixture("video_apple_sw_stps.mp4");
    let src_tables = samples(video(&moov(&src)));
    let marks = src_tables
        .partial_sync
        .clone()
        .expect("stps in the fixture");
    let marked: Vec<usize> = (0..marks.len()).filter(|&i| marks[i]).collect();
    assert_eq!(
        marked,
        vec![1],
        "the second sample, as AVFoundation wrote it"
    );
    let info = inspect(&mut Cursor::new(&src)).unwrap();
    assert!(info.lossless_edit && !info.lossless_too_long);
    assert_eq!((info.width, info.height), (320, 180));
    assert_eq!(
        darkvid::frame_times(&mut Cursor::new(&src))
            .unwrap()
            .map(|t| t.len()),
        Some(31)
    );

    let (out, _) = run(
        &src,
        &EditPlan {
            trim: Some((0, 500_000)),
            crop: None,
            cover: None,
        },
    );
    let kept = samples(video(&moov(&out)));
    let out_marks = kept
        .partial_sync
        .expect("a kept partial sync sample keeps stps");
    assert_eq!(out_marks.len(), kept.samples.len());
    for (s, &mark) in kept.samples.iter().zip(&out_marks) {
        let bytes = sample_bytes(&out, s);
        let i = src_tables
            .samples
            .iter()
            .position(|o| sample_bytes(&src, o) == bytes)
            .unwrap();
        assert_eq!(mark, marks[i], "sample {i} keeps its mark");
    }
    assert!(inspect(&mut Cursor::new(&out)).unwrap().lossless_edit);
}

/// A box no table here knows: the facts come from the tables known, the
/// editor and the frame index refuse it as before.
#[test]
fn vid50_an_unknown_table_box_stops_the_editor_not_the_facts() {
    let src = fixture("video_apple_sw_stps.mp4");
    let known = inspect(&mut Cursor::new(&src)).unwrap();
    let mut unknown = src.clone();
    let at = unknown.windows(4).position(|w| w == b"stps").unwrap();
    unknown[at..at + 4].copy_from_slice(b"zzzz");
    let info = inspect(&mut Cursor::new(&unknown)).unwrap();
    assert!(!info.lossless_edit && !info.lossless_too_long);
    assert_eq!(
        (
            info.duration_us,
            info.width,
            info.height,
            info.fps,
            info.video_bitrate
        ),
        (
            known.duration_us,
            known.width,
            known.height,
            known.fps,
            known.video_bitrate
        )
    );
    let mut out = Vec::new();
    let plan = EditPlan {
        trim: Some((0, 500_000)),
        crop: None,
        cover: None,
    };
    assert!(matches!(
        edit(&mut Cursor::new(&unknown), &mut out, &plan, &mut |_| true),
        Err(Error::Unsupported("video sample table box"))
    ));
    assert!(darkvid::frame_times(&mut Cursor::new(&unknown)).is_err());
}

/// An SPS this parser cannot read: the entry's size, no transfer known, a
/// crop step of 1; nothing refused.
#[test]
fn vid50_an_unreadable_stream_window_leaves_the_entry_size() {
    let src = fixture("video_x264_bf.mp4");
    let known = inspect(&mut Cursor::new(&src)).unwrap();
    let mut odd = src.clone();
    let avcc = odd.windows(4).position(|w| w == b"avcC").unwrap() + 4;
    let len = u16::from_be_bytes([odd[avcc + 6], odd[avcc + 7]]) as usize;
    let sps = avcc + 8;
    // NAL header, profile, constraints and level stay; the rest reads as
    // an endless Exp-Golomb prefix.
    odd[sps + 4..sps + len].fill(0);
    let info = inspect(&mut Cursor::new(&odd)).unwrap();
    assert_eq!((info.width, info.height), (known.width, known.height));
    assert_eq!((info.crop_step, info.transfer), (1, 0));
    assert!(info.lossless_edit, "a trim does not read the SPS");
}

/// A clean aperture whose centre falls between pixels: its size is the
/// picture's; only a crop would need where it sits.
#[test]
fn vid50_a_clean_aperture_between_pixels_keeps_its_size() {
    let crop = CropRequest {
        x: 100,
        y: 20,
        w: 160,
        h: 120,
        method: CropMethod::CleanAperture,
    };
    let (cropped, _) = run(
        &fixture("video_x264_bf.mp4"),
        &EditPlan {
            trim: None,
            crop: Some(crop),
            cover: None,
        },
    );
    let mut half = cropped.clone();
    let clap = half.windows(4).position(|w| w == b"clap").unwrap() + 4;
    let (n, d) = (
        u32_at(&half, clap + 16).unwrap(),
        u32_at(&half, clap + 20).unwrap(),
    );
    darkvid::boxes::put_u32(&mut half, clap + 16, (n as i32 * 2 + 1) as u32);
    darkvid::boxes::put_u32(&mut half, clap + 20, d * 2);
    let info = inspect(&mut Cursor::new(&half)).unwrap();
    assert_eq!((info.width, info.height), (160, 120));
    let plan = EditPlan {
        trim: None,
        crop: Some(CropRequest {
            x: 0,
            y: 0,
            w: 80,
            h: 60,
            ..crop
        }),
        cover: None,
    };
    assert!(matches!(
        edit(&mut Cursor::new(&half), &mut Vec::new(), &plan, &mut |_| {
            true
        }),
        Err(Error::Unsupported("fractional clean aperture"))
    ));
}

/// Two sample entries for the same picture (clips joined by an editor) give
/// the facts of one; entries for different pictures are still refused.
#[test]
fn vid50_identical_sample_entries_are_read_different_ones_refused() {
    let src = fixture("video_x264_bf.mp4");
    let known = inspect(&mut Cursor::new(&src)).unwrap();
    let twice = |change: &dyn Fn(&mut [u8])| {
        let mut m = moov(&src);
        let stsd = video_mut(&mut m)
            .path_mut(&[b"mdia", b"minf", b"stbl", b"stsd"])
            .unwrap()
            .payload_mut()
            .unwrap();
        let mut entry = stsd[8..].to_vec();
        change(&mut entry);
        stsd.extend(entry);
        darkvid::boxes::put_u32(stsd, 4, 2);
        with_moov(&src, &m)
    };
    let same = inspect(&mut Cursor::new(twice(&|_| {}))).unwrap();
    assert_eq!(
        (
            same.duration_us,
            same.width,
            same.height,
            same.codec,
            same.transfer
        ),
        (
            known.duration_us,
            known.width,
            known.height,
            known.codec.clone(),
            known.transfer
        )
    );
    // The second entry 16 pixels wider (width at byte 24 of the visual
    // entry's fields, after its 8-byte header).
    let wider = twice(&|e| {
        let w = u16::from_be_bytes([e[32], e[33]]) + 16;
        e[32..34].copy_from_slice(&w.to_be_bytes());
    });
    assert!(matches!(
        inspect(&mut Cursor::new(wider)),
        Err(Error::Unsupported("several sample descriptions"))
    ));
}

/// Two shown stretches of one media (cut in QuickTime without re-encoding):
/// `inspect` gives their length, the editor and the frame index leave it.
#[test]
fn vid50_an_edit_list_the_editor_cannot_rewrite_gives_its_length() {
    let src = fixture("video_x264_bf.mp4");
    let mut m = moov(&src);
    let movie_ts = timescale(m.child(b"mvhd").unwrap().payload().unwrap());
    for t in m
        .children_mut()
        .unwrap()
        .iter_mut()
        .filter(|t| &t.typ == b"trak")
    {
        let media_ts = mdhd_ts(t) as i64;
        let mut elst = vec![0, 0, 0, 0, 0, 0, 0, 2];
        // 0.5 s from 0, then 0.75 s from 2 s: 1.25 s in all.
        for (seg, at) in [(movie_ts / 2, 0), (movie_ts * 3 / 4, 2 * media_ts)] {
            elst.extend_from_slice(&seg.to_be_bytes());
            elst.extend_from_slice(&(at as u32).to_be_bytes());
            elst.extend_from_slice(&[0, 1, 0, 0]);
        }
        let kids = t.children_mut().unwrap();
        kids.retain(|n| &n.typ != b"edts");
        kids.insert(1, Node::container(b"edts", vec![Node::data(b"elst", elst)]));
    }
    let odd = with_moov(&src, &m);
    let info = inspect(&mut Cursor::new(&odd)).unwrap();
    assert_eq!(info.duration_us, 1_250_000);
    assert!(!info.lossless_edit && !info.lossless_too_long);
    assert_eq!(darkvid::frame_times(&mut Cursor::new(&odd)).unwrap(), None);
    let plan = EditPlan {
        trim: Some((0, 500_000)),
        crop: None,
        cover: None,
    };
    assert!(matches!(
        edit(&mut Cursor::new(&odd), &mut Vec::new(), &plan, &mut |_| {
            true
        }),
        Err(Error::Unsupported("edit list"))
    ));
}
