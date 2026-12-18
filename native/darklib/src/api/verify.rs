//! FFI surface for output verification: a conversion's result checked against
//! its source by decoding pixels. Heavy → async, off the Dart isolate.

use crate::engine::codec;
use crate::engine::verify::{self, AlphaKept};

/// Whether `output` keeps the transparency of `source`, from decoded alpha
/// values rather than channel presence (Hayn IMG-15).
pub fn alpha_kept(source: Vec<u8>, output: Vec<u8>) -> AlphaKept {
    verify::alpha_kept(&source, &output)
}

/// Whether the picture data of an AVIF is damaged, from decoding it: ImageIO
/// answers such a file with a black picture and no error (Hayn IMG-55).
/// `false` for other formats and for what cannot be judged.
pub fn avif_damaged(bytes: Vec<u8>) -> bool {
    codec::avif_damaged(&bytes)
}
