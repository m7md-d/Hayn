//! Hayn ANIM-10: the animated AVIF encoder that replaces flutter_avif's.
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use darklib::api::avif_sequence::{
    encode, encode_pipe, release_pipe, rgb_to_yuv444, AvifSequenceProgress, Settings,
};

const W: u32 = 64;
const H: u32 = 32;

fn settings() -> Settings {
    Settings {
        width: W,
        height: H,
        speed: 8,
        threads: 6,
        min_quantizer: 20,
        max_quantizer: 28,
    }
}

fn dir(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("darklib-avif-seq-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

/// Raw straight-RGBA frames: a gradient that moves, with [alpha] per frame.
fn frames(dir: &Path, alphas: &[u8]) -> Vec<String> {
    alphas
        .iter()
        .enumerate()
        .map(|(f, &a)| {
            let mut rgba = Vec::with_capacity((W * H * 4) as usize);
            for y in 0..H {
                for x in 0..W {
                    rgba.extend_from_slice(&[
                        (x * 4 + f as u32 * 20) as u8,
                        (y * 8) as u8,
                        128,
                        if x < W / 2 { a } else { 255 },
                    ]);
                }
            }
            let path = dir.join(format!("{f}.rgba"));
            std::fs::write(&path, rgba).unwrap();
            path.to_string_lossy().into_owned()
        })
        .collect()
}

/// done, total, finished
type Event = (u32, u32, bool);

struct Ivf {
    fourcc: [u8; 4],
    width: u16,
    height: u16,
    den: u32,
    num: u32,
    frames: u32,
    pts: Vec<u64>,
}

fn read_ivf(path: &Path) -> Ivf {
    let b = std::fs::read(path).unwrap();
    assert_eq!(&b[0..4], b"DKIF");
    assert_eq!(u16::from_le_bytes([b[6], b[7]]), 32);
    let mut pts = Vec::new();
    let mut at = 32;
    while at < b.len() {
        let len = u32::from_le_bytes(b[at..at + 4].try_into().unwrap()) as usize;
        pts.push(u64::from_le_bytes(b[at + 4..at + 12].try_into().unwrap()));
        assert!(len > 0);
        at += 12 + len;
    }
    assert_eq!(at, b.len(), "packets fill the file exactly");
    Ivf {
        fourcc: b[8..12].try_into().unwrap(),
        width: u16::from_le_bytes([b[12], b[13]]),
        height: u16::from_le_bytes([b[14], b[15]]),
        den: u32::from_le_bytes(b[16..20].try_into().unwrap()),
        num: u32::from_le_bytes(b[20..24].try_into().unwrap()),
        frames: u32::from_le_bytes(b[24..28].try_into().unwrap()),
        pts,
    }
}

fn run(frames: &[String], delays: &[u32], d: &Path) -> (Result<(), String>, Vec<Event>) {
    let mut events = Vec::new();
    let result = encode(
        frames,
        delays,
        &settings(),
        &d.join("color.ivf").to_string_lossy(),
        &d.join("alpha.ivf").to_string_lossy(),
        &mut |p: AvifSequenceProgress| {
            events.push((p.done, p.total, p.finished));
            Ok(())
        },
    );
    (result, events)
}

#[test]
fn yuv_follows_libavif_bt601_full_range() {
    let rgba = [
        255, 255, 255, 255, // white
        0, 0, 0, 255, // black
        255, 0, 0, 255, // red
        0, 0, 255, 255, // blue
        128, 128, 128, 0, // grey, transparent: alpha does not touch colour
    ];
    let (mut y, mut u, mut v) = ([0u8; 5], [0u8; 5], [0u8; 5]);
    rgb_to_yuv444(&rgba, &mut y, &mut u, &mut v);
    assert_eq!((y[0], u[0], v[0]), (255, 128, 128));
    assert_eq!((y[1], u[1], v[1]), (0, 128, 128));
    // Y = 0.299·255 = 76.2; Cb = −0.299/1.772·255 + 128 = 85.0;
    // Cr = 0.701/1.402·255 + 128 = 255.5, clamped to 255.
    assert_eq!((y[2], u[2], v[2]), (76, 85, 255));
    // Y = 0.114·255 = 29.1; Cb = 255.5 → 255; Cr = −0.114/1.402·255 + 128 = 107.3.
    assert_eq!((y[3], u[3], v[3]), (29, 255, 107));
    assert_eq!((y[4], u[4], v[4]), (128, 128, 128));
}

/// Colours where libavif's arm64 build (clang fuses multiply-adds) and the
/// same maths unfused round differently; the expected values are that clang
/// build's, from libavif 0.11.1's formula compiled with `-ffp-contract=on`
/// (the unfused value in each comment).
#[test]
fn yuv_rounds_as_libavif_arm64_does() {
    let rgba = [
        0, 62, 229, 255, // Y 63 (unfused 62)
        0, 125, 125, 255, // V 65 (unfused 66)
        68, 68, 9, 255, // U 98 (unfused 99)
    ];
    let (mut y, mut u, mut v) = ([0u8; 3], [0u8; 3], [0u8; 3]);
    rgb_to_yuv444(&rgba, &mut y, &mut u, &mut v);
    assert_eq!((y[0], u[0], v[0]), (63, 222, 83));
    assert_eq!((y[1], u[1], v[1]), (88, 149, 65));
    assert_eq!((y[2], u[2], v[2]), (61, 98, 133));
}

#[test]
fn opaque_frames_still_get_an_alpha_stream_as_libavif_gave() {
    let d = dir("opaque");
    let f = frames(&d, &[255, 255, 255, 255]);
    let (result, events) = run(&f, &[40, 60, 100, 30], &d);
    result.unwrap();
    let ivf = read_ivf(&d.join("color.ivf"));
    assert_eq!(&ivf.fourcc, b"AV01");
    assert_eq!((ivf.width, ivf.height), (W as u16, H as u16));
    assert_eq!((ivf.den, ivf.num), (1000, 1));
    assert_eq!(ivf.frames, 4);
    // Frame starts; packets may come in coding order.
    let pts: BTreeSet<u64> = ivf.pts.iter().copied().collect();
    assert_eq!(pts, BTreeSet::from([0, 40, 100, 200]));
    // libavif writes alpha for every RGBA sequence (write.c).
    let alpha = read_ivf(&d.join("alpha.ivf"));
    assert_eq!(alpha.frames, 4);
    assert_eq!(alpha.pts.iter().copied().collect::<BTreeSet<_>>(), pts);
    // One event per coded frame of the two streams, counting up by one,
    // then the end.
    let expected: Vec<Event> = (1..=8)
        .map(|done| (done, 8, false))
        .chain([(8, 8, true)])
        .collect();
    assert_eq!(events, expected);
}

#[test]
fn transparent_frames_give_an_alpha_stream() {
    let d = dir("alpha");
    let f = frames(&d, &[0, 128, 255]);
    let (result, events) = run(&f, &[50, 50, 50], &d);
    result.unwrap();
    let alpha = read_ivf(&d.join("alpha.ivf"));
    assert_eq!(alpha.frames, 3);
    assert_eq!(
        alpha.pts.iter().copied().collect::<BTreeSet<_>>(),
        BTreeSet::from([0, 50, 100])
    );
    assert_eq!(read_ivf(&d.join("color.ivf")).frames, 3);
    assert_eq!(*events.last().unwrap(), (6, 6, true));
    assert_eq!(events.len(), 7);
}

#[test]
fn bad_input_is_refused() {
    let d = dir("bad");
    let f = frames(&d, &[255, 255]);
    assert!(run(&f, &[50], &d).0.is_err(), "durations must match frames");
    std::fs::write(&f[1], [0u8; 7]).unwrap();
    let err = run(&f, &[50, 50], &d).0.unwrap_err();
    assert!(err.contains("wrong size"), "{err}");
    assert!(run(&[], &[], &d).0.is_err());
}

#[test]
fn a_closed_listener_cancels_the_encode() {
    let d = dir("cancel");
    let f = frames(&d, &[255; 6]);
    let mut calls = 0;
    let result = encode(
        &f,
        &[40; 6],
        &settings(),
        &d.join("color.ivf").to_string_lossy(),
        &d.join("alpha.ivf").to_string_lossy(),
        &mut |_| {
            calls += 1;
            if calls == 2 {
                Err("cancelled: progress listener closed".into())
            } else {
                Ok(())
            }
        },
    );
    assert!(result.unwrap_err().starts_with("cancelled"));
    assert_eq!(calls, 2, "stops at once");
}

/// A named pipe, as FFmpegKit's registerNewFFmpegPipe makes.
fn fifo(d: &Path) -> String {
    let path = d.join("pipe");
    let made = std::process::Command::new("mkfifo")
        .arg(&path)
        .status()
        .unwrap();
    assert!(made.success());
    path.to_string_lossy().into_owned()
}

fn run_pipe(pipe: &str, delay: u32, expected: u32, d: &Path) -> (Result<u32, String>, Vec<Event>) {
    let mut events = Vec::new();
    let result = encode_pipe(
        pipe,
        delay,
        expected,
        &settings(),
        &d.join("pc.ivf").to_string_lossy(),
        &d.join("pa.ivf").to_string_lossy(),
        &mut |p: AvifSequenceProgress| {
            events.push((p.done, p.total, p.finished));
            Ok(())
        },
    );
    (result, events)
}

// M1: the frames FFmpeg writes into a pipe give the same streams, byte for
// byte, as the same frames read from files; the pipe's end is the last
// frame, whatever count was expected.
#[test]
fn piped_frames_encode_as_the_same_frames_from_files() {
    let d = dir("pipe");
    let f = frames(&d, &[255, 255, 200, 255, 0, 255, 255]);
    assert!(run(&f, &[40; 7], &d).0.is_ok());
    let pipe = fifo(&d);
    let writer = {
        let (pipe, f) = (pipe.clone(), f.clone());
        std::thread::spawn(move || {
            let mut out = std::fs::OpenOptions::new().write(true).open(pipe).unwrap();
            for path in f {
                std::io::Write::write_all(&mut out, &std::fs::read(path).unwrap()).unwrap();
            }
        })
    };
    let (result, events) = run_pipe(&pipe, 40, 5, &d);
    writer.join().unwrap();
    assert_eq!(result, Ok(7));
    for (file, piped) in [("color.ivf", "pc.ivf"), ("alpha.ivf", "pa.ivf")] {
        assert!(
            std::fs::read(d.join(file)).unwrap() == std::fs::read(d.join(piped)).unwrap(),
            "{file} differs"
        );
    }
    // More frames than expected: the total follows what was read.
    assert!(events.iter().all(|&(done, total, _)| done <= total));
    assert_eq!(events.last(), Some(&(14, 14, true)));
}

#[test]
fn a_pipe_that_ends_inside_a_frame_fails() {
    let d = dir("pipe-partial");
    let f = frames(&d, &[255, 255]);
    let pipe = fifo(&d);
    let writer = {
        let (pipe, first) = (pipe.clone(), f[0].clone());
        std::thread::spawn(move || {
            let mut out = std::fs::OpenOptions::new().write(true).open(pipe).unwrap();
            let bytes = std::fs::read(first).unwrap();
            std::io::Write::write_all(&mut out, &bytes).unwrap();
            std::io::Write::write_all(&mut out, &bytes[..9]).unwrap();
        })
    };
    let err = run_pipe(&pipe, 40, 2, &d).0.unwrap_err();
    writer.join().unwrap();
    assert!(err.contains("inside a frame"), "{err}");
}

// FFmpeg failed before it opened its output: the reader waiting to open the
// pipe is let go, and reports no frames, not success.
#[test]
fn a_reader_waiting_for_a_writer_that_never_comes_is_let_go() {
    let d = dir("pipe-release");
    let pipe = fifo(&d);
    let reader = {
        let (pipe, d) = (pipe.clone(), d.clone());
        std::thread::spawn(move || run_pipe(&pipe, 40, 2, &d).0)
    };
    std::thread::sleep(std::time::Duration::from_millis(200));
    assert!(!reader.is_finished(), "waits for a writer");
    let start = std::time::Instant::now();
    while !reader.is_finished() {
        release_pipe(pipe.clone());
        assert!(start.elapsed().as_secs() < 5, "still waiting");
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    assert_eq!(reader.join().unwrap(), Err("no frames".into()));
    // Nobody there: returns at once, no file made.
    release_pipe(pipe.clone());
    release_pipe(d.join("none").to_string_lossy().into_owned());
    assert!(!d.join("none").exists());
}

// ANIM-21: a cancel before the reader started left FFmpeg waiting to open its
// output, and the task waiting for FFmpeg.
#[test]
fn a_writer_waiting_for_a_reader_that_never_comes_is_let_go() {
    let d = dir("pipe-release-writer");
    let pipe = fifo(&d);
    let writer = {
        let pipe = pipe.clone();
        std::thread::spawn(move || std::fs::OpenOptions::new().write(true).open(pipe).is_ok())
    };
    std::thread::sleep(std::time::Duration::from_millis(200));
    assert!(!writer.is_finished(), "waits for a reader");
    let start = std::time::Instant::now();
    while !writer.is_finished() {
        release_pipe(pipe.clone());
        assert!(start.elapsed().as_secs() < 5, "still waiting");
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    assert!(writer.join().unwrap());
}

/// Still AVIF bytes as rav1e 0.6.6 wrote them under the same ravif (ANIM-20):
/// a newer encoder must not change the photos the app writes. Under 2×128²
/// pixels ravif uses one tile, so the bytes do not follow the core count.
#[test]
fn still_avif_bytes_are_pinned() {
    use darklib::engine::codec::{encode, Decoded, Target};
    let image = |alpha: bool| Decoded {
        width: 160,
        height: 120,
        rgba: (0..160 * 120u32)
            .flat_map(|i| {
                let (x, y) = (i % 160, i / 160);
                let noise = i.wrapping_mul(2654435761) >> 28;
                let a = if alpha { (x * 255 / 159) as u8 } else { 255 };
                [(x + noise) as u8, (y * 2) as u8, (x * y / 80) as u8, a]
            })
            .collect(),
    };
    let fnv = |bytes: &[u8]| {
        bytes.iter().fold(0xcbf29ce484222325u64, |h, &b| {
            (h ^ b as u64).wrapping_mul(0x100000001b3)
        })
    };
    let mut got = Vec::new();
    for alpha in [false, true] {
        for (quality, depth) in [(40, None), (75, None), (75, Some(8)), (95, None)] {
            let speed = 8; // what the pinned bytes were written at
            let target = Target::AvifAt {
                quality,
                depth,
                speed,
            };
            let bytes = encode(image(alpha), target).unwrap();
            got.push((bytes.len(), fnv(&bytes)));
        }
    }
    assert_eq!(got, PINNED);
}

const PINNED: [(usize, u64); 8] = [
    (573, 16002367095600103475),
    (991, 878029801716996066),
    (971, 8458218486669261640),
    (4321, 15442722163993511547),
    (765, 5153295572554949676),
    (1021, 8431439635864491459),
    (1021, 8431439635864491459),
    (3035, 9859530524706656737),
];
