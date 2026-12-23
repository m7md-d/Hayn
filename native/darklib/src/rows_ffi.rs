//! The rows of a PNG file for the HEIC tile encoders of Hayn's Swift and
//! Kotlin (IMG-75): HEVC is the platform's to encode, so the pixels go to it,
//! a row of tiles at a time.

use std::ffi::{c_char, CStr};
use std::fs::File;
use std::io::BufReader;
use std::path::Path;

use crate::engine::codec::png_rows::PngRows;

pub struct Rows(PngRows<BufReader<File>>);

impl Rows {
    pub(crate) fn open(path: &str) -> Option<Rows> {
        let file = File::open(Path::new(path)).ok()?;
        let rows = PngRows::open(BufReader::with_capacity(1 << 20, file)).ok()?;
        Some(Rows(rows))
    }

    pub(crate) fn size(&self) -> (u32, u32) {
        (self.0.width, self.0.height)
    }

    /// Fills `rgba` with whole rows, opaque. False at a damaged row.
    pub(crate) fn read(&mut self, rgba: &mut [u8]) -> bool {
        let width = self.0.width as usize;
        let mut row = vec![0; width * 3];
        rgba.chunks_exact_mut(width * 4).all(|line| {
            let read = self.0.read(&mut row).is_ok();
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
    rows.map_or(std::ptr::null_mut(), |rows| {
        (*width, *height) = rows.size();
        Box::into_raw(Box::new(rows))
    })
}

/// Fills `rgba` with the next `length / (4 * width)` rows.
///
/// # Safety
/// `rows` is from [`darklib_png_rows_open`] and not closed; `rgba` holds
/// `length` writable bytes.
#[no_mangle]
pub unsafe extern "C" fn darklib_png_rows_read(
    rows: *mut Rows,
    rgba: *mut u8,
    length: usize,
) -> bool {
    (*rows).read(std::slice::from_raw_parts_mut(rgba, length))
}

/// # Safety
/// `rows` is from [`darklib_png_rows_open`], closed once.
#[no_mangle]
pub unsafe extern "C" fn darklib_png_rows_close(rows: *mut Rows) {
    drop(Box::from_raw(rows));
}
