//! FFI surface for DarkVid, the lossless video editor (`native/darkvid`,
//! docs/27-VIDEO-RESEARCH.md §4). Video work lives in DarkVid, not DarkLib
//! (docs/10-DARKLIB.md); this file only passes calls through the one native
//! library the app loads. Files by path: a video is too large to pass
//! as bytes. The edit runs on the FRB worker pool; its progress and
//! cancellation go through a job id the caller picks, polled from Dart.

use std::collections::HashMap;
use std::fs::File;
use std::io::{BufReader, BufWriter};
use std::sync::{Mutex, OnceLock};

use darkvid::{self as video, EditPlan};

/// What a video file allows, for the trim and crop screens.
pub struct VideoFacts {
    pub duration_us: i64,
    /// Sample positions are indexed in movie fragments.
    pub fragmented: bool,
    /// Displayed size (rotation and any existing crop applied).
    pub width: u32,
    pub height: u32,
    pub rotation: u32,
    pub codec: String,
    pub tracks: u32,
    pub has_audio: bool,
    /// Pixel step of a parameter-set crop.
    pub crop_step: u32,
    pub frame_us: i64,
    pub fps: f64,
    /// Average stored bit rates, bits per second.
    pub video_bitrate: u64,
    pub audio_bitrate: u64,
    /// CICP transfer (16 PQ, 18 HLG; 2 none signalled; 0 not known: no
    /// `colr` value and no SPS read, as for VP9 or AV1).
    pub transfer: u8,
    pub dolby_vision: bool,
    pub ten_bit: bool,
    /// The editor can trim without re-encoding: its rows fit (VID-48), and
    /// it knows every sample table box and edit list (VID-50).
    pub lossless_edit: bool,
    /// `lossless_edit` is false because the video is too long (VID-48).
    pub lossless_too_long: bool,
}

/// The device's hardware video encoders, as the platform reports them.
pub struct VideoEncoders {
    pub hevc: bool,
    pub avc: bool,
    pub hevc_10bit: bool,
}

pub enum VideoCodec {
    Hevc,
    Avc,
}

pub enum VideoQuality {
    High,
    Medium,
    Low,
}

/// What the compress screen offers for a file on this device.
pub struct VideoCompressOptions {
    pub codecs: Vec<VideoCodec>,
    pub short_sides: Vec<u32>,
    pub frame_rates: Vec<u32>,
    pub advanced_frame_rates: Vec<u32>,
    /// AAC bit rates offered for re-encoding the audio (advanced).
    pub audio_bitrates: Vec<u64>,
}

pub struct VideoCompressRequest {
    pub codec: VideoCodec,
    /// 0 = original size.
    pub short_side: u32,
    /// 0 = original frame rate.
    pub fps: u32,
    /// 0 = the quality's preset.
    pub video_bitrate: u64,
    pub quality: VideoQuality,
    /// 0 = copy the audio.
    pub audio_bitrate: u64,
}

pub struct VideoCompressPlan {
    pub width: u32,
    pub height: u32,
    pub fps: f64,
    pub video_bitrate: u64,
    pub audio_bitrate: u64,
    pub copy_audio: bool,
    pub hdr: bool,
    /// High, medium, low.
    pub presets: Vec<u64>,
    pub min_bitrate: u64,
    pub max_bitrate: u64,
    pub estimated_bytes: u64,
}

/// Geometry and duration of the selected part before compression.
pub struct VideoCompressRegion {
    pub width: u32,
    pub height: u32,
    pub start_us: i64,
    pub end_us: i64,
}

pub struct VideoCropEncodePlan {
    pub codec: VideoCodec,
    pub settings: VideoCompressPlan,
    pub needs_duration_limit: bool,
}

pub struct VideoEditResult {
    pub start_us: i64,
    pub end_us: i64,
    pub width: u32,
    pub height: u32,
    pub bytes: u64,
}

fn info_of(path: &str) -> Result<video::VideoInfo, String> {
    let f = File::open(path).map_err(|_| "unsupported:unreadable file".to_string())?;
    video::inspect(&mut BufReader::new(f)).map_err(error)
}

fn compression_info(
    path: &str,
    region: Option<VideoCompressRegion>,
) -> Result<video::VideoInfo, String> {
    let mut info = info_of(path)?;
    if let Some(r) = region {
        if r.width == 0
            || r.height == 0
            || r.width > info.width
            || r.height > info.height
            || r.start_us < 0
            || r.end_us <= r.start_us
            || r.end_us > info.duration_us
        {
            return Err("invalid compression region".into());
        }
        let pixels = f64::from(r.width) * f64::from(r.height);
        let source_pixels = f64::from(info.width) * f64::from(info.height);
        info.video_bitrate = (info.video_bitrate as f64 * pixels / source_pixels).round() as u64;
        info.width = r.width;
        info.height = r.height;
        info.duration_us = r.end_us - r.start_us;
    }
    Ok(info)
}

pub fn video_crop_encode_plan(
    path: String,
    encoders: VideoEncoders,
    region: VideoCompressRegion,
) -> Result<VideoCropEncodePlan, String> {
    let info = compression_info(&path, Some(region))?;
    let (codec, plan) =
        video::compress::crop_plan(&info, &encoders_of(&encoders)).map_err(error)?;
    Ok(VideoCropEncodePlan {
        codec: match codec {
            video::compress::VideoCodec::Avc => VideoCodec::Avc,
            video::compress::VideoCodec::Hevc => VideoCodec::Hevc,
        },
        settings: compression_plan_of(plan),
        needs_duration_limit: info.needs_duration_limit,
    })
}

fn encoders_of(e: &VideoEncoders) -> video::compress::Encoders {
    video::compress::Encoders {
        hevc: e.hevc,
        avc: e.avc,
        hevc_10bit: e.hevc_10bit,
    }
}

fn codec_of(c: &VideoCodec) -> video::compress::VideoCodec {
    match c {
        VideoCodec::Hevc => video::compress::VideoCodec::Hevc,
        VideoCodec::Avc => video::compress::VideoCodec::Avc,
    }
}

/// Compression choices for `path` with these encoders (DarkVid plan).
pub fn video_compress_options(
    path: String,
    encoders: VideoEncoders,
    region: Option<VideoCompressRegion>,
    upscale: Option<bool>,
) -> Result<VideoCompressOptions, String> {
    let info = compression_info(&path, region)?;
    let info = if upscale == Some(true) {
        video::compress::upscaled(info).map_err(error)?
    } else {
        info
    };
    let o = video::compress::options(&info, &encoders_of(&encoders)).map_err(error)?;
    Ok(VideoCompressOptions {
        codecs: o
            .codecs
            .iter()
            .map(|c| match c {
                video::compress::VideoCodec::Hevc => VideoCodec::Hevc,
                video::compress::VideoCodec::Avc => VideoCodec::Avc,
            })
            .collect(),
        short_sides: o.short_sides,
        frame_rates: o.frame_rates,
        advanced_frame_rates: o.advanced_frame_rates,
        audio_bitrates: o.audio_bitrates,
    })
}

/// The numbers for one compress request: size, frame rate, bit rates, the
/// presets and slider range, and the estimated file size.
pub fn video_compress_plan(
    path: String,
    encoders: VideoEncoders,
    request: VideoCompressRequest,
    region: Option<VideoCompressRegion>,
    upscale: Option<bool>,
) -> Result<VideoCompressPlan, String> {
    let info = compression_info(&path, region)?;
    let nz = |v: u64| (v > 0).then_some(v);
    let req = video::compress::Request {
        codec: codec_of(&request.codec),
        short_side: (request.short_side > 0).then_some(request.short_side),
        fps: (request.fps > 0).then_some(request.fps),
        video_bitrate: nz(request.video_bitrate),
        quality: match request.quality {
            VideoQuality::High => video::compress::Quality::High,
            VideoQuality::Medium => video::compress::Quality::Medium,
            VideoQuality::Low => video::compress::Quality::Low,
        },
        audio_bitrate: nz(request.audio_bitrate),
    };
    let enc = encoders_of(&encoders);
    let p = if upscale == Some(true) {
        let info = video::compress::upscaled(info).map_err(error)?;
        video::compress::plan_upscaled(&info, &enc, &req)
    } else {
        video::compress::plan(&info, &enc, &req)
    }
    .map_err(error)?;
    Ok(compression_plan_of(p))
}

fn compression_plan_of(p: video::compress::Plan) -> VideoCompressPlan {
    VideoCompressPlan {
        width: p.width,
        height: p.height,
        fps: p.fps,
        video_bitrate: p.video_bitrate,
        audio_bitrate: p.audio_bitrate,
        copy_audio: p.copy_audio,
        hdr: p.hdr,
        presets: p.presets.to_vec(),
        min_bitrate: p.min_bitrate,
        max_bitrate: p.max_bitrate,
        estimated_bytes: p.estimated_bytes,
    }
}

/// Job id → (progress 0..1, cancel requested).
fn jobs() -> &'static Mutex<HashMap<String, (f64, bool)>> {
    static JOBS: OnceLock<Mutex<HashMap<String, (f64, bool)>>> = OnceLock::new();
    JOBS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn error(e: video::Error) -> String {
    e.to_string()
}

/// Reads what the editor needs; throws `unsupported:…` for a file it cannot
/// edit and `malformed …` for a broken one.
pub fn video_facts(path: String) -> Result<VideoFacts, String> {
    let f = File::open(&path).map_err(|_| "unsupported:unreadable file".to_string())?;
    let i = video::inspect(&mut BufReader::new(f)).map_err(error)?;
    Ok(VideoFacts {
        duration_us: i.duration_us,
        fragmented: i.fragmented,
        width: i.width,
        height: i.height,
        rotation: i.rotation,
        codec: i.codec,
        tracks: i.tracks,
        has_audio: i.has_audio,
        crop_step: i.crop_step,
        frame_us: i.frame_us,
        fps: i.fps,
        video_bitrate: i.video_bitrate,
        audio_bitrate: i.audio_bitrate,
        transfer: i.transfer,
        dolby_vision: i.dolby_vision,
        ten_bit: i.ten_bit,
        lossless_edit: i.lossless_edit,
        lossless_too_long: i.lossless_too_long,
    })
}

/// When each video frame is shown (microseconds, presentation order), read
/// from the sample tables; `None` where they do not settle it and a decoder
/// must (T1, `darkvid::frame_times`).
pub fn video_frame_times(path: String) -> Result<Option<Vec<i64>>, String> {
    let f = File::open(&path).map_err(|_| "unsupported:unreadable file".to_string())?;
    video::frame_times(&mut BufReader::new(f)).map_err(error)
}

/// Whether FFmpeg must be told the video is BT.709; `None` where its stream
/// could not be read (AUD-63, `darkvid::unsaid_bt709`).
pub fn video_unsaid_bt709(path: String) -> Result<Option<bool>, String> {
    let f = File::open(&path).map_err(|_| "unsupported:unreadable file".to_string())?;
    video::unsaid_bt709(&mut BufReader::new(f)).map_err(error)
}

/// Trims (`start_us`..`end_us`, both 0 for no trim) and/or crops `input` into
/// a new file at `output`. A failed or cancelled edit deletes `output` and
/// throws (`cancelled` when cancelled).
pub fn video_edit(
    job: String,
    input: String,
    output: String,
    start_us: i64,
    end_us: i64,
) -> Result<VideoEditResult, String> {
    // Registered by `video_edit_register` before the call was sent, so a
    // cancel that came while it was in flight is already here (C1).
    if jobs()
        .lock()
        .unwrap()
        .entry(job.clone())
        .or_insert((0.0, false))
        .1
    {
        jobs().lock().unwrap().remove(&job);
        return Err(error(video::Error::Cancelled));
    }
    let plan = EditPlan {
        trim: (end_us > 0).then_some((start_us, end_us)),
        ..EditPlan::default()
    };
    let result = (|| {
        let src = File::open(&input).map_err(|_| "unsupported:unreadable file".to_string())?;
        let dst =
            File::create(&output).map_err(|_| "unsupported:cannot write output".to_string())?;
        let mut w = BufWriter::with_capacity(1 << 20, dst);
        let report = video::edit(&mut BufReader::new(src), &mut w, &plan, &mut |p| {
            let mut j = jobs().lock().unwrap();
            match j.get_mut(&job) {
                Some(e) => {
                    e.0 = p;
                    !e.1
                }
                None => false,
            }
        })
        .map_err(error)?;
        // A cancel after the last buffer: no sync, no result.
        if jobs().lock().unwrap().get(&job).is_none_or(|e| e.1) {
            return Err(error(video::Error::Cancelled));
        }
        w.into_inner()
            .map_err(|_| "unsupported:cannot write output".to_string())?
            .sync_all()
            .map_err(|_| "unsupported:cannot write output".to_string())?;
        Ok(report)
    })();
    jobs().lock().unwrap().remove(&job);
    match result {
        Ok(r) => Ok(VideoEditResult {
            start_us: r.start_us,
            end_us: r.end_us,
            width: r.width,
            height: r.height,
            bytes: r.bytes,
        }),
        Err(e) => {
            let _ = std::fs::remove_file(&output);
            Err(e)
        }
    }
}

/// Copied fraction of a running edit (0 when it has not started or ended).
#[flutter_rust_bridge::frb(sync)]
pub fn video_edit_progress(job: String) -> f64 {
    jobs().lock().unwrap().get(&job).map_or(0.0, |e| e.0)
}

/// Makes `job` known before `video_edit` is sent, so a cancel that comes
/// while the call is in flight is not lost. `video_edit` removes it.
#[flutter_rust_bridge::frb(sync)]
pub fn video_edit_register(job: String) {
    jobs().lock().unwrap().insert(job, (0.0, false));
}

/// Asks a running edit to stop; it throws `cancelled` at its next chunk.
#[flutter_rust_bridge::frb(sync)]
pub fn video_edit_cancel(job: String) {
    if let Some(e) = jobs().lock().unwrap().get_mut(&job) {
        e.1 = true;
    }
}
