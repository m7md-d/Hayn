//! The probabilities of four symbols, the most common count by far, adapted
//! at once (Hayn, EXP-024).

use crate::ec::rust;
use std::arch::aarch64::*;

#[inline(always)]
pub fn update_cdf<const N: usize>(cdf: &mut [u16; N], val: u32) {
  if N != 4 {
    return rust::update_cdf(cdf, val);
  }
  const SYMBOLS: [u16; 4] = [0, 1, 2, 3];
  let count = cdf[3];
  let rate = 5 + (count >> 4) as i16;
  // SAFETY: `cdf` and `SYMBOLS` have the four values loaded and stored.
  unsafe {
    let old = vld1_u16(cdf.as_ptr());
    let below = vclt_u16(vld1_u16(SYMBOLS.as_ptr()), vdup_n_u16(val as u16));
    let shift = vdup_n_s16(-rate);
    // Towards 32768 below the symbol coded, towards 0 from it on
    let up = vsub_u16(vdup_n_u16(32768), old);
    let up = vadd_u16(old, vshl_u16(up, shift));
    let down = vsub_u16(old, vshl_u16(old, shift));
    vst1_u16(cdf.as_mut_ptr(), vbsl_u16(below, up, down));
  }
  // The last value is not a probability but how many were coded, up to 32.
  cdf[3] = count + 1 - (count >> 5);
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn four_symbols_adapt_as_in_the_code() {
    let mut state = 1u32;
    let mut random = || {
      state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
      state >> 16
    };
    for count in 0..=32 {
      for val in 0..4 {
        for _ in 0..500 {
          let mut p = [0; 3].map(|_| (random() % 32769) as u16);
          p.sort_unstable();
          let mut cdf = [p[2], p[1], p[0], count];
          let mut expected = cdf;
          update_cdf(&mut cdf, val);
          rust::update_cdf(&mut expected, val);
          assert_eq!(cdf, expected);
        }
      }
    }
  }
}
