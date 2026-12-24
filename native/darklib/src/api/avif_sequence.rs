//! Animated AVIF frames encoded with rav1e one at a time (Hayn ANIM-10), so
//! the encode reports real progress and holds one source frame at a time.
//! It reproduces what flutter_avif (libavif 0.11.1 with rav1e) did, except
//! that each frame is split into tiles coded at once (ANIM-20): 8-bit
//! 4:4:4, full range, BT.601 coefficients from straight RGBA with libavif's
//! float maths, signalled as libavif's default image does (all unspecified),
//! the alpha plane as a separate 4:0:0 full-range stream, and libavif's
//! quantizer and speed mapping. libavif writes that alpha stream for every
//! sequence from RGBA, opaque or not (write.c: a later frame may fade in), so
//! this does too. The packets go to two IVF files (colour, alpha) that FFmpeg
//! muxes into the AVIF sequence; IVF is only that hand-over, deleted after the
//! mux.
use std::fs::File;
use std::io::{BufWriter, Read, Seek, SeekFrom, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, sync_channel, Receiver, Sender};

use rav1e::prelude::*;

use crate::frb_generated::StreamSink;

/// Progress of [encode_avif_sequence]: coded frames out of the two encoders
/// (colour and alpha) so far, of twice the frame count. rav1e holds a window
/// of frames before it codes any, so these come during the reading and the
/// final flush alike; one event per coded frame.
pub struct AvifSequenceProgress {
    pub done: u32,
    pub total: u32,
    /// The last event: both IVF files are complete.
    pub finished: bool,
}

/// Encodes the straight-RGBA frames in [frames] (one raw file each,
/// `width * height * 4` bytes) into [color_ivf], and their alpha into
/// [alpha_ivf]. [delays_ms] are the frame
/// durations; the IVF time base is milliseconds. [threads] is also how many
/// tiles a frame is split into, so it decides the output. Quantizers are
/// libavif's 0..=63. Fails on a frame of the wrong size or bad settings. When the
/// listener on [sink] has gone (cancelled), stops and returns without an
/// error: nobody is waiting for it, and the bridge would raise it unhandled.
#[allow(clippy::too_many_arguments)]
pub fn encode_avif_sequence(
    frames: Vec<String>,
    width: u32,
    height: u32,
    delays_ms: Vec<u32>,
    speed: u8,
    threads: u32,
    min_quantizer: u8,
    max_quantizer: u8,
    color_ivf: String,
    alpha_ivf: String,
    sink: StreamSink<AvifSequenceProgress>,
) -> Result<(), String> {
    let settings = Settings {
        width,
        height,
        speed,
        threads,
        min_quantizer,
        max_quantizer,
    };
    left_unheard(encode(
        &frames,
        &delays_ms,
        &settings,
        &color_ivf,
        &alpha_ivf,
        &mut |p| sink.add(p).map_err(|_| CANCELLED.to_string()),
    ))
}

/// [encode_avif_sequence] from a named pipe: FFmpeg writes the straight-RGBA
/// frames into [pipe] one after another, and each is encoded as it arrives,
/// so neither side holds more than a frame (Hayn M1, ANIM-16). Every frame
/// lasts [delay_ms]. [expected_frames] is only the progress total; the
/// pipe's end is the last frame, and the last event's `total` is twice the
/// frames coded. A partial frame at the end is a failure. Blocks until a
/// writer opens [pipe]: one that never will is let go by [release_pipe].
#[allow(clippy::too_many_arguments)]
pub fn encode_avif_sequence_pipe(
    pipe: String,
    width: u32,
    height: u32,
    delay_ms: u32,
    expected_frames: u32,
    speed: u8,
    threads: u32,
    min_quantizer: u8,
    max_quantizer: u8,
    color_ivf: String,
    alpha_ivf: String,
    sink: StreamSink<AvifSequenceProgress>,
) -> Result<(), String> {
    let settings = Settings {
        width,
        height,
        speed,
        threads,
        min_quantizer,
        max_quantizer,
    };
    left_unheard(
        encode_pipe(
            &pipe,
            delay_ms,
            expected_frames,
            &settings,
            &color_ivf,
            &alpha_ivf,
            &mut |p| sink.add(p).map_err(|_| CANCELLED.to_string()),
        )
        .map(|_| ()),
    )
}

/// Lets go of whoever is waiting to open [path] for another end that may
/// never come: a reader when FFmpeg ended before opening its output, FFmpeg
/// when the reader never started. It opens and closes both ends once, without
/// waiting. One that starts to wait after that needs another call (ANIM-21).
pub fn release_pipe(path: String) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        #[cfg(any(target_os = "macos", target_os = "ios"))]
        const O_NONBLOCK: i32 = 0x0004;
        #[cfg(not(any(target_os = "macos", target_os = "ios")))]
        const O_NONBLOCK: i32 = 0o4000;
        // No pipe (ENOENT): nobody to let go.
        let _ = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(O_NONBLOCK)
            .open(path);
    }
    #[cfg(not(unix))]
    let _ = path;
}

const CANCELLED: &str = "cancelled: progress listener closed";
const NO_FRAMES: &str = "no frames";

/// Not a failure the bridge should raise, since its future is not awaited:
/// the encode stopped because its listener went away, or its pipe ended with
/// nothing in it, as a cancel leaves it (ANIM-21). The listener hears no
/// last event then, which the app takes as a failure unless it cancelled.
fn left_unheard(result: Result<(), String>) -> Result<(), String> {
    match result {
        Err(e) if e == CANCELLED || e == NO_FRAMES => Ok(()),
        other => other,
    }
}

#[flutter_rust_bridge::frb(ignore)]
/// The encoder settings, as libavif received them.
pub struct Settings {
    pub width: u32,
    pub height: u32,
    pub speed: u8,
    pub threads: u32,
    pub min_quantizer: u8,
    pub max_quantizer: u8,
}

#[flutter_rust_bridge::frb(ignore)]
/// [encode_avif_sequence] without the bridge, for tests and other callers.
#[doc(hidden)]
pub fn encode(
    frames: &[String],
    delays_ms: &[u32],
    settings: &Settings,
    color_ivf: &str,
    alpha_ivf: &str,
    progress: &mut dyn FnMut(AvifSequenceProgress) -> Result<(), String>,
) -> Result<(), String> {
    if frames.is_empty() || frames.len() != delays_ms.len() || frames.len() > u32::MAX as usize {
        return Err("invalid AVIF sequence settings".into());
    }
    check(settings)?;
    // Frame start times in milliseconds: the IVF timestamps.
    let mut starts = Vec::with_capacity(frames.len());
    let mut at = 0u64;
    for &d in delays_ms {
        starts.push(at);
        at += d as u64;
    }
    let mut paths = frames.iter();
    let count = encode_frames(
        settings,
        frames.len() as u32,
        &|frame| starts.get(frame as usize).copied(),
        &mut |rgba| match paths.next() {
            Some(path) => read_frame(path, rgba).map(|_| true),
            None => Ok(false),
        },
        color_ivf,
        alpha_ivf,
        progress,
    )?;
    if count as usize != frames.len() {
        return Err("encoder returned a different frame count".into());
    }
    Ok(())
}

#[flutter_rust_bridge::frb(ignore)]
/// [encode_avif_sequence_pipe] without the bridge, for tests: the frames
/// coded.
#[doc(hidden)]
pub fn encode_pipe(
    pipe: &str,
    delay_ms: u32,
    expected_frames: u32,
    settings: &Settings,
    color_ivf: &str,
    alpha_ivf: &str,
    progress: &mut dyn FnMut(AvifSequenceProgress) -> Result<(), String>,
) -> Result<u32, String> {
    check(settings)?;
    if delay_ms == 0 {
        return Err("invalid AVIF sequence settings".into());
    }
    let mut file = File::open(pipe).map_err(|e| format!("pipe open: {e}"))?;
    encode_frames(
        settings,
        expected_frames,
        &|frame| Some(frame * delay_ms as u64),
        &mut |rgba| read_piped_frame(&mut file, rgba),
        color_ivf,
        alpha_ivf,
        progress,
    )
}

fn check(settings: &Settings) -> Result<(), String> {
    let (w, h) = (settings.width, settings.height);
    if w == 0
        || h == 0
        || w > u16::MAX as u32
        || h > u16::MAX as u32
        || settings.speed > 10
        || settings.min_quantizer > 63
        || settings.max_quantizer > 63
    {
        return Err("invalid AVIF sequence settings".into());
    }
    Ok(())
}

/// The encode itself: frames from [next] (false at the end) until it ends,
/// each coded frame stamped by [start_of] its input number. The progress
/// total is twice [expected], or twice the frames read when more came. The
/// frames coded.
#[allow(clippy::too_many_arguments)]
fn encode_frames(
    settings: &Settings,
    expected: u32,
    start_of: &(dyn Fn(u64) -> Option<u64> + Sync),
    next: &mut dyn FnMut(&mut [u8]) -> Result<bool, String>,
    color_ivf: &str,
    alpha_ivf: &str,
    progress: &mut dyn FnMut(AvifSequenceProgress) -> Result<(), String>,
) -> Result<u32, String> {
    let (w, h) = (settings.width, settings.height);
    let pixels = (w as usize)
        .checked_mul(h as usize)
        .ok_or("frame too large")?;
    let frame_bytes = pixels.checked_mul(4).ok_or("frame too large")?;

    let mut color = Stream::new(settings, false, color_ivf)?;
    let mut alpha = Stream::new(settings, true, alpha_ivf)?;
    let mut read = 0u32;
    let mut done = 0u32;
    let mut report = |done: u32, read: u32| {
        progress(AvifSequenceProgress {
            done,
            total: expected.max(read).saturating_mul(2),
            finished: false,
        })
    };

    // The two streams are encoded at once, each on its own thread (ANIM-20).
    // This one reads and converts the frames, and reports what they code. A
    // stream is at most one frame behind what was read, so memory does not
    // grow with the length.
    let stop = AtomicBool::new(false);
    std::thread::scope(|scope| {
        let (coded, codings) = channel();
        let (color_frames, frames) = sync_channel(1);
        let color_run = {
            let (coded, stream, stop) = (coded.clone(), &mut color, &stop);
            scope.spawn(move || stream.run(frames, start_of, coded, stop))
        };
        let (alpha_frames, frames) = sync_channel(1);
        let alpha_run = {
            let (stream, stop) = (&mut alpha, &stop);
            scope.spawn(move || stream.run(frames, start_of, coded, stop))
        };

        let feed = || -> Result<(), String> {
            let mut rgba = vec![0u8; frame_bytes];
            while next(&mut rgba)? {
                read = read.checked_add(1).ok_or("too many frames")?;
                let (mut y, mut u, mut v) =
                    (vec![0u8; pixels], vec![0u8; pixels], vec![0u8; pixels]);
                rgb_to_yuv444(&rgba, &mut y, &mut u, &mut v);
                let a = rgba.as_chunks::<4>().0.iter().map(|p| p[3]).collect();
                // Refused only by a stream that failed: its error is below.
                if color_frames.send(vec![y, u, v]).is_err() || alpha_frames.send(vec![a]).is_err()
                {
                    return Ok(());
                }
                for () in codings.try_iter() {
                    done += 1;
                    report(done, read)?;
                }
            }
            drop((color_frames, alpha_frames));
            for () in codings {
                done += 1;
                report(done, read)?;
            }
            Ok(())
        };
        let fed = feed(); // drops the senders, so both streams end
        if fed.is_err() {
            stop.store(true, Ordering::Relaxed);
        }
        let ran = [color_run.join(), alpha_run.join()];
        fed?;
        for result in ran {
            result.map_err(|_| "encoder panicked".to_string())??;
        }
        Ok::<(), String>(())
    })?;
    if read == 0 {
        return Err(NO_FRAMES.into());
    }
    color.close()?;
    alpha.close()?;
    if color.packets != read || alpha.packets != read {
        return Err("encoder returned a different frame count".into());
    }
    let coded = read * 2;
    progress(AvifSequenceProgress {
        done: coded,
        total: coded,
        finished: true,
    })?;
    Ok(read)
}

/// The next whole frame from [pipe] into [into]: false at its end, an error
/// when it ends inside a frame.
fn read_piped_frame(pipe: &mut impl Read, into: &mut [u8]) -> Result<bool, String> {
    let mut filled = 0;
    while filled < into.len() {
        match pipe.read(&mut into[filled..]) {
            Ok(0) if filled == 0 => return Ok(false),
            Ok(0) => return Err("pipe ended inside a frame".into()),
            Ok(n) => filled += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(format!("pipe read: {e}")),
        }
    }
    Ok(true)
}

fn read_frame(path: &str, into: &mut [u8]) -> Result<(), String> {
    let mut file = File::open(path).map_err(|e| format!("frame open: {e}"))?;
    let len = file
        .metadata()
        .map_err(|e| format!("frame size: {e}"))?
        .len();
    if len != into.len() as u64 {
        return Err("frame has the wrong size".into());
    }
    file.read_exact(into)
        .map_err(|e| format!("frame read: {e}"))
}

// BT.601 coefficients: libavif's fallback for the unspecified matrix its
// images default to (avifImageSetDefaults), and its table's values.
const KR: f32 = 0.299;
const KB: f32 = 0.114;
const KG: f32 = 1.0 - KR - KB;

/// libavif 0.11 `avifImageRGBToYUV` without libyuv, for 8-bit straight RGBA
/// to 8-bit full-range 4:4:4: f32 maths, `roundf`, clamped. As compiled for
/// iOS and Android arm64 (clang, `-ffp-contract=on`), its sums are fused
/// multiply-adds: the luma, and each value scaled into 0..=255. `mul_add`
/// fuses the same way; unfused, about 7,500 of the 16.7M colours land one
/// step off and rav1e then codes the frames differently.
#[flutter_rust_bridge::frb(ignore)]
#[doc(hidden)]
pub fn rgb_to_yuv444(rgba: &[u8], y: &mut [u8], u: &mut [u8], v: &mut [u8]) {
    for (i, p) in rgba.chunks_exact(4).enumerate() {
        let r = p[0] as f32 / 255.0;
        let g = p[1] as f32 / 255.0;
        let b = p[2] as f32 / 255.0;
        let luma = KB.mul_add(b, KR.mul_add(r, KG * g));
        let cb = (b - luma) / (2.0 * (1.0 - KB));
        let cr = (r - luma) / (2.0 * (1.0 - KR));
        y[i] = unorm(luma.mul_add(255.0, 0.0));
        u[i] = unorm(cb.mul_add(255.0, 128.0));
        v[i] = unorm(cr.mul_add(255.0, 128.0));
    }
}

fn unorm(value: f32) -> u8 {
    (value.round() as i32).clamp(0, 255) as u8
}

/// rav1e's preset, choosing by prediction error what it would code to compare
/// (EXP-011). Key frames too at the fastest speed: its preset has one block
/// size, which makes drawings and text 40% larger; the others gain nothing.
///
/// Frames coded in order make no use of the ones ahead: the window that held
/// ten of them changed no byte (EXP-018). Alpha is close to lossless, where
/// CDEF has nothing to clean.
fn speed_settings(speed: u8, alpha: bool) -> SpeedSettings {
    let mut settings = SpeedSettings::from_preset(speed);
    settings.prediction.fast_inter = speed >= 8;
    settings.prediction.fast_still = speed >= 10;
    settings.rdo_lookahead_frames = 1;
    // A cut costs no more as an ordinary frame, whose blocks may all be intra,
    // than as a key frame, and the quick detector took panning for cuts: files
    // nearly twice the size (EXP-026).
    settings.scene_detection_mode = SceneDetectionSpeed::None;
    settings.transform.quant_matrices = speed >= 8 && !alpha;
    settings.cdef = !alpha;
    settings
}

/// One rav1e encoder and the IVF file its packets go to.
struct Stream {
    context: Context<u8>,
    width: usize,
    out: BufWriter<File>,
    packets: u32,
}

impl Stream {
    fn new(s: &Settings, alpha: bool, path: &str) -> Result<Self, String> {
        // libavif's rav1e mapping: quantizers rescaled from 0..=63 to 0..=255;
        // alpha uses its own (0, 0 from Hayn: lossless).
        let (min_q, max_q) = if alpha {
            (0u32, 0u32)
        } else {
            (s.min_quantizer as u32, s.max_quantizer as u32)
        };
        let config = EncoderConfig {
            width: s.width as usize,
            height: s.height as usize,
            bit_depth: 8,
            chroma_sampling: if alpha {
                ChromaSampling::Cs400
            } else {
                ChromaSampling::Cs444
            },
            chroma_sample_position: ChromaSamplePosition::Unknown,
            pixel_range: PixelRange::Full,
            // libavif passes the image's description for both streams, and
            // flutter_avif left its defaults: all three unspecified.
            color_description: Some(ColorDescription {
                color_primaries: ColorPrimaries::Unspecified,
                transfer_characteristics: TransferCharacteristics::Unspecified,
                matrix_coefficients: MatrixCoefficients::Unspecified,
            }),
            min_quantizer: (min_q * 255 / 63) as u8,
            // A little finer, for what the matrices take from the quality at
            // the same setting (EXP-019). Finer still makes video larger.
            quantizer: max_q as usize * 255 / 63 * 31 / 32,
            // rav1e shares a frame's work between tiles only. Four cost 1 to
            // 3% in size on real video and take under half the time (ANIM-20);
            // the app's six, rounded up to eight, up to 2% more for a sixth less.
            tiles: s.threads as usize,
            speed_settings: speed_settings(s.speed, alpha),
            // Every frame predicted from the one before it, in order. rav1e's
            // pyramid of reordered frames searches three references and their
            // pairs: a fifth to a third more work, and larger files on real
            // video. Only cross-fades are smaller with it (Hayn, EXP-016).
            low_latency: true,
            ..Default::default()
        };
        let context = Config::new()
            .with_encoder_config(config)
            .with_threads(s.threads as usize)
            .new_context()
            .map_err(|e| format!("rav1e config: {e}"))?;
        let mut out = BufWriter::new(File::create(path).map_err(|e| format!("ivf create: {e}"))?);
        write_ivf_header(&mut out, s.width as u16, s.height as u16, 0)?;
        Ok(Self {
            context,
            width: s.width as usize,
            out,
            packets: 0,
        })
    }

    /// Encodes [frames] (a frame's planes each) until they end, then what is
    /// left inside rav1e, telling [coded] of each packet written. A failure
    /// raises [stop], which ends the other stream; raised, this one ends
    /// after the frame it is on.
    fn run(
        &mut self,
        frames: Receiver<Vec<Vec<u8>>>,
        start_of: &(dyn Fn(u64) -> Option<u64> + Sync),
        coded: Sender<()>,
        stop: &AtomicBool,
    ) -> Result<(), String> {
        let encode = || {
            for planes in frames {
                self.send(&planes)?;
                self.drain(start_of, false, &coded, stop)?;
            }
            self.context.flush();
            self.drain(start_of, true, &coded, stop)
        };
        let result = encode();
        if result.is_err() {
            stop.store(true, Ordering::Relaxed);
        }
        result
    }

    fn drain(
        &mut self,
        start_of: &dyn Fn(u64) -> Option<u64>,
        flushing: bool,
        coded: &Sender<()>,
        stop: &AtomicBool,
    ) -> Result<(), String> {
        while !stop.load(Ordering::Relaxed) {
            match self.step(start_of, flushing)? {
                // Nobody listens once the reading side has failed.
                Step::Coded => drop(coded.send(())),
                Step::Working => {}
                Step::Idle => break,
            }
        }
        Ok(())
    }

    fn send(&mut self, planes: &[Vec<u8>]) -> Result<(), String> {
        let mut frame = self.context.new_frame();
        for (plane, data) in frame.planes.iter_mut().zip(planes) {
            plane.copy_from_raw_u8(data, self.width, 1);
        }
        self.context
            .send_frame(frame)
            .map_err(|e| format!("rav1e send: {e:?}"))
    }

    /// Writes the frame count, now known, into the header.
    fn close(&mut self) -> Result<(), String> {
        self.out.flush().map_err(|e| format!("ivf write: {e}"))?;
        let file = self.out.get_mut();
        file.seek(SeekFrom::Start(24))
            .and_then(|_| file.write_all(&self.packets.to_le_bytes()))
            .and_then(|_| file.flush())
            .map_err(|e| format!("ivf write: {e}"))
    }

    /// One call into rav1e: a coded frame written out, work without one
    /// (a frame coded but not yet output), or nothing more for now.
    fn step(
        &mut self,
        start_of: &dyn Fn(u64) -> Option<u64>,
        flushing: bool,
    ) -> Result<Step, String> {
        match self.context.receive_packet() {
            Ok(packet) => {
                let pts = start_of(packet.input_frameno).ok_or("packet for an unknown frame")?;
                let len = u32::try_from(packet.data.len()).map_err(|_| "packet too large")?;
                self.out
                    .write_all(&len.to_le_bytes())
                    .and_then(|_| self.out.write_all(&pts.to_le_bytes()))
                    .and_then(|_| self.out.write_all(&packet.data))
                    .map_err(|e| format!("ivf write: {e}"))?;
                self.packets += 1;
                Ok(Step::Coded)
            }
            Err(EncoderStatus::Encoded) => Ok(Step::Working),
            Err(EncoderStatus::NeedMoreData) if !flushing => Ok(Step::Idle),
            Err(EncoderStatus::LimitReached) if flushing => Ok(Step::Idle),
            Err(e) => Err(format!("rav1e receive: {e:?}")),
        }
    }
}

enum Step {
    Coded,
    Working,
    Idle,
}

/// The 32-byte IVF header: AV01, time base 1/1000.
fn write_ivf_header(
    out: &mut impl Write,
    width: u16,
    height: u16,
    frames: u32,
) -> Result<(), String> {
    let mut header = Vec::with_capacity(32);
    header.extend_from_slice(b"DKIF");
    header.extend_from_slice(&0u16.to_le_bytes()); // version
    header.extend_from_slice(&32u16.to_le_bytes()); // header size
    header.extend_from_slice(b"AV01");
    header.extend_from_slice(&width.to_le_bytes());
    header.extend_from_slice(&height.to_le_bytes());
    header.extend_from_slice(&1000u32.to_le_bytes()); // time base denominator
    header.extend_from_slice(&1u32.to_le_bytes()); // numerator
    header.extend_from_slice(&frames.to_le_bytes());
    header.extend_from_slice(&0u32.to_le_bytes());
    out.write_all(&header)
        .map_err(|e| format!("ivf write: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_gone_listener_is_not_an_error_but_failures_stay() {
        assert_eq!(left_unheard(Err(CANCELLED.into())), Ok(()));
        assert_eq!(left_unheard(Err(NO_FRAMES.into())), Ok(()));
        assert_eq!(left_unheard(Ok(())), Ok(()));
        let bad = Err("frame 2: wrong size".to_string());
        assert_eq!(left_unheard(bad.clone()), bad);
    }

    #[test]
    fn piped_frames_end_with_the_pipe_and_a_partial_one_fails() {
        let mut whole: &[u8] = &[1, 2, 3, 4, 5, 6, 7, 8];
        let mut frame = [0u8; 4];
        assert_eq!(read_piped_frame(&mut whole, &mut frame), Ok(true));
        assert_eq!(frame, [1, 2, 3, 4]);
        assert_eq!(read_piped_frame(&mut whole, &mut frame), Ok(true));
        assert_eq!(read_piped_frame(&mut whole, &mut frame), Ok(false));
        let mut partial: &[u8] = &[1, 2, 3, 4, 5];
        assert_eq!(read_piped_frame(&mut partial, &mut frame), Ok(true));
        assert!(read_piped_frame(&mut partial, &mut frame).is_err());
    }

    /// The planes a decoder shows for each packet of a 4:4:4 stream.
    fn decoded(packets: &[Packet<u8>], w: usize, h: usize) -> Vec<[Vec<u8>; 3]> {
        use rav1d::include::dav1d::{data::Dav1dData, dav1d::Dav1dSettings, picture::Dav1dPicture};
        use rav1d::src::lib::{
            dav1d_close, dav1d_data_create, dav1d_default_settings, dav1d_get_picture, dav1d_open,
            dav1d_picture_unref, dav1d_send_data,
        };
        use std::{mem::MaybeUninit, ptr::NonNull};
        // SAFETY: rav1d's own types, each made by the call meant for it and
        // freed here; a plane has `h` rows of `w` bytes at its stride.
        unsafe {
            let mut settings = MaybeUninit::<Dav1dSettings>::zeroed();
            dav1d_default_settings(NonNull::new(settings.as_mut_ptr()).unwrap());
            let mut settings = settings.assume_init();
            settings.max_frame_delay = 1; // a frame out for each one in
            let mut decoder = None;
            let opened = dav1d_open(NonNull::new(&mut decoder), NonNull::new(&mut settings));
            assert_eq!(opened.0, 0);
            let shown = packets.iter().map(|packet| {
                let mut data = MaybeUninit::<Dav1dData>::zeroed();
                let bytes = dav1d_data_create(NonNull::new(data.as_mut_ptr()), packet.data.len());
                std::ptr::copy_nonoverlapping(packet.data.as_ptr(), bytes, packet.data.len());
                let mut data = data.assume_init();
                assert_eq!(dav1d_send_data(decoder, NonNull::new(&mut data)).0, 0);
                let mut picture = Dav1dPicture::default();
                assert_eq!(dav1d_get_picture(decoder, NonNull::new(&mut picture)).0, 0);
                let planes = [0, 1, 2].map(|p| {
                    let first = picture.data[p].unwrap().as_ptr().cast::<u8>();
                    let stride = picture.stride[p.min(1)];
                    (0..h)
                        .flat_map(|y| {
                            std::slice::from_raw_parts(first.offset(y as isize * stride), w)
                        })
                        .copied()
                        .collect()
                });
                dav1d_picture_unref(NonNull::new(&mut picture));
                planes
            });
            let shown = shown.collect();
            dav1d_close(NonNull::new(&mut decoder));
            shown
        }
    }

    fn coded(settings: &Settings, frames: impl Iterator<Item = [Vec<u8>; 3]>) -> Vec<Packet<u8>> {
        // The packets are taken before they are written.
        let mut stream = Stream::new(settings, false, "/dev/null").unwrap();
        for planes in frames {
            stream.send(&planes).unwrap();
        }
        stream.context.flush();
        let mut packets = Vec::new();
        loop {
            match stream.context.receive_packet() {
                Ok(packet) => packets.push(packet),
                Err(EncoderStatus::Encoded) => {}
                Err(EncoderStatus::LimitReached) => return packets,
                Err(e) => panic!("{e:?}"),
            }
        }
    }

    /// A jump of the camera was taken for a new scene, a whole picture again
    /// (EXP-026). No detector looks before the twelfth frame.
    #[test]
    fn only_the_first_frame_is_a_whole_picture() {
        let (w, h) = (320usize, 180usize);
        let bars = |i: usize| -> Vec<u8> {
            (0..w * h)
                .map(|at| (at % w + 24 * i) / 24 % 2 * 200 + at / w % 40)
                .map(|v| v as u8)
                .collect()
        };
        for speed in [8, 9, 10] {
            let settings = Settings {
                width: w as u32,
                height: h as u32,
                speed,
                threads: 6,
                min_quantizer: 0,
                max_quantizer: 30,
            };
            let packets = coded(&settings, (0..15).map(|i| [0; 3].map(|_| bars(i / 13))));
            let types: Vec<_> = packets.iter().map(|p| p.frame_type).collect();
            assert_eq!(types[0], FrameType::KEY);
            assert!(
                types[1..].iter().all(|&t| t == FrameType::INTER),
                "{types:?}"
            );
        }
    }

    /// Every frame is predicted from the one before it as the encoder kept it:
    /// if a decoder does not see the same, the error grows with the length and
    /// no decoder reports it. The size leaves part blocks at both edges, which
    /// must come out as well as the rest.
    #[test]
    fn decoders_show_what_the_encoder_kept() {
        let (w, h) = (200usize, 98usize);
        let frame = |i: usize, p: usize| -> Vec<u8> {
            (0..w * h)
                .map(|at| {
                    let (x, y) = (at % w + 3 * i, at / w + i);
                    let texture = (x * x + 3 * y * y) / (9 + p) % 90;
                    (60 + texture + x / 3 + (x / 16 + y / 16) % 2 * 40) as u8
                })
                .collect()
        };
        for speed in [8, 9, 10] {
            for max_quantizer in [15, 40] {
                let settings = Settings {
                    width: w as u32,
                    height: h as u32,
                    speed,
                    threads: 6,
                    min_quantizer: 0,
                    max_quantizer,
                };
                let frames = (0..6).map(|i| [0, 1, 2].map(|p| frame(i, p)));
                let packets = coded(&settings, frames);
                assert_eq!(packets.len(), 6);
                for (i, shown) in decoded(&packets, w, h).iter().enumerate() {
                    let kept = packets[i].rec.as_ref().unwrap();
                    let error = |y: usize| {
                        let source = &frame(i, 0)[y * w..][..w];
                        let row = source.iter().zip(&shown[0][y * w..][..w]);
                        row.map(|(&a, &b)| f64::from(a.abs_diff(b)).powi(2))
                            .sum::<f64>()
                    };
                    let mean = |rows: std::ops::Range<usize>| {
                        let count = (rows.len() * w) as f64;
                        rows.map(error).sum::<f64>() / count
                    };
                    let (whole, edge) = (mean(0..64), mean(64..h));
                    assert!(
                        edge < 3.0 * whole,
                        "speed {speed}, frame {i}: {edge}, not {whole}"
                    );
                    for (p, shown) in shown.iter().enumerate() {
                        let mut plane = vec![0; w * h];
                        kept.planes[p].copy_to_raw_u8(&mut plane, w, 1);
                        assert!(plane == *shown, "speed {speed}, frame {i}, plane {p}");
                    }
                }
            }
        }
    }
}
