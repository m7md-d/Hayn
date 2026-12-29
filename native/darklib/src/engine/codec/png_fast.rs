//! The common PNG (8-bit RGB or RGBA, not interlaced) to RGBA on two threads:
//! one inflates, the other undoes the filters. Each is about half the work, so
//! it takes half the time (EXP-013). The app's pictures travel between engines
//! as such PNGs.
//!
//! It judges nothing: whatever is unusual or damaged is `None`, and the
//! caller's ordinary decoder says what that file is.

use std::io::Cursor;
use std::sync::mpsc::{sync_channel, SyncSender};

use fdeflate::Decompressor;
use png::{BitDepth, ColorType};

use super::Decoded;

/// How far back deflate may copy from.
const WINDOW: usize = 32 << 10;
/// About how much is inflated before it is handed over.
const BATCH: usize = 256 << 10;

pub fn decode(bytes: &[u8]) -> Option<Decoded> {
    let reader = png::Decoder::new(Cursor::new(bytes)).read_info().ok()?;
    let info = reader.info();
    let channels = match info.color_type {
        ColorType::Rgb => 3,
        ColorType::Rgba => 4,
        _ => return None,
    };
    if info.bit_depth != BitDepth::Eight
        || info.interlaced
        || info.trns.is_some()
        || info.animation_control.is_some()
    {
        return None;
    }
    let (width, height) = (info.width as usize, info.height as usize);
    // A filter's name, then the row.
    let line = 1 + width * channels;

    let mut rgba = vec![0; width * height * 4];
    let done = std::thread::scope(|scope| {
        let (send, batches) = sync_channel::<Vec<u8>>(4);
        let inflated = scope.spawn(move || inflate(bytes, line, line * height, &send));
        let mut above = &vec![0; width * 4][..];
        let mut rows = rgba.chunks_exact_mut(width * 4);
        for batch in batches {
            for coded in batch.chunks_exact(line) {
                let row = rows.next()?;
                if channels == 3 {
                    unfilter::<3>(coded, above, row)?;
                } else {
                    unfilter::<4>(coded, above, row)?;
                }
                above = row;
            }
        }
        inflated.join().ok().flatten()
    });
    done?;
    Some(Decoded {
        width: width as u32,
        height: height as u32,
        rgba,
    })
}

/// The chunk at `at`: its name and data, which its checksum covers, that
/// checksum, and where the next one starts. One at a time: a file may hold
/// millions of empty ones (IMG-84).
fn chunk(bytes: &[u8], at: usize) -> Option<(&[u8], u32, usize)> {
    let word = |at: usize| {
        let word = bytes.get(at..at + 4)?;
        Some(u32::from_be_bytes(word.try_into().ok()?))
    };
    let end = at.checked_add(8)?.checked_add(word(at)? as usize)?;
    Some((bytes.get(at + 4..end)?, word(end)?, end + 4))
}

/// Inflates the IDAT chunks of `png` into whole lines, `total` bytes of them,
/// or fails.
fn inflate(png: &[u8], line: usize, total: usize, send: &SyncSender<Vec<u8>>) -> Option<()> {
    let mut stream = Decompressor::new();
    // As the `png` crate does: the chunks have checksums of their own.
    stream.ignore_adler32();
    let mut buffer = vec![0; WINDOW + 2 * BATCH.max(line)];
    // Where the next byte goes, and the first not yet handed over.
    let (mut at, mut sent, mut left) = (0, 0, total);
    let is_data = |named: &[u8]| named.starts_with(b"IDAT");
    let mut next = chunk(png, 8)?;
    while !is_data(next.0) {
        next = chunk(png, next.2)?;
    }
    while is_data(next.0) {
        let (named, checksum, after) = next;
        if crc32fast::hash(named) != checksum {
            return None;
        }
        next = chunk(png, after)?;
        let last = !is_data(next.0);
        let mut input = &named[4..];
        while !input.is_empty() || last && !stream.is_done() {
            let (read, written) = stream.read(input, &mut buffer, at, last).ok()?;
            input = &input[read..];
            at += written;
            let whole = (at - sent) / line * line;
            if whole >= BATCH || stream.is_done() {
                left = left.checked_sub(whole)?;
                send.send(buffer[sent..sent + whole].to_vec()).ok()?;
                sent += whole;
            }
            if stream.is_done() {
                break;
            }
            if at == buffer.len() {
                let from = sent.min(at - WINDOW);
                buffer.copy_within(from.., 0);
                (at, sent) = (at - from, sent - from);
            }
        }
    }
    (stream.is_done() && left == 0 && at == sent).then_some(())
}

/// Undoes a line's filter into `row`, RGBA, below the row `above`. All four
/// channels go at once, whatever the file holds: the fourth of an opaque
/// picture is overwritten.
fn unfilter<const CHANNELS: usize>(coded: &[u8], above: &[u8], row: &mut [u8]) -> Option<()> {
    let (&filter, coded) = coded.split_first()?;
    match filter {
        0 => each::<CHANNELS>(coded, above, row, |_, _, _| [0; 4]),
        1 => each::<CHANNELS>(coded, above, row, |left, _, _| left),
        2 => each::<CHANNELS>(coded, above, row, |_, up, _| up),
        3 => each::<CHANNELS>(coded, above, row, |left, up, _| {
            std::array::from_fn(|i| ((u16::from(left[i]) + u16::from(up[i])) / 2) as u8)
        }),
        4 => each::<CHANNELS>(coded, above, row, |left, up, corner| {
            std::array::from_fn(|i| paeth(left[i].into(), up[i].into(), corner[i].into()))
        }),
        _ => return None,
    }
    Some(())
}

#[inline(always)]
fn each<const CHANNELS: usize>(
    coded: &[u8],
    above: &[u8],
    row: &mut [u8],
    predict: impl Fn([u8; 4], [u8; 4], [u8; 4]) -> [u8; 4],
) {
    let (mut left, mut corner) = ([0; 4], [0; 4]);
    let coded = coded.as_chunks::<CHANNELS>().0;
    let rows = row.as_chunks_mut::<4>().0.iter_mut();
    for ((coded, &up), out) in coded.iter().zip(above.as_chunks::<4>().0).zip(rows) {
        let mut pixel = predict(left, up, corner);
        for i in 0..CHANNELS {
            pixel[i] = pixel[i].wrapping_add(coded[i]);
        }
        if CHANNELS == 3 {
            pixel[3] = 255;
        }
        (*out, left, corner) = (pixel, pixel, up);
    }
}

/// Whichever of the three is nearest to `left + up - corner`, without a
/// branch: when the corner lies outside the other two, the far one of them.
#[inline(always)]
fn paeth(left: i16, up: i16, corner: i16) -> u8 {
    let threshold = corner * 3 - (left + up);
    let (low, high) = (left.min(up), left.max(up));
    let near = if high <= threshold { low } else { corner };
    (if threshold <= low { high } else { near }) as u8
}

#[cfg(test)]
mod tests {
    use super::*;
    use png::Filter;

    fn file(width: u32, height: u32, color: ColorType, filter: Filter) -> Vec<u8> {
        let channels = color.samples();
        // Smooth, with noise over part of it, so every filter has work.
        let pixels: Vec<u8> = (0..width as usize * height as usize * channels)
            .map(|i| {
                let (x, y) = (i / channels % width as usize, i / channels / width as usize);
                let noise = if x % 7 < 3 { i * 7919 % 61 } else { 0 };
                (x * 3 + y * 5 + i % channels * 40 + noise) as u8
            })
            .collect();
        let mut out = Vec::new();
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(color);
        encoder.set_filter(filter);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&pixels).unwrap();
        writer.finish().unwrap();
        out
    }

    fn ordinary(png: &[u8]) -> Vec<u8> {
        image::load_from_memory(png)
            .unwrap()
            .into_rgba8()
            .into_raw()
    }

    #[test]
    fn the_pixels_are_the_ordinary_decoders() {
        for color in [ColorType::Rgb, ColorType::Rgba] {
            for filter in [
                Filter::NoFilter,
                Filter::Sub,
                Filter::Up,
                Filter::Avg,
                Filter::Paeth,
                Filter::Adaptive,
            ] {
                // The last is many batches, and lines longer than the window.
                for (width, height) in [(1, 1), (3, 5), (257, 64), (12_000, 90)] {
                    let png = file(width, height, color, filter);
                    let fast = decode(&png).expect("a common PNG");
                    assert_eq!((fast.width, fast.height), (width, height));
                    assert!(
                        fast.rgba == ordinary(&png),
                        "{color:?} {filter:?} {width}x{height}"
                    );
                }
            }
        }
    }

    #[test]
    fn what_is_unusual_or_damaged_is_left_to_the_ordinary_decoder() {
        assert!(decode(&file(9, 9, ColorType::Grayscale, Filter::Sub)).is_none());
        let png = file(300, 200, ColorType::Rgb, Filter::Paeth);
        for cut in [png.len() / 2, png.len() - 20, 40, 8] {
            assert!(decode(&png[..cut]).is_none(), "cut at {cut}");
        }
        for at in (60..png.len() - 16).step_by(97) {
            let mut bad = png.clone();
            bad[at] ^= 0x10;
            assert!(decode(&bad).is_none(), "changed at {at}");
        }
    }

    #[test]
    fn empty_chunks_between_the_data_change_nothing() {
        let png = file(300, 200, ColorType::Rgb, Filter::Paeth);
        let at = png.windows(4).position(|w| w == b"IDAT").unwrap() - 4;
        let mut empty = vec![0, 0, 0, 0];
        empty.extend(b"IDAT");
        empty.extend(crc32fast::hash(b"IDAT").to_be_bytes());
        let after = chunk(&png, at).unwrap().2;
        // Before the first data, and after the last.
        let many = [
            &png[..at],
            &empty.repeat(1000),
            &png[at..after],
            &empty.repeat(1000),
            &png[after..],
        ]
        .concat();
        assert!(decode(&many).unwrap().rgba == decode(&png).unwrap().rgba);
    }
}
