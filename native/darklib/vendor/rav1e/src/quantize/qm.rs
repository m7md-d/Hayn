// Hayn's own module, not part of upstream rav1e.

//! Quantization matrices (Hayn, EXP-006): a step of its own for each
//! frequency, wider where the eye sees less.
//!
//! The bitstream names one of 15 standard matrices for luma and one for each
//! chroma plane, and every AV1 decoder has them. A weight is in 32nds of the
//! plane's step.

use super::{ac_q, get_log_tx_scale};
use crate::transform::TxSize;
use crate::util::*;
use std::mem::MaybeUninit;
use std::sync::OnceLock;

/// `qm_y`, `qm_u` and `qm_v` of the frame header, from 0, the steepest, to 14.
/// Stronger ones gain more by SSIMULACRA2 and lose as much by SSIM.
pub const LEVELS: [u8; 3] = [8, 6, 6];

/// The steps of a block's coefficients.
pub struct Steps {
  /// DC's, whose step in the plane is another than theirs.
  dc_weight: u8,
  /// As decoders compute them.
  steps: Vec<i32>,
  /// The plane's step over each.
  scales: Vec<f32>,
}

/// A coefficient's step as decoders compute it.
fn step(quant: i32, weight: u8) -> i32 {
  (quant * i32::from(weight) + 16) >> 5
}

impl Steps {
  /// The steps of plane `p` at `qindex`, worked out the first time they are
  /// asked for: a division for each coefficient of each block took longer
  /// than quantizing it (EXP-019).
  pub fn of(
    p: usize, qindex: u8, ac_delta_q: i8, tx_size: TxSize, bit_depth: usize,
  ) -> &'static Self {
    /// By bit depth, luma or chroma, size and quantizer index.
    static ALL: [[[[OnceLock<Box<Steps>>; 256]; 4]; 2]; 3] = [const {
      [const { [const { [const { OnceLock::new() }; 256] }; 4] }; 2]
    }; 3];
    assert!(tx_size.width() == tx_size.height());
    // Of 64×64 only the 32×32 lowest frequencies are coded.
    let size = (tx_size as usize).min(TxSize::TX_32X32 as usize);
    let index = (i32::from(qindex) + i32::from(ac_delta_q)).clamp(0, 255);
    ALL[(bit_depth - 8) / 2][usize::from(p > 0)][size][index as usize]
      .get_or_init(|| {
        let quant = ac_q(index as u8, 0, bit_depth).get().into();
        let triangle = if p == 0 { &LUMA } else { &CHROMA };
        let weights: Vec<_> = matrix(triangle, 4 << size).collect();
        let steps: Vec<_> =
          weights.iter().map(|&weight| step(quant, weight)).collect();
        let scales =
          steps.iter().map(|&step| quant as f32 / step as f32).collect();
        Box::new(Steps { dc_weight: weights[0], steps, scales })
      })
  }

  /// Scales the coefficients so that the plane's step does for all of them.
  pub fn weigh<T: Coefficient>(&self, coeffs: &mut [T]) {
    for (c, &scale) in coeffs.iter_mut().zip(&self.scales) {
      *c = T::cast_from((i32::cast_from(*c) as f32 * scale).round() as i32);
    }
  }

  /// `dequantize` with a step for each coefficient. `dc_quant` is the plane's
  /// step for DC.
  pub fn dequantize<T: Coefficient>(
    &self, dc_quant: i32, coeffs: &[T], rcoeffs: &mut [MaybeUninit<T>],
    tx_size: TxSize,
  ) {
    let log_tx_scale = get_log_tx_scale(tx_size) as i32;
    let offset = (1 << log_tx_scale) - 1;
    let dequantized = |c: T, step: i32| {
      let c = i32::cast_from(c);
      T::cast_from((c * step + ((c >> 31) & offset)) >> log_tx_scale)
    };
    for ((r, &c), &step) in rcoeffs.iter_mut().zip(coeffs).zip(&self.steps) {
      r.write(dequantized(c, step));
    }
    rcoeffs[0].write(dequantized(coeffs[0], step(dc_quant, self.dc_weight)));
  }
}

/// The `side`×`side` matrix out of the 32×32 one, which is symmetric.
fn matrix(triangle: &[u8; 528], side: usize) -> impl Iterator<Item = u8> + '_ {
  let every = 32 / side;
  let place = move |i: usize| (every - 1) / 2 + i * every;
  (0..side * side).map(move |i| {
    let (row, column) = (place(i / side), place(i % side));
    let (low, high) = (row.min(column), row.max(column));
    triangle[high * (high + 1) / 2 + low]
  })
}

/// The lower triangles of two of the specification's 32×32 matrices
/// (`Quantizer_Matrix`), row by row: luma's at level 8, chroma's at level 6.
#[rustfmt::skip]
static LUMA: [u8; 528] = [
  32, 31, 31, 31, 31, 32, 31, 31, 32, 32, 31, 32, 32, 32, 32, 31, 32, 32,
  32, 32, 32, 31, 32, 32, 32, 32, 32, 32, 31, 32, 32, 32, 32, 32, 32, 33,
  31, 32, 32, 32, 32, 32, 32, 33, 33, 32, 32, 32, 32, 32, 32, 33, 33, 33,
  34, 32, 32, 32, 32, 32, 32, 33, 34, 34, 34, 35, 32, 32, 32, 32, 32, 32,
  33, 34, 34, 34, 35, 35, 32, 33, 33, 33, 33, 33, 33, 34, 34, 35, 36, 36,
  36, 34, 34, 34, 34, 33, 33, 34, 35, 35, 35, 37, 37, 38, 39, 34, 34, 34,
  34, 33, 33, 34, 35, 35, 35, 37, 37, 38, 39, 39, 35, 34, 34, 34, 34, 34,
  34, 35, 36, 36, 37, 37, 39, 41, 41, 43, 36, 35, 35, 35, 34, 34, 35, 36,
  36, 37, 38, 38, 40, 42, 42, 45, 48, 36, 35, 35, 35, 34, 34, 35, 36, 36,
  37, 38, 38, 40, 42, 42, 45, 48, 48, 38, 37, 37, 37, 36, 36, 36, 38, 38,
  38, 39, 39, 41, 44, 44, 47, 50, 50, 51, 39, 39, 38, 38, 37, 37, 38, 39,
  39, 39, 40, 40, 42, 45, 45, 47, 50, 50, 52, 54, 39, 39, 38, 38, 37, 37,
  38, 39, 39, 39, 40, 40, 42, 45, 45, 47, 50, 50, 52, 54, 54, 42, 41, 41,
  41, 40, 40, 40, 41, 41, 41, 42, 42, 44, 47, 47, 49, 53, 53, 55, 56, 56,
  60, 44, 43, 42, 42, 41, 41, 41, 42, 42, 42, 42, 42, 44, 47, 47, 50, 54,
  54, 56, 58, 58, 61, 63, 44, 43, 43, 42, 41, 41, 41, 42, 42, 42, 43, 43,
  45, 48, 48, 51, 54, 54, 56, 58, 58, 62, 64, 64, 47, 46, 45, 45, 44, 44,
  44, 44, 45, 45, 45, 45, 47, 50, 50, 53, 56, 56, 58, 60, 60, 64, 66, 66,
  69, 48, 47, 46, 46, 45, 44, 45, 45, 45, 45, 46, 46, 47, 51, 51, 53, 57,
  57, 59, 61, 61, 65, 67, 67, 70, 71, 49, 48, 47, 47, 46, 45, 45, 46, 46,
  46, 46, 46, 48, 51, 51, 54, 57, 57, 60, 62, 62, 66, 68, 68, 71, 72, 73,
  53, 51, 51, 51, 49, 49, 49, 49, 49, 49, 49, 49, 51, 54, 54, 57, 59, 59,
  62, 64, 64, 69, 71, 71, 74, 75, 77, 81, 54, 52, 51, 51, 50, 49, 49, 50,
  50, 49, 49, 49, 51, 54, 54, 57, 60, 60, 63, 65, 65, 69, 71, 72, 75, 76,
  77, 81, 82, 55, 53, 53, 52, 51, 50, 50, 51, 51, 51, 50, 50, 52, 55, 55,
  58, 61, 61, 64, 66, 66, 70, 72, 73, 76, 77, 78, 83, 83, 85, 59, 57, 56,
  56, 54, 54, 54, 54, 54, 54, 53, 53, 55, 58, 58, 61, 64, 64, 67, 69, 69,
  73, 75, 76, 79, 80, 81, 86, 87, 88, 92, 59, 57, 56, 56, 54, 54, 54, 54,
  54, 54, 53, 53, 55, 58, 58, 61, 64, 64, 67, 69, 69, 73, 75, 76, 79, 80,
  81, 86, 87, 88, 92, 92,
];

#[rustfmt::skip]
static CHROMA: [u8; 528] = [
  32, 31, 31, 31, 31, 31, 30, 31, 31, 31, 30, 31, 31, 31, 32, 32, 32, 33,
  33, 33, 35, 33, 34, 34, 35, 35, 37, 39, 34, 35, 35, 36, 36, 38, 40, 41,
  36, 38, 38, 39, 40, 41, 43, 44, 47, 37, 38, 39, 40, 40, 42, 43, 44, 47,
  47, 41, 42, 42, 42, 42, 43, 45, 45, 47, 47, 48, 41, 42, 42, 42, 42, 43,
  45, 45, 47, 47, 48, 48, 47, 46, 46, 46, 45, 46, 47, 47, 47, 48, 50, 50,
  52, 49, 48, 47, 47, 46, 47, 47, 47, 48, 48, 50, 50, 52, 53, 49, 47, 47,
  46, 46, 46, 46, 47, 47, 47, 50, 50, 52, 53, 53, 48, 47, 47, 46, 45, 46,
  46, 46, 46, 47, 49, 49, 52, 53, 54, 54, 49, 47, 47, 46, 45, 45, 46, 46,
  46, 46, 49, 49, 52, 53, 54, 55, 55, 49, 47, 47, 45, 45, 45, 45, 45, 45,
  45, 49, 49, 52, 53, 55, 55, 57, 58, 49, 47, 47, 46, 45, 45, 45, 45, 45,
  46, 49, 49, 52, 53, 55, 56, 57, 59, 59, 50, 48, 48, 47, 46, 46, 46, 46,
  46, 46, 50, 50, 53, 54, 55, 56, 58, 60, 60, 61, 50, 48, 48, 47, 46, 46,
  46, 46, 46, 46, 50, 50, 53, 54, 55, 56, 58, 60, 60, 61, 61, 52, 50, 49,
  48, 47, 47, 47, 47, 46, 47, 50, 50, 53, 54, 56, 57, 59, 61, 61, 63, 63,
  66, 52, 50, 50, 48, 47, 47, 47, 47, 47, 47, 50, 50, 53, 54, 56, 57, 59,
  61, 61, 63, 63, 66, 66, 54, 51, 51, 50, 49, 49, 49, 48, 48, 48, 51, 51,
  54, 55, 57, 58, 60, 62, 62, 65, 65, 67, 68, 69, 54, 52, 52, 50, 49, 49,
  49, 49, 48, 48, 52, 52, 55, 55, 57, 58, 60, 62, 63, 65, 65, 68, 68, 70,
  71, 56, 53, 53, 51, 51, 50, 50, 50, 49, 49, 52, 52, 55, 56, 58, 59, 61,
  63, 63, 66, 66, 69, 69, 71, 72, 73, 57, 54, 54, 52, 52, 51, 51, 51, 50,
  50, 53, 53, 56, 56, 58, 60, 61, 63, 64, 67, 67, 70, 70, 72, 73, 75, 76,
  58, 55, 55, 53, 52, 52, 52, 51, 50, 51, 54, 54, 56, 57, 59, 60, 62, 64,
  65, 67, 67, 71, 71, 73, 74, 75, 77, 78, 60, 57, 57, 55, 54, 54, 53, 53,
  52, 52, 55, 55, 58, 58, 60, 61, 63, 65, 66, 68, 68, 72, 72, 74, 75, 77,
  79, 80, 82, 60, 57, 57, 55, 54, 54, 54, 53, 52, 52, 55, 55, 58, 58, 60,
  62, 63, 65, 66, 69, 69, 72, 73, 75, 76, 77, 79, 80, 82, 82, 63, 60, 60,
  58, 57, 57, 56, 55, 54, 55, 57, 57, 60, 60, 62, 63, 65, 67, 68, 71, 71,
  74, 75, 77, 78, 80, 82, 83, 85, 85, 89, 63, 60, 60, 58, 57, 57, 56, 55,
  54, 55, 57, 57, 60, 60, 62, 63, 65, 67, 68, 71, 71, 74, 75, 77, 78, 80,
  82, 83, 85, 85, 89, 89,
];

#[cfg(test)]
mod test {
  use super::*;
  use crate::quantize::dc_q;

  /// Coefficients come back within half of their own steps, however large
  /// they are.
  #[test]
  fn weighing_is_undone_by_dequantizing() {
    for (plane, tx_size) in [
      (0, TxSize::TX_8X8),
      (1, TxSize::TX_4X4),
      (1, TxSize::TX_16X16),
      (0, TxSize::TX_32X32),
    ] {
      let (qindex, scale) = (30, get_log_tx_scale(tx_size));
      let quant = i32::from(ac_q(qindex, 0, 8).get());
      let count = tx_size.area();
      let coeffs: Vec<i16> =
        (0..count).map(|i| (i as i32 * 37 % 4001 - 2000) as i16).collect();
      let mut levels = coeffs.clone();
      let steps = Steps::of(plane, qindex, 0, tx_size, 8);
      steps.weigh(&mut levels);
      for c in &mut levels {
        let level = f64::from(i32::from(*c) << scale) / f64::from(quant);
        *c = level.round() as i16;
      }
      let mut back = vec![MaybeUninit::uninit(); count];
      let dc_quant = dc_q(qindex, 0, 8).get().into();
      steps.dequantize(dc_quant, &levels, &mut back, tx_size);
      // DC has a step of its own.
      for i in 1..count {
        // SAFETY: `dequantize` wrote every one.
        let back = i32::from(unsafe { back[i].assume_init() });
        let off = (back - i32::from(coeffs[i])).abs();
        let half = steps.steps[i] >> scale >> 1;
        // `weigh` rounds too, by as much as the weight stretches it.
        assert!(off <= half + 3, "{tx_size:?} {i}: {off}, not {half}");
      }
    }
  }
}
