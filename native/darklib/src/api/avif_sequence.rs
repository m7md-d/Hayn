//! Animated AVIF frames encoded with rav1e one at a time (Hayn ANIM-10), so
//! the encode reports real progress and holds one source frame at a time.
//! It reproduces what flutter_avif (libavif 0.11.1 with rav1e) did: 8-bit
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

use rav1e::prelude::*;

use crate::frb_generated::StreamSink;

/// Progress of [encode_avif_sequence]: packets out of the encoders so far.
pub struct AvifSequenceProgress {
    pub done: u32,
    pub total: u32,
    /// The last event: both IVF files are complete.
    pub finished: bool,
}

/// Encodes the straight-RGBA frames in [frames] (one raw file each,
/// `width * height * 4` bytes) into [color_ivf], and their alpha into
/// [alpha_ivf]. [delays_ms] are the frame
/// durations; the IVF time base is milliseconds. Quantizers are libavif's
/// 0..=63. Fails on a frame of the wrong size, bad settings, or when the
/// listener on [sink] has gone (cancelled).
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
    encode(
        &frames,
        &delays_ms,
        &settings,
        &color_ivf,
        &alpha_ivf,
        &mut |p| {
            sink.add(p)
                .map_err(|_| "cancelled: progress listener closed".to_string())
        },
    )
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
    let (w, h) = (settings.width, settings.height);
    if frames.is_empty()
        || frames.len() != delays_ms.len()
        || frames.len() > u32::MAX as usize
        || w == 0
        || h == 0
        || w > u16::MAX as u32
        || h > u16::MAX as u32
        || settings.speed > 10
        || settings.min_quantizer > 63
        || settings.max_quantizer > 63
    {
        return Err("invalid AVIF sequence settings".into());
    }
    let pixels = (w as usize)
        .checked_mul(h as usize)
        .ok_or("frame too large")?;
    let frame_bytes = pixels.checked_mul(4).ok_or("frame too large")?;
    let total = frames.len() as u32;

    // Frame start times in milliseconds: the IVF timestamps.
    let mut starts = Vec::with_capacity(frames.len());
    let mut at = 0u64;
    for &d in delays_ms {
        starts.push(at);
        at += d as u64;
    }

    let mut color = Stream::new(settings, false, color_ivf)?;
    let mut alpha = Stream::new(settings, true, alpha_ivf)?;

    let mut rgba = vec![0u8; frame_bytes];
    let (mut y, mut u, mut v) = (vec![0u8; pixels], vec![0u8; pixels], vec![0u8; pixels]);
    let mut a = vec![0u8; pixels];
    for path in frames {
        read_frame(path, &mut rgba)?;
        rgb_to_yuv444(&rgba, &mut y, &mut u, &mut v);
        color.send(&[&y, &u, &v], w as usize, &starts)?;
        for (out, p) in a.iter_mut().zip(rgba.chunks_exact(4)) {
            *out = p[3];
        }
        alpha.send(&[&a], w as usize, &starts)?;
        progress(AvifSequenceProgress {
            done: (color.packets + alpha.packets) / 2,
            total,
            finished: false,
        })?;
    }
    color.finish(&starts)?;
    alpha.finish(&starts)?;
    if color.packets != total || alpha.packets != total {
        return Err("encoder returned a different frame count".into());
    }
    progress(AvifSequenceProgress {
        done: total,
        total,
        finished: true,
    })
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

/// One rav1e encoder and the IVF file its packets go to.
struct Stream {
    context: Context<u8>,
    planes: usize,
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
            quantizer: (max_q * 255 / 63) as usize,
            speed_settings: SpeedSettings::from_preset(s.speed),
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
            planes: if alpha { 1 } else { 3 },
            out,
            packets: 0,
        })
    }

    fn send(&mut self, planes: &[&Vec<u8>], width: usize, starts: &[u64]) -> Result<(), String> {
        let mut frame = self.context.new_frame();
        for (plane, data) in frame.planes.iter_mut().zip(planes).take(self.planes) {
            plane.copy_from_raw_u8(data, width, 1);
        }
        self.context
            .send_frame(frame)
            .map_err(|e| format!("rav1e send: {e:?}"))?;
        self.drain(starts, false)
    }

    fn finish(&mut self, starts: &[u64]) -> Result<(), String> {
        self.context.flush();
        self.drain(starts, true)?;
        // The frame count in the header, now known.
        self.out.flush().map_err(|e| format!("ivf write: {e}"))?;
        let file = self.out.get_mut();
        file.seek(SeekFrom::Start(24))
            .and_then(|_| file.write_all(&self.packets.to_le_bytes()))
            .and_then(|_| file.flush())
            .map_err(|e| format!("ivf write: {e}"))
    }

    fn drain(&mut self, starts: &[u64], flushing: bool) -> Result<(), String> {
        loop {
            match self.context.receive_packet() {
                Ok(packet) => {
                    let pts = *starts
                        .get(packet.input_frameno as usize)
                        .ok_or("packet for an unknown frame")?;
                    let len = u32::try_from(packet.data.len()).map_err(|_| "packet too large")?;
                    self.out
                        .write_all(&len.to_le_bytes())
                        .and_then(|_| self.out.write_all(&pts.to_le_bytes()))
                        .and_then(|_| self.out.write_all(&packet.data))
                        .map_err(|e| format!("ivf write: {e}"))?;
                    self.packets += 1;
                }
                Err(EncoderStatus::Encoded) => continue,
                Err(EncoderStatus::NeedMoreData) if !flushing => return Ok(()),
                Err(EncoderStatus::LimitReached) if flushing => return Ok(()),
                Err(e) => return Err(format!("rav1e receive: {e:?}")),
            }
        }
    }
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
