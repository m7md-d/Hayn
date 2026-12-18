//! Indexes the media samples of a self-contained fragmented movie.

use std::collections::HashMap;
use std::ops::Range;

use crate::boxes::{header, u32_at, u64_at};
use crate::tables::{Sample, Tables, MAX_SAMPLES};
use crate::{Error, Result};

fn children(mut data: &[u8]) -> impl Iterator<Item = Result<([u8; 4], &[u8])>> {
    std::iter::from_fn(move || {
        if data.is_empty() {
            return None;
        }
        Some(match header(data, 0) {
            Ok((kind, start, end)) => {
                let payload = &data[start..end];
                data = &data[end..];
                Ok((kind, payload))
            }
            Err(error) => {
                data = &[];
                Err(error)
            }
        })
    })
}

struct Fields<'a>(&'a [u8]);

impl Fields<'_> {
    fn u32(&mut self) -> Result<u32> {
        let value = u32_at(self.0, 0).ok_or(Error::Malformed("fragment field"))?;
        self.0 = &self.0[4..];
        Ok(value)
    }

    fn u64(&mut self) -> Result<u64> {
        let value = u64_at(self.0, 0).ok_or(Error::Malformed("fragment field"))?;
        self.0 = &self.0[8..];
        Ok(value)
    }

    fn optional(&mut self, flags: u32, bit: u32, fallback: u32) -> Result<u32> {
        if flags & bit == 0 {
            Ok(fallback)
        } else {
            self.u32()
        }
    }

    fn finish(self) -> Result<()> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(Error::Malformed("fragment box size"))
        }
    }
}

#[derive(Clone, Copy)]
pub(super) struct Defaults {
    sdi: u32,
    duration: u32,
    size: u32,
    flags: u32,
}

pub(super) fn defaults(mvex: &[u8]) -> Result<HashMap<u32, Defaults>> {
    let mut tracks = HashMap::new();
    for child in children(mvex) {
        let (kind, payload) = child?;
        if &kind != b"trex" {
            continue;
        }
        let mut fields = Fields(payload);
        if fields.u32()? != 0 {
            return Err(Error::Unsupported("trex version or flags"));
        }
        let id = fields.u32()?;
        let defaults = Defaults {
            sdi: fields.u32()?,
            duration: fields.u32()?,
            size: fields.u32()?,
            flags: fields.u32()?,
        };
        fields.finish()?;
        if tracks.insert(id, defaults).is_some() {
            return Err(Error::Malformed("duplicate trex"));
        }
    }
    Ok(tracks)
}

pub(super) struct FragmentTrack<'a> {
    pub defaults: Defaults,
    pub descriptions: u32,
    pub tables: &'a mut Tables,
}

pub(super) fn index(
    payload: &[u8],
    moof_start: u64,
    media: &[Range<u64>],
    tracks: &mut HashMap<u32, FragmentTrack<'_>>,
    budget: &mut u64,
) -> Result<()> {
    let mut previous_end = moof_start;
    for child in children(payload) {
        let (kind, data) = child?;
        if &kind == b"traf" {
            previous_end = read_traf(data, moof_start, previous_end, media, tracks, budget)?;
        }
    }
    Ok(())
}

fn read_traf(
    payload: &[u8],
    moof_start: u64,
    previous_end: u64,
    media: &[Range<u64>],
    tracks: &mut HashMap<u32, FragmentTrack<'_>>,
    budget: &mut u64,
) -> Result<u64> {
    let (mut tfhd, mut tfdt) = (None, None);
    for child in children(payload) {
        let (kind, data) = child?;
        let field = match &kind {
            b"tfhd" => &mut tfhd,
            b"tfdt" => &mut tfdt,
            b"trun" | b"free" | b"skip" => continue,
            _ => return Err(Error::Unsupported("track fragment sample metadata")),
        };
        if field.replace(data).is_some() {
            return Err(Error::Malformed("duplicate fragment header"));
        }
    }

    let mut header = Fields(tfhd.ok_or(Error::Malformed("missing tfhd"))?);
    let flags = header.u32()?;
    if flags & !0x03003b != 0 {
        return Err(Error::Unsupported("tfhd version or flags"));
    }
    let track = tracks
        .get_mut(&header.u32()?)
        .ok_or(Error::Malformed("fragment track"))?;
    let base = if flags & 1 != 0 {
        header.u64()?
    } else if flags & 0x020000 != 0 {
        moof_start
    } else {
        previous_end
    };
    let defaults = Defaults {
        sdi: header.optional(flags, 2, track.defaults.sdi)?,
        duration: header.optional(flags, 8, track.defaults.duration)?,
        size: header.optional(flags, 16, track.defaults.size)?,
        flags: header.optional(flags, 32, track.defaults.flags)?,
    };
    header.finish()?;
    if defaults.sdi == 0 || defaults.sdi > track.descriptions {
        return Err(Error::Malformed("fragment sample description"));
    }

    let expected_dts = track
        .tables
        .samples
        .last()
        .map(|s| s.dts + i64::from(s.dur));
    let mut dts = expected_dts.unwrap_or(0);
    if let Some(tfdt) = tfdt {
        let mut time = Fields(tfdt);
        dts = match time.u32()? {
            0 => i64::from(time.u32()?),
            0x01000000 => i64::try_from(time.u64()?).map_err(|_| Error::TooLarge)?,
            _ => return Err(Error::Unsupported("tfdt version or flags")),
        };
        time.finish()?;
    }

    let mut offset = base;
    let mut end = None;
    for child in children(payload) {
        let (kind, data) = child?;
        if &kind != b"trun" {
            continue;
        }
        let mut run = Fields(data);
        let version_flags = run.u32()?;
        let version = version_flags >> 24;
        let fields = version_flags & 0x00ff_ffff;
        if version > 1 || fields & !0x000f05 != 0 || fields & 0x404 == 0x404 {
            return Err(Error::Unsupported("trun version or flags"));
        }
        let count = u64::from(run.u32()?);
        if fields & 1 != 0 {
            offset = base
                .checked_add_signed(i64::from(run.u32()? as i32))
                .ok_or(Error::Malformed("trun offset"))?;
        }
        let first_flags = run.optional(fields, 4, defaults.flags)?;
        let words_per_sample = u64::from((fields & 0xf00).count_ones());
        if count * words_per_sample * 4 != run.0.len() as u64 {
            return Err(Error::Malformed("trun sample fields"));
        }
        if count == 0 {
            continue;
        }
        if flags & 0x010000 != 0 {
            return Err(Error::Malformed("nonempty duration-is-empty fragment"));
        }
        if end.is_none() && expected_dts.is_some_and(|previous| previous != dts) {
            return Err(Error::Unsupported("discontinuous fragment decode time"));
        }
        if track.tables.samples.len() as u64 + count > MAX_SAMPLES {
            return Err(Error::TooLarge);
        }
        // Rows of every track and fragment together, before any is made (V2).
        *budget = budget.checked_sub(count).ok_or(Error::TooLarge)?;
        let index = media.partition_point(|range| range.start <= offset);
        let media_end = index
            .checked_sub(1)
            .and_then(|i| media.get(i))
            .map(|r| r.end)
            .filter(|&end| end.saturating_sub(offset) >= count)
            .ok_or(Error::Malformed("fragment samples outside mdat"))?;
        let chunk = track.tables.samples.last().map_or(0, |s| s.chunk + 1);
        for i in 0..count {
            let duration = run.optional(fields, 0x100, defaults.duration)?;
            let size = run.optional(fields, 0x200, defaults.size)?;
            let flags = run.optional(
                fields,
                0x400,
                if i == 0 { first_flags } else { defaults.flags },
            )?;
            let cto = run.optional(fields, 0x800, 0)?;
            let cto = if version == 1 {
                i64::from(cto as i32)
            } else {
                i64::from(cto)
            };
            if cto > i64::from(i32::MAX) {
                return Err(Error::Unsupported("fragment composition offset"));
            }
            let new_offset = offset
                .checked_add(u64::from(size))
                .filter(|&p| p <= media_end)
                .ok_or(Error::Malformed("fragment samples outside mdat"))?;
            if duration == 0 || size == 0 {
                return Err(Error::Malformed("empty fragment sample"));
            }
            let new_dts = dts
                .checked_add(i64::from(duration))
                .ok_or(Error::TooLarge)?;
            if new_dts.checked_add(cto).is_none() {
                return Err(Error::TooLarge);
            }
            track.tables.samples.push(Sample {
                offset,
                size,
                dts,
                dur: duration,
                cto,
                sync: flags & 0x00010000 == 0,
                chunk,
                sdi: defaults.sdi,
            });
            track.tables.had_ctts |= cto != 0;
            track.tables.had_stss |= flags & 0x00010000 != 0;
            offset = new_offset;
            dts = new_dts;
        }
        end = Some(end.map_or(offset, |old: u64| old.max(offset)));
    }
    Ok(end.unwrap_or(previous_end))
}
