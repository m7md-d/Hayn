//! Pixels in and out of the video upscale models (Hayn VID-54): one tile at a
//! time between an RGBA frame and the model's floats. QuickSRNet-Small ×2 takes
//! interleaved values (`read_tile`, `write_tile`), and the photos' Fallin Soft
//! ×2 takes planes (`read_planes`, `write_planes`, VID-59).
//! Frames are OpenGL's, the bottom row first; tiles start at the top.

/// Output values per input pixel: 2 × 2 pixels of three channels.
const CELL: usize = 12;

/// An RGBA frame, bottom row first.
#[derive(Clone, Copy)]
pub struct Frame {
    pub width: usize,
    pub height: usize,
}

/// The part of a frame a tile covers. The model reads `side` pixels a side
/// from (`tile_x`, `tile_y`); the tile owns `columns` × `rows` from (`x`, `y`).
#[derive(Clone, Copy)]
pub struct Tile {
    pub side: usize,
    pub tile_x: usize,
    pub tile_y: usize,
    pub x: usize,
    pub y: usize,
    pub columns: usize,
    pub rows: usize,
}

impl Tile {
    /// What the tile owns lies inside both its window and `frame`.
    fn owns_within(&self, frame: Frame) -> bool {
        self.x >= self.tile_x
            && self.y >= self.tile_y
            && self.x - self.tile_x + self.columns <= self.side
            && self.y - self.tile_y + self.rows <= self.side
            && self.x + self.columns <= frame.width
            && self.y + self.rows <= frame.height
    }
}

/// Fills `values` (side × side × RGB, 0..=1) from `frame`; what lies past the
/// frame is 0. False when a size does not fit.
pub fn read_tile(rgba: &[u8], frame: Frame, tile: Tile, values: &mut [f32]) -> bool {
    let Tile {
        side,
        tile_x,
        tile_y,
        ..
    } = tile;
    if rgba.len() != frame.width * frame.height * 4
        || side == 0
        || values.len() != side * side * 3
        || tile_x >= frame.width
        || tile_y >= frame.height
    {
        return false;
    }
    let columns = side.min(frame.width - tile_x);
    let rows = side.min(frame.height - tile_y);
    for (row, line) in values.chunks_exact_mut(side * 3).enumerate() {
        if row >= rows {
            line.fill(0.0);
            continue;
        }
        let from = ((frame.height - 1 - tile_y - row) * frame.width + tile_x) * 4;
        let (used, past) = line.split_at_mut(columns * 3);
        for (value, pixel) in used
            .as_chunks_mut::<3>()
            .0
            .iter_mut()
            .zip(rgba[from..from + columns * 4].as_chunks::<4>().0)
        {
            for channel in 0..3 {
                value[channel] = f32::from(pixel[channel]) / 255.0;
            }
        }
        past.fill(0.0);
    }
    true
}

/// Writes what the tile owns, twice as large and opaque, into `rgba`, a frame
/// twice the size of `frame`. `values` hold 12 a pixel: R, G and B, each its
/// top left, top right, bottom left and bottom right. False when a size does
/// not fit.
pub fn write_tile(values: &[f32], frame: Frame, tile: Tile, rgba: &mut [u8]) -> bool {
    let Tile {
        side,
        tile_x,
        tile_y,
        x,
        y,
        columns,
        rows,
    } = tile;
    if rgba.len() != frame.width * frame.height * 16
        || values.len() != side * side * CELL
        || !tile.owns_within(frame)
    {
        return false;
    }
    let (width, height) = (frame.width * 2, frame.height * 2);
    for row in 0..rows * 2 {
        let from = ((y - tile_y + row / 2) * side + x - tile_x) * CELL;
        let cells = values[from..from + columns * CELL].as_chunks::<CELL>().0;
        let to = ((height - 1 - 2 * y - row) * width + 2 * x) * 4;
        let pixels = rgba[to..to + columns * 8].as_chunks_mut::<8>().0;
        let phase = row % 2 * 2;
        for (cell, pair) in cells.iter().zip(pixels) {
            *pair = [
                byte(cell[phase]),
                byte(cell[4 + phase]),
                byte(cell[8 + phase]),
                255,
                byte(cell[1 + phase]),
                byte(cell[5 + phase]),
                byte(cell[9 + phase]),
                255,
            ];
        }
    }
    true
}

/// `at` within `size`, mirrored at both edges as often as needed.
fn mirrored(at: usize, size: usize) -> usize {
    if size == 1 {
        return 0;
    }
    let period = 2 * (size - 1);
    let at = at % period;
    at.min(period - at)
}

/// Fills `planes` (RGB × side × side, 0..=1) from `frame`; past the frame it
/// is mirrored, since this model sees far. False when a size does not fit.
pub fn read_planes(rgba: &[u8], frame: Frame, tile: Tile, planes: &mut [f32]) -> bool {
    let Tile {
        side,
        tile_x,
        tile_y,
        ..
    } = tile;
    if rgba.len() != frame.width * frame.height * 4
        || side == 0
        || planes.len() != side * side * 3
        || tile_x >= frame.width
        || tile_y >= frame.height
    {
        return false;
    }
    let columns = side.min(frame.width - tile_x);
    let (red, rest) = planes.split_at_mut(side * side);
    let (green, blue) = rest.split_at_mut(side * side);
    for row in 0..side {
        let y = mirrored(tile_y + row, frame.height);
        let line = &rgba[(frame.height - 1 - y) * frame.width * 4..][..frame.width * 4];
        let pixels = line.as_chunks::<4>().0;
        let at = row * side;
        let targets = red[at..at + side]
            .iter_mut()
            .zip(&mut green[at..at + side])
            .zip(&mut blue[at..at + side]);
        for (column, ((r, g), b)) in targets.enumerate() {
            let x = if column < columns {
                tile_x + column
            } else {
                mirrored(tile_x + column, frame.width)
            };
            let pixel = pixels[x];
            *r = f32::from(pixel[0]) / 255.0;
            *g = f32::from(pixel[1]) / 255.0;
            *b = f32::from(pixel[2]) / 255.0;
        }
    }
    true
}

/// Writes what the tile owns, twice as large and opaque, into `rgba`, a frame
/// twice the size of `frame`. `planes` are RGB × 2 side × 2 side. False when a
/// size does not fit.
pub fn write_planes(planes: &[f32], frame: Frame, tile: Tile, rgba: &mut [u8]) -> bool {
    let wide = tile.side * 2;
    if rgba.len() != frame.width * frame.height * 16
        || planes.len() != wide * wide * 3
        || !tile.owns_within(frame)
    {
        return false;
    }
    let (width, height) = (frame.width * 2, frame.height * 2);
    let (red, rest) = planes.split_at(wide * wide);
    let (green, blue) = rest.split_at(wide * wide);
    let columns = tile.columns * 2;
    for row in 0..tile.rows * 2 {
        let from = (2 * (tile.y - tile.tile_y) + row) * wide + 2 * (tile.x - tile.tile_x);
        let to = ((height - 1 - 2 * tile.y - row) * width + 2 * tile.x) * 4;
        let sources = red[from..from + columns]
            .iter()
            .zip(&green[from..from + columns])
            .zip(&blue[from..from + columns]);
        let pixels = rgba[to..to + columns * 4].as_chunks_mut::<4>().0;
        for (((r, g), b), pixel) in sources.zip(pixels) {
            *pixel = [byte(*r), byte(*g), byte(*b), 255];
        }
    }
    true
}

#[inline(always)]
fn byte(value: f32) -> u8 {
    (value.clamp(0.0, 1.0) * 255.0 + 0.5) as i32 as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The Kotlin this replaced, pixel by pixel.
    fn reference(values: &[f32], frame: Frame, tile: Tile, rgba: &mut [u8]) {
        let (width, height) = (frame.width * 2, frame.height * 2);
        for row in 0..2 * tile.rows {
            for column in 0..2 * tile.columns {
                let cell = (tile.y - tile.tile_y + row / 2) * tile.side + tile.x - tile.tile_x;
                let at = (cell + column / 2) * CELL + row % 2 * 2 + column % 2;
                let to = ((height - 1 - 2 * tile.y - row) * width + 2 * tile.x + column) * 4;
                for channel in 0..3 {
                    let value = values[at + 4 * channel].clamp(0.0, 1.0) * 255.0;
                    rgba[to + channel] = value.round() as u8;
                }
                rgba[to + 3] = 255;
            }
        }
    }

    fn tile(frame: Frame, side: usize, halo: usize, x: usize, y: usize) -> Tile {
        let step = side - 2 * halo;
        let window =
            |at: usize, size: usize| at.saturating_sub(halo).min(size.saturating_sub(side));
        Tile {
            side,
            tile_x: window(x, frame.width),
            tile_y: window(y, frame.height),
            x,
            y,
            columns: step.min(frame.width - x),
            rows: step.min(frame.height - y),
        }
    }

    #[test]
    fn tiles_match_the_pixel_by_pixel_conversion() {
        let (side, halo) = (16, 2);
        // Smaller than a tile, an exact fit, and one with leftovers.
        for (width, height) in [(5, 7), (16, 16), (37, 29)] {
            let frame = Frame { width, height };
            let rgba: Vec<u8> = (0..width * height * 4)
                .map(|i| (i * 31 % 256) as u8)
                .collect();
            let mut out = vec![7; width * height * 16];
            let mut expected = out.clone();
            for y in (0..height).step_by(side - 2 * halo) {
                for x in (0..width).step_by(side - 2 * halo) {
                    let tile = tile(frame, side, halo, x, y);
                    let mut values = vec![9.0; side * side * 3];
                    assert!(read_tile(&rgba, frame, tile, &mut values));
                    for row in 0..side {
                        for column in 0..side {
                            let (px, py) = (tile.tile_x + column, tile.tile_y + row);
                            for channel in 0..3 {
                                let want = if px < width && py < height {
                                    let at = ((height - 1 - py) * width + px) * 4 + channel;
                                    f32::from(rgba[at]) / 255.0
                                } else {
                                    0.0
                                };
                                assert_eq!(values[(row * side + column) * 3 + channel], want);
                            }
                        }
                    }
                    // Past both ends, and on the halves where rounding decides.
                    let model: Vec<f32> = (0..side * side * CELL)
                        .map(|i| ((i * 7919 + x + y) % 2600) as f32 / 2550.0 - 0.01)
                        .collect();
                    assert!(write_tile(&model, frame, tile, &mut out));
                    reference(&model, frame, tile, &mut expected);
                }
            }
            assert!(out == expected, "{width}x{height}");
            assert!(out.iter().skip(3).step_by(4).all(|&alpha| alpha == 255));
        }
    }

    #[test]
    fn planes_match_the_pixel_by_pixel_conversion() {
        let (side, halo) = (16, 2);
        let mirror = |at: usize, size: usize| {
            let mut at = at as isize;
            let last = size as isize - 1;
            while at < 0 || at > last {
                at = if at < 0 { -at } else { 2 * last - at };
            }
            at as usize
        };
        for (width, height) in [(5, 7), (16, 16), (37, 29)] {
            let frame = Frame { width, height };
            let rgba: Vec<u8> = (0..width * height * 4)
                .map(|i| (i * 31 % 256) as u8)
                .collect();
            let mut out = vec![7; width * height * 16];
            let mut expected = out.clone();
            for y in (0..height).step_by(side - 2 * halo) {
                for x in (0..width).step_by(side - 2 * halo) {
                    let tile = tile(frame, side, halo, x, y);
                    let mut planes = vec![9.0; side * side * 3];
                    assert!(read_planes(&rgba, frame, tile, &mut planes));
                    for (at, value) in planes.iter().enumerate() {
                        let (channel, row, column) =
                            (at / (side * side), at / side % side, at % side);
                        let px = mirror(tile.tile_x + column, width);
                        let py = mirror(tile.tile_y + row, height);
                        let from = ((height - 1 - py) * width + px) * 4 + channel;
                        assert_eq!(*value, f32::from(rgba[from]) / 255.0);
                    }
                    let wide = side * 2;
                    let model: Vec<f32> = (0..wide * wide * 3)
                        .map(|i| ((i * 7919 + x + y) % 2600) as f32 / 2550.0 - 0.01)
                        .collect();
                    assert!(write_planes(&model, frame, tile, &mut out));
                    for row in 0..2 * tile.rows {
                        for column in 0..2 * tile.columns {
                            let from = (2 * (y - tile.tile_y) + row) * wide
                                + 2 * (x - tile.tile_x)
                                + column;
                            let to =
                                ((2 * height - 1 - 2 * y - row) * 2 * width + 2 * x + column) * 4;
                            for channel in 0..3 {
                                let value = model[channel * wide * wide + from];
                                expected[to + channel] =
                                    (value.clamp(0.0, 1.0) * 255.0).round() as u8;
                            }
                            expected[to + 3] = 255;
                        }
                    }
                }
            }
            assert!(out == expected, "{width}x{height}");
        }
        assert_eq!((mirrored(9, 1), mirrored(3, 2)), (0, 1));
    }

    #[test]
    fn sizes_that_do_not_fit_are_refused() {
        let frame = Frame {
            width: 8,
            height: 8,
        };
        let good = tile(frame, 8, 1, 0, 0);
        let rgba = [0; 8 * 8 * 4];
        assert!(!read_tile(&rgba[1..], frame, good, &mut [0.0; 8 * 8 * 3]));
        assert!(!read_tile(&rgba, frame, good, &mut [0.0; 8 * 8 * 3 - 1]));
        let values = [0.0; 8 * 8 * CELL];
        let mut out = [0; 8 * 8 * 16];
        assert!(!write_tile(&values[1..], frame, good, &mut out));
        assert!(!write_tile(&values, frame, Tile { x: 4, ..good }, &mut out));
        assert!(!write_tile(&values, frame, good, &mut out[1..]));
        assert!(!read_planes(&rgba, frame, good, &mut [0.0; 8 * 8 * 3 - 1]));
        assert!(!write_planes(&values[1..], frame, good, &mut out));
        assert!(!write_planes(
            &values,
            frame,
            Tile { x: 4, ..good },
            &mut out
        ));
    }
}
