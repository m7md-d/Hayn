//! The rows of an image for the HEIC tile encoders of Hayn's Swift and Kotlin:
//! HEVC is the platform's to encode, so the pixels go to it, a row of tiles at
//! a time. A PNG file (IMG-75), or a JPEG that ImageIO would decode from its
//! start for every tile (IMG-77).

use std::ffi::{c_char, CStr};
use std::fs::File;
use std::io::BufReader;
use std::path::Path;

use crate::engine::codec::{jpeg_stream::JpegRows, png_rows::PngRows};

pub enum Rows {
    Png(Box<PngRows<BufReader<File>>>),
    Jpeg(Box<JpegRows>),
}

impl Rows {
    pub(crate) fn open(path: &str) -> Option<Rows> {
        let file = File::open(Path::new(path)).ok()?;
        let rows = PngRows::open(BufReader::with_capacity(1 << 20, file)).ok()?;
        Some(Rows::Png(Box::new(rows)))
    }

    /// As stored, not turned upright. None for a JPEG with restart markers
    /// too: ImageIO reads any part of that one quickly.
    fn jpeg(bytes: &[u8]) -> Option<Rows> {
        if !JpegRows::only_in_order(bytes) {
            return None;
        }
        let rows = JpegRows::open(bytes.to_vec()).ok()?;
        Some(Rows::Jpeg(Box::new(rows)))
    }

    pub(crate) fn size(&self) -> (u32, u32) {
        match self {
            Rows::Png(rows) => (rows.width, rows.height),
            Rows::Jpeg(rows) => (rows.width, rows.height),
        }
    }

    /// Fills `rgba` with whole rows, opaque. False at a damaged row.
    pub(crate) fn read(&mut self, rgba: &mut [u8]) -> bool {
        let width = self.size().0 as usize;
        let mut row = vec![0; width * 3];
        rgba.chunks_exact_mut(width * 4).all(|line| {
            let read = match self {
                Rows::Png(rows) => rows.read(&mut row),
                Rows::Jpeg(rows) => rows.read(&mut row),
            }
            .is_ok();
            for (to, from) in line
                .as_chunks_mut::<4>()
                .0
                .iter_mut()
                .zip(row.as_chunks::<3>().0)
            {
                *to = [from[0], from[1], from[2], 255];
            }
            read
        })
    }
}

/// Null when the file does not open as a PNG read row by row.
///
/// # Safety
/// `path` is a C string; `width` and `height` point to writable numbers.
#[no_mangle]
pub unsafe extern "C" fn darklib_png_rows_open(
    path: *const c_char,
    width: *mut u32,
    height: *mut u32,
) -> *mut Rows {
    let rows = CStr::from_ptr(path).to_str().ok().and_then(Rows::open);
    handle(rows, width, height)
}

/// Null for a JPEG that is not read this way; `bytes` are copied.
///
/// # Safety
/// `bytes` holds `length` bytes; `width` and `height` point to writable
/// numbers.
#[no_mangle]
pub unsafe extern "C" fn darklib_jpeg_rows_open(
    bytes: *const u8,
    length: usize,
    width: *mut u32,
    height: *mut u32,
) -> *mut Rows {
    handle(
        Rows::jpeg(std::slice::from_raw_parts(bytes, length)),
        width,
        height,
    )
}

unsafe fn handle(rows: Option<Rows>, width: *mut u32, height: *mut u32) -> *mut Rows {
    rows.map_or(std::ptr::null_mut(), |rows| {
        (*width, *height) = rows.size();
        Box::into_raw(Box::new(rows))
    })
}

/// Fills `rgba` with the next `length / (4 * width)` rows.
///
/// # Safety
/// `rows` is from an `open` above and not closed; `rgba` holds
/// `length` writable bytes.
#[no_mangle]
pub unsafe extern "C" fn darklib_rows_read(rows: *mut Rows, rgba: *mut u8, length: usize) -> bool {
    (*rows).read(std::slice::from_raw_parts_mut(rgba, length))
}

/// # Safety
/// `rows` is from an `open` above, closed once.
#[no_mangle]
pub unsafe extern "C" fn darklib_rows_close(rows: *mut Rows) {
    drop(Box::from_raw(rows));
}
