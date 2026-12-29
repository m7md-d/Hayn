//! A PNG's rows as 8-bit RGB, one at a time: a large image never has to be
//! decoded whole (Hayn IMG-75). The app's PNGs between engines are read this
//! way by the JPEG encoder here, and by the HEIC tile encoders on Android and
//! iOS through [`crate::rows_ffi`].

use std::io::{BufRead, Seek};

use png::{ColorType, Decoder, Reader, Transformations};

use crate::engine::error::{DarkError, Result};

pub struct PngRows<R: BufRead + Seek> {
    reader: Reader<R>,
    line: Vec<u8>,
    channels: usize,
    pub width: u32,
    pub height: u32,
    /// False once a row read so far had a pixel that is not opaque.
    pub opaque: bool,
}

const FAILED: DarkError = DarkError::Malformed("png: rows");

impl<R: BufRead + Seek> PngRows<R> {
    /// Refuses an interlaced PNG, whose rows do not come in order, and one of
    /// 16 bits, which would lose half of them here.
    pub fn open(source: R) -> Result<Self> {
        let mut decoder = Decoder::new(source);
        decoder.set_transformations(Transformations::EXPAND);
        let reader = decoder.read_info().map_err(|_| FAILED)?;
        let info = reader.info();
        if info.interlaced || info.bit_depth == png::BitDepth::Sixteen {
            return Err(DarkError::Unsupported("png_rows"));
        }
        let (width, height) = (info.width, info.height);
        let channels = match reader.output_color_type().0 {
            ColorType::Grayscale => 1,
            ColorType::GrayscaleAlpha => 2,
            ColorType::Rgb => 3,
            ColorType::Rgba => 4,
            ColorType::Indexed => return Err(FAILED),
        };
        Ok(PngRows {
            line: vec![0; reader.output_line_size(width).ok_or(FAILED)?],
            reader,
            channels,
            width,
            height,
            opaque: true,
        })
    }

    /// Whether the file has an alpha channel or a transparent colour at all.
    pub fn may_be_transparent(&self) -> bool {
        self.channels.is_multiple_of(2)
    }

    /// Fills `rows` (whole RGB rows) with the next ones; alpha is left out
    /// and noted in `opaque`.
    pub fn read(&mut self, rows: &mut [u8]) -> Result<()> {
        self.fill::<3>(rows)
    }

    /// [`PngRows::read`], as RGBA.
    pub fn read_rgba(&mut self, rows: &mut [u8]) -> Result<()> {
        self.fill::<4>(rows)
    }

    fn fill<const N: usize>(&mut self, rows: &mut [u8]) -> Result<()> {
        for row in rows.chunks_exact_mut(self.width as usize * N) {
            if self.channels == N && N == 3 {
                self.reader.read_row(row).ok().flatten().ok_or(FAILED)?;
                continue;
            }
            let line = &mut self.line[..];
            self.reader.read_row(line).ok().flatten().ok_or(FAILED)?;
            let pixels = line.chunks_exact(self.channels);
            for (out, pixel) in row.as_chunks_mut::<N>().0.iter_mut().zip(pixels) {
                let [r, g, b] = if self.channels < 3 {
                    [pixel[0]; 3]
                } else {
                    [pixel[0], pixel[1], pixel[2]]
                };
                let mut alpha = 255;
                if self.channels.is_multiple_of(2) {
                    alpha = pixel[self.channels - 1];
                    self.opaque &= alpha == 255;
                }
                out.copy_from_slice(&[r, g, b, alpha][..N]);
            }
        }
        Ok(())
    }
}
