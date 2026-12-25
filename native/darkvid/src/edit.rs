//! The lossless trim and crop (see `mod.rs`).

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom, Write};
use std::ops::Range;

use super::boxes::{header, put_u32, put_u64, u16_at, u32_at, u64_at, Node};
use super::sps::{self, Codec, Window};
use super::tables::{self, OutChunk, Tables, MAX_SAMPLES};
use crate::error::{Error, Result};
use crate::fragments::{self, FragmentTrack};

/// How the crop is written (user decision 2026-12-02: `clap` on the iPhone,
/// the parameter-set window everywhere else).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CropMethod {
    /// QuickTime clean aperture box in the sample entry.
    CleanAperture,
    /// The crop window in the H.264/HEVC sequence parameter sets.
    ParameterSets,
}

/// A crop rectangle in displayed pixels: after the track's rotation and any
/// crop the file already has.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CropRequest {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
    pub method: CropMethod,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EditPlan {
    /// Presentation interval in microseconds, end exclusive.
    pub trim: Option<(i64, i64)>,
    pub crop: Option<CropRequest>,
    /// A JPEG to embed as the cover (`covr`, VID-02): Samsung Gallery uses
    /// it as the thumbnail instead of decoding a frame, which its resizer
    /// cannot do for a cropped stream larger than 4K.
    pub cover: Option<Vec<u8>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EditReport {
    /// The interval the output presents, in source microseconds.
    pub start_us: i64,
    pub end_us: i64,
    /// The applied crop in displayed pixels, after snapping to the codec's
    /// crop step (parameter sets only).
    pub crop: Option<(u32, u32, u32, u32)>,
    /// Displayed size of the output's video.
    pub width: u32,
    pub height: u32,
    pub tracks: u32,
    pub dropped_tracks: u32,
    /// Apple `csgm` sample groups that did not decode and were not carried
    /// (playback hints; see `tables::parse_csgm`).
    pub dropped_sample_groups: u32,
    /// The cover was embedded (false when asked for none, or when the file's
    /// metadata is not of a kind it can be added to).
    pub cover: bool,
    pub bytes: u64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct VideoInfo {
    pub duration_us: i64,
    pub needs_duration_limit: bool,
    pub fragmented: bool,
    /// Displayed size (rotation and any existing crop applied).
    pub width: u32,
    pub height: u32,
    /// Clockwise rotation from the track matrix: 0, 90, 180 or 270.
    pub rotation: u32,
    /// Sample entry type of the video (`avc1`, `hvc1`, `dvh1`, …).
    pub codec: String,
    pub tracks: u32,
    pub has_audio: bool,
    /// Pixel step of a parameter-set crop (1 when it cannot be written).
    pub crop_step: u32,
    /// Duration of the first video frame, microseconds.
    pub frame_us: i64,
    /// Average frame rate of the video track (frames / shown seconds).
    pub fps: f64,
    /// Average bit rates of the stored samples, bits per second (0 = none).
    pub video_bitrate: u64,
    pub audio_bitrate: u64,
    /// CICP transfer from `colr` or the H.264/HEVC SPS VUI: 16 PQ, 18 HLG,
    /// 1 BT.709; 2 when they signal none; 0 when neither could be read
    /// (another codec, no SPS in the configuration), so not known.
    pub transfer: u8,
    /// A Dolby Vision configuration (`dvcC`/`dvvC`) is present.
    pub dolby_vision: bool,
    /// 10-bit or deeper stream (HEVC Main10 and up, H.264 High 10 and up).
    pub ten_bit: bool,
    /// The editor can read every track's tables: its rows, samples and
    /// groupings together, fit `MAX_SAMPLES` (VID-48); `stbl` holds no box
    /// it does not know, and every edit list has the shape it rewrites
    /// (VID-50). A trim without re-encoding may still be refused at its cut.
    pub lossless_edit: bool,
    /// `lossless_edit` is false for the rows alone: the video is too long.
    pub lossless_too_long: bool,
}

/// The CICP code at `at` in the entry's `colr`: 6 the transfer, 8 the matrix.
fn colr(e: &Entry, at: usize) -> Option<u8> {
    e.children
        .iter()
        .filter(|c| &c.typ == b"colr")
        .filter_map(Node::payload)
        .find_map(|p| match p.get(..4) {
            Some(b"nclx") | Some(b"nclc") => u16_at(p, at).and_then(|t| u8::try_from(t).ok()),
            _ => None,
        })
}

/// 0 only when nothing says: no `colr` value and no SPS to read. A stream
/// that signals no transfer gives 2, as FFprobe's "unknown" did (REV-03).
fn transfer_of(e: &Entry, sps: Option<(Codec, &[u8])>) -> u8 {
    let container = colr(e, 6).unwrap_or(0);
    if !matches!(container, 0 | 2) {
        return container;
    }
    // "Unspecified" does not override a transfer signalled by the stream.
    match sps.map(|(codec, nal)| sps::colour(codec, nal)) {
        Some(Ok(Some((t, _)))) if !matches!(t, 0 | 2) => t,
        Some(Ok(_)) => 2,
        Some(Err(_)) | None => container,
    }
}

/// Bit depth above 8 from the decoder configuration.
fn ten_bit(e: &Entry) -> bool {
    let Some(cfg) = e.config() else { return false };
    let p = cfg.payload().unwrap_or(&[]);
    match &cfg.typ {
        // general_profile_idc 2 = Main10; bitDepthLumaMinus8 in byte 17.
        b"hvcC" => {
            p.get(1).is_some_and(|b| b & 0x1f == 2) || p.get(17).is_some_and(|b| b & 0x07 > 0)
        }
        // profile_idc 110 (High 10) and up.
        b"avcC" => p.get(1).is_some_and(|&x| matches!(x, 110 | 122 | 244)),
        _ => false,
    }
}

fn track_bitrate(t: &Track) -> u64 {
    let (bytes, dur) = (t.facts.size_sum, t.facts.dur_sum);
    if dur <= 0 {
        return 0;
    }
    (bytes as u128 * 8 * t.timescale as u128 / dur as u128) as u64
}

// ─── reading the file ───────────────────────────────────────────────────────

/// A movie header larger than this is not a phone video.
const MAX_MOOV: u64 = 256 << 20;
/// Top-level `uuid` boxes kept: a phone file has a few. Each is its own
/// allocation, so 8-byte boxes within the byte budget could be millions.
const MAX_EXTRA: usize = 256;
const MAX_MOOF: u64 = 32 << 20;
const MAX_MEDIA_BOXES: usize = 1_000_000;

struct Layout {
    ftyp: Option<Vec<u8>>,
    moov: Vec<u8>,
    fragments: Vec<Range<u64>>,
    media: Vec<Range<u64>>,
    /// Top-level boxes copied as they are (`uuid`).
    extra: Vec<Vec<u8>>,
}

fn read_exact_at<R: Read + Seek>(r: &mut R, at: u64, len: usize) -> Result<Vec<u8>> {
    let mut v = vec![0; len];
    r.seek(SeekFrom::Start(at))
        .map_err(|_| Error::Malformed("mp4 read"))?;
    r.read_exact(&mut v)
        .map_err(|_| Error::Malformed("mp4 read"))?;
    Ok(v)
}

fn scan<R: Read + Seek>(r: &mut R) -> Result<Layout> {
    scan_within(r, MAX_MOOV)
}

/// [`scan`], keeping at most `budget` bytes of top-level boxes (`ftyp`,
/// `moov`, `uuid`) in all: each was capped alone, and any number of `uuid`
/// boxes were kept.
fn scan_within<R: Read + Seek>(r: &mut R, mut budget: u64) -> Result<Layout> {
    let len = r
        .seek(SeekFrom::End(0))
        .map_err(|_| Error::Malformed("mp4 read"))?;
    let mut pos = 0u64;
    let (mut ftyp, mut moov, mut extra) = (None, None, Vec::new());
    let (mut fragments, mut media) = (Vec::new(), Vec::new());
    while len - pos >= 8 {
        let h = read_exact_at(r, pos, 8)?;
        let size32 = u32::from_be_bytes([h[0], h[1], h[2], h[3]]) as u64;
        let typ: [u8; 4] = [h[4], h[5], h[6], h[7]];
        let (hl, size) = match size32 {
            0 => (8, len - pos),
            1 => {
                if len - pos < 16 {
                    return Err(Error::Malformed("mp4 top-level box"));
                }
                let l = read_exact_at(r, pos + 8, 8)?;
                (16, u64::from_be_bytes(l.try_into().unwrap()))
            }
            n => (8, n),
        };
        if size < hl || size > len - pos {
            return Err(Error::Malformed("mp4 top-level box"));
        }
        match &typ {
            b"ftyp" | b"moov" | b"uuid" => {
                if size > MAX_MOOV {
                    return Err(Error::TooLarge);
                }
                budget = budget.checked_sub(size).ok_or(Error::TooLarge)?;
                if &typ == b"uuid" && extra.len() >= MAX_EXTRA {
                    return Err(Error::TooLarge);
                }
                let b = read_exact_at(r, pos, size as usize)?;
                match &typ {
                    b"ftyp" => ftyp = Some(b),
                    b"moov" => {
                        if moov.is_some() {
                            return Err(Error::Malformed("two moov boxes"));
                        }
                        moov = Some(b)
                    }
                    _ => extra.push(b),
                }
            }
            b"moof" | b"mdat" => {
                let boxes = if &typ == b"moof" {
                    if size > MAX_MOOF {
                        return Err(Error::TooLarge);
                    }
                    &mut fragments
                } else {
                    &mut media
                };
                if boxes.len() >= MAX_MEDIA_BOXES {
                    return Err(Error::TooLarge);
                }
                let start = if &typ == b"mdat" { pos + hl } else { pos };
                boxes.push(start..pos + size);
            }
            // Sample data is read by offset; padding and unknown boxes are
            // not carried (a top-level `meta` would hold stale offsets).
            _ => {}
        }
        pos += size;
    }
    Ok(Layout {
        ftyp,
        moov: moov.ok_or(Error::Malformed("no moov"))?,
        fragments,
        media,
        extra,
    })
}

// ─── the movie and its tracks ──────────────────────────────────────────────

fn fullbox_version(b: &[u8]) -> Result<u8> {
    b.first().copied().ok_or(Error::Malformed("full box"))
}

/// (timescale, duration) of an `mvhd` or `mdhd` payload, and the duration
/// offset.
fn time_fields(b: &[u8]) -> Result<(u32, u64, usize)> {
    let bad = Error::Malformed("time header");
    if fullbox_version(b)? == 1 {
        Ok((
            u32_at(b, 20).ok_or(bad.clone())?,
            u64_at(b, 24).ok_or(bad)?,
            24,
        ))
    } else {
        Ok((
            u32_at(b, 12).ok_or(bad.clone())?,
            u32_at(b, 16).ok_or(bad)? as u64,
            16,
        ))
    }
}

fn set_duration(b: &mut [u8], d: u64) -> Result<()> {
    let (_, _, at) = time_fields(b)?;
    if fullbox_version(b)? == 1 {
        put_u64(b, at, d);
    } else {
        put_u32(
            b,
            at,
            u32::try_from(d).map_err(|_| Error::Unsupported("duration overflow"))?,
        );
    }
    Ok(())
}

struct Tkhd {
    id: u32,
    dur_at: usize,
    matrix_at: usize,
    version: u8,
}

fn tkhd(b: &[u8]) -> Result<Tkhd> {
    let v = fullbox_version(b)?;
    let (id_at, dur_at, matrix_at) = if v == 1 { (20, 28, 52) } else { (12, 20, 40) };
    if b.len() < matrix_at + 44 {
        return Err(Error::Malformed("tkhd"));
    }
    Ok(Tkhd {
        id: u32_at(b, id_at).unwrap(),
        dur_at,
        matrix_at,
        version: v,
    })
}

/// The track's edit list in its one supported shape: optional empty edits,
/// then one normal edit at rate 1.
#[derive(Clone, Copy, Debug)]
struct EditMap {
    /// Movie-timescale delay before the media starts.
    empty: i64,
    /// Media time shown first.
    media_time: i64,
    /// Movie-timescale length shown, or until the media ends.
    seg: Option<i64>,
}

fn edit_map(trak: &Node) -> Result<EditMap> {
    let Some(elst) = trak.path(&[b"edts", b"elst"]).and_then(Node::payload) else {
        return Ok(EditMap {
            empty: 0,
            media_time: 0,
            seg: None,
        });
    };
    let bad = Error::Malformed("elst");
    let v = fullbox_version(elst)?;
    let n = u32_at(elst, 4).ok_or(bad.clone())? as usize;
    let size = if v == 1 { 20 } else { 12 };
    if elst.len() < 8 + n * size {
        return Err(bad);
    }
    let mut empty = 0i64;
    let mut normal: Option<(i64, i64)> = None;
    for i in 0..n {
        let o = 8 + i * size;
        let (seg, mt, rate, rate_frac) = if v == 1 {
            (
                u64_at(elst, o).unwrap() as i64,
                u64_at(elst, o + 8).unwrap() as i64,
                u16_at(elst, o + 16).unwrap(),
                u16_at(elst, o + 18).unwrap(),
            )
        } else {
            (
                u32_at(elst, o).unwrap() as i64,
                u32_at(elst, o + 4).unwrap() as i32 as i64,
                u16_at(elst, o + 8).unwrap(),
                u16_at(elst, o + 10).unwrap(),
            )
        };
        if mt == -1 {
            if normal.is_some() {
                return Err(Error::Unsupported("edit list"));
            }
            empty += seg;
        } else {
            if normal.is_some() || rate != 1 || rate_frac != 0 {
                return Err(Error::Unsupported("edit list"));
            }
            normal = Some((seg, mt));
        }
    }
    let (seg, media_time) = normal.ok_or(Error::Unsupported("edit list"))?;
    Ok(EditMap {
        empty,
        media_time,
        seg: (seg > 0).then_some(seg),
    })
}

/// The movie-timescale length of every edit together: what an edit list of
/// any shape presents (VID-50).
fn edits_length(trak: &Node) -> Result<EditMap> {
    let bad = Error::Malformed("elst");
    let elst = trak
        .path(&[b"edts", b"elst"])
        .and_then(Node::payload)
        .ok_or(bad.clone())?;
    let wide = fullbox_version(elst)? == 1;
    let n = u32_at(elst, 4).ok_or(bad.clone())? as usize;
    let size = if wide { 20 } else { 12 };
    if elst.len() < 8 + n * size {
        return Err(bad);
    }
    let mut total = 0i64;
    for i in 0..n {
        let o = 8 + i * size;
        let seg = if wide {
            u64_at(elst, o).unwrap() as i64
        } else {
            u32_at(elst, o).unwrap() as i64
        };
        total = total.saturating_add(seg.max(0));
    }
    Ok(EditMap {
        empty: 0,
        media_time: 0,
        seg: (total > 0).then_some(total),
    })
}

fn elst_node(empty: i64, media_time: i64, seg: i64) -> Node {
    let mut entries: Vec<(i64, i64)> = Vec::new();
    if empty > 0 {
        entries.push((empty, -1));
    }
    entries.push((seg, media_time));
    let wide = entries
        .iter()
        .any(|&(s, m)| s > u32::MAX as i64 || m > i32::MAX as i64);
    let mut b = vec![u8::from(wide), 0, 0, 0];
    b.extend_from_slice(&(entries.len() as u32).to_be_bytes());
    for (s, m) in entries {
        if wide {
            b.extend_from_slice(&(s as u64).to_be_bytes());
            b.extend_from_slice(&(m as u64).to_be_bytes());
        } else {
            b.extend_from_slice(&(s as u32).to_be_bytes());
            b.extend_from_slice(&(m as i32 as u32).to_be_bytes());
        }
        b.extend_from_slice(&[0, 1, 0, 0]);
    }
    Node::container(b"edts", vec![Node::data(b"elst", b)])
}

/// Every data reference must be in this file (`url ` with the self flag).
fn self_contained(trak: &Node) -> Result<()> {
    let Some(dinf) = trak
        .path(&[b"mdia", b"minf", b"dinf"])
        .and_then(Node::payload)
    else {
        return Ok(());
    };
    for d in Node::parse_all(dinf)? {
        if &d.typ != b"dref" {
            continue;
        }
        let p = d.payload().unwrap();
        for e in Node::parse_all(p.get(8..).unwrap_or(&[]))? {
            let flags = e.payload().and_then(|x| x.get(3).copied()).unwrap_or(0);
            if flags & 1 == 0 {
                return Err(Error::Unsupported("external media reference"));
            }
        }
    }
    Ok(())
}

/// Read a length-delimited MPEG-4 descriptor, including its tag.
fn descriptor(data: &[u8], tag: u8) -> Option<&[u8]> {
    if *data.first()? != tag {
        return None;
    }
    let mut size = 0usize;
    for i in 1..=4 {
        let b = *data.get(i)?;
        size = size * 128 + usize::from(b & 0x7f);
        if b & 0x80 == 0 {
            return data.get(i + 1..i + 1 + size);
        }
    }
    None
}

fn aac_lc_entry(stbl: &Node) -> Option<()> {
    let stsd = stbl.child(b"stsd")?.payload()?;
    if u32_at(stsd, 4)? != 1 {
        return None;
    }
    let (kind, start, end) = header(stsd, 8).ok()?;
    if &kind != b"mp4a" {
        return None;
    }
    let entry = stsd.get(8 + start..8 + end)?;
    let prefix = match u16_at(entry, 8)? {
        0 => 28,
        1 => 44,
        2 => 64,
        _ => return None,
    };
    let children = Node::parse_all(entry.get(prefix..)?).ok()?;
    let bytes = children.iter().find_map(|node| match &node.typ {
        b"esds" => node.payload().map(ToOwned::to_owned),
        b"wave" => Node::parse_all(node.payload()?)
            .ok()?
            .into_iter()
            .find(|child| &child.typ == b"esds")?
            .payload()
            .map(ToOwned::to_owned),
        _ => None,
    })?;
    let es = descriptor(bytes.get(4..)?, 3)?;
    let flags = *es.get(2)?;
    let mut start = 3 + if flags & 0x80 != 0 { 2 } else { 0 };
    if flags & 0x40 != 0 {
        start += 1 + usize::from(*es.get(start)?);
    }
    if flags & 0x20 != 0 {
        start += 2;
    }
    let config = descriptor(es.get(start..)?, 4)?;
    if config.first() != Some(&0x40) {
        return None;
    }
    let asc = descriptor(config.get(13..)?, 5)?;
    (asc.first()? >> 3 == 2).then_some(())
}

fn write_aac_roll(stbl: &mut Node, count: u32) {
    let children = stbl.children_mut().expect("sample table container");
    if children.iter().any(|node| {
        matches!(&node.typ, b"sgpd" | b"sbgp")
            && node.payload().and_then(|p| p.get(4..8)) == Some(b"roll")
    }) {
        return;
    }
    // The trim retains one AAC-LC packet before the edit for decoder overlap.
    // Advertise that roll distance so readers respect the explicit edit list.
    let mut description = b"\x01\0\0\0roll".to_vec();
    description.extend_from_slice(&2u32.to_be_bytes());
    description.extend_from_slice(&1u32.to_be_bytes());
    description.extend_from_slice(&(-1i16).to_be_bytes());
    let mut mapping = b"\0\0\0\0roll".to_vec();
    mapping.extend_from_slice(&1u32.to_be_bytes());
    mapping.extend_from_slice(&count.to_be_bytes());
    mapping.extend_from_slice(&1u32.to_be_bytes());
    children.push(Node::data(b"sgpd", description));
    children.push(Node::data(b"sbgp", mapping));
}

struct Track {
    /// Index among `moov`'s children.
    at: usize,
    id: u32,
    handler: [u8; 4],
    timescale: u32,
    edit: EditMap,
    /// The edit list has another shape than [`EditMap`]'s; `edit` then holds
    /// its whole length alone, for `inspect`'s duration (VID-50).
    odd_edits: bool,
    /// Rows for the editor; empty when only inspected.
    tables: Tables,
    facts: tables::Facts,
}

impl Track {
    fn is_video(&self) -> bool {
        &self.handler == b"vide"
    }
    /// Movie-timescale length the track presents.
    fn shown(&self, movie_ts: u32) -> i64 {
        self.shown_at(movie_ts, movie_ts)
    }

    fn shown_at(&self, movie_ts: u32, target_ts: u32) -> i64 {
        let seg = if let Some(seg) = self.edit.seg {
            rescale(seg, movie_ts, target_ts, Round::Nearest)
        } else {
            let end = self.facts.end();
            rescale(
                end - self.edit.media_time,
                self.timescale,
                target_ts,
                Round::Ceil,
            )
            .max(0)
        };
        rescale(self.edit.empty, movie_ts, target_ts, Round::Nearest) + seg
    }
}

/// Repair a contradictory decode tail in a video with a matching audio track.
/// A long sample that is also last in presentation order could be a deliberate
/// hold. Only repair an overlapping tail when the preceding cadence is uniform
/// and the audio ends at the independently inferred picture boundary.
fn normalize_video_tail(tracks: &mut [Track], movie_ts: u32) -> Option<usize> {
    let mut videos = tracks.iter().enumerate().filter(|(_, t)| t.is_video());
    let (index, video) = videos.next()?;
    if videos.next().is_some() || video.odd_edits {
        return None;
    }
    let mut audio = tracks.iter().filter(|t| &t.handler == b"soun");
    let audio_end = audio.next()?.shown(movie_ts);
    if audio.next().is_some() {
        return None;
    }
    let f = &video.facts;
    let (last_pts, last_dur) = f.last?;
    let frame = f.first_dur;
    // Three or more samples before the last, all of one duration.
    if f.count < 4 || frame == 0 || last_dur <= frame || !f.head_uniform {
        return None;
    }
    let latest_pts = f.head_max_pts?;
    let nominal_media_end = latest_pts + i64::from(frame);
    if last_pts >= latest_pts || last_pts + i64::from(last_dur) <= nominal_media_end {
        return None;
    }
    let segment = rescale(
        nominal_media_end - video.edit.media_time,
        video.timescale,
        movie_ts,
        Round::Ceil,
    );
    let end = video.edit.empty + segment;
    let tolerance = rescale(i64::from(frame) * 3, video.timescale, movie_ts, Round::Ceil);
    if segment <= 0
        || (audio_end - end).abs() > tolerance
        || video.shown(movie_ts) - end <= tolerance
    {
        return None;
    }
    let track = &mut tracks[index];
    track.facts.set_last_dur(frame);
    if let Some(last) = track.tables.samples.last_mut() {
        last.dur = frame;
    }
    track.edit.seg = Some(segment);
    Some(index)
}

/// The movie's tracks: with their rows when `rows` (the editor), else with
/// their facts alone (`inspect`). Every track spends from one `budget`.
/// `lenient` (`inspect`, the frame index) reads an edit list the editor
/// refuses as its length alone, marked `odd_edits` (VID-50).
fn tracks(moov: &Node, budget: &mut u64, rows: bool, lenient: bool) -> Result<Vec<Track>> {
    let mut out = Vec::new();
    for (at, trak) in moov.children().iter().enumerate() {
        if &trak.typ != b"trak" {
            continue;
        }
        let id = tkhd(
            trak.child(b"tkhd")
                .and_then(Node::payload)
                .ok_or(Error::Malformed("tkhd"))?,
        )?
        .id;
        let mdhd = trak
            .path(&[b"mdia", b"mdhd"])
            .and_then(Node::payload)
            .ok_or(Error::Malformed("mdhd"))?;
        let (timescale, _, _) = time_fields(mdhd)?;
        if timescale == 0 {
            return Err(Error::Malformed("timescale"));
        }
        let hdlr = trak
            .path(&[b"mdia", b"hdlr"])
            .and_then(Node::payload)
            .ok_or(Error::Malformed("hdlr"))?;
        let handler: [u8; 4] = hdlr
            .get(8..12)
            .ok_or(Error::Malformed("hdlr"))?
            .try_into()
            .unwrap();
        self_contained(trak)?;
        let stbl = trak
            .path(&[b"mdia", b"minf", b"stbl"])
            .ok_or(Error::Malformed("stbl"))?;
        let (tables, facts) = if rows {
            let tables = tables::read(stbl, budget)?;
            let facts = tables::Facts::of(&tables.samples);
            (tables, facts)
        } else {
            (Tables::default(), tables::facts(stbl, budget)?)
        };
        let (edit, odd_edits) = match edit_map(trak) {
            Err(Error::Unsupported("edit list")) if lenient => (edits_length(trak)?, true),
            other => (other?, false),
        };
        out.push(Track {
            at,
            id,
            handler,
            timescale,
            edit,
            odd_edits,
            tables,
            facts,
        });
    }
    Ok(out)
}

/// The tracks, with their rows when `rows` (the editor) or the file is
/// fragmented; rows of every track and fragment share one budget (V2).
fn read_tracks<R: Read + Seek>(
    src: &mut R,
    layout: &Layout,
    moov: &Node,
    rows: bool,
) -> Result<Vec<Track>> {
    let fragmented = !layout.fragments.is_empty();
    let mut budget = MAX_SAMPLES;
    let mut tracks = tracks(moov, &mut budget, rows || fragmented, !rows)?;
    if !fragmented {
        return Ok(tracks);
    }
    let defaults = fragments::defaults(
        moov.child(b"mvex")
            .and_then(Node::payload)
            .ok_or(Error::Malformed("missing mvex"))?,
    )?;
    let mut indexed = HashMap::new();
    for track in &mut tracks {
        let Some(&defaults) = defaults.get(&track.id) else {
            continue;
        };
        let tables = &mut track.tables;
        if !tables.samples.is_empty()
            || tables.sdtp.is_some()
            || tables.partial_sync.is_some()
            || !tables.groupings.is_empty()
        {
            return Err(Error::Unsupported(
                "fragment track with initial sample tables",
            ));
        }
        let descriptions = moov.children()[track.at]
            .path(&[b"mdia", b"minf", b"stbl", b"stsd"])
            .and_then(Node::payload)
            .and_then(|data| u32_at(data, 4))
            .ok_or(Error::Malformed("fragment sample descriptions"))?;
        if indexed
            .insert(
                track.id,
                FragmentTrack {
                    defaults,
                    descriptions,
                    tables,
                },
            )
            .is_some()
        {
            return Err(Error::Malformed("duplicate track id"));
        }
    }
    for fragment in &layout.fragments {
        let data = read_exact_at(
            src,
            fragment.start,
            (fragment.end - fragment.start) as usize,
        )?;
        let (_, start, end) = header(&data, 0)?;
        fragments::index(
            &data[start..end],
            fragment.start,
            &layout.media,
            &mut indexed,
            &mut budget,
        )?;
    }
    drop(indexed);
    for track in &mut tracks {
        track.facts = tables::Facts::of(&track.tables.samples);
    }
    if !tracks
        .iter()
        .any(|t| t.is_video() && !t.tables.samples.is_empty())
    {
        return Err(Error::Malformed("no fragment video samples"));
    }
    Ok(tracks)
}

#[derive(Clone, Copy)]
enum Round {
    Floor,
    Ceil,
    Nearest,
}

fn rescale(v: i64, from: u32, to: u32, r: Round) -> i64 {
    let n = v as i128 * to as i128;
    let d = from as i128;
    let q = match r {
        Round::Floor => n.div_euclid(d),
        Round::Ceil => -(-n).div_euclid(d),
        Round::Nearest => (n * 2 + d).div_euclid(d * 2),
    };
    q as i64
}

// ─── the video sample entry ────────────────────────────────────────────────

/// Size of the fixed VisualSampleEntry fields before its child boxes.
const VISUAL_FIXED: usize = 78;

struct Entry {
    typ: [u8; 4],
    fixed: Vec<u8>,
    children: Vec<Node>,
}

impl Entry {
    fn width(&self) -> u32 {
        u16_at(&self.fixed, 24).unwrap() as u32
    }
    fn height(&self) -> u32 {
        u16_at(&self.fixed, 26).unwrap() as u32
    }
    fn codec(&self) -> Option<Codec> {
        match &self.typ {
            b"avc1" | b"avc3" | b"dvav" | b"dva1" => Some(Codec::Avc),
            b"hvc1" | b"hev1" | b"dvh1" | b"dvhe" => Some(Codec::Hevc),
            _ => None,
        }
    }
    fn config(&self) -> Option<&Node> {
        self.children
            .iter()
            .find(|c| &c.typ == b"avcC" || &c.typ == b"hvcC")
    }
    fn to_node(&self) -> Node {
        let mut p = self.fixed.clone();
        self.children.iter().for_each(|c| c.write(&mut p));
        Node::data(&self.typ, p)
    }
}

/// The single sample entry of a video track's `stsd`.
fn video_entry(trak: &Node) -> Result<Entry> {
    let stsd = trak
        .path(&[b"mdia", b"minf", b"stbl", b"stsd"])
        .and_then(Node::payload)
        .ok_or(Error::Malformed("stsd"))?;
    if u32_at(stsd, 4) != Some(1) {
        return Err(Error::Unsupported("several sample descriptions"));
    }
    let body = stsd.get(8..).ok_or(Error::Malformed("stsd"))?;
    let (typ, hl, total) = header(body, 0)?;
    let p = &body[hl..total];
    if p.len() < VISUAL_FIXED {
        return Err(Error::Malformed("visual sample entry"));
    }
    Ok(Entry {
        typ,
        fixed: p[..VISUAL_FIXED].to_vec(),
        children: Node::parse_all(&p[VISUAL_FIXED..])?,
    })
}

fn put_video_entry(trak: &mut Node, e: &Entry) {
    let stsd = trak
        .path_mut(&[b"mdia", b"minf", b"stbl", b"stsd"])
        .unwrap();
    let old = stsd.payload().unwrap();
    let mut p = old[..8].to_vec();
    e.to_node().write(&mut p);
    *stsd.payload_mut().unwrap() = p;
}

/// The parameter sets in `avcC`/`hvcC`, each rewritten by `f`.
fn map_config(
    codec: Codec,
    cfg: &[u8],
    f: &mut dyn FnMut(&[u8]) -> Result<Vec<u8>>,
) -> Result<Vec<u8>> {
    let bad = || Error::Malformed("decoder configuration");
    let mut out = Vec::with_capacity(cfg.len() + 16);
    let mut nal = |out: &mut Vec<u8>, p: &mut usize| -> Result<()> {
        let n = u16_at(cfg, *p).ok_or_else(bad)? as usize;
        let src = cfg.get(*p + 2..*p + 2 + n).ok_or_else(bad)?;
        let new = if sps::is_sps(codec, src) {
            f(src)?
        } else {
            src.to_vec()
        };
        out.extend_from_slice(&(u16::try_from(new.len()).map_err(|_| bad())?).to_be_bytes());
        out.extend_from_slice(&new);
        *p += 2 + n;
        Ok(())
    };
    match codec {
        Codec::Avc => {
            out.extend_from_slice(cfg.get(..6).ok_or_else(bad)?);
            let mut p = 6;
            for _ in 0..(cfg[5] & 0x1f) {
                nal(&mut out, &mut p)?;
            }
            let pps = *cfg.get(p).ok_or_else(bad)?;
            out.push(pps);
            p += 1;
            for _ in 0..pps {
                nal(&mut out, &mut p)?;
            }
            // High-profile extension fields (chroma, depths, SPS-ext) as they were.
            out.extend_from_slice(&cfg[p..]);
        }
        Codec::Hevc => {
            out.extend_from_slice(cfg.get(..23).ok_or_else(bad)?);
            let mut p = 23;
            for _ in 0..cfg[22] {
                out.push(*cfg.get(p).ok_or_else(bad)?);
                let n = u16_at(cfg, p + 1).ok_or_else(bad)?;
                out.extend_from_slice(&n.to_be_bytes());
                p += 3;
                for _ in 0..n {
                    nal(&mut out, &mut p)?;
                }
            }
            out.extend_from_slice(&cfg[p..]);
        }
    }
    Ok(out)
}

fn nal_length_size(codec: Codec, cfg: &[u8]) -> Result<usize> {
    let b = match codec {
        Codec::Avc => cfg.get(4),
        Codec::Hevc => cfg.get(21),
    };
    Ok((*b.ok_or(Error::Malformed("decoder configuration"))? & 3) as usize + 1)
}

fn config_sps(codec: Codec, cfg: &[u8]) -> Result<Vec<Vec<u8>>> {
    let mut found = Vec::new();
    map_config(codec, cfg, &mut |n| {
        found.push(n.to_vec());
        Ok(n.to_vec())
    })?;
    Ok(found)
}

/// Rewrites the SPS NAL units inside one length-prefixed sample; `None` when
/// the sample carries none.
fn rewrite_in_band(
    codec: Codec,
    len_size: usize,
    data: &[u8],
    f: &mut dyn FnMut(&[u8]) -> Result<Vec<u8>>,
) -> Result<Option<Vec<u8>>> {
    let bad = || Error::Malformed("video sample NAL units");
    let mut p = 0usize;
    let mut out = Vec::new();
    let mut changed = false;
    while p < data.len() {
        let l = data.get(p..p + len_size).ok_or_else(bad)?;
        let n = l.iter().fold(0usize, |a, &b| (a << 8) | b as usize);
        let nal = data.get(p + len_size..p + len_size + n).ok_or_else(bad)?;
        let new = if sps::is_sps(codec, nal) {
            changed = true;
            f(nal)?
        } else {
            nal.to_vec()
        };
        if len_size < 4 && new.len() >= 1 << (8 * len_size) {
            return Err(bad());
        }
        let len = (new.len() as u32).to_be_bytes();
        out.extend_from_slice(&len[4 - len_size..]);
        out.extend_from_slice(&new);
        p += len_size + n;
    }
    Ok(changed.then_some(out))
}

// ─── geometry ──────────────────────────────────────────────────────────────

/// The track matrix's rotation part, as integers in {-1, 0, 1}.
#[derive(Clone, Copy)]
struct Rot {
    a: i64,
    b: i64,
    c: i64,
    d: i64,
}

fn read_matrix(tk: &[u8], at: usize) -> Result<(Rot, i32, i32)> {
    let f = |i: usize| u32_at(tk, at + i * 4).unwrap() as i32;
    let unit = |v: i32| match v {
        0 => Ok(0),
        0x10000 => Ok(1),
        -0x10000 => Ok(-1),
        _ => Err(Error::Unsupported("track matrix")),
    };
    let r = Rot {
        a: unit(f(0))?,
        b: unit(f(1))?,
        c: unit(f(3))?,
        d: unit(f(4))?,
    };
    if r.a * r.d - r.b * r.c == 0 || (r.a != 0 && r.b != 0) {
        return Err(Error::Unsupported("track matrix"));
    }
    Ok((r, f(6), f(7)))
}

impl Rot {
    fn apply(&self, x: i64, y: i64) -> (i64, i64) {
        (self.a * x + self.c * y, self.b * x + self.d * y)
    }
    /// The smallest corner of a `w`×`h` picture after the rotation.
    fn min_corner(&self, w: i64, h: i64) -> (i64, i64) {
        let pts = [
            self.apply(0, 0),
            self.apply(w, 0),
            self.apply(0, h),
            self.apply(w, h),
        ];
        (
            pts.iter().map(|p| p.0).min().unwrap(),
            pts.iter().map(|p| p.1).min().unwrap(),
        )
    }
    fn swaps(&self) -> bool {
        self.a == 0
    }
    /// Displayed rect → rect in the stored picture of size `w`×`h`.
    fn stored_rect(
        &self,
        w: i64,
        h: i64,
        x: i64,
        y: i64,
        rw: i64,
        rh: i64,
    ) -> (i64, i64, i64, i64) {
        let (mx, my) = self.min_corner(w, h);
        // Inverse of an orthogonal integer matrix is its transpose.
        let inv = |qx: i64, qy: i64| {
            let (px, py) = (qx + mx, qy + my);
            (self.a * px + self.b * py, self.c * px + self.d * py)
        };
        let (p0, p1) = (inv(x, y), inv(x + rw, y + rh));
        (
            p0.0.min(p1.0),
            p0.1.min(p1.1),
            (p0.0 - p1.0).abs(),
            (p0.1 - p1.1).abs(),
        )
    }
    fn display_rect(
        &self,
        w: i64,
        h: i64,
        x: i64,
        y: i64,
        rw: i64,
        rh: i64,
    ) -> (i64, i64, i64, i64) {
        let (mx, my) = self.min_corner(w, h);
        let (p0, p1) = (self.apply(x, y), self.apply(x + rw, y + rh));
        (
            p0.0.min(p1.0) - mx,
            p0.1.min(p1.1) - my,
            (p0.0 - p1.0).abs(),
            (p0.1 - p1.1).abs(),
        )
    }
    fn degrees(&self) -> u32 {
        match (self.a, self.b) {
            (1, 0) => 0,
            (0, 1) => 90,
            (-1, 0) => 180,
            _ => 270,
        }
    }
}

/// The clean aperture as (x, y, w, h) in the entry's pixels.
fn read_clap(e: &Entry) -> Result<Option<(i64, i64, i64, i64)>> {
    let Some(c) = e.children.iter().find(|c| &c.typ == b"clap") else {
        return Ok(None);
    };
    let p = c.payload().unwrap();
    let f = |i: usize| -> Result<(i64, i64)> {
        let n = u32_at(p, i * 8).ok_or(Error::Malformed("clap"))? as i32 as i64;
        let d = u32_at(p, i * 8 + 4).ok_or(Error::Malformed("clap"))? as i32 as i64;
        if d <= 0 {
            return Err(Error::Malformed("clap"));
        }
        Ok((n, d))
    };
    let (w, h, ho, vo) = (f(0)?, f(1)?, f(2)?, f(3)?);
    if w.0 % w.1 != 0 || h.0 % h.1 != 0 {
        return Err(Error::Unsupported("fractional clean aperture"));
    }
    let (cw, ch) = (w.0 / w.1, h.0 / h.1);
    // Offsets of the aperture centre from the picture centre: x = (W - w)/2 + ho.
    let x2 = (e.width() as i64 - cw) * ho.1 + 2 * ho.0;
    let y2 = (e.height() as i64 - ch) * vo.1 + 2 * vo.0;
    if x2 % (2 * ho.1) != 0 || y2 % (2 * vo.1) != 0 {
        return Err(Error::Unsupported("fractional clean aperture"));
    }
    Ok(Some((x2 / (2 * ho.1), y2 / (2 * vo.1), cw, ch)))
}

fn clap_node(entry_w: i64, entry_h: i64, x: i64, y: i64, w: i64, h: i64) -> Node {
    let mut p = Vec::with_capacity(32);
    for (n, d) in [
        (w, 1),
        (h, 1),
        (2 * x + w - entry_w, 2),
        (2 * y + h - entry_h, 2),
    ] {
        p.extend_from_slice(&(n as i32 as u32).to_be_bytes());
        p.extend_from_slice(&(d as u32).to_be_bytes());
    }
    Node::data(b"clap", p)
}

fn square_pixels(e: &Entry) -> Result<()> {
    if let Some(p) = e
        .children
        .iter()
        .find(|c| &c.typ == b"pasp")
        .and_then(Node::payload)
    {
        if u32_at(p, 0) != u32_at(p, 4) {
            return Err(Error::Unsupported("non-square pixels"));
        }
    }
    Ok(())
}

/// The visible picture of the video track: (x, y, w, h) in the entry's pixels.
/// The stream's own crop window, when the codec has one.
fn stream_window(e: &Entry) -> Result<Option<Window>> {
    let (Some(codec), Some(cfg)) = (e.codec(), e.config().and_then(Node::payload)) else {
        return Ok(None);
    };
    match config_sps(codec, cfg)?.first() {
        Some(s) => Ok(Some(sps::read_window(codec, s)?)),
        None => Ok(None),
    }
}

/// True when the stream window crops more than the sample entry says: a
/// file written by an earlier version of this editor, whose entry kept the
/// uncropped size (VID-01).
fn stream_cropped(e: &Entry) -> Result<bool> {
    Ok(stream_window(e)?.is_some_and(|w| (w.width(), w.height()) != (e.width(), e.height())))
}

/// True when the stream window is a real crop, not the encoder's alignment
/// padding (a 1080p H.264 stream codes 1088 rows and drops 8 at the bottom):
/// it starts away from the top-left, or drops 16 pixels or more.
fn window_is_crop(e: &Entry) -> Result<bool> {
    Ok(stream_window(e)?
        .is_some_and(|w| w.left > 0 || w.top > 0 || w.right >= 16 || w.bottom >= 16))
}

/// The visible picture of the video track: (x, y, w, h) in the entry's
/// pixels for a clean aperture, or the stream window's size.
fn visible(e: &Entry) -> Result<(i64, i64, i64, i64)> {
    if let Some(c) = read_clap(e)? {
        return Ok(c);
    }
    if stream_cropped(e)? {
        let w = stream_window(e)?.unwrap();
        return Ok((0, 0, w.width() as i64, w.height() as i64));
    }
    Ok((0, 0, e.width() as i64, e.height() as i64))
}

fn crop_window(old: &Window, x: i64, y: i64, w: i64, h: i64) -> Window {
    let mut n = *old;
    n.left = old.left + x as u32;
    n.top = old.top + y as u32;
    n.right = old.right + (old.width() as i64 - x - w) as u32;
    n.bottom = old.bottom + (old.height() as i64 - y - h) as u32;
    n
}

/// What a crop changes, decided before any byte is written.
struct CropPlan {
    /// Rect in the visible picture's pixels (x, y, w, h).
    rect: (i64, i64, i64, i64),
    method: CropMethod,
    codec: Option<Codec>,
    len_size: usize,
    display: (u32, u32, u32, u32),
}

fn plan_crop(trak: &Node, req: &CropRequest) -> Result<CropPlan> {
    let tk = trak.child(b"tkhd").and_then(Node::payload).unwrap();
    let (rot, _, _) = read_matrix(tk, tkhd(tk)?.matrix_at)?;
    let e = video_entry(trak)?;
    square_pixels(&e)?;
    let (_, _, vw, vh) = visible(&e)?;
    let (dw, dh) = if rot.swaps() { (vh, vw) } else { (vw, vh) };
    let (x, y, w, h) = (req.x as i64, req.y as i64, req.w as i64, req.h as i64);
    if w <= 0 || h <= 0 || x + w > dw || y + h > dh {
        return Err(Error::Unsupported("crop outside the picture"));
    }
    let (mut sx, mut sy, mut sw, mut sh) = rot.stored_rect(vw, vh, x, y, w, h);
    let codec = e.codec();
    let mut len_size = 0;
    match req.method {
        CropMethod::CleanAperture => {
            if window_is_crop(&e)? {
                return Err(Error::Unsupported(
                    "clean aperture over a parameter-set crop",
                ));
            }
        }
        CropMethod::ParameterSets => {
            let codec =
                codec.ok_or(Error::Unsupported("parameter-set crop needs H.264 or HEVC"))?;
            if read_clap(&e)?.is_some() {
                return Err(Error::Unsupported("clean aperture with parameter-set crop"));
            }
            let cfg = e
                .config()
                .and_then(Node::payload)
                .ok_or(Error::Malformed("decoder configuration"))?;
            len_size = nal_length_size(codec, cfg)?;
            let all = config_sps(codec, cfg)?;
            let first = all
                .first()
                .ok_or(Error::Malformed("no sequence parameter set"))?;
            let win = sps::read_window(codec, first)?;
            // Snap inward to the window's step.
            let (ux, uy) = (win.unit_x as i64, win.unit_y as i64);
            let (x0, y0) = ((sx + ux - 1) / ux * ux, (sy + uy - 1) / uy * uy);
            let (x1, y1) = ((sx + sw) / ux * ux, (sy + sh) / uy * uy);
            if x1 <= x0 || y1 <= y0 {
                return Err(Error::Unsupported("crop smaller than the codec step"));
            }
            (sx, sy, sw, sh) = (x0, y0, x1 - x0, y1 - y0);
        }
    }
    let d = rot.display_rect(vw, vh, sx, sy, sw, sh);
    Ok(CropPlan {
        rect: (sx, sy, sw, sh),
        method: req.method,
        codec,
        len_size,
        display: (d.0 as u32, d.1 as u32, d.2 as u32, d.3 as u32),
    })
}

/// Writes the crop into the track header and sample entry.
fn apply_crop(trak: &mut Node, plan: &CropPlan) -> Result<()> {
    let mut e = video_entry(trak)?;
    let (vx, vy, vw, vh) = visible(&e)?;
    let (x, y, w, h) = plan.rect;
    match plan.method {
        CropMethod::CleanAperture => {
            let node = clap_node(e.width() as i64, e.height() as i64, vx + x, vy + y, w, h);
            if let Some(i) = e.children.iter().position(|c| &c.typ == b"clap") {
                e.children[i] = node;
            } else {
                // Clean aperture comes before the pixel aspect box (ISO 14496-12
                // 12.1.3); otherwise after the codec configuration.
                let at = e
                    .children
                    .iter()
                    .position(|c| &c.typ == b"pasp")
                    .or_else(|| {
                        e.children
                            .iter()
                            .position(|c| &c.typ == b"avcC" || &c.typ == b"hvcC")
                            .map(|i| i + 1)
                    })
                    .unwrap_or(e.children.len());
                e.children.insert(at, node);
            }
        }
        CropMethod::ParameterSets => {
            let codec = plan.codec.unwrap();
            let ci = e
                .children
                .iter()
                .position(|c| &c.typ == b"avcC" || &c.typ == b"hvcC")
                .unwrap();
            let cfg = e.children[ci].payload().unwrap().to_vec();
            let new = map_config(codec, &cfg, &mut |nal| {
                let win = sps::read_window(codec, nal)?;
                sps::with_window(codec, nal, &crop_window(&win, x, y, w, h))
            })?;
            *e.children[ci].payload_mut().unwrap() = new;
            // Square pixels said outright (`pasp` 1:1, VID-01). Without it
            // Android's MediaMetadataRetriever (gallery thumbnails, Samsung
            // Gallery) sizes the frame from `tkhd`, which keeps the full
            // width below, and stretches the crop back over it; with it, the
            // frame is the window's size (measured on the S25 8K clip).
            if !e.children.iter().any(|c| &c.typ == b"pasp") {
                let at = e
                    .children
                    .iter()
                    .position(|c| &c.typ == b"btrt")
                    .unwrap_or(e.children.len());
                let mut one = 1u32.to_be_bytes().to_vec();
                one.extend_from_slice(&1u32.to_be_bytes());
                e.children.insert(at, Node::data(b"pasp", one));
            }
            // The sample entry and track header take the cropped size
            // (VID-01, measured 2026-12-02): Android's MediaStore and gallery
            // size the video from the entry, so a full-size entry stretched
            // the crop back over the full width. Apple reads the size from
            // `tkhd` and ignores the window's offsets, so a file cropped here
            // shows there at the right size but from the top-left corner;
            // that is the accepted cost of one method per platform, and
            // better than a stretched picture.
            e.fixed[24..26].copy_from_slice(&(w as u16).to_be_bytes());
            e.fixed[26..28].copy_from_slice(&(h as u16).to_be_bytes());
        }
    }
    put_video_entry(trak, &e);

    // QuickTime track aperture modes (`tapt`, iPhone video): the clean and
    // production apertures follow the crop; the encoded size stays.
    if let Some(tapt) = trak.child_mut(b"tapt") {
        let mut kids = Node::parse_all(tapt.payload().unwrap_or(&[]))?;
        for k in kids
            .iter_mut()
            .filter(|k| &k.typ == b"clef" || &k.typ == b"prof")
        {
            if let Some(p) = k.payload_mut().filter(|p| p.len() >= 12) {
                put_u32(p, 4, (w as u32) << 16);
                put_u32(p, 8, (h as u32) << 16);
            }
        }
        let mut bytes = Vec::new();
        kids.iter().for_each(|k| k.write(&mut bytes));
        *tapt.payload_mut().unwrap() = bytes;
    }

    // Track size and the matrix translation follow the new picture.
    let tk = trak.child_mut(b"tkhd").unwrap().payload_mut().unwrap();
    let t = tkhd(tk)?;
    let (rot, tx, ty) = read_matrix(tk, t.matrix_at)?;
    if (tx, ty) != (0, 0) {
        let (mx, my) = rot.min_corner(vw, vh);
        if (tx as i64, ty as i64) != (-mx << 16, -my << 16) {
            return Err(Error::Unsupported("track matrix translation"));
        }
        let (nx, ny) = rot.min_corner(w, h);
        put_u32(tk, t.matrix_at + 24, ((-nx) << 16) as i32 as u32);
        put_u32(tk, t.matrix_at + 28, ((-ny) << 16) as i32 as u32);
    }
    put_u32(tk, t.matrix_at + 36, (w as u32) << 16);
    put_u32(tk, t.matrix_at + 40, (h as u32) << 16);
    Ok(())
}

// ─── public entry points ───────────────────────────────────────────────────

fn movie(layout: &Layout) -> Result<(Node, u32, u64)> {
    let moov = Node::parse_box(&layout.moov)?;
    let mvhd = moov
        .child(b"mvhd")
        .and_then(Node::payload)
        .ok_or(Error::Malformed("mvhd"))?;
    let (ts, dur, _) = time_fields(mvhd)?;
    if ts == 0 {
        return Err(Error::Malformed("timescale"));
    }
    Ok((moov, ts, dur))
}

/// Where a picture that starts late ends, or 0 without one: Media3 leaves the
/// gap before it out of the movie header (AUD-62, AUD-65).
fn late_video_end(tracks: &[Track], movie_ts: u32) -> u64 {
    tracks
        .iter()
        .filter(|t| t.edit.empty > 0 && t.is_video())
        .map(|t| t.shown(movie_ts))
        .max()
        .unwrap_or(0)
        .max(0) as u64
}

/// What the editor needs to know before offering a trim or crop. Fails for a
/// file it cannot edit, with the reason.
pub fn inspect<R: Read + Seek>(src: &mut R) -> Result<VideoInfo> {
    let layout = scan(src)?;
    let (moov, ts, dur) = movie(&layout)?;
    let fragmented = !layout.fragments.is_empty();
    let mut tracks = read_tracks(src, &layout, &moov, false)?;
    if !fragmented {
        normalize_video_tail(&mut tracks, ts);
    }
    let video = tracks
        .iter()
        .find(|t| t.is_video() && (!fragmented || t.facts.count > 0))
        .ok_or(Error::Unsupported("no video track"))?;
    let trak = &moov.children()[video.at];
    let tk = trak.child(b"tkhd").and_then(Node::payload).unwrap();
    let (rot, _, _) = read_matrix(tk, tkhd(tk)?.matrix_at)?;
    let e = facts_entry(trak)?;
    let (vw, vh) = shown_size(&e)?;
    let (width, height) = if rot.swaps() { (vh, vw) } else { (vw, vh) };
    let codec = e.codec();
    // A configuration this parser cannot walk leaves the transfer unknown;
    // a decoder may still read the stream (VID-50).
    let parameter_sets = match (codec, e.config().and_then(Node::payload)) {
        (Some(c), Some(cfg)) => config_sps(c, cfg).unwrap_or_default(),
        _ => Vec::new(),
    };
    let first_sps = parameter_sets.first().map(Vec::as_slice);
    // Only a crop steps by it; a window this parser cannot read does not
    // stop the facts (VID-50).
    let crop_step = match (codec, first_sps) {
        (Some(c), Some(s)) => sps::read_window(c, s).map_or(1, |w| w.unit_x.max(w.unit_y)),
        _ => 1,
    };
    let frame = video.facts.first_dur as i64;
    let media = video.facts.dur_sum;
    let fps = if media > 0 {
        video.facts.count as f64 * video.timescale as f64 / media as f64
    } else {
        0.0
    };
    let audio_bitrate = tracks
        .iter()
        .filter(|t| &t.handler == b"soun")
        .map(track_bitrate)
        .sum();
    // An old movie header can outlast every playable track. Editing and
    // compression use the presentation timeline backed by the track edits
    // and samples, including any audio that continues past the last picture.
    let too_long = tracks
        .iter()
        .map(|t| t.facts.count as u64 + t.facts.group_rows)
        .sum::<u64>()
        > MAX_SAMPLES;
    let playable_end = tracks
        .iter()
        .filter(|t| t.is_video() || &t.handler == b"soun")
        .map(|t| t.shown(ts))
        .max()
        .unwrap_or(0)
        .max(0) as u64;
    let shown = dur.max(late_video_end(&tracks, ts)).min(playable_end);
    Ok(VideoInfo {
        duration_us: if fragmented {
            tracks
                .iter()
                .filter(|t| t.is_video() || &t.handler == b"soun")
                .map(|t| t.shown_at(ts, 1_000_000))
                .max()
                .unwrap_or(0)
        } else {
            rescale(shown as i64, ts, 1_000_000, Round::Nearest)
        },
        needs_duration_limit: fragmented || playable_end < dur,
        fragmented,
        width: width as u32,
        height: height as u32,
        rotation: rot.degrees(),
        codec: String::from_utf8_lossy(&e.typ).into_owned(),
        tracks: tracks.len() as u32,
        has_audio: tracks.iter().any(|t| &t.handler == b"soun"),
        crop_step,
        frame_us: rescale(frame, video.timescale, 1_000_000, Round::Nearest),
        fps,
        video_bitrate: track_bitrate(video),
        audio_bitrate,
        transfer: transfer_of(&e, codec.zip(first_sps)),
        dolby_vision: e
            .children
            .iter()
            .any(|c| &c.typ == b"dvcC" || &c.typ == b"dvvC"),
        ten_bit: ten_bit(&e),
        lossless_edit: !too_long && !tracks.iter().any(|t| t.facts.unknown_boxes || t.odd_edits),
        lossless_too_long: too_long,
    })
}

/// Whether the video is BT.709 without its stream saying so: `colr` alone
/// says it, or nothing does and the picture is larger than SD, which players
/// then read as BT.709 and FFmpeg as BT.601 (AUD-63). `None` when the stream
/// could not be read.
pub fn unsaid_bt709<R: Read + Seek>(src: &mut R) -> Result<Option<bool>> {
    let layout = scan(src)?;
    let (moov, _, _) = movie(&layout)?;
    let tracks = read_tracks(src, &layout, &moov, false)?;
    let video = tracks
        .iter()
        .find(|t| t.is_video())
        .ok_or(Error::Unsupported("no video track"))?;
    let e = facts_entry(&moov.children()[video.at])?;
    let assumed = match colr(&e, 8) {
        Some(1) => true,
        None | Some(2) => {
            let (w, h) = (e.width(), e.height());
            w.max(h) > 720 || w.min(h) > 576
        }
        Some(_) => false,
    };
    let (Some(codec), Some(cfg)) = (e.codec(), e.config().and_then(Node::payload)) else {
        return Ok(None);
    };
    let sets = config_sps(codec, cfg).unwrap_or_default();
    Ok(match sets.first().map(|s| sps::colour(codec, s)) {
        Some(Ok(None | Some((_, 2)))) => Some(assumed),
        Some(Ok(Some(_))) => Some(false),
        Some(Err(_)) | None => None,
    })
}

/// The video track's sample entry for `inspect`. Several entries (clips
/// joined by an editor) are read when they describe the same picture: codec,
/// size, depth and transfer; the facts are then true of every frame. The
/// editor still refuses them, but only a crop reaches that (VID-50).
fn facts_entry(trak: &Node) -> Result<Entry> {
    match video_entry(trak) {
        Err(Error::Unsupported("several sample descriptions")) => {}
        other => return other,
    }
    let stsd = trak
        .path(&[b"mdia", b"minf", b"stbl", b"stsd"])
        .and_then(Node::payload)
        .ok_or(Error::Malformed("stsd"))?;
    let n = u32_at(stsd, 4).ok_or(Error::Malformed("stsd"))?;
    if n > MAX_ENTRIES {
        return Err(Error::Unsupported("several sample descriptions"));
    }
    let picture = |e: &Entry| {
        let sps = match (e.codec(), e.config().and_then(Node::payload)) {
            (Some(c), Some(cfg)) => config_sps(c, cfg)
                .ok()
                .and_then(|s| s.into_iter().next())
                .map(|s| (c, s)),
            _ => None,
        };
        let transfer = transfer_of(e, sps.as_ref().map(|(c, s)| (*c, s.as_slice())));
        (e.typ, e.width(), e.height(), ten_bit(e), transfer)
    };
    let mut at = 8;
    let mut first: Option<Entry> = None;
    for _ in 0..n {
        let (typ, hl, total) = header(stsd, at)?;
        let p = stsd
            .get(at + hl..at + total)
            .ok_or(Error::Malformed("stsd"))?;
        if p.len() < VISUAL_FIXED {
            return Err(Error::Malformed("visual sample entry"));
        }
        let e = Entry {
            typ,
            fixed: p[..VISUAL_FIXED].to_vec(),
            children: Node::parse_all(&p[VISUAL_FIXED..])?,
        };
        match &first {
            None => first = Some(e),
            Some(f) if picture(f) == picture(&e) => {}
            Some(_) => return Err(Error::Unsupported("several sample descriptions")),
        }
        at += total;
    }
    first.ok_or(Error::Malformed("stsd"))
}

/// Sample entries `inspect` compares before it reads several.
const MAX_ENTRIES: u32 = 64;

/// The picture's shown size for `inspect`: the clean aperture's, the stream
/// window's, else the entry's. Unlike [`visible`], an aperture whose centre
/// falls between pixels, or a stream window this parser cannot read, does not
/// refuse the file: only a crop needs where the picture sits (VID-50).
fn shown_size(e: &Entry) -> Result<(i64, i64)> {
    match read_clap(e) {
        Ok(Some((_, _, w, h))) => return Ok((w, h)),
        Ok(None) => {}
        Err(Error::Unsupported(_)) => {
            // The size alone, when it is whole pixels.
            let p = e
                .children
                .iter()
                .find(|c| &c.typ == b"clap")
                .and_then(Node::payload)
                .ok_or(Error::Malformed("clap"))?;
            let ratio = |i: usize| -> Result<(i64, i64)> {
                let n = u32_at(p, i * 8).ok_or(Error::Malformed("clap"))? as i32 as i64;
                let d = u32_at(p, i * 8 + 4).ok_or(Error::Malformed("clap"))? as i32 as i64;
                Ok((n, d))
            };
            let (w, h) = (ratio(0)?, ratio(1)?);
            if w.1 <= 0 || h.1 <= 0 || w.0 % w.1 != 0 || h.0 % h.1 != 0 {
                return Err(Error::Unsupported("fractional clean aperture"));
            }
            return Ok((w.0 / w.1, h.0 / h.1));
        }
        Err(other) => return Err(other),
    }
    if let Ok(Some(w)) = stream_window(e) {
        if (w.width(), w.height()) != (e.width(), e.height()) {
            return Ok((w.width() as i64, w.height() as i64));
        }
    }
    Ok((e.width() as i64, e.height() as i64))
}

/// When each video frame is shown, in microseconds from the start of the
/// movie, in presentation order: what ffprobe's `best_effort_timestamp_time`
/// less the format's `start_time` gives, read from the sample tables instead
/// of decoding every frame (T1). `None` where the tables alone do not settle
/// it, and the caller asks a decoder: a fragmented file, more or fewer than
/// one video track, an edit list beyond the editor's form, any track delayed
/// by an empty edit, or a first frame not at 0 (ffmpeg then moves the start).
/// B-frames and variable frame rates are the tables' own: presentation time
/// is decode time plus composition offset, sorted. Frames the edit list
/// hides, before its media time or past its length, are not shown.
pub fn frame_times<R: Read + Seek>(src: &mut R) -> Result<Option<Vec<i64>>> {
    let layout = scan(src)?;
    if !layout.fragments.is_empty() {
        return Ok(None);
    }
    let (moov, ts, _) = movie(&layout)?;
    // Every track's handler and edits, without rows; then the video's times.
    let mut budget = MAX_SAMPLES;
    let tracks = match tracks(&moov, &mut budget, false, true) {
        Ok(tracks) => tracks,
        Err(Error::Unsupported(_)) => return Ok(None),
        Err(e) => return Err(e),
    };
    let mut videos = tracks.iter().filter(|t| t.is_video());
    let (Some(video), None) = (videos.next(), videos.next()) else {
        return Ok(None);
    };
    if tracks.iter().any(|t| t.edit.empty != 0 || t.odd_edits) {
        return Ok(None);
    }
    let shown = video
        .edit
        .seg
        .map(|seg| rescale(seg, ts, video.timescale, Round::Nearest));
    let stbl = moov.children()[video.at]
        .path(&[b"mdia", b"minf", b"stbl"])
        .ok_or(Error::Malformed("stbl"))?;
    // The walk above spent its samples; this one is bounded by itself.
    let mut own = MAX_SAMPLES;
    let pts = tables::presentation_times(stbl, &mut own)?;
    // An edit list cuts what comes before its media time, as FFmpeg drops
    // it. Without one, nothing is cut: a frame before 0 is shown, and
    // FFprobe's times count from it (REV-04).
    let listed = moov.children()[video.at]
        .path(&[b"edts", b"elst"])
        .is_some();
    if !listed && pts.iter().any(|&t| t < 0) {
        return Ok(None);
    }
    let mut times: Vec<i64> = pts
        .into_iter()
        .map(|pts| pts - video.edit.media_time)
        .filter(|&t| t >= 0 && shown.is_none_or(|end| t < end))
        .collect();
    times.sort_unstable();
    times.dedup();
    if times.first() != Some(&0) {
        return Ok(None);
    }
    Ok(Some(
        times
            .into_iter()
            .map(|t| rescale(t, video.timescale, 1_000_000, Round::Nearest))
            .collect(),
    ))
}

/// One track's part of the output.
struct Kept {
    track: usize,
    /// Indices into the track's samples, decode order.
    samples: Vec<usize>,
    /// Output size of each kept sample.
    sizes: Vec<u32>,
    /// Kept positions whose bytes are rewritten (in-band SPS).
    rewritten: Vec<bool>,
}

/// A run of kept samples stored together, in source order.
struct Run {
    src_offset: u64,
    kept: usize,
    first: usize,
    count: usize,
    bytes: u64,
}

/// Embeds `jpeg` as the cover in `moov/udta/meta/ilst/covr` (iTunes-style
/// metadata, which Android's MPEG4Extractor reads as album art), replacing a
/// cover there. Returns false, changing nothing, when `udta` already has a
/// `meta` of another kind (QuickTime `mdta` keys), which this does not merge.
fn put_cover(moov: &mut Node, jpeg: &[u8]) -> Result<bool> {
    let mut data = vec![0, 0, 0, 13, 0, 0, 0, 0]; // type 13: JPEG; locale 0
    data.extend_from_slice(jpeg);
    let covr = Node::container(b"covr", vec![Node::data(b"data", data)]);
    let children = moov.children_mut().unwrap();
    let ui = match children.iter().position(|c| &c.typ == b"udta") {
        Some(i) => i,
        None => {
            children.push(Node::data(b"udta", Vec::new()));
            children.len() - 1
        }
    };
    let mut kids = Node::parse_all(children[ui].payload().unwrap_or(&[]))?;
    let mi = match kids.iter().position(|k| &k.typ == b"meta") {
        Some(i) => i,
        None => {
            let mut hdlr = vec![0u8; 8];
            hdlr.extend_from_slice(b"mdirappl");
            hdlr.extend_from_slice(&[0; 9]);
            let mut meta = vec![0, 0, 0, 0];
            Node::data(b"hdlr", hdlr).write(&mut meta);
            Node::data(b"ilst", Vec::new()).write(&mut meta);
            kids.push(Node::data(b"meta", meta));
            kids.len() - 1
        }
    };
    let meta = kids[mi].payload().unwrap().to_vec();
    // ISO full box (version/flags first) or QuickTime (boxes straight away).
    let head = if meta.get(4..8).is_some_and(|t| t == b"hdlr") {
        0
    } else {
        4
    };
    let mut mkids = Node::parse_all(meta.get(head..).unwrap_or(&[]))?;
    let is_mdir = mkids
        .iter()
        .find(|k| &k.typ == b"hdlr")
        .and_then(Node::payload)
        .is_some_and(|h| h.get(8..12) == Some(b"mdir"));
    if !is_mdir {
        return Ok(false);
    }
    let li = match mkids.iter().position(|k| &k.typ == b"ilst") {
        Some(i) => i,
        None => {
            mkids.push(Node::data(b"ilst", Vec::new()));
            mkids.len() - 1
        }
    };
    let mut items = Node::parse_all(mkids[li].payload().unwrap_or(&[]))?;
    items.retain(|i| &i.typ != b"covr");
    items.push(covr);
    let mut ilst = Vec::new();
    items.iter().for_each(|i| i.write(&mut ilst));
    *mkids[li].payload_mut().unwrap() = ilst;
    let mut new_meta = meta[..head].to_vec();
    mkids.iter().for_each(|k| k.write(&mut new_meta));
    *kids[mi].payload_mut().unwrap() = new_meta;
    let mut udta = Vec::new();
    kids.iter().for_each(|k| k.write(&mut udta));
    *children[ui].payload_mut().unwrap() = udta;
    Ok(true)
}

/// Edits `src` into `dst`. `progress` gets the copied fraction and returns
/// false to cancel. On error `dst` holds a partial file the caller deletes.
pub fn edit<R: Read + Seek, W: Write>(
    src: &mut R,
    dst: &mut W,
    plan: &EditPlan,
    progress: &mut dyn FnMut(f64) -> bool,
) -> Result<EditReport> {
    if plan.trim.is_none() && plan.crop.is_none() {
        return Err(Error::Unsupported("nothing to edit"));
    }
    let layout = scan(src)?;
    let (mut moov, movie_ts, mut movie_dur) = movie(&layout)?;
    let fragmented = !layout.fragments.is_empty();
    let mut tracks = read_tracks(src, &layout, &moov, true)?;
    let normalized = if fragmented {
        None
    } else {
        normalize_video_tail(&mut tracks, movie_ts)
    };
    if fragmented {
        movie_dur = tracks
            .iter()
            .filter(|t| t.is_video() || &t.handler == b"soun")
            .map(|t| t.shown(movie_ts))
            .max()
            .unwrap_or(0)
            .max(0) as u64;
    } else {
        movie_dur = movie_dur.max(late_video_end(&tracks, movie_ts));
    }
    let videos: Vec<usize> = (0..tracks.len())
        .filter(|&i| tracks[i].is_video() && (!fragmented || !tracks[i].tables.samples.is_empty()))
        .collect();
    let &video = videos.first().ok_or(Error::Unsupported("no video track"))?;

    // The crop, decided before anything is written.
    let crop = match &plan.crop {
        Some(req) => {
            if videos.len() > 1 {
                return Err(Error::Unsupported("several video tracks"));
            }
            Some(plan_crop(&moov.children()[tracks[video].at], req)?)
        }
        None => None,
    };

    // The trim: which samples each track keeps, and its new edit list.
    let mut kept: Vec<Kept> = Vec::new();
    let mut new_edits: Vec<Option<(i64, i64, i64)>> = vec![None; tracks.len()];
    let mut start_mv = 0i64;
    if let Some((s_us, e_us)) = plan.trim {
        if s_us < 0 || e_us <= s_us {
            return Err(Error::Unsupported("empty trim"));
        }
        start_mv = rescale(s_us, 1_000_000, movie_ts, Round::Nearest);
        let end_mv = rescale(e_us, 1_000_000, movie_ts, Round::Nearest).min(movie_dur as i64);
        if end_mv <= start_mv {
            return Err(Error::Unsupported("empty trim"));
        }
        for (ti, t) in tracks.iter().enumerate() {
            let t0 = t.edit.empty;
            let t1 = t.shown(movie_ts);
            let (a, b) = (start_mv.max(t0), end_mv.min(t1));
            if a >= b {
                if ti == video {
                    return Err(Error::Unsupported("trim outside the video"));
                }
                continue;
            }
            let mut ma = t.edit.media_time + rescale(a - t0, movie_ts, t.timescale, Round::Floor);
            let mut mb = t.edit.media_time + rescale(b - t0, movie_ts, t.timescale, Round::Ceil);
            let mut seg = b - a;
            let s = &t.tables.samples;
            if t.is_video() {
                // A frame rarely starts on a movie tick (30 fps in 1/1000 s),
                // so a cut at a frame came up to a tick before it, showing the
                // frame before first, or after it, where FFmpeg drops it; and
                // could end on an extra one. The media time is exact, so the
                // cut starts at the frame; the length is rounded down.
                let tick = rescale(1, movie_ts, t.timescale, Round::Ceil);
                let near = |at: i64, least: i64| {
                    let pts = s.iter().map(|s| s.pts());
                    pts.filter(|&p| p >= least && (p - at).abs() <= tick)
                        .min_by_key(|&p| (p - at).abs())
                        .unwrap_or(at)
                };
                ma = near(ma, 0);
                mb = near(mb, ma + 1);
                let whole = rescale(mb - ma, t.timescale, movie_ts, Round::Floor);
                seg = seg.min(whole).max(1);
            }
            let needed: Vec<usize> = (0..s.len())
                .filter(|&i| s[i].pts() < mb && s[i].pts() + s[i].dur as i64 > ma)
                .collect();
            let (Some(&dmin), Some(&dmax)) = (needed.iter().min(), needed.iter().max()) else {
                if ti == video {
                    return Err(Error::Unsupported("trim outside the video"));
                }
                continue;
            };
            let first = if t.is_video() {
                // Frames shown before a sync sample but stored after it (an
                // open GOP's) are decoded from the one before: starting at
                // theirs lost them (AUD-44).
                let shown = needed.iter().map(|&i| s[i].pts()).min().unwrap();
                let syncs = || (0..=dmin).rev().filter(|&i| s[i].sync);
                syncs()
                    .find(|&i| s[i].pts() <= shown)
                    .or_else(|| syncs().next())
                    .ok_or(Error::Malformed("no sync sample"))?
            } else if &t.handler == b"soun" {
                // One packet of pre-roll: AAC decodes a frame from the overlap
                // with the one before; the edit list hides it.
                dmin.saturating_sub(1)
            } else {
                dmin
            };
            let media_time = ma - s[first].dts;
            if media_time < 0 {
                return Err(Error::Unsupported("negative composition offset at the cut"));
            }
            new_edits[ti] = Some((a - start_mv, media_time, seg));
            kept.push(Kept {
                track: ti,
                samples: (first..=dmax).collect(),
                sizes: vec![],
                rewritten: vec![],
            });
        }
    } else {
        if let Some(ti) = normalized {
            let edit = tracks[ti].edit;
            new_edits[ti] = edit.seg.map(|seg| (edit.empty, edit.media_time, seg));
        }
        for (ti, t) in tracks.iter().enumerate() {
            if fragmented {
                let Some(first) = t.tables.samples.first() else {
                    continue;
                };
                let media_time = t.edit.media_time - first.dts;
                if media_time < 0 {
                    return Err(Error::Unsupported("leading fragment decode gap"));
                }
                new_edits[ti] = Some((t.edit.empty, media_time, t.shown(movie_ts) - t.edit.empty));
            }
            kept.push(Kept {
                track: ti,
                samples: (0..t.tables.samples.len()).collect(),
                sizes: vec![],
                rewritten: vec![],
            });
        }
    }

    // Output sizes, and the in-band SPS that a parameter-set crop rewrites.
    let in_band = crop
        .as_ref()
        .filter(|c| c.method == CropMethod::ParameterSets);
    for k in &mut kept {
        let s = &tracks[k.track].tables.samples;
        k.sizes = k.samples.iter().map(|&i| s[i].size).collect();
        k.rewritten = vec![false; k.samples.len()];
        if let (Some(c), true) = (in_band, k.track == video) {
            let codec = c.codec.unwrap();
            let (x, y, w, h) = c.rect;
            for (j, &i) in k.samples.iter().enumerate() {
                if !s[i].sync {
                    continue;
                }
                let data = read_exact_at(src, s[i].offset, s[i].size as usize)?;
                if let Some(new) = rewrite_in_band(codec, c.len_size, &data, &mut |nal| {
                    let win = sps::read_window(codec, nal)?;
                    sps::with_window(codec, nal, &crop_window(&win, x, y, w, h))
                })? {
                    k.sizes[j] = new.len() as u32;
                    k.rewritten[j] = true;
                }
            }
        }
    }

    // Runs: kept samples that were stored contiguously in one chunk.
    let mut runs: Vec<Run> = Vec::new();
    for (ki, k) in kept.iter().enumerate() {
        let s = &tracks[k.track].tables.samples;
        for (j, &i) in k.samples.iter().enumerate() {
            let extend = match runs.last() {
                Some(r) if r.kept == ki && j > 0 => {
                    let p = &s[k.samples[j - 1]];
                    p.chunk == s[i].chunk
                        && p.sdi == s[i].sdi
                        && p.offset + p.size as u64 == s[i].offset
                }
                _ => false,
            };
            if extend {
                let r = runs.last_mut().unwrap();
                r.count += 1;
                r.bytes += k.sizes[j] as u64;
            } else {
                runs.push(Run {
                    src_offset: s[i].offset,
                    kept: ki,
                    first: j,
                    count: 1,
                    bytes: k.sizes[j] as u64,
                });
            }
        }
    }
    runs.sort_by_key(|r| (r.src_offset, r.kept));
    // Each track's chunks are listed in decode order, so its samples must be
    // stored in that order too (every phone writer does).
    for ki in 0..kept.len() {
        let firsts: Vec<usize> = runs
            .iter()
            .filter(|r| r.kept == ki)
            .map(|r| r.first)
            .collect();
        if firsts.windows(2).any(|w| w[1] < w[0]) {
            return Err(Error::Unsupported("samples stored out of decode order"));
        }
    }
    let data_len: u64 = runs.iter().map(|r| r.bytes).sum();

    // Durations and edit lists.
    let mut dropped = 0u32;
    let keep_ids: Vec<u32> = kept.iter().map(|k| tracks[k.track].id).collect();
    let mut new_movie_dur = 0i64;
    for (ti, t) in tracks.iter().enumerate() {
        let Some(k) = kept.iter().find(|k| k.track == ti) else {
            dropped += 1;
            continue;
        };
        let trak = &mut moov.children_mut().unwrap()[t.at];
        let tk_dur = if let Some((empty, mt, seg)) = new_edits[ti] {
            let edts = elst_node(empty, mt, seg);
            match trak.children().iter().position(|c| &c.typ == b"edts") {
                Some(i) => trak.children_mut().unwrap()[i] = edts,
                None => {
                    let i = trak
                        .children()
                        .iter()
                        .position(|c| &c.typ == b"tkhd")
                        .unwrap()
                        + 1;
                    trak.children_mut().unwrap().insert(i, edts);
                }
            }
            let md: u64 = k
                .samples
                .iter()
                .map(|&i| t.tables.samples[i].dur as u64)
                .sum();
            set_duration(
                trak.path_mut(&[b"mdia", b"mdhd"])
                    .unwrap()
                    .payload_mut()
                    .unwrap(),
                md,
            )?;
            let d = empty + seg;
            let tk = trak.child_mut(b"tkhd").unwrap().payload_mut().unwrap();
            let h = tkhd(tk)?;
            if h.version == 1 {
                put_u64(tk, h.dur_at, d as u64);
            } else {
                put_u32(tk, h.dur_at, d as u32);
            }
            d
        } else {
            let tk = trak.child(b"tkhd").and_then(Node::payload).unwrap();
            let h = tkhd(tk)?;
            if h.version == 1 {
                u64_at(tk, h.dur_at).unwrap() as i64
            } else {
                u32_at(tk, h.dur_at).unwrap() as i64
            }
        };
        new_movie_dur = new_movie_dur.max(tk_dur);
        // References to dropped tracks go.
        if let Some(tref) = trak.child_mut(b"tref") {
            let refs = Node::parse_all(tref.payload().unwrap())?;
            let mut out = Vec::new();
            for r in refs {
                let ids: Vec<u32> = r
                    .payload()
                    .unwrap()
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|c| u32::from_be_bytes(*c))
                    .filter(|id| keep_ids.contains(id))
                    .collect();
                if !ids.is_empty() {
                    let p: Vec<u8> = ids.iter().flat_map(|i| i.to_be_bytes()).collect();
                    Node::data(&r.typ, p).write(&mut out);
                }
            }
            *tref.payload_mut().unwrap() = out;
        }
    }
    if plan.trim.is_some() || fragmented || normalized.is_some() {
        set_duration(
            moov.child_mut(b"mvhd").unwrap().payload_mut().unwrap(),
            new_movie_dur as u64,
        )?;
    } else {
        new_movie_dur = movie_dur as i64;
    }
    let cover = match &plan.cover {
        Some(jpeg) => put_cover(&mut moov, jpeg)?,
        None => false,
    };
    if let Some(c) = &crop {
        apply_crop(&mut moov.children_mut().unwrap()[tracks[video].at], c)?;
    }
    // Drop the tracks that keep nothing, and empty `tref` boxes.
    let drop_at: Vec<usize> = (0..tracks.len())
        .filter(|ti| !kept.iter().any(|k| k.track == *ti))
        .map(|ti| tracks[ti].at)
        .collect();
    let children = moov.children_mut().unwrap();
    let mut i = 0;
    children.retain(|node| {
        let keep = !drop_at.contains(&i) && !(fragmented && &node.typ == b"mvex");
        i += 1;
        keep
    });
    for trak in children.iter_mut().filter(|c| &c.typ == b"trak") {
        let c = trak.children_mut().unwrap();
        c.retain(|n| !(&n.typ == b"tref" && n.payload().is_some_and(|p| p.is_empty())));
    }

    // Lay out: ftyp, uuid boxes, moov, mdat. The moov size depends on the
    // chunk offsets (stco or co64), so settle it by iterating.
    let mut prefix_len = layout.ftyp.as_ref().map_or(0, |f| f.len() as u64);
    prefix_len += layout.extra.iter().map(|b| b.len() as u64).sum::<u64>();
    let mdat_header = if data_len + 8 > u32::MAX as u64 {
        16
    } else {
        8
    };
    let at_of = |moov: &Node, ti: usize| {
        // Position of the track in the (already filtered) moov.
        let id = tracks[ti].id;
        moov.children()
            .iter()
            .position(|c| {
                &c.typ == b"trak"
                    && c.child(b"tkhd")
                        .and_then(Node::payload)
                        .and_then(|p| tkhd(p).ok())
                        .map(|t| t.id)
                        == Some(id)
            })
            .unwrap()
    };
    let build = |base: u64| -> Result<Node> {
        let mut m = moov.clone();
        let mut chunks: Vec<Vec<OutChunk>> = vec![Vec::new(); kept.len()];
        let mut off = base;
        for r in &runs {
            let t = &tracks[kept[r.kept].track].tables;
            chunks[r.kept].push(OutChunk {
                offset: off,
                samples: t
                    .pcm
                    .map_or(r.count as u32, |one| (r.bytes / one as u64) as u32),
                sdi: t.samples[kept[r.kept].samples[r.first]].sdi,
            });
            off += r.bytes;
        }
        // stco lists chunks in the track's decode order; runs were sorted by
        // source offset, which is the same order within one track.
        for (ki, k) in kept.iter().enumerate() {
            let at = at_of(&m, k.track);
            let stbl = m.children_mut().unwrap()[at]
                .path_mut(&[b"mdia", b"minf", b"stbl"])
                .unwrap();
            tables::write(
                stbl,
                &tracks[k.track].tables,
                &k.samples,
                &k.sizes,
                &chunks[ki],
            );
            if fragmented && &tracks[k.track].handler == b"soun" && aac_lc_entry(stbl).is_some() {
                write_aac_roll(stbl, k.samples.len() as u32);
            }
        }
        Ok(m)
    };
    let mut moov_len = build(0)?.size();
    let mut out_moov = build(prefix_len + moov_len + mdat_header)?;
    for _ in 0..4 {
        if out_moov.size() == moov_len {
            break;
        }
        moov_len = out_moov.size();
        out_moov = build(prefix_len + moov_len + mdat_header)?;
    }
    if out_moov.size() != moov_len {
        return Err(Error::Malformed("moov layout did not settle"));
    }

    // Write. A cancel that came while the tables were read stops here.
    if !progress(0.0) {
        return Err(Error::Cancelled);
    }
    let io = |_| Error::Malformed("write failed");
    let mut written = 0u64;
    let put = |dst: &mut W, b: &[u8], written: &mut u64| -> Result<()> {
        dst.write_all(b).map_err(io)?;
        *written += b.len() as u64;
        Ok(())
    };
    if let Some(f) = &layout.ftyp {
        put(dst, f, &mut written)?;
    }
    for b in &layout.extra {
        put(dst, b, &mut written)?;
    }
    put(dst, &out_moov.to_bytes(), &mut written)?;
    if mdat_header == 16 {
        let mut h = 1u32.to_be_bytes().to_vec();
        h.extend_from_slice(b"mdat");
        h.extend_from_slice(&(data_len + 16).to_be_bytes());
        put(dst, &h, &mut written)?;
    } else {
        let mut h = ((data_len + 8) as u32).to_be_bytes().to_vec();
        h.extend_from_slice(b"mdat");
        put(dst, &h, &mut written)?;
    }
    let mut copied = 0u64;
    let total = data_len.max(1) as f64;
    let mut buf = vec![0u8; 1 << 20];
    for r in &runs {
        let k = &kept[r.kept];
        let s = &tracks[k.track].tables.samples;
        let any_rewritten = k.rewritten[r.first..r.first + r.count].iter().any(|&x| x);
        // A run can hold gigabytes: a cancel is seen after each buffer (C1).
        let mut in_run = 0u64;
        if !any_rewritten {
            src.seek(SeekFrom::Start(r.src_offset))
                .map_err(|_| Error::Malformed("mp4 read"))?;
            let mut left = r.bytes;
            while left > 0 {
                let n = left.min(buf.len() as u64) as usize;
                src.read_exact(&mut buf[..n])
                    .map_err(|_| Error::Malformed("mp4 read"))?;
                put(dst, &buf[..n], &mut written)?;
                left -= n as u64;
                in_run += n as u64;
                if left > 0 && !progress((copied + in_run) as f64 / total) {
                    return Err(Error::Cancelled);
                }
            }
        } else {
            let c = crop.as_ref().unwrap();
            let codec = c.codec.unwrap();
            let (x, y, w, h) = c.rect;
            for j in r.first..r.first + r.count {
                let smp = &s[k.samples[j]];
                let data = read_exact_at(src, smp.offset, smp.size as usize)?;
                let out = if k.rewritten[j] {
                    rewrite_in_band(codec, c.len_size, &data, &mut |nal| {
                        let win = sps::read_window(codec, nal)?;
                        sps::with_window(codec, nal, &crop_window(&win, x, y, w, h))
                    })?
                    .unwrap()
                } else {
                    data
                };
                if out.len() as u32 != k.sizes[j] {
                    return Err(Error::Malformed("rewritten sample size changed"));
                }
                put(dst, &out, &mut written)?;
                in_run += out.len() as u64;
                if !progress((copied + in_run) as f64 / total) {
                    return Err(Error::Cancelled);
                }
            }
        }
        copied += r.bytes;
        if !progress(copied as f64 / total) {
            return Err(Error::Cancelled);
        }
    }
    dst.flush().map_err(io)?;

    let (width, height) = match &crop {
        Some(c) => (c.display.2, c.display.3),
        None => {
            let info_trak = &out_moov.children()[at_of(&out_moov, video)];
            let tk = info_trak.child(b"tkhd").and_then(Node::payload).unwrap();
            let (rot, _, _) = read_matrix(tk, tkhd(tk)?.matrix_at)?;
            let (_, _, vw, vh) = visible(&video_entry(info_trak)?)?;
            if rot.swaps() {
                (vh as u32, vw as u32)
            } else {
                (vw as u32, vh as u32)
            }
        }
    };
    Ok(EditReport {
        start_us: rescale(start_mv, movie_ts, 1_000_000, Round::Nearest),
        end_us: rescale(
            start_mv + new_movie_dur,
            movie_ts,
            1_000_000,
            Round::Nearest,
        ),
        crop: crop.as_ref().map(|c| c.display),
        width,
        height,
        tracks: kept.len() as u32,
        dropped_tracks: dropped,
        cover,
        dropped_sample_groups: kept
            .iter()
            .map(|k| tracks[k.track].tables.dropped_groups)
            .sum(),
        bytes: written,
    })
}

#[cfg(test)]
mod tail_tests {
    use super::*;

    fn track(handler: [u8; 4], times: &[(i64, i64, u32)], duration: i64) -> Track {
        let mut track = Track {
            at: 0,
            id: 1,
            handler,
            timescale: 1000,
            edit: EditMap {
                empty: 0,
                media_time: 0,
                seg: Some(duration),
            },
            odd_edits: false,
            tables: Tables {
                samples: times
                    .iter()
                    .map(|&(dts, pts, dur)| tables::Sample {
                        offset: 0,
                        size: 1,
                        dts,
                        dur,
                        cto: pts - dts,
                        sync: true,
                        chunk: 0,
                        sdi: 1,
                    })
                    .collect(),
                had_ctts: true,
                had_stss: false,
                sdtp: None,
                partial_sync: None,
                groupings: Vec::new(),
                dropped_groups: 0,
                pcm: None,
            },
            facts: tables::Facts::default(),
        };
        track.facts = tables::Facts::of(&track.tables.samples);
        track
    }

    #[test]
    fn only_a_contradictory_tail_with_matching_audio_is_normalized() {
        let reordered = [(0, 0, 40), (40, 40, 40), (80, 120, 40), (120, 80, 500)];
        let hold = [(0, 0, 40), (40, 40, 40), (80, 80, 40), (120, 120, 500)];
        let mut damaged = [
            track(*b"vide", &reordered, 620),
            track(*b"soun", &[(0, 0, 160)], 160),
        ];
        assert_eq!(normalize_video_tail(&mut damaged, 1000), Some(0));
        assert_eq!(damaged[0].shown(1000), 160);
        assert_eq!(damaged[0].tables.samples[3].pts(), 80);
        assert_eq!(damaged[0].tables.samples[3].dur, 40);

        let mut intentional = [
            track(*b"vide", &hold, 620),
            track(*b"soun", &[(0, 0, 160)], 160),
        ];
        assert_eq!(normalize_video_tail(&mut intentional, 1000), None);
        assert_eq!(intentional[0].shown(1000), 620);

        let mut unmatched_audio = [
            track(*b"vide", &reordered, 620),
            track(*b"soun", &[(0, 0, 620)], 620),
        ];
        assert_eq!(normalize_video_tail(&mut unmatched_audio, 1000), None);
    }
}

#[cfg(test)]
mod scan_tests {
    use super::*;
    use std::io::Cursor;

    fn boxed(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut b = ((payload.len() + 8) as u32).to_be_bytes().to_vec();
        b.extend_from_slice(typ);
        b.extend_from_slice(payload);
        b
    }

    // V1: each kept top-level box was capped alone; any number of `uuid`
    // boxes were all kept.
    #[test]
    fn kept_top_level_boxes_share_one_budget() {
        let moov = boxed(b"moov", &[0; 32]);
        let uuid = boxed(b"uuid", &[1; 92]); // 100 bytes
        let file = |uuids: usize| -> Vec<u8> {
            let mut f = boxed(b"ftyp", b"isom\0\0\0\0");
            for _ in 0..uuids {
                f.extend_from_slice(&uuid);
            }
            f.extend_from_slice(&moov);
            f.extend_from_slice(&boxed(b"mdat", &[0; 1000])); // not kept
            f
        };
        // ftyp 16 + moov 40 + three uuid 300 = 356.
        let layout = scan_within(&mut Cursor::new(file(3)), 356).unwrap();
        assert_eq!(layout.extra.len(), 3);
        assert_eq!(layout.media.len(), 1, "mdat is not counted");
        assert_eq!(
            scan_within(&mut Cursor::new(file(3)), 355).err(),
            Some(Error::TooLarge)
        );
        assert_eq!(
            scan_within(&mut Cursor::new(file(10_000)), 10_000).err(),
            Some(Error::TooLarge)
        );
        // Their number is capped too, before each is read: tiny boxes would
        // be one allocation each within any byte budget.
        let tiny = |uuids: usize| -> Vec<u8> {
            let mut f = boxed(b"ftyp", b"isom\0\0\0\0");
            f.extend_from_slice(&boxed(b"uuid", &[]).repeat(uuids));
            f.extend_from_slice(&moov);
            f
        };
        let at = scan_within(&mut Cursor::new(tiny(MAX_EXTRA)), MAX_MOOV).unwrap();
        assert_eq!(at.extra.len(), MAX_EXTRA);
        for over in [MAX_EXTRA + 1, 1_000_000] {
            assert_eq!(
                scan_within(&mut Cursor::new(tiny(over)), MAX_MOOV).err(),
                Some(Error::TooLarge)
            );
        }
    }

    #[test]
    fn a_cut_moov_is_refused() {
        let mut f = boxed(b"ftyp", b"isom\0\0\0\0");
        f.extend_from_slice(&boxed(b"moov", &[0; 64]));
        f.truncate(f.len() - 10);
        assert!(scan(&mut Cursor::new(f)).is_err());
    }
}
