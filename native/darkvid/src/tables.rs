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

#[derive(Clone, Debug)]
pub struct Tables {
    pub samples: Vec<Sample>,
    pub had_ctts: bool,
    pub had_stss: bool,
    /// One `sdtp` byte per sample, when present.
    pub sdtp: Option<Vec<u8>>,
    pub groupings: Vec<Grouping>,
    /// Apple `csgm` boxes that did not decode and are not carried (each a
    /// playback hint, not needed to decode; see `parse_csgm`).
    pub dropped_groups: u32,
}

/// Sample count limit: a day of 240 fps video, far above any phone file, so a
/// corrupt count cannot ask for gigabytes of rows.
pub(crate) const MAX_SAMPLES: u64 = 24 * 3600 * 240;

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
const KNOWN: [&[u8; 4]; 13] = [
    b"stsd", b"stts", b"ctts", b"stss", b"stsz", b"stsc", b"stco", b"co64", b"sdtp", b"sbgp",
    b"sgpd", b"cslg", b"csgm",
];

pub fn read(stbl: &Node) -> Result<Tables> {
    for c in stbl.children() {
        if !KNOWN.contains(&&c.typ) {
            return Err(Error::Unsupported("video sample table box"));
        }
    }
    let p = |t: &[u8; 4]| stbl.child(t).and_then(Node::payload);

    // Durations (stts).
    let stts = p(b"stts").ok_or(bad("stts"))?;
    let n = count(stts, 4, 8, "stts")?;
    let mut durs = Vec::new();
    for i in 0..n {
        let c = u32_at(stts, 8 + i * 8).ok_or(bad("stts"))? as u64;
        let d = u32_at(stts, 12 + i * 8).ok_or(bad("stts"))?;
        if durs.len() as u64 + c > MAX_SAMPLES {
            return Err(bad("stts"));
        }
        durs.extend(std::iter::repeat_n(d, c as usize));
    }
    let total = durs.len();

    // Sizes (stsz).
    let stsz = p(b"stsz").ok_or(Error::Unsupported("video sample sizes"))?;
    let fixed = u32_at(stsz, 4).ok_or(bad("stsz"))?;
    let zn = u32_at(stsz, 8).ok_or(bad("stsz"))? as usize;
    if zn != total {
        return Err(bad("stsz count"));
    }
    let sizes: Vec<u32> = if fixed != 0 {
        vec![fixed; total]
    } else {
        count(stsz, 8, 4, "stsz")?;
        (0..total)
            .map(|i| u32_at(stsz, 12 + i * 4).unwrap())
            .collect()
    };

    // Composition offsets (ctts): version 0 is unsigned by the letter of the
    // spec, but writers put negative values there too; read both as signed.
    let mut ctos = vec![0i64; total];
    let had_ctts = p(b"ctts").is_some();
    if let Some(ctts) = p(b"ctts") {
        let n = count(ctts, 4, 8, "ctts")?;
        let mut i = 0usize;
        for e in 0..n {
            let c = u32_at(ctts, 8 + e * 8).unwrap() as usize;
            let off = u32_at(ctts, 12 + e * 8).unwrap() as i32 as i64;
            for _ in 0..c {
                if i >= total {
                    return Err(bad("ctts count"));
                }
                ctos[i] = off;
                i += 1;
            }
        }
    }

    // Sync samples (stss); absent means every sample is one.
    let had_stss = p(b"stss").is_some();
    let mut sync = vec![!had_stss; total];
    if let Some(stss) = p(b"stss") {
        let n = count(stss, 4, 4, "stss")?;
        for e in 0..n {
            let s = u32_at(stss, 8 + e * 4).unwrap() as usize;
            if s == 0 || s > total {
                return Err(bad("stss index"));
            }
            sync[s - 1] = true;
        }
    }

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

    let mut samples = Vec::with_capacity(total);
    let mut dts = 0i64;
    let mut i = 0usize;
    'chunks: for (r, &(first, per, sdi)) in runs.iter().enumerate() {
        if first == 0 || (r > 0 && first <= runs[r - 1].0) {
            return Err(bad("stsc order"));
        }
        let last = runs
            .get(r + 1)
            .map(|x| x.0 - 1)
            .unwrap_or(offsets.len() as u32);
        for chunk in first..=last {
            let base = *offsets.get(chunk as usize - 1).ok_or(bad("stsc chunk"))?;
            let mut off = base;
            for _ in 0..per {
                if i == total {
                    break 'chunks;
                }
                samples.push(Sample {
                    offset: off,
                    size: sizes[i],
                    dts,
                    dur: durs[i],
                    cto: ctos[i],
                    sync: sync[i],
                    chunk: chunk - 1,
                    sdi,
                });
                off += sizes[i] as u64;
                dts += durs[i] as i64;
                i += 1;
            }
        }
    }
    if samples.len() != total {
        return Err(bad("stsc covers too few samples"));
    }

    let sdtp = match p(b"sdtp") {
        Some(d) if d.len() >= 4 + total => Some(d[4..4 + total].to_vec()),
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
        let mut index = Vec::with_capacity(total);
        for e in 0..n {
            let c = u32_at(d, at + 4 + e * 8).unwrap() as usize;
            let g = u32_at(d, at + 8 + e * 8).unwrap();
            if index.len() + c > total {
                return Err(bad("sbgp count"));
            }
            index.extend(std::iter::repeat_n(g, c));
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
        match parse_csgm(c.payload().unwrap(), total) {
            Some(g) => groupings.push(g),
            None => dropped_groups += 1,
        }
    }

    Ok(Tables {
        samples,
        had_ctts,
        had_stss,
        sdtp,
        groupings,
        dropped_groups,
    })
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

    let mut stts = Vec::new();
    let r = runs((0..keep.len()).map(|i| sample(i).dur));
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

    let mut stsz = 0u32.to_be_bytes().to_vec();
    stsz.extend_from_slice(&(keep.len() as u32).to_be_bytes());
    sizes
        .iter()
        .for_each(|s| stsz.extend_from_slice(&s.to_be_bytes()));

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
