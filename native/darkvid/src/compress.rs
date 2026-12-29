//! The plan for re-encoding a video smaller (docs/19 «واجهة الضغط»,
//! docs/27 §5). DarkVid decides the numbers; the platform encoders (VideoToolbox
//! through AVAssetWriter, MediaCodec through Media3 Transformer) do the work.
//!
//! Control is the bit rate, the one both phones' hardware encoders take (the
//! Galaxy S25 offers no constant quality for video sizes). A quality button
//! moves the bit rate to a preset computed from bits per pixel for the target
//! codec, size and frame rate, so the size can be estimated before anything
//! runs. Estimates are of the file, not a promise of equal quality across
//! devices (Hayn rule 6).

use crate::edit::VideoInfo;
use crate::error::{Error, Result};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VideoCodec {
    Hevc,
    Avc,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Quality {
    High,
    Medium,
    Low,
}

/// The device's hardware encoders (phones list only these, user decision
/// 2026-12-01; a desktop passes its software encoders as available).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Encoders {
    pub hevc: bool,
    pub avc: bool,
    /// HEVC Main10, so HDR can stay HDR.
    pub hevc_10bit: bool,
}

/// What the compress screen offers for one source on one device.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Options {
    /// Codecs with a hardware encoder, HEVC first.
    pub codecs: Vec<VideoCodec>,
    /// Short sides below the source's (1080, 720, 480); the original size is
    /// always offered besides these.
    pub short_sides: Vec<u32>,
    /// The frame rate offered by default: 30 when the source is faster.
    pub frame_rates: Vec<u32>,
    /// The wider list behind the advanced settings, none above the source.
    pub advanced_frame_rates: Vec<u32>,
    /// AAC bit rates for re-encoding the audio (advanced), none above the
    /// source's; empty for a silent video.
    pub audio_bitrates: Vec<u64>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Request {
    pub codec: VideoCodec,
    /// Target short side, or the original size.
    pub short_side: Option<u32>,
    /// Target frame rate, or the original.
    pub fps: Option<u32>,
    /// Bit rate chosen on the slider; `None` takes `quality`'s preset.
    pub video_bitrate: Option<u64>,
    pub quality: Quality,
    /// AAC bit rate when the audio is re-encoded; `None` copies it.
    pub audio_bitrate: Option<u64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Plan {
    /// Output size as shown (rotation applied), even numbers.
    pub width: u32,
    pub height: u32,
    pub fps: f64,
    pub video_bitrate: u64,
    /// Copied audio's measured rate, or the re-encode target.
    pub audio_bitrate: u64,
    pub copy_audio: bool,
    /// HDR kept (HEVC Main10 with the source's transfer); otherwise SDR.
    pub hdr: bool,
    /// Presets for this size and frame rate: high, medium, low.
    pub presets: [u64; 3],
    /// Slider range.
    pub min_bitrate: u64,
    pub max_bitrate: u64,
    pub estimated_bytes: u64,
}

const SHORT_SIDES: [u32; 3] = [1080, 720, 480];
const ADVANCED_FPS: [u32; 6] = [24, 25, 30, 48, 50, 60];
const MIN_BITRATE: u64 = 100_000;
const UPSCALE_MAX_BITRATE: u64 = 80_000_000;
const AUDIO_BITRATES: [u64; 5] = [64_000, 96_000, 128_000, 192_000, 256_000];

/// Bits per pixel per frame for each quality (HEVC); H.264 needs about half
/// again as many for a like picture, and 10-bit HDR a fifth more.
fn bits_per_pixel(codec: VideoCodec, q: Quality, hdr: bool) -> f64 {
    let hevc = match q {
        Quality::High => 0.09,
        Quality::Medium => 0.055,
        Quality::Low => 0.03,
    };
    let c = match codec {
        VideoCodec::Hevc => 1.0,
        VideoCodec::Avc => 1.5,
    };
    hevc * c * if hdr { 1.2 } else { 1.0 }
}

fn source_is_hdr(info: &VideoInfo) -> bool {
    info.dolby_vision || matches!(info.transfer, 16 | 18)
}

/// Describe the SDR frames that QuickSRNet produces before compression.
pub fn upscaled(mut info: VideoInfo) -> Result<VideoInfo> {
    if info.width == 0
        || info.height == 0
        || info.width > 1920
        || info.height > 1920
        || info.width * info.height > 1920 * 1080
    {
        return Err(Error::Unsupported("video upscale dimensions"));
    }
    info.width *= 2;
    info.height *= 2;
    info.transfer = 0;
    info.dolby_vision = false;
    info.ten_bit = false;
    // The original file's bitrate neither describes nor caps these new pixels.
    info.video_bitrate = 0;
    Ok(info)
}

pub fn options(info: &VideoInfo, enc: &Encoders) -> Result<Options> {
    let mut codecs = Vec::new();
    if enc.hevc {
        codecs.push(VideoCodec::Hevc);
    }
    if enc.avc {
        codecs.push(VideoCodec::Avc);
    }
    if codecs.is_empty() {
        return Err(Error::Unsupported("no hardware video encoder"));
    }
    let short = info.width.min(info.height);
    let src_fps = info.fps.round() as u32;
    Ok(Options {
        codecs,
        short_sides: SHORT_SIDES.iter().copied().filter(|&s| s < short).collect(),
        frame_rates: if src_fps > 31 { vec![30] } else { vec![] },
        advanced_frame_rates: ADVANCED_FPS
            .iter()
            .copied()
            .filter(|&f| f < src_fps)
            .collect(),
        audio_bitrates: if info.has_audio {
            // Re-encoding above the source's rate gains nothing; within 10%
            // of it still counts as below.
            AUDIO_BITRATES
                .iter()
                .copied()
                .filter(|&b| info.audio_bitrate == 0 || b as f64 <= info.audio_bitrate as f64 * 1.1)
                .collect()
        } else {
            vec![]
        },
    })
}

/// Output size for a target short side, keeping the aspect, never larger.
fn scaled(w: u32, h: u32, short_side: Option<u32>) -> (u32, u32) {
    let short = w.min(h);
    let target = short_side.filter(|&s| s < short).unwrap_or(short);
    let even = |v: f64| ((v / 2.0).round() as u32 * 2).max(2);
    let k = target as f64 / short as f64;
    (even(w as f64 * k), even(h as f64 * k))
}

pub fn plan(info: &VideoInfo, enc: &Encoders, req: &Request) -> Result<Plan> {
    plan_with_ceiling(info, enc, req, None)
}

pub fn plan_upscaled(info: &VideoInfo, enc: &Encoders, req: &Request) -> Result<Plan> {
    plan_with_ceiling(info, enc, req, Some(UPSCALE_MAX_BITRATE))
}

fn plan_with_ceiling(
    info: &VideoInfo,
    enc: &Encoders,
    req: &Request,
    ceiling: Option<u64>,
) -> Result<Plan> {
    let opts = options(info, enc)?;
    if !opts.codecs.contains(&req.codec) {
        return Err(Error::Unsupported("codec without a hardware encoder"));
    }
    if info.width == 0 || info.height == 0 || info.fps <= 0.0 {
        return Err(Error::Malformed("video size or frame rate"));
    }
    let (width, height) = scaled(info.width, info.height, req.short_side);
    let fps = match req.fps {
        Some(f) if (f as f64) < info.fps => f as f64,
        _ => info.fps,
    };
    let hdr = source_is_hdr(info) && req.codec == VideoCodec::Hevc && enc.hevc_10bit;
    let pixels = width as f64 * height as f64 * fps;
    // Never ask for more per pixel than the source spent.
    let cap = if info.video_bitrate > 0 {
        let src_pixels = info.width as f64 * info.height as f64 * info.fps;
        Some((info.video_bitrate as f64 * pixels / src_pixels) as u64)
    } else {
        ceiling
    };
    let preset = |q| {
        let b = (bits_per_pixel(req.codec, q, hdr) * pixels) as u64;
        cap.map_or(b, |c| b.min(c)).max(MIN_BITRATE)
    };
    let presets = [
        preset(Quality::High),
        preset(Quality::Medium),
        preset(Quality::Low),
    ];
    let max_bitrate = cap.unwrap_or(presets[0]).max(presets[0]);
    let min_bitrate = MIN_BITRATE;
    let video_bitrate = req
        .video_bitrate
        .map(|b| b.clamp(min_bitrate, max_bitrate))
        .unwrap_or(match req.quality {
            Quality::High => presets[0],
            Quality::Medium => presets[1],
            Quality::Low => presets[2],
        });
    let (copy_audio, audio_bitrate) = match req.audio_bitrate {
        _ if !info.has_audio => (true, 0),
        None => (true, info.audio_bitrate),
        Some(b) => (false, b.clamp(32_000, 320_000)),
    };
    let seconds = info.duration_us as f64 / 1e6;
    // About 1% for the container's own tables.
    let estimated_bytes = ((video_bitrate + audio_bitrate) as f64 * seconds / 8.0 * 1.01) as u64;
    Ok(Plan {
        width,
        height,
        fps,
        video_bitrate,
        audio_bitrate,
        copy_audio,
        hdr,
        presets,
        min_bitrate,
        max_bitrate,
        estimated_bytes,
    })
}

/// Plan a spatial edit at the selected size and the source frame cadence.
/// `info` already describes the selected region, including its share of the
/// source video bitrate.
pub fn crop_plan(info: &VideoInfo, enc: &Encoders) -> Result<(VideoCodec, Plan)> {
    let codec = if enc.hevc
        && (source_is_hdr(info) && enc.hevc_10bit
            || matches!(info.codec.as_str(), "hvc1" | "hev1" | "dvh1" | "dvhe")
            || !enc.avc)
    {
        VideoCodec::Hevc
    } else {
        VideoCodec::Avc
    };
    if !info.width.is_multiple_of(2) || !info.height.is_multiple_of(2) {
        return Err(Error::Malformed("crop dimensions must be even"));
    }
    let mut output = plan(
        info,
        enc,
        &Request {
            codec,
            short_side: None,
            fps: None,
            video_bitrate: None,
            quality: Quality::High,
            audio_bitrate: None,
        },
    )?;
    if info.video_bitrate > 0 {
        output.video_bitrate = info.video_bitrate;
        output.estimated_bytes = ((output.video_bitrate as f64 + output.audio_bitrate as f64)
            * info.duration_us as f64
            / 8e6
            * 1.01) as u64;
    }
    Ok((codec, output))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn phone_4k_hdr() -> VideoInfo {
        VideoInfo {
            fragmented: false,
            duration_us: 10_000_000,
            needs_duration_limit: false,
            width: 2160,
            height: 3840,
            rotation: 90,
            codec: "hvc1".into(),
            tracks: 2,
            has_audio: true,
            crop_step: 2,
            frame_us: 16_667,
            fps: 60.0,
            video_bitrate: 50_000_000,
            audio_bitrate: 192_000,
            transfer: 18,
            dolby_vision: true,
            ten_bit: true,
            lossless_edit: true,
            lossless_too_long: false,
        }
    }

    #[test]
    fn spatial_edit_uses_the_selected_size_source_rate_and_audio_copy() {
        let mut selected = phone_4k_hdr();
        selected.width = 1440;
        selected.height = 2560;
        selected.video_bitrate = 34_000_000;
        let (codec, plan) = crop_plan(&selected, &BOTH).unwrap();
        assert_eq!(codec, VideoCodec::Hevc);
        assert_eq!((plan.width, plan.height, plan.fps), (1440, 2560, 60.0));
        assert_eq!(plan.video_bitrate, selected.video_bitrate);
        assert_eq!(plan.audio_bitrate, selected.audio_bitrate);
        assert!(plan.copy_audio && plan.hdr);

        let avc = Encoders {
            avc: true,
            ..Encoders::default()
        };
        let (codec, plan) = crop_plan(&selected, &avc).unwrap();
        assert_eq!(codec, VideoCodec::Avc);
        assert!(!plan.hdr);

        selected.width -= 1;
        assert!(crop_plan(&selected, &BOTH).is_err());
    }

    const BOTH: Encoders = Encoders {
        hevc: true,
        avc: true,
        hevc_10bit: true,
    };

    fn req(codec: VideoCodec) -> Request {
        Request {
            codec,
            short_side: Some(1080),
            fps: Some(30),
            video_bitrate: None,
            quality: Quality::Medium,
            audio_bitrate: None,
        }
    }

    #[test]
    fn options_follow_the_source_and_the_encoders() {
        let o = options(&phone_4k_hdr(), &BOTH).unwrap();
        assert_eq!(o.codecs, vec![VideoCodec::Hevc, VideoCodec::Avc]);
        assert_eq!(o.short_sides, vec![1080, 720, 480]);
        assert_eq!(o.frame_rates, vec![30]);
        assert_eq!(o.advanced_frame_rates, vec![24, 25, 30, 48, 50]);
        let only_avc = Encoders {
            hevc: false,
            avc: true,
            hevc_10bit: false,
        };
        assert_eq!(
            options(&phone_4k_hdr(), &only_avc).unwrap().codecs,
            vec![VideoCodec::Avc]
        );
        assert!(options(&phone_4k_hdr(), &Encoders::default()).is_err());
        assert_eq!(o.audio_bitrates, vec![64_000, 96_000, 128_000, 192_000]);
        let mut mute = phone_4k_hdr();
        mute.has_audio = false;
        assert!(options(&mute, &BOTH).unwrap().audio_bitrates.is_empty());
    }

    #[test]
    fn hevc_keeps_hdr_and_presets_scale_with_pixels() {
        let p = plan(&phone_4k_hdr(), &BOTH, &req(VideoCodec::Hevc)).unwrap();
        assert_eq!((p.width, p.height, p.fps), (1080, 1920, 30.0));
        assert!(p.hdr);
        assert!(p.copy_audio);
        // 0.055 bpp × 1.2 (HDR) × 1080×1920×30 ≈ 4.1 Mbps.
        assert_eq!(p.video_bitrate, p.presets[1]);
        assert!(
            (4_000_000..4_200_000).contains(&p.video_bitrate),
            "{}",
            p.video_bitrate
        );
        assert!(p.presets[0] > p.presets[1] && p.presets[1] > p.presets[2]);
        // (4.1 Mbps + 192 kbps) × 10 s / 8 ≈ 5.4 MB.
        assert!(
            (5_200_000..5_600_000).contains(&p.estimated_bytes),
            "{}",
            p.estimated_bytes
        );
    }

    #[test]
    fn compression_plans_against_upscaled_sdr_frames() {
        let mut source = phone_4k_hdr();
        source.width = 384;
        source.height = 640;
        source.video_bitrate = 100_000;
        let frames = upscaled(source).unwrap();
        assert_eq!((frames.width, frames.height), (768, 1280));
        assert_eq!(options(&frames, &BOTH).unwrap().short_sides, [720, 480]);

        let mut request = req(VideoCodec::Hevc);
        request.short_side = None;
        let full = plan_upscaled(&frames, &BOTH, &request).unwrap();
        assert_eq!((full.width, full.height, full.fps), (768, 1280, 30.0));
        assert!(!full.hdr && full.copy_audio);
        assert!(full.video_bitrate > MIN_BITRATE);
        assert!(full.presets[0] > full.video_bitrate);

        request.short_side = Some(480);
        request.video_bitrate = Some(500_000);
        request.audio_bitrate = Some(96_000);
        let scaled = plan_upscaled(&frames, &BOTH, &request).unwrap();
        assert_eq!((scaled.width, scaled.height), (480, 800));
        assert_eq!(scaled.video_bitrate, 500_000);
        assert_eq!(scaled.audio_bitrate, 96_000);
        assert!(!scaled.copy_audio && !scaled.hdr);
        assert!(upscaled(phone_4k_hdr()).is_err());
    }

    #[test]
    fn h264_turns_hdr_into_sdr_and_needs_more_bits() {
        let h = plan(&phone_4k_hdr(), &BOTH, &req(VideoCodec::Hevc)).unwrap();
        let a = plan(&phone_4k_hdr(), &BOTH, &req(VideoCodec::Avc)).unwrap();
        assert!(!a.hdr);
        assert!(a.video_bitrate > h.video_bitrate);
        let no10 = Encoders {
            hevc_10bit: false,
            ..BOTH
        };
        assert!(
            !plan(&phone_4k_hdr(), &no10, &req(VideoCodec::Hevc))
                .unwrap()
                .hdr
        );
    }

    #[test]
    fn never_above_the_source_and_the_slider_is_clamped() {
        let mut lean = phone_4k_hdr();
        lean.video_bitrate = 3_000_000; // already small
        let mut r = req(VideoCodec::Hevc);
        r.short_side = None;
        r.fps = None;
        let p = plan(&lean, &BOTH, &r).unwrap();
        assert!(p.presets.iter().all(|&b| b <= 3_000_000));
        assert_eq!(p.max_bitrate, 3_000_000);
        r.video_bitrate = Some(90_000_000);
        assert_eq!(plan(&lean, &BOTH, &r).unwrap().video_bitrate, 3_000_000);
        r.video_bitrate = Some(1);
        assert_eq!(plan(&lean, &BOTH, &r).unwrap().video_bitrate, MIN_BITRATE);
    }

    #[test]
    fn sizes_stay_even_and_never_grow() {
        assert_eq!(scaled(1280, 720, Some(480)), (854, 480));
        assert_eq!(scaled(1920, 1080, Some(1080)), (1920, 1080));
        assert_eq!(scaled(720, 1280, Some(1080)), (720, 1280));
        let (w, h) = scaled(1918, 1080, Some(721));
        assert!(w % 2 == 0 && h % 2 == 0, "{w}x{h}");
    }

    #[test]
    fn re_encoded_audio_and_silent_video() {
        let mut r = req(VideoCodec::Hevc);
        r.audio_bitrate = Some(96_000);
        let p = plan(&phone_4k_hdr(), &BOTH, &r).unwrap();
        assert!(!p.copy_audio);
        assert_eq!(p.audio_bitrate, 96_000);
        let mut mute = phone_4k_hdr();
        mute.has_audio = false;
        assert_eq!(plan(&mute, &BOTH, &r).unwrap().audio_bitrate, 0);
    }
}
