// Hayn's own module, not part of upstream rav1e.

//! The forward transform of 8-bit pictures in 16-bit lanes (Hayn, EXP-017):
//! eight values to a register where `forward.rs`, which any bit depth needs,
//! holds four. The steps are the same, from `forward_shared.rs`, and so is
//! every result.

use crate::transform::forward_shared::*;
use crate::transform::{TxSize, TxType};
use crate::util::slice_assume_init_mut;
use core::arch::aarch64::*;
use std::mem::MaybeUninit;

/// The largest difference from the prediction that no step of a transform up
/// to 32×32 can bring past 16 bits, less some room for rounding. The most any
/// step makes of the pixels' differences is 164 times the largest one
/// (`no_step_overflows`), and 32767 / 164 is 199.
const LARGEST: i16 = 192;

/// Whether `forward_transform` can take the block.
pub fn fits(input: &[i16], stride: usize, tx_size: TxSize, bd: usize) -> bool {
  let (width, height) = (tx_size.width(), tx_size.height());
  let sizes = 8..=32;
  if bd != 8 || !sizes.contains(&width) || !sizes.contains(&height) {
    return false;
  }
  // One run is quicker than rows, and what lies between them can only refuse.
  let input = &input[..stride * (height - 1) + width];
  let largest = input.iter().fold(0, |most, d| d.unsigned_abs().max(most));
  largest <= LARGEST.unsigned_abs()
}

#[derive(Clone, Copy)]
#[repr(transparent)]
struct I16X8(int16x8_t);

type TxfmFunc = unsafe fn(&mut [I16X8]);

impl_1d_tx!(allow(unused_attributes), unsafe);

impl TxOperations for I16X8 {
  #[inline]
  unsafe fn zero() -> Self {
    I16X8(vdupq_n_s16(0))
  }

  /// `sqrdmulh` multiplies by a fraction of 2^15 and rounds as the wide form
  /// does. The whole part of a multiplier over 1 is added apart.
  #[inline]
  unsafe fn tx_mul<const SHIFT: i32>(self, mul: i32) -> Self {
    let whole = mul >> SHIFT;
    let fraction = (mul - (whole << SHIFT)) << (15 - SHIFT);
    let product = vqrdmulhq_n_s16(self.0, fraction as i16);
    I16X8(if whole == 0 {
      product
    } else {
      vmlaq_n_s16(product, self.0, whole as i16)
    })
  }

  #[inline]
  unsafe fn rshift1(self) -> Self {
    I16X8(vhsubq_s16(self.0, vreinterpretq_s16_u16(vcltzq_s16(self.0))))
  }

  #[inline]
  unsafe fn add(self, b: Self) -> Self {
    I16X8(vaddq_s16(self.0, b.0))
  }

  #[inline]
  unsafe fn sub(self, b: Self) -> Self {
    I16X8(vsubq_s16(self.0, b.0))
  }

  #[inline]
  unsafe fn add_avg(self, b: Self) -> Self {
    I16X8(vhaddq_s16(self.0, b.0))
  }

  #[inline]
  unsafe fn sub_avg(self, b: Self) -> Self {
    I16X8(vhsubq_s16(self.0, b.0))
  }
}

/// Shifts left by `shift`, or right with rounding when it is negative.
#[inline]
unsafe fn shift(values: &mut [I16X8], shift: i8) {
  let shift = vdupq_n_s16(shift.into());
  for v in values {
    v.0 = vrshlq_s16(v.0, shift);
  }
}

#[inline]
unsafe fn transpose(rows: &[I16X8], into: &mut [MaybeUninit<I16X8>]) {
  let pairs = |a: int16x8_t, b: int16x8_t| {
    (
      vreinterpretq_s32_s16(vtrn1q_s16(a, b)),
      vreinterpretq_s32_s16(vtrn2q_s16(a, b)),
    )
  };
  let fours = |a: int32x4_t, b: int32x4_t| {
    (
      vreinterpretq_s64_s32(vtrn1q_s32(a, b)),
      vreinterpretq_s64_s32(vtrn2q_s32(a, b)),
    )
  };
  let half = |r: &[I16X8]| {
    let (a0, a1) = pairs(r[0].0, r[1].0);
    let (b0, b1) = pairs(r[2].0, r[3].0);
    let ((c0, c2), (c1, c3)) = (fours(a0, b0), fours(a1, b1));
    [c0, c1, c2, c3]
  };
  let (top, bottom) = (half(&rows[..4]), half(&rows[4..8]));
  for i in 0..4 {
    let (a, b) = (top[i], bottom[i]);
    into[i].write(I16X8(vreinterpretq_s16_s64(vtrn1q_s64(a, b))));
    into[i + 4].write(I16X8(vreinterpretq_s16_s64(vtrn2q_s64(a, b))));
  }
}

/// # Safety
///
/// Needs NEON, and a block that `fits`.
pub unsafe fn forward_transform(
  input: &[i16], output: &mut [MaybeUninit<i16>], stride: usize,
  tx_size: TxSize, tx_type: TxType,
) {
  let (width, height) = (tx_size.width(), tx_size.height());
  let output = &mut output[..width * height];
  let cfg = Txfm2DFlipCfg::fwd(tx_type, tx_size, 8);
  let columns = get_func(cfg.txfm_type_col);
  let rows = get_func(cfg.txfm_type_row);

  // Eight rows to a vector, one vector for each column of theirs.
  let mut buf = [MaybeUninit::<I16X8>::uninit(); 32 * 32 / 8];
  let buf = &mut buf[..width * height / 8];
  for x in (0..width).step_by(8) {
    let mut block = [I16X8::zero(); 32];
    let block = &mut block[..height];
    for (row, v) in input.chunks(stride).zip(block.iter_mut()) {
      v.0 = vld1q_s16(row[x..x + 8].as_ptr());
    }
    if cfg.ud_flip {
      block.reverse();
    }
    shift(block, cfg.shift[0]);
    columns(block);
    shift(block, cfg.shift[1]);
    for (block, into) in block.chunks(8).zip(buf.chunks_mut(width)) {
      transpose(block, &mut into[x..x + 8]);
    }
  }
  let buf = slice_assume_init_mut(buf);

  for (y, block) in buf.chunks_mut(width).enumerate() {
    if cfg.lr_flip {
      block.reverse();
    }
    rows(block);
    shift(block, cfg.shift[2]);
    // Coefficients are kept column by column.
    for (column, v) in output.chunks_mut(height).zip(block) {
      let column = &mut column[y * 8..y * 8 + 8];
      vst1q_s16(column.as_mut_ptr().cast(), v.0);
    }
  }
}

#[cfg(test)]
mod test {
  use super::LARGEST;
  use crate::cpu_features::CpuFeatureLevel;
  use crate::transform::forward_shared::*;
  use crate::transform::{get_valid_txfm_types, TxSize, TxType};
  use std::cell::Cell;
  use std::mem::MaybeUninit;

  /// A value as what each of the transform's inputs adds to it. It is largest
  /// when every input is, each with the sign of its share.
  #[derive(Clone, Copy)]
  struct Shares([f64; 32]);

  type TxfmFunc = fn(&mut [Shares]);

  impl_1d_tx!();

  thread_local!(static LARGEST_SHARE: Cell<f64> = const { Cell::new(1.0) });

  impl Shares {
    fn sum(&self) -> f64 {
      self.0.iter().map(|share| share.abs()).sum()
    }

    fn each(self, b: Self, f: impl Fn(f64, f64) -> f64) -> Self {
      let out = Shares(std::array::from_fn(|i| f(self.0[i], b.0[i])));
      LARGEST_SHARE.with(|most| most.set(most.get().max(out.sum())));
      out
    }
  }

  impl TxOperations for Shares {
    fn zero() -> Self {
      Shares([0.0; 32])
    }
    fn tx_mul<const SHIFT: i32>(self, mul: i32) -> Self {
      self.each(self, |a, _| a * f64::from(mul) / f64::from(1 << SHIFT))
    }
    fn rshift1(self) -> Self {
      self.each(self, |a, _| a / 2.0)
    }
    fn add(self, b: Self) -> Self {
      self.each(b, |a, b| a + b)
    }
    fn sub(self, b: Self) -> Self {
      self.each(b, |a, b| a - b)
    }
    fn add_avg(self, b: Self) -> Self {
      self.each(b, |a, b| (a + b) / 2.0)
    }
    fn sub_avg(self, b: Self) -> Self {
      self.each(b, |a, b| (a - b) / 2.0)
    }
  }

  /// The most a step, and an output, makes of the largest input.
  fn growth(kind: TxfmType, side: usize) -> (f64, f64) {
    let mut values: Vec<_> = (0..side)
      .map(|i| Shares(std::array::from_fn(|j| f64::from(i == j))))
      .collect();
    LARGEST_SHARE.with(|most| most.set(1.0));
    get_func(kind)(&mut values);
    let out = values.iter().map(Shares::sum).fold(0.0, f64::max);
    (LARGEST_SHARE.with(Cell::get), out)
  }

  fn sizes() -> impl Iterator<Item = TxSize> {
    use TxSize::*;
    [
      TX_8X8, TX_16X16, TX_32X32, TX_8X16, TX_16X8, TX_16X32, TX_32X16,
      TX_8X32, TX_32X8,
    ]
    .into_iter()
  }

  #[test]
  fn no_step_overflows() {
    for size in sizes() {
      for &kind in get_valid_txfm_types(size) {
        let cfg = Txfm2DFlipCfg::fwd(kind, size, 8);
        let shift = |i: usize| f64::from(cfg.shift[i]).exp2();
        let (inside, out) = growth(cfg.txfm_type_col, size.height());
        let input = f64::from(LARGEST) * shift(0);
        let columns = input * inside;
        let (inside, _) = growth(cfg.txfm_type_row, size.width());
        let rows = input * out * shift(1) * inside;
        let worst = columns.max(rows);
        // Rounding adds a few units at each of some ten steps.
        assert!(worst < 32767.0 - 1000.0, "{size:?} {kind:?}: {worst}");
      }
    }
  }

  /// The same coefficients as the portable code, at the largest differences
  /// too, laid out to add up in each coefficient in turn.
  #[test]
  fn narrow_is_the_same() {
    let check = |input: &[i16], stride, size: TxSize, kind: TxType| {
      assert!(super::fits(input, stride, size, 8));
      let mut narrow = vec![MaybeUninit::new(0i16); size.area()];
      let mut wide = narrow.clone();
      // SAFETY: aarch64 always has NEON, and the block fits.
      unsafe {
        super::forward_transform(input, &mut narrow, stride, size, kind);
      }
      crate::transform::forward::rust::forward_transform(
        input,
        &mut wide,
        stride,
        size,
        kind,
        8,
        CpuFeatureLevel::RUST,
      );
      for (narrow, wide) in narrow.iter().zip(&wide) {
        // SAFETY: Both started initialized.
        let (narrow, wide) =
          unsafe { (narrow.assume_init(), wide.assume_init()) };
        assert_eq!(narrow, wide, "{size:?} {kind:?}");
      }
    };
    for size in sizes() {
      let (width, height) = (size.width(), size.height());
      let stride = width + 5;
      for &kind in get_valid_txfm_types(size) {
        for u in 0..width {
          for v in 0..height {
            let wave = |i: usize, k: usize, n: usize| {
              (std::f64::consts::PI * (i as f64 + 0.5) * k as f64 / n as f64)
                .cos()
            };
            let input: Vec<i16> = (0..stride * height)
              .map(|i| {
                let (x, y) = (i % stride, i / stride);
                if wave(x, u, width) * wave(y, v, height) < 0.0 {
                  -LARGEST
                } else {
                  LARGEST
                }
              })
              .collect();
            check(&input, stride, size, kind);
          }
        }
      }
    }
  }
}
