//! What a camera's JPEG holds, read from pieces of it.
//!
//! A baseline JPEG is the coefficients [`Content`] counts, in Huffman codes,
//! so there is nothing to decode but those, and not all of them: pieces spread
//! over the file say what the whole says. A 12 MP photo takes a millisecond
//! this way and forty by its pixels.
//!
//! A piece may start in the middle of a code. That mends itself: read from a
//! wrong bit, Huffman codes fall into step with the true ones after a few
//! symbols. What can stay wrong is which of a macroblock's six blocks comes
//! next; colour read with brightness's codes soon gives a block of more than
//! 64 coefficients, and the reader then tries the next of the six. What it
//! read before [`SETTLED`] blocks without such an error is not counted.
//!
//! Pieces are even in bytes, not in area: a detailed part has more of them
//! than its area is due. But the coefficients a byte holds hardly vary, and
//! both the bytes and the macroblocks of the whole are known, so the counts
//! are scaled by those.

use super::content::{basis, transform, Block, Content, Errors, Exact, Shares, Tally, BLOCKS};
use crate::engine::codec::huffman::{Look, Reader, Table};

const PIECES: usize = 32;

/// Blocks in a row without an error that say the reader is in step.
const SETTLED: usize = 24;

/// Deviation of the rounding a decoder adds to each coefficient, brightness
/// and colour: the encoder that comes next is given pixels, not these.
const ROUNDING: [f32; 2] = [0.35, 0.25];

struct Scan<'a> {
    data: &'a [u8],
    quant: [[f32; 64]; 2],
    dc: [Look; 2],
    ac: [Look; 2],
    macroblocks: usize,
}

/// Where each coefficient of the code is in the block, by rows.
const ZIGZAG: [u8; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20,
    13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59,
    52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

/// The scan of a baseline 4:2:0 JPEG with all its colours in one scan: what
/// cameras write. `None` for any other.
fn open(b: &[u8]) -> Option<Scan<'_>> {
    let mut quant: [Option<[f32; 64]>; 4] = [None; 4];
    let mut tables: [[Option<Look>; 4]; 2] = Default::default();
    let (mut macroblocks, mut uses) = (0, None);
    let mut i = 2;
    loop {
        let marker = *b.get(i + 1)?;
        let len = u16::from_be_bytes([*b.get(i + 2)?, *b.get(i + 3)?]) as usize;
        let mut body = b.get(i + 4..i + 2 + len)?;
        i += 2 + len;
        match marker {
            0xDB => {
                while let Some((&id, rest)) = body.split_first() {
                    let wide = 1 + (id >> 4) as usize;
                    let (now, later) = rest.split_at_checked(64 * wide)?;
                    *quant.get_mut((id & 15) as usize)? = Some(std::array::from_fn(|k| {
                        now[k * wide..][..wide]
                            .iter()
                            .fold(0, |v, &b| v << 8 | b as u32) as f32
                    }));
                    body = later;
                }
            }
            0xC4 => {
                while let Some((&id, rest)) = body.split_first() {
                    let (counts, rest) = rest.split_at_checked(16)?;
                    let mut bits = [0; 17];
                    bits[1..].copy_from_slice(counts);
                    let all = counts.iter().map(|&n| n as usize).sum();
                    let (vals, later) = rest.split_at_checked(all)?;
                    let table = Table {
                        bits,
                        vals: vals.to_vec(),
                    };
                    *tables
                        .get_mut((id >> 4) as usize)?
                        .get_mut((id & 15) as usize)? = Some(table.look()?);
                    body = later;
                }
            }
            0xC0 => {
                let &[8, h1, h0, w1, w0, 3, a, 0x22, qa, c, 0x11, qc, d, 0x11, qd] = body else {
                    return None;
                };
                if qc != qd {
                    return None;
                }
                let of = |a, b| u16::from_be_bytes([a, b]) as usize;
                macroblocks = of(h1, h0).div_ceil(16) * of(w1, w0).div_ceil(16);
                uses = Some(([a, c, d], [qa, qc]));
            }
            0xDA => {
                let (ids, q) = uses?;
                let &[3, a, ta, c, tc, d, td, 0, 63, 0] = body else {
                    return None;
                };
                if [a, c, d] != ids || tc != td {
                    return None;
                }
                let mut table = |class: usize, t: u8| {
                    tables[class]
                        .get_mut((if class == 0 { t >> 4 } else { t & 15 }) as usize)?
                        .take()
                };
                return Some(Scan {
                    data: &b[i..i + end(&b[i..])],
                    quant: [quant[q[0] as usize & 3]?, quant[q[1] as usize & 3]?],
                    dc: [table(0, ta)?, table(0, tc)?],
                    ac: [table(1, ta)?, table(1, tc)?],
                    macroblocks,
                });
            }
            0xC1..=0xCF => return None,
            _ => {}
        }
    }
}

/// Where the entropy-coded data ends: at a marker that is not a restart. This
/// is the only thing done to every byte, so it has no branch to a byte.
fn end(b: &[u8]) -> usize {
    let marks = |i: usize| -> bool {
        let next = b[i + 1];
        (b[i] == 0xFF) & (next != 0) & (next != 0xFF) & (next & 0xF8 != 0xD0)
    };
    let last = b.len().saturating_sub(1);
    (0..last)
        .step_by(4096)
        .map(|from| from..last.min(from + 4096))
        .find(|part| part.clone().fold(false, |any, i| any | marks(i)))
        .and_then(|mut part| part.find(|&i| marks(i)))
        .unwrap_or(b.len())
}

/// `None` for a JPEG its pixels must be asked, and for a damaged one.
pub(super) fn look(file: &[u8]) -> Option<Content> {
    let scan = open(file)?;
    let mut counts = Counts {
        luma: Tally::default(),
        colour: Tally::default(),
        errors: Errors::default(),
        macroblocks: 0,
        bytes: 0,
        rounding: rounding(),
        at: 0,
    };
    let all = scan.data.len();
    // Two pieces would touch: read it through.
    if scan.macroblocks <= 2 * BLOCKS {
        piece(&scan, 0, usize::MAX, &mut counts)?;
        if counts.macroblocks != scan.macroblocks {
            return None;
        }
    } else {
        let long = all / scan.macroblocks * BLOCKS / PIECES + 1;
        for i in 0..PIECES {
            piece(&scan, all * i / PIECES, long, &mut counts)?;
        }
    }
    if counts.macroblocks == 0 {
        return None;
    }
    let share = counts.macroblocks as f64 / scan.macroblocks as f64;
    let by = (all as f64 / counts.bytes as f64 * share) as f32;
    let exact = counts.errors.exact();
    Some(Content {
        luma: counts.luma.shares().scaled(by),
        colour: counts.colour.shares().scaled(by),
        alpha: Shares::NONE,
        exact: Exact {
            error: exact.error.map(|v| v * by),
            changed: (exact.changed * by).min(1.0),
        },
    })
}

struct Counts {
    luma: Tally,
    colour: Tally,
    errors: Errors,
    macroblocks: usize,
    bytes: usize,
    /// Values of deviation 1, taken in turn.
    rounding: [f32; 1024],
    at: usize,
}

fn rounding() -> [f32; 1024] {
    let mut s = 1u32;
    std::array::from_fn(|_| {
        let mut sum = 0.0;
        for _ in 0..3 {
            s = s.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            sum += (s >> 8) as f32 / (1 << 24) as f32 - 0.5;
        }
        sum * 2.0
    })
}

/// Counts what `long` bytes from `from` hold, once in step. `None` when the
/// reader does not get in step: the data is not what the header says.
fn piece(scan: &Scan, from: usize, long: usize, counts: &mut Counts) -> Option<()> {
    let data = scan.data;
    // Not between an 0xFF and the zero or marker that follows it.
    let mut from = from + (from > 0 && data[from - 1] == 0xFF) as usize;
    let mut reader = Reader::new(data.get(from..)?);
    let mut settled = from == 0;
    let (mut next, mut good, mut tries) = (0, 0, 0);
    // Bytes of the piece counted before `since`, a position of `reader`.
    let (mut counted, mut since) = (0, 0);
    let mut held: Vec<[Block; 6]> = Vec::new();
    let mut now = [[[0.0; 8]; 8]; 6];
    loop {
        // The last blocks of a macroblock may be a few bits, no whole byte.
        if (next == 0 || !settled) && reader.at_end() {
            // A restart marker, where every piece is in step, or the end.
            if settled {
                counted += reader.position() - since;
            }
            from += reader.position() + 2;
            let rest = data.get(from..).filter(|rest| !rest.is_empty());
            let Some(rest) = rest.filter(|_| counted < long) else {
                break;
            };
            reader = Reader::new(rest);
            (settled, next, since) = (true, 0, 0);
            continue;
        }
        if next == 0 && settled && counted + reader.position() - since >= long {
            counted += reader.position() - since;
            break;
        }
        let kind = (next >= 4) as usize;
        let read = block(&mut reader, scan, kind);
        if let Some(b) = read.filter(|_| reader.within()) {
            now[next] = b;
            next = (next + 1) % 6;
            good += 1;
            if next == 0 {
                if settled {
                    held.push(now);
                } else if good >= SETTLED {
                    settled = true;
                    since = reader.position();
                }
            }
        } else {
            if from == 0 {
                return None;
            }
            tries += 1;
            if tries > 1000 {
                return None;
            }
            // A code that does not exist has not been passed.
            reader.take(1);
            // What was counted may have been out of step.
            held.clear();
            (settled, good, counted) = (false, 0, 0);
            next = (next + 1) % 6;
        }
    }
    counts.macroblocks += held.len();
    counts.bytes += counted;
    let basis = basis();
    let back: Block = std::array::from_fn(|x| std::array::from_fn(|u| basis[u][x]));
    for (i, mut m) in held.into_iter().enumerate() {
        // Decoding costs more than all the rest, and half says as much.
        if i.is_multiple_of(2) {
            counts.errors.add(&pixels(&m, &back), 16, 16);
        }
        for (i, b) in m.iter_mut().enumerate() {
            // A flat block decodes to equal pixels, and has nothing to round.
            if b.iter().flatten().skip(1).any(|v| *v != 0.0) {
                for v in b.iter_mut().flatten().skip(1) {
                    counts.at = (counts.at + 1) % counts.rounding.len();
                    *v += counts.rounding[counts.at] * ROUNDING[(i >= 4) as usize];
                }
            }
        }
        // Levels are coded as steps from the block before. As pixels are
        // looked at, each is taken against its neighbour in the macroblock.
        m[2][0][0] += m[1][0][0];
        for i in [0, 4, 5] {
            m[i][0][0] = 0.0;
        }
        m[..4].iter().for_each(|b| counts.luma.add(b));
        m[4..].iter().for_each(|b| counts.colour.add(b));
    }
    Some(())
}

/// A macroblock decoded, at a middle level: a piece does not know its own,
/// and only the steps between pixels are asked. `back` is the inverse basis.
fn pixels(m: &[Block; 6], back: &Block) -> [[[u8; 3]; 16]; 16] {
    let mut m = *m;
    let mut level = 128.0 * 8.0;
    m[0][0][0] = level;
    for b in &mut m[1..4] {
        level += b[0][0];
        b[0][0] = level;
    }
    (m[4][0][0], m[5][0][0]) = (0.0, 0.0);
    m.iter_mut().for_each(|b| transform(b, back));
    // Colour is at half size: ¾ of the nearest and ¼ of the next, as libjpeg.
    let near = |i: usize| {
        (
            i / 2,
            if i.is_multiple_of(2) {
                (i / 2).saturating_sub(1)
            } else {
                (i / 2 + 1).min(7)
            },
        )
    };
    std::array::from_fn(|y| {
        std::array::from_fn(|x| {
            let light = m[y / 8 * 2 + x / 8][y % 8][x % 8];
            let ((y, y2), (x, x2)) = (near(y), near(x));
            let [b, r] = [&m[4], &m[5]]
                .map(|c| (9.0 * c[y][x] + 3.0 * (c[y2][x] + c[y][x2]) + c[y2][x2]) / 16.0);
            let rgb = [r * 1.402, -0.344 * b - 0.714 * r, b * 1.772];
            rgb.map(|v| (light + v + 0.5) as u8)
        })
    })
}

/// The next block, of brightness (0) or colour (1).
fn block(reader: &mut Reader, scan: &Scan, kind: usize) -> Option<Block> {
    let mut out: Block = [[0.0; 8]; 8];
    let quant = &scan.quant[kind];
    let value = |reader: &mut Reader, size: u32| {
        let v = reader.take(size) as i32;
        // Values with a first bit of 0 are the negative ones (F.2.2.1).
        let negative = size > 0 && v >> (size - 1) == 0;
        (if negative { v + 1 - (1 << size) } else { v }) as f32
    };
    let size = reader.symbol(&scan.dc[kind]).ok()? as u32;
    if size > 11 {
        return None;
    }
    out[0][0] = value(reader, size) * quant[0];
    let mut k = 1;
    while k < 64 {
        let symbol = reader.symbol(&scan.ac[kind]).ok()?;
        let (run, size) = ((symbol >> 4) as usize, (symbol & 15) as u32);
        if size == 0 {
            if run != 15 {
                break;
            }
            k += 16;
            continue;
        }
        k += run;
        if k > 63 || size > 10 {
            return None;
        }
        let at = ZIGZAG[k] as usize;
        out[at / 8][at % 8] = value(reader, size) * quant[k];
        k += 1;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::codec::{self, jpeg_stream, png_rows::PngRows, Decoded};
    use crate::engine::estimate::{Look, Model, Output, Size};

    /// A picture with a flat part, a slope and grain: `side`² pixels.
    fn picture(side: u32) -> Decoded {
        let mut s = 7u32;
        let rgba = (0..side * side)
            .flat_map(|i| {
                let (x, y) = (i % side, i / side);
                s = s.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                let grain = if x > side / 2 { s >> 27 } else { 0 };
                let slope = if y > side / 3 {
                    (x + y) * 200 / (2 * side)
                } else {
                    60
                };
                let v = (slope + grain) as u8;
                [v, v / 2 + 40, 200 - v / 2, 255]
            })
            .collect();
        Decoded {
            width: side,
            height: side,
            rgba,
        }
    }

    /// `restarts`: as DarkLib writes, a marker at each row of macroblocks.
    fn jpeg(image: &Decoded, restart: bool) -> Vec<u8> {
        let png = codec::encode(image, codec::Target::Png).unwrap();
        let mut rows = PngRows::open(std::io::Cursor::new(&png)).unwrap();
        let side = image.width as usize;
        let file = jpeg_stream::encode_rows(side, side, 90, |band| rows.read(band)).unwrap();
        if restart {
            return file;
        }
        let options = jpeg_stream::Options {
            restart,
            threads: 1,
        };
        jpeg_stream::reencode_with(&file, 90, options).unwrap()
    }

    fn sizes(content: &Content, side: u32) -> Vec<f64> {
        let size = Size {
            width: side,
            height: side,
        };
        let look = Look {
            content: content.clone(),
            scale: 1.0,
        };
        let size = |to, q| Model::SHIPPED.estimate(Some(&look), &size, to, q).expected as f64;
        [
            Output::Jpeg,
            Output::Avif8,
            Output::HeicImageIo,
            Output::Png,
            Output::WebpLossless,
        ]
        .into_iter()
        .flat_map(|to| [30, 80, 95].map(|q| size(to, q)))
        .collect()
    }

    /// Read whole (small) and in pieces (large), with restart markers to get in
    /// step at and without, a file says what its pixels say.
    #[test]
    fn the_data_says_what_the_pixels_say() {
        for (side, restarts) in [(300, true), (300, false), (1800, true), (1800, false)] {
            let file = jpeg(&picture(side), restarts);
            let data = sizes(&look(&file).expect("taken"), side);
            let pixels = sizes(&Content::of_file_pixels(&file, 1.0).unwrap(), side);
            for (a, b) in data.iter().zip(&pixels) {
                assert!((a / b - 1.0).abs() < 0.12, "{side} {restarts}: {a} for {b}");
            }
        }
    }

    #[test]
    fn a_damaged_file_never_panics() {
        for restarts in [true, false] {
            let file = jpeg(&picture(1000), restarts);
            for at in (2..file.len()).step_by(file.len() / 7) {
                let mut bad = file.clone();
                bad[at] ^= 0x55;
                look(&bad);
                look(&file[..at]);
            }
        }
    }

    /// A damaged table may give one symbol two codes. The first is then in no
    /// lookahead, and lies under the codes of every longer length.
    #[test]
    fn a_code_under_its_length_is_an_error() {
        let mut bits = [0; 17];
        (bits[10], bits[11]) = (1, 1);
        let vals = vec![5, 5];
        let table = Table { bits, vals }.look().unwrap();
        assert!(Reader::new(&[0, 0x20, 0, 0]).symbol(&table).is_err());
    }

    #[test]
    fn others_are_left_to_their_pixels() {
        assert!(look(b"\xFF\xD8\xFF\xD9").is_none());
        assert!(look(b"not a jpeg").is_none());
        let mut file = jpeg(&picture(100), true);
        assert!(look(&file).is_some());
        let frame = file.windows(2).position(|w| w == [0xFF, 0xC0]).unwrap();
        file[frame + 1] = 0xC2; // progressive
        assert!(look(&file).is_none());
    }
}
