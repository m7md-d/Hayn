//! Sample tables (`stbl`) read into one row per sample, and written back for a
//! kept subset. Decode order throughout; times in the track's media timescale.

use super::boxes::{u32_at, u64_at, Node};
use crate::error::{Error, Result};

/// One sample as the file stores it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Sample {
    pub offset: u64,
    pub size: u32,
    /// Decode time.
    pub dts: i64,
    pub dur: u32,
    /// Composition offset: presentation time = dts + cto.
    pub cto: i64,
    pub sync: bool,
    /// Index of the chunk it was stored in (0-based).
    pub chunk: u32,
    /// Sample description index (1-based, `stsd` entry).
    pub sdi: u32,
}

impl Sample {
    pub fn pts(&self) -> i64 {
        self.dts + self.cto
    }
}

/// A sample-to-group mapping (`sbgp`), expanded to one index per sample.
#[derive(Clone, Debug)]
pub struct Grouping {
    pub version: u8,
    pub grouping_type: [u8; 4],
    pub param: u32,
    pub index: Vec<u32>,
}

#[derive(Clone, Debug, Default)]
pub struct Tables {
    pub samples: Vec<Sample>,
    pub had_ctts: bool,
    pub had_stss: bool,
    /// One `sdtp` byte per sample, when present.
    pub sdtp: Option<Vec<u8>>,
    /// Which samples QuickTime's `stps` lists as partial sync samples (an
    /// intra picture a decoder may start from once it drops what leads it),
    /// when present. Not cut points: those are `stss`'s alone (VID-50).
    pub partial_sync: Option<Vec<bool>>,
    pub groupings: Vec<Grouping>,
    /// Apple `csgm` boxes that did not decode and are not carried (each a
    /// playback hint, not needed to decode; see `parse_csgm`).
    pub dropped_groups: u32,
    /// Uncompressed audio (AUD-43): the size of one sample. Each of `samples`
    /// is then up to `PCM_ROW` of them stored together, a tick long each.
    pub pcm: Option<u32>,
}

/// Rows one file may take: every track, grouping and fragment together (V2).
/// At 48 bytes a `Sample`, at most about 384 MB. An iPhone video costs three
/// rows a frame (its two `csgm` groupings) plus about 47 audio packets a
/// second: some 9.8 hours at 60 fps, 2.9 hours at 240 fps (user decision,
/// 2026-12-19).
pub(crate) const MAX_SAMPLES: u64 = 8_000_000;

/// Samples of uncompressed audio in one row. It has one a tick, 48,000 a
/// second: a row each filled `MAX_SAMPLES` in 166 seconds (AUD-43). About as
/// long as an AAC packet, so a trim keeps as little extra.
const PCM_ROW: u32 = 1024;

/// The sample size of a table of uncompressed audio that says nothing of
/// single samples: one of these formats, all of one size and a tick long.
fn pcm_size(stbl: &Node) -> Option<u32> {
    const FORMATS: [&[u8; 4]; 13] = [
        b"sowt", b"twos", b"lpcm", b"ipcm", b"fpcm", b"in24", b"in32", b"fl32", b"fl64", b"raw ",
        b"NONE", b"ulaw", b"alaw",
    ];
    const PER_SAMPLE: [&[u8; 4]; 6] = [b"ctts", b"stss", b"stps", b"sdtp", b"sbgp", b"csgm"];
    let p = |t: &[u8; 4]| stbl.child(t).and_then(Node::payload);
    let stsd = p(b"stsd")?;
    if u32_at(stsd, 4)? != 1 || !FORMATS.iter().any(|f| stsd.get(12..16) == Some(&f[..])) {
        return None;
    }
    if PER_SAMPLE.iter().any(|t| stbl.child(t).is_some()) {
        return None;
    }
    let stts = p(b"stts")?;
    let n = count(stts, 4, 8, "stts").ok()?;
    if (0..n).any(|e| u32_at(stts, 12 + e * 8) != Some(1)) {
        return None;
    }
    u32_at(p(b"stsz")?, 4).filter(|s| (1..=1 << 16).contains(s))
}

fn bad(why: &'static str) -> Error {
    Error::Malformed(why)
}

fn count(p: &[u8], o: usize, entry: usize, why: &'static str) -> Result<usize> {
    let n = u32_at(p, o).ok_or(bad(why))? as u64;
    if n > MAX_SAMPLES || (o as u64 + 4 + n * entry as u64) > p.len() as u64 {
        return Err(bad(why));
    }
    Ok(n as usize)
}

/// Boxes a kept-subset rewrite understands. Anything else in `stbl` carries
/// per-sample data this editor would leave stale, so it refuses the file.
const KNOWN: [&[u8; 4]; 14] = [
    b"stsd", b"stts", b"ctts", b"stss", b"stsz", b"stsc", b"stco", b"co64", b"sdtp", b"sbgp",
    b"sgpd", b"cslg", b"csgm", b"stps",
];

/// What `inspect` needs from a track's samples, gathered as they pass, so a
/// file can be judged without a row per sample (V2). The editor gathers the
/// same from its rows: one reckoning for both.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Facts {
    pub count: usize,
    pub dur_sum: i64,
    pub size_sum: u64,
    /// The first sample's duration; 0 with no samples.
    pub first_dur: u32,
    /// Every sample but the last lasts `first_dur`.
    pub head_uniform: bool,
    /// Latest presentation time, and latest end, of every sample but the last.
    pub head_max_pts: Option<i64>,
    pub head_end: Option<i64>,
    /// The last sample's presentation time and duration.
    pub last: Option<(i64, u32)>,
    /// Rows the editor would add for the `sbgp`/`csgm` groupings, one per
    /// sample each; counted by `inspect`, which builds none (VID-48).
    pub group_rows: u64,
    /// `stbl` holds a box the editor does not know: `inspect` reads the
    /// facts from the tables it knows, and the editor refuses (VID-50).
    pub unknown_boxes: bool,
}

impl Facts {
    pub fn add(&mut self, dts: i64, dur: u32, cto: i64, size: u32) {
        match self.last.take() {
            Some((pts, d)) => {
                self.head_uniform &= d == self.first_dur;
                self.head_max_pts = Some(self.head_max_pts.map_or(pts, |m| m.max(pts)));
                let end = pts + d as i64;
                self.head_end = Some(self.head_end.map_or(end, |m| m.max(end)));
            }
            None => {
                self.first_dur = dur;
                self.head_uniform = true;
            }
        }
        self.last = Some((dts + cto, dur));
        self.count += 1;
        self.dur_sum += dur as i64;
        self.size_sum += size as u64;
    }

    pub fn of(samples: &[Sample]) -> Facts {
        let mut f = Facts::default();
        for s in samples {
            f.add(s.dts, s.dur, s.cto, s.size);
        }
        f
    }

    /// Latest presentation end; 0 with no samples.
    pub fn end(&self) -> i64 {
        let last = self.last.map(|(pts, d)| pts + d as i64);
        match (self.head_end, last) {
            (Some(h), Some(l)) => h.max(l),
            (h, l) => h.or(l).unwrap_or(0),
        }
    }

    /// The last sample now lasts `dur`.
    pub fn set_last_dur(&mut self, dur: u32) {
        if let Some((_, d)) = self.last.as_mut() {
            self.dur_sum += dur as i64 - *d as i64;
            *d = dur;
        }
    }
}

/// The values of a run-length table (`stts`, `ctts`: count, value pairs from
/// byte `at`), one per sample, read in place: nothing per sample is stored.
struct Runs<'a> {
    p: &'a [u8],
    at: usize,
    n: usize,
    e: usize,
    left: u32,
    value: u32,
}

impl<'a> Runs<'a> {
    fn new(p: &'a [u8], at: usize, n: usize) -> Self {
        Runs {
            p,
            at,
            n,
            e: 0,
            left: 0,
            value: 0,
        }
    }

    fn next(&mut self) -> Option<u32> {
        while self.left == 0 {
            if self.e == self.n {
                return None;
            }
            let o = self.at + self.e * 8;
            self.left = u32_at(self.p, o)?;
            self.value = u32_at(self.p, o + 4)?;
            self.e += 1;
        }
        self.left -= 1;
        Some(self.value)
    }

    /// Samples the table covers, checked against `max` before anything is
    /// read per sample.
    fn total(&self, max: u64, why: &'static str) -> Result<u64> {
        let mut sum = 0u64;
        for e in 0..self.n {
            sum += u32_at(self.p, self.at + e * 8).ok_or(bad(why))? as u64;
            if sum > max {
                return Err(bad(why));
            }
        }
        Ok(sum)
    }
}

/// A track's sample table as rows, for the editor. `budget` is the rows
/// (samples, and one per sample for each grouping) every track and fragment
/// may still take; it is spent before anything is expanded (V2).
pub fn read(stbl: &Node, budget: &mut u64) -> Result<Tables> {
    walk(stbl, budget, true, None).map(|(tables, _)| tables)
}

/// The same table checked the same way, its [`Facts`] gathered without a
/// row per sample: what `inspect` needs. `budget` is the samples every track
/// may still have walked, so tens of tracks cannot each take the whole limit.
pub fn facts(stbl: &Node, budget: &mut u64) -> Result<Facts> {
    walk(stbl, budget, false, None).map(|(_, facts)| facts)
}

/// Each sample's presentation time (decode time plus composition offset),
/// in decode order, checked like [`read`] but without its rows or groupings:
/// 8 bytes a sample for the frame index (T1).
pub fn presentation_times(stbl: &Node, budget: &mut u64) -> Result<Vec<i64>> {
    let mut times = Vec::new();
    walk(stbl, budget, false, Some(&mut times))?;
    Ok(times)
}

fn spend(budget: &mut u64, rows: u64) -> Result<()> {
    *budget = budget.checked_sub(rows).ok_or(Error::TooLarge)?;
    Ok(())
}

/// Reads and checks `stbl`, spending its samples from `budget` before
/// anything per sample is allocated or walked; builds its rows when `build`.
fn walk(
    stbl: &Node,
    budget: &mut u64,
    build: bool,
    mut times: Option<&mut Vec<i64>>,
) -> Result<(Tables, Facts)> {
    // The editor would leave an unknown box's per-sample data stale, and
    // the frame index would not know what it says of timing; `inspect`
    // needs only the tables it knows (VID-50).
    let mut unknown_boxes = false;
    for c in stbl.children() {
        if !KNOWN.contains(&&c.typ) {
            if build || times.is_some() {
                return Err(Error::Unsupported("video sample table box"));
            }
            unknown_boxes = true;
        }
    }
    let p = |t: &[u8; 4]| stbl.child(t).and_then(Node::payload);

    // Durations (stts): counted before anything per sample.
    let stts = p(b"stts").ok_or(bad("stts"))?;
    let mut durs = Runs::new(stts, 8, count(stts, 4, 8, "stts")?);
    // Never for the frame index: it takes 8 bytes a sample.
    let pcm = if times.is_none() {
        pcm_size(stbl)
    } else {
        None
    };
    let most = pcm.map_or(MAX_SAMPLES, |_| u32::MAX as u64);
    let total = durs.total(most, "stts")? as usize;
    if pcm.is_none() {
        spend(budget, total as u64)?;
    }
    if let Some(t) = times.as_deref_mut() {
        t.reserve_exact(total);
    }

    // Sizes (stsz).
    let stsz = p(b"stsz").ok_or(Error::Unsupported("video sample sizes"))?;
    let fixed = u32_at(stsz, 4).ok_or(bad("stsz"))?;
    let zn = u32_at(stsz, 8).ok_or(bad("stsz"))? as usize;
    if zn != total {
        return Err(bad("stsz count"));
    }
    if fixed == 0 {
        count(stsz, 8, 4, "stsz")?;
    }
    let size = |i: usize| {
        if fixed != 0 {
            fixed
        } else {
            u32_at(stsz, 12 + i * 4).unwrap()
        }
    };

    // Composition offsets (ctts): version 0 is unsigned by the letter of the
    // spec, but writers put negative values there too; read both as signed.
    let had_ctts = p(b"ctts").is_some();
    let mut ctos = match p(b"ctts") {
        Some(ctts) => {
            let runs = Runs::new(ctts, 8, count(ctts, 4, 8, "ctts")?);
            runs.total(total as u64, "ctts count")?;
            Some(runs)
        }
        None => None,
    };

    // Sync samples (stss); absent means every sample is one.
    let had_stss = p(b"stss").is_some();
    let mut sync = if build && pcm.is_none() {
        vec![!had_stss; total]
    } else {
        Vec::new()
    };
    if let Some(stss) = p(b"stss") {
        let n = count(stss, 4, 4, "stss")?;
        for e in 0..n {
            let s = u32_at(stss, 8 + e * 4).unwrap() as usize;
            if s == 0 || s > total {
                return Err(bad("stss index"));
            }
            if build {
                sync[s - 1] = true;
            }
        }
    }

    // Partial sync samples (stps): checked like stss, kept for the rewrite.
    let partial_sync = match p(b"stps") {
        Some(stps) => {
            let n = count(stps, 4, 4, "stps")?;
            let mut marks = if build {
                vec![false; total]
            } else {
                Vec::new()
            };
            for e in 0..n {
                let s = u32_at(stps, 8 + e * 4).unwrap() as usize;
                if s == 0 || s > total {
                    return Err(bad("stps index"));
                }
                if build {
                    marks[s - 1] = true;
                }
            }
            build.then_some(marks)
        }
        None => None,
    };

    // Chunk offsets (stco / co64).
    let offsets: Vec<u64> = if let Some(stco) = p(b"stco") {
        let n = count(stco, 4, 4, "stco")?;
        (0..n)
            .map(|i| u32_at(stco, 8 + i * 4).unwrap() as u64)
            .collect()
    } else if let Some(co64) = p(b"co64") {
        let n = count(co64, 4, 8, "co64")?;
        (0..n).map(|i| u64_at(co64, 8 + i * 8).unwrap()).collect()
    } else {
        return Err(bad("chunk offsets"));
    };

    // Samples per chunk (stsc).
    let stsc = p(b"stsc").ok_or(bad("stsc"))?;
    let n = count(stsc, 4, 12, "stsc")?;
    let runs: Vec<(u32, u32, u32)> = (0..n)
        .map(|e| {
            let o = 8 + e * 12;
            (
                u32_at(stsc, o).unwrap(),
                u32_at(stsc, o + 4).unwrap(),
                u32_at(stsc, o + 8).unwrap(),
            )
        })
        .collect();

    let mut rows = total;
    if pcm.is_some() {
        // Every chunk may end in a row that is not full.
        rows = total / PCM_ROW as usize + offsets.len();
        spend(budget, rows as u64)?;
    }
    let mut samples = Vec::new();
    if build {
        samples.reserve_exact(rows);
    }
    let mut facts = Facts {
        unknown_boxes,
        ..Facts::default()
    };
    let mut dts = 0i64;
    let mut i = 0usize;
    'chunks: for (r, &(first, per, sdi)) in runs.iter().enumerate() {
        if first == 0 || (r > 0 && first <= runs[r - 1].0) {
            return Err(bad("stsc order"));
        }
        let last = match runs.get(r + 1) {
            Some(x) => x.0.checked_sub(1).ok_or(bad("stsc order"))?,
            None => offsets.len() as u32,
        };
        for chunk in first..=last {
            let base = *offsets.get(chunk as usize - 1).ok_or(bad("stsc chunk"))?;
            let mut off = base;
            let mut left = per;
            while left > 0 {
                if i == total {
                    break 'chunks;
                }
                let (n, size, dur) = match pcm {
                    Some(one) => {
                        let n = left.min(PCM_ROW).min((total - i) as u32);
                        (n, n * one, n)
                    }
                    None => (1, size(i), durs.next().ok_or(bad("stts"))?),
                };
                let cto = ctos.as_mut().and_then(Runs::next).unwrap_or(0) as i32 as i64;
                facts.add(dts, dur, cto, size);
                if let Some(t) = times.as_deref_mut() {
                    t.push(dts + cto);
                }
                if build {
                    samples.push(Sample {
                        offset: off,
                        size,
                        dts,
                        dur,
                        cto,
                        sync: pcm.is_some() || sync[i],
                        chunk: chunk - 1,
                        sdi,
                    });
                }
                off = off
                    .checked_add(size as u64)
                    .ok_or(bad("stco/co64 offset"))?;
                dts += dur as i64;
                i += n as usize;
                left -= n;
            }
        }
    }
    if i != total {
        return Err(bad("stsc covers too few samples"));
    }

    let sdtp = match p(b"sdtp") {
        Some(d) if d.len() >= 4 + total => build.then(|| d[4..4 + total].to_vec()),
        Some(_) => return Err(bad("sdtp")),
        None => None,
    };

    let mut groupings = Vec::new();
    for c in stbl.children().iter().filter(|c| &c.typ == b"sbgp") {
        let d = c.payload().unwrap();
        let version = *d.first().ok_or(bad("sbgp"))?;
        let grouping_type: [u8; 4] = d.get(4..8).ok_or(bad("sbgp"))?.try_into().unwrap();
        let (param, at) = if version == 1 {
            (u32_at(d, 8).ok_or(bad("sbgp"))?, 12)
        } else {
            (0, 8)
        };
        let n = count(d, at, 8, "sbgp")?;
        Runs::new(d, at + 4, n).total(total as u64, "sbgp count")?;
        if !build {
            // Checked; its index is the editor's, which `inspect` reports
            // whether it fits (VID-48).
            facts.group_rows += total as u64;
            continue;
        }
        spend(budget, total as u64)?;
        let mut index = Vec::with_capacity(total);
        let mut runs = Runs::new(d, at + 4, n);
        while let Some(g) = runs.next() {
            index.push(g);
        }
        index.resize(total, 0);
        groupings.push(Grouping {
            version,
            grouping_type,
            param,
            index,
        });
    }

    let mut dropped_groups = 0;
    for c in stbl.children().iter().filter(|c| &c.typ == b"csgm") {
        if !build {
            facts.group_rows += total as u64; // as for `sbgp` (VID-48)
            continue;
        }
        spend(budget, total as u64)?;
        match parse_csgm(c.payload().unwrap(), total) {
            Some(g) => groupings.push(g),
            None => dropped_groups += 1,
        }
    }

    Ok((
        Tables {
            samples,
            had_ctts,
            had_stss,
            sdtp,
            partial_sync,
            groupings,
            dropped_groups,
            pcm,
        },
        facts,
    ))
}

/// Apple's compact sample-to-group box (`csgm`, iPhone video: the `tscl`
/// and `tsas` temporal-layer groups). Not in a public specification (ISO's
/// compact box is `csgp`); the layout here is read from iPhone files
/// (2026-12-02, docs/27 §4) and accepted only when it accounts for every byte
/// and every sample:
///   grouping_type, a word (the grouping parameter, 0 seen), a code word
///   (0x004 or 0x104 seen), pattern_count, then per pattern a 32-bit length
///   and a 32-bit sample count, then the description indices, 4 bits each,
///   pattern after pattern. Pattern j covers its sample count, cycling
///   through its indices.
/// Anything else is `None`: the box is dropped (a playback hint for frame
/// thinning, not needed to decode) and counted in `dropped_groups`.
pub fn parse_csgm(d: &[u8], total: usize) -> Option<Grouping> {
    let grouping_type: [u8; 4] = d.get(4..8)?.try_into().ok()?;
    let param = u32_at(d, 8)?;
    let code = u32_at(d, 12)?;
    if code != 0x004 && code != 0x104 {
        return None;
    }
    let n = u32_at(d, 16)? as usize;
    if n > total {
        return None;
    }
    let mut patterns = Vec::with_capacity(n);
    let (mut lengths, mut samples) = (0usize, 0usize);
    for j in 0..n {
        let len = u32_at(d, 20 + j * 8)? as usize;
        let count = u32_at(d, 24 + j * 8)? as usize;
        if len == 0 || len > total {
            return None;
        }
        lengths += len;
        samples += count;
        patterns.push((len, count));
    }
    let base = 20 + n * 8;
    if samples != total || d.len() != base + lengths.div_ceil(2) {
        return None;
    }
    let nibble = |k: usize| -> u32 {
        let b = d[base + k / 2];
        (if k.is_multiple_of(2) {
            b >> 4
        } else {
            b & 0x0f
        }) as u32
    };
    let mut index = Vec::with_capacity(total);
    let mut k = 0usize;
    for (len, count) in patterns {
        for s in 0..count {
            index.push(nibble(k + s % len));
        }
        k += len;
    }
    Some(Grouping {
        version: u8::from(param != 0),
        grouping_type,
        param,
        index,
    })
}

/// A run of kept samples stored together in the output.
#[derive(Clone, Debug)]
pub struct OutChunk {
    pub offset: u64,
    pub samples: u32,
    pub sdi: u32,
}

fn fullbox(version: u8, body: &[u8]) -> Vec<u8> {
    let mut v = vec![version, 0, 0, 0];
    v.extend_from_slice(body);
    v
}

fn runs<T: PartialEq + Copy>(vals: impl Iterator<Item = T>) -> Vec<(u32, T)> {
    let mut out: Vec<(u32, T)> = Vec::new();
    for v in vals {
        match out.last_mut() {
            Some((c, last)) if *last == v => *c += 1,
            _ => out.push((1, v)),
        }
    }
    out
}

/// Rewrites `stbl` for the kept samples (`keep`, indices into `t.samples`),
/// with sizes `sizes` (a rewritten sample may change size) and the output
/// chunks. `stsd` and `sgpd` are kept as they were; `cslg` is dropped (its
/// shifts describe the old sample set, and it is optional).
pub fn write(stbl: &mut Node, t: &Tables, keep: &[usize], sizes: &[u32], chunks: &[OutChunk]) {
    let old = std::mem::take(stbl.children_mut().unwrap());
    let mut out = Vec::new();
    let sample = |i: usize| &t.samples[keep[i]];

    // Uncompressed audio: how many samples its rows hold.
    let pcm = t
        .pcm
        .map(|one| (one, sizes.iter().map(|s| s / one).sum::<u32>()));

    let mut stts = Vec::new();
    let r = match pcm {
        Some((_, n)) => vec![(n, 1)],
        None => runs((0..keep.len()).map(|i| sample(i).dur)),
    };
    stts.extend_from_slice(&(r.len() as u32).to_be_bytes());
    for (c, d) in &r {
        stts.extend_from_slice(&c.to_be_bytes());
        stts.extend_from_slice(&d.to_be_bytes());
    }

    let mut ctts = if t.had_ctts {
        let r = runs((0..keep.len()).map(|i| sample(i).cto));
        let neg = r.iter().any(|(_, o)| *o < 0);
        let mut b = Vec::new();
        b.extend_from_slice(&(r.len() as u32).to_be_bytes());
        for (c, o) in &r {
            b.extend_from_slice(&c.to_be_bytes());
            b.extend_from_slice(&(*o as i32 as u32).to_be_bytes());
        }
        Some(fullbox(if neg { 1 } else { 0 }, &b))
    } else {
        None
    };

    let mut stss = t.had_stss.then(|| {
        let nums: Vec<u32> = (0..keep.len())
            .filter(|&i| sample(i).sync)
            .map(|i| i as u32 + 1)
            .collect();
        let mut b = (nums.len() as u32).to_be_bytes().to_vec();
        nums.iter()
            .for_each(|n| b.extend_from_slice(&n.to_be_bytes()));
        fullbox(0, &b)
    });

    let (one, n) = pcm.unwrap_or((0, keep.len() as u32));
    let mut stsz = one.to_be_bytes().to_vec();
    stsz.extend_from_slice(&n.to_be_bytes());
    if one == 0 {
        sizes
            .iter()
            .for_each(|s| stsz.extend_from_slice(&s.to_be_bytes()));
    }

    let mut stsc_runs: Vec<(u32, u32, u32)> = Vec::new();
    for (i, c) in chunks.iter().enumerate() {
        match stsc_runs.last() {
            Some(&(_, per, sdi)) if per == c.samples && sdi == c.sdi => {}
            _ => stsc_runs.push((i as u32 + 1, c.samples, c.sdi)),
        }
    }
    let mut stsc = (stsc_runs.len() as u32).to_be_bytes().to_vec();
    for (f, p, s) in &stsc_runs {
        stsc.extend_from_slice(&f.to_be_bytes());
        stsc.extend_from_slice(&p.to_be_bytes());
        stsc.extend_from_slice(&s.to_be_bytes());
    }

    let wide = chunks.iter().any(|c| c.offset > u32::MAX as u64);
    let mut co = (chunks.len() as u32).to_be_bytes().to_vec();
    for c in chunks {
        if wide {
            co.extend_from_slice(&c.offset.to_be_bytes());
        } else {
            co.extend_from_slice(&(c.offset as u32).to_be_bytes());
        }
    }

    // Same order as the input, each table replaced in place.
    let mut wrote_groups = false;
    for n in old {
        match &n.typ {
            b"stts" => out.push(Node::data(b"stts", fullbox(0, &stts))),
            b"ctts" => out.extend(ctts.take().map(|data| Node::data(b"ctts", data))),
            b"stss" => out.extend(stss.take().map(|data| Node::data(b"stss", data))),
            b"stsz" => out.push(Node::data(b"stsz", fullbox(0, &stsz))),
            b"stsc" => out.push(Node::data(b"stsc", fullbox(0, &stsc))),
            b"stco" | b"co64" => out.push(Node::data(
                if wide { b"co64" } else { b"stco" },
                fullbox(0, &co),
            )),
            b"sdtp" => {
                let s = t.sdtp.as_ref().unwrap();
                let bytes: Vec<u8> = keep.iter().map(|&i| s[i]).collect();
                out.push(Node::data(b"sdtp", fullbox(0, &bytes)));
            }
            // Renumbered for the kept samples; gone when none is kept.
            b"stps" => {
                let marks = t.partial_sync.as_ref().unwrap();
                let nums: Vec<u32> = (0..keep.len())
                    .filter(|&i| marks[keep[i]])
                    .map(|i| i as u32 + 1)
                    .collect();
                if !nums.is_empty() {
                    let mut b = (nums.len() as u32).to_be_bytes().to_vec();
                    nums.iter()
                        .for_each(|n| b.extend_from_slice(&n.to_be_bytes()));
                    out.push(Node::data(b"stps", fullbox(0, &b)));
                }
            }
            // Groupings from `sbgp` and decoded `csgm` are all written as
            // `sbgp`, where the first of them stood.
            b"sbgp" | b"csgm" => {
                if !wrote_groups {
                    wrote_groups = true;
                    for g in &t.groupings {
                        let r = runs(keep.iter().map(|&i| g.index[i]));
                        let mut b = g.grouping_type.to_vec();
                        if g.version == 1 {
                            b.extend_from_slice(&g.param.to_be_bytes());
                        }
                        b.extend_from_slice(&(r.len() as u32).to_be_bytes());
                        for (c, gi) in &r {
                            b.extend_from_slice(&c.to_be_bytes());
                            b.extend_from_slice(&gi.to_be_bytes());
                        }
                        out.push(Node::data(b"sbgp", fullbox(g.version, &b)));
                    }
                }
            }
            b"cslg" => {}
            _ => out.push(n),
        }
    }
    out.extend(ctts.map(|data| Node::data(b"ctts", data)));
    out.extend(stss.map(|data| Node::data(b"stss", data)));
    *stbl.children_mut().unwrap() = out;
}

#[cfg(test)]
mod csgm_tests {
    use super::parse_csgm;

    /// The `tscl` csgm of an iPhone 4K 60 fps HEVC clip (600 samples),
    /// version/flags then payload, as the file stores it.
    fn iphone_tscl() -> Vec<u8> {
        let hex = "00000000\
                   7473636c000000000000000400000004000000010000000100000004000001550000000c\
                   0000000c00000004000000f63334443434343434343340";
        (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
            .collect()
    }

    #[test]
    fn decodes_every_sample() {
        let g = parse_csgm(&iphone_tscl(), 600).unwrap();
        assert_eq!(&g.grouping_type, b"tscl");
        assert_eq!(g.index.len(), 600);
        // Pattern 1: one sample, index 3. Pattern 2: 341 samples cycling
        // 3,3,4,4. Pattern 3 starts after 342 samples.
        assert_eq!(g.index[0], 3);
        assert_eq!(&g.index[1..9], &[3, 3, 4, 4, 3, 3, 4, 4]);
        assert!(g.index.iter().all(|&i| (3..=4).contains(&i)));
    }

    #[test]
    fn refuses_what_does_not_add_up() {
        assert!(parse_csgm(&iphone_tscl(), 601).is_none(), "sample count");
        let mut short = iphone_tscl();
        short.pop();
        assert!(parse_csgm(&short, 600).is_none(), "byte length");
        let mut code = iphone_tscl();
        code[15] = 0x05;
        assert!(parse_csgm(&code, 600).is_none(), "unknown code word");
    }
}

#[cfg(test)]
mod budget_tests {
    use super::*;

    fn full(body: &[u8]) -> Vec<u8> {
        [&[0u8, 0, 0, 0][..], body].concat()
    }

    fn be(vals: &[u32]) -> Vec<u8> {
        vals.iter().flat_map(|v| v.to_be_bytes()).collect()
    }

    /// A sample table of `total` samples in one chunk: one `stts` run of
    /// `dur`, a fixed `stsz`, and `extra` boxes.
    fn stbl(total: u32, dur: u32, extra: Vec<Node>) -> Node {
        let mut kids = vec![
            Node::data(b"stsd", full(&be(&[0]))),
            Node::data(b"stts", full(&be(&[1, total, dur]))),
            Node::data(b"stsz", full(&be(&[100, total]))),
            Node::data(b"stsc", full(&be(&[1, 1, total, 1]))),
            Node::data(b"stco", full(&be(&[1, 4096]))),
        ];
        kids.extend(extra);
        Node::container(b"stbl", kids)
    }

    #[test]
    fn inspecting_a_constant_table_builds_no_rows() {
        // All the limit allows, in a few dozen bytes; one more is refused.
        let total = MAX_SAMPLES as u32;
        let f = facts(&stbl(total, 1, vec![]), &mut { MAX_SAMPLES }).unwrap();
        assert_eq!(f.count, total as usize);
        assert_eq!(f.dur_sum, total as i64);
        assert_eq!(f.size_sum, 100 * total as u64);
        assert_eq!(f.end(), total as i64);
        assert_eq!(
            facts(&stbl(total + 1, 1, vec![]), &mut { u64::MAX }).err(),
            Some(Error::Malformed("stts"))
        );
        // The editor's rows are refused from the counts, before any is made.
        let mut budget = MAX_SAMPLES - 1;
        assert_eq!(
            read(&stbl(total, 1, vec![]), &mut budget).err(),
            Some(Error::TooLarge)
        );
        assert_eq!(budget, MAX_SAMPLES - 1, "nothing spent on a refusal");
    }

    #[test]
    fn rows_and_groupings_share_one_budget() {
        let sbgp = |g| Node::data(b"sbgp", full(&[&b"roll"[..], &be(&[1, 600, g])].concat()));
        let table = stbl(600, 512, vec![sbgp(1), sbgp(2)]);
        // 600 rows and 600 per grouping: 1800 fit, 1799 do not.
        let mut budget = 1800;
        let t = read(&table, &mut budget).unwrap();
        assert_eq!((t.samples.len(), t.groupings.len(), budget), (600, 2, 0));
        assert_eq!(read(&table, &mut 1799).err(), Some(Error::TooLarge));
        // Inspecting counts the rows the editor's groupings would take,
        // without spending them: the video still opens for what re-encodes,
        // and the editor's limit is known before the user edits (VID-48).
        let mut budget = 600;
        assert_eq!(facts(&table, &mut budget).unwrap().group_rows, 1200);
        assert_eq!(budget, 0);
        let csgm = Node::data(b"csgm", vec![0; 8]); // unreadable: still counted
        let apple = stbl(600, 512, vec![csgm.clone(), csgm]);
        assert_eq!(read(&apple, &mut 1799).err(), Some(Error::TooLarge));
        assert_eq!(facts(&apple, &mut 600).unwrap().group_rows, 1200);
        // Two tracks from one budget: the second does not fit.
        let mut budget = 1000;
        assert!(read(&stbl(600, 512, vec![]), &mut budget).is_ok());
        assert_eq!(
            read(&stbl(600, 512, vec![]), &mut budget).err(),
            Some(Error::TooLarge)
        );
        // Inspecting walks from one budget too: a file of tens of tracks,
        // each at the limit, cannot each take the whole of it.
        let mut budget = 1000;
        assert!(facts(&stbl(600, 512, vec![]), &mut budget).is_ok());
        assert_eq!(budget, 400);
        assert_eq!(
            facts(&stbl(600, 512, vec![]), &mut budget).err(),
            Some(Error::TooLarge)
        );
        let all = MAX_SAMPLES as u32;
        let mut budget = MAX_SAMPLES;
        assert!(facts(&stbl(all, 1, vec![]), &mut budget).is_ok());
        assert_eq!(
            facts(&stbl(1, 1, vec![]), &mut budget).err(),
            Some(Error::TooLarge)
        );
    }

    #[test]
    fn uncompressed_audio_takes_a_row_for_many_samples() {
        // AUD-43: ten minutes at 48 kHz, stored 1601 samples a chunk, in one
        // `stts` run and a fixed size. The last chunk is cut short.
        let (per, chunks, total) = (1601u32, 18_000u32, 28_800_000u32);
        let table = |total: u32, format: &[u8; 4], extra: Vec<Node>| {
            let entry = [&be(&[1, 16])[..], format, &[0; 8]].concat();
            let offsets: Vec<u32> = (0..chunks).map(|c| c * 10_000).collect();
            let mut kids = vec![
                Node::data(b"stsd", full(&entry)),
                Node::data(b"stts", full(&be(&[1, total, 1]))),
                Node::data(b"stsz", full(&be(&[4, total]))),
                Node::data(b"stsc", full(&be(&[1, 1, per, 1]))),
                Node::data(b"stco", full(&[be(&[chunks]), be(&offsets)].concat())),
            ];
            kids.extend(extra);
            Node::container(b"stbl", kids)
        };
        let sound = table(total, b"sowt", vec![]);
        let mut budget = MAX_SAMPLES;
        let t = read(&sound, &mut budget).unwrap();
        assert_eq!(t.pcm, Some(4));
        assert!(MAX_SAMPLES - budget < 50_000);
        let first: Vec<_> = t.samples[..3].iter().map(|s| (s.dts, s.dur)).collect();
        assert_eq!(first, [(0, 1024), (1024, 577), (1601, 1024)]);
        assert_eq!((t.samples[1].offset, t.samples[1].size), (4096, 577 * 4));
        let f = facts(&sound, &mut { MAX_SAMPLES }).unwrap();
        assert_eq!(f, Facts::of(&t.samples));
        assert_eq!((f.end(), f.size_sum), (total as i64, total as u64 * 4));

        // Written back: samples again, not rows.
        let mut out = sound.clone();
        let chunk = |offset, samples| OutChunk {
            offset,
            samples,
            sdi: 1,
        };
        let sizes = [577 * 4, 1024 * 4];
        write(
            &mut out,
            &t,
            &[1, 2],
            &sizes,
            &[chunk(0, 577), chunk(2308, 1024)],
        );
        let p = |b: &[u8; 4]| out.child(b).unwrap().payload().unwrap()[4..].to_vec();
        assert_eq!(p(b"stts"), be(&[1, 1601, 1]));
        assert_eq!(p(b"stsz"), be(&[4, 1601]));

        // Another format, or a table about single samples, keeps its rows.
        for odd in [
            table(total, b"mp4a", vec![]),
            table(total, b"sowt", vec![Node::data(b"stss", full(&be(&[0])))]),
        ] {
            assert!(facts(&odd, &mut { MAX_SAMPLES }).is_err());
        }
        // Counts the chunks cannot hold are refused, not allocated.
        let lying = table(u32::MAX, b"sowt", vec![]);
        assert!(read(&lying, &mut { MAX_SAMPLES }).is_err());
    }

    #[test]
    fn facts_match_the_rows_they_stand_for() {
        // Uneven durations, signed composition offsets and three chunks.
        let table = Node::container(
            b"stbl",
            vec![
                Node::data(b"stsd", full(&be(&[0]))),
                Node::data(b"stts", full(&be(&[3, 4, 10, 1, 7, 2, 30]))),
                Node::data(b"ctts", full(&be(&[2, 2, 20, 1, (-10i32) as u32, 4, 0]))),
                Node::data(b"stsz", full(&be(&[0, 7, 5, 6, 7, 8, 9, 10, 11]))),
                Node::data(b"stsc", full(&be(&[2, 1, 3, 1, 3, 2, 1]))),
                Node::data(b"stco", full(&be(&[3, 100, 200, 300]))),
                Node::data(b"stss", full(&be(&[2, 1, 5]))),
            ],
        );
        let rows = read(&table, &mut { u64::MAX }).unwrap();
        let f = facts(&table, &mut { u64::MAX }).unwrap();
        assert_eq!(f, Facts::of(&rows.samples));
        assert_eq!((f.count, f.first_dur, f.head_uniform), (7, 10, false));
        assert_eq!(f.last, Some((10 * 4 + 7 + 30, 30)));
    }

    #[test]
    fn a_table_that_does_not_add_up_is_refused_both_ways() {
        // stsc puts 5 samples in the one chunk of a 6-sample table.
        let short = Node::container(
            b"stbl",
            vec![
                Node::data(b"stsd", full(&be(&[0]))),
                Node::data(b"stts", full(&be(&[1, 6, 1]))),
                Node::data(b"stsz", full(&be(&[10, 6]))),
                Node::data(b"stsc", full(&be(&[1, 1, 5, 1]))),
                Node::data(b"stco", full(&be(&[1, 0]))),
            ],
        );
        let why = Some(Error::Malformed("stsc covers too few samples"));
        assert_eq!(facts(&short, &mut { u64::MAX }).err(), why);
        assert_eq!(read(&short, &mut { u64::MAX }).err(), why);
        // ctts for more samples than stts has.
        let ctts = Node::data(b"ctts", full(&be(&[1, 601, 0])));
        let over = stbl(600, 1, vec![ctts]);
        assert_eq!(
            facts(&over, &mut { u64::MAX }).err(),
            Some(Error::Malformed("ctts count"))
        );
    }
}
