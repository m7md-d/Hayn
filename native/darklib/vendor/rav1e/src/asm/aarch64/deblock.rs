//! The deblocking filters sixteen pixels of an edge at a time (Hayn, EXP-020),
//! with dav1d's assembly, which was here but not built.

use crate::deblock::{rust, Edge, GROUP};
use crate::tiling::PlaneRegionMut;
use crate::util::{Pixel, PixelType};

type LoopFilterFn = unsafe extern "C" fn(
  dst: *mut u8,
  stride: isize,
  // The units of four pixels to filter by size, from the narrowest
  masks: *const [u32; 3],
  // Four bytes a unit, of which the first is its level; a unit before is read
  // for the units that have none
  levels: *const [u8; 4],
  levels_stride: isize,
  sharpness: *const Sharpness,
  size: i32,
);

extern "C" {
  // An "h" filters across a vertical edge, a "v" across a horizontal one.
  fn rav1e_lpf_h_sb_y_8bpc_neon(
    dst: *mut u8, stride: isize, masks: *const [u32; 3],
    levels: *const [u8; 4], levels_stride: isize, sharpness: *const Sharpness,
    size: i32,
  );
  fn rav1e_lpf_v_sb_y_8bpc_neon(
    dst: *mut u8, stride: isize, masks: *const [u32; 3],
    levels: *const [u8; 4], levels_stride: isize, sharpness: *const Sharpness,
    size: i32,
  );
  fn rav1e_lpf_h_sb_uv_8bpc_neon(
    dst: *mut u8, stride: isize, masks: *const [u32; 3],
    levels: *const [u8; 4], levels_stride: isize, sharpness: *const Sharpness,
    size: i32,
  );
  fn rav1e_lpf_v_sb_uv_8bpc_neon(
    dst: *mut u8, stride: isize, masks: *const [u32; 3],
    levels: *const [u8; 4], levels_stride: isize, sharpness: *const Sharpness,
    size: i32,
  );
}

/// dav1d's `Av1FilterLUT`, of which the assembly reads `sharp` alone. The
/// encoder writes sharpness 0 always, for which these are the values.
#[repr(C)]
struct Sharpness {
  e: [u8; 64],
  i: [u8; 64],
  sharp: [u64; 2],
}
static SHARPNESS: Sharpness =
  Sharpness { e: [0; 64], i: [0; 64], sharp: [0, 63] };

/// Filter four units along an edge that starts at `x`, `y` of the plane.
pub(crate) fn filter_group<T: Pixel>(
  p: &mut PlaneRegionMut<T>, x: usize, y: usize, edges: &[Edge; GROUP],
  chroma: bool, vertical: bool, bd: usize,
) {
  // The assembly reads all sixteen pixels along the edge, and across it whole
  // vectors on both sides.
  let reach = match edges.iter().map(|e| e.size).max() {
    Some(14) => 8,
    Some(6 | 8) => 4,
    _ => 2,
  };
  let (width, height) = (p.rect().width, p.rect().height);
  let (along, across) = if vertical { (y, x) } else { (x, y) };
  let (long, wide) = if vertical { (height, width) } else { (width, height) };
  let fits =
    along + GROUP * 4 <= long && across >= reach && across + reach <= wide;
  if T::type_enum() != PixelType::U8 || !fits {
    return rust::filter_group(p, x, y, edges, chroma, vertical, bd);
  }

  let mut masks = [0; 3];
  // Both levels of a unit are the one to use.
  let mut levels = [[0; 4]; 2 * GROUP];
  let (first, step) = if vertical { (1, 2) } else { (GROUP, 1) };
  for (i, edge) in edges.iter().enumerate().filter(|(_, e)| e.level > 0) {
    let size = match edge.size {
      4 => 0,
      6 | 8 => 1,
      _ => 2,
    };
    masks[size] |= 1 << i;
    levels[first + i * step][0] = edge.level as u8;
  }
  let filter: LoopFilterFn = match (chroma, vertical) {
    (false, true) => rav1e_lpf_h_sb_y_8bpc_neon,
    (false, false) => rav1e_lpf_v_sb_y_8bpc_neon,
    (true, true) => rav1e_lpf_h_sb_uv_8bpc_neon,
    (true, false) => rav1e_lpf_v_sb_uv_8bpc_neon,
  };
  let stride = p.plane_cfg.stride;
  // SAFETY: all it reads is in the region, by `fits`, and each level has the
  // one it would fall back to before it.
  unsafe {
    filter(
      p.data_ptr_mut().add(y * stride + x) as *mut u8,
      stride as isize,
      &masks,
      levels.as_ptr().add(first),
      step as isize,
      &SHARPNESS,
      GROUP as i32,
    );
  }
}

#[cfg(test)]
mod tests {
  use super::*;
  use crate::frame::{AsRegion, Plane};
  use rand::{Rng, SeedableRng};
  use rand_chacha::ChaChaRng;

  /// Every mix of sizes and levels, on flat, soft and noisy pixels, at every
  /// distance from the region's edges that a filter can be at.
  #[test]
  fn assembly_filters_as_the_code_does() {
    let mut rng = ChaChaRng::from_seed([20; 32]);
    let mut changed = 0;
    for _ in 0..20_000 {
      let (chroma, vertical) = (rng.gen(), rng.gen());
      let edges = [(); GROUP].map(|_| Edge {
        size: if chroma {
          [4, 6][rng.gen_range(0..2)]
        } else {
          [4, 8, 14][rng.gen_range(0..3)]
        },
        level: if rng.gen_range(0..4) == 0 { 0 } else { rng.gen_range(1..64) },
      });
      let reach = edges.iter().map(|e| e.size).max().unwrap() / 2;
      let across = rng.gen_range(reach..=32 - reach);
      let along = 4 * rng.gen_range(0..=4);
      let (x, y) = if vertical { (across, along) } else { (along, across) };

      let mut plane = Plane::<u8>::from_slice(&[0; 32 * 32], 32);
      let (base, noise) =
        (rng.gen_range(0..256), [0, 1, 3, 9, 60][rng.gen_range(0..5)]);
      let side = rng.gen_range(0..=noise * 2);
      for (i, px) in plane.data_origin_mut().iter_mut().take(1024).enumerate()
      {
        let far = if vertical { i % 32 >= x } else { i / 32 >= y };
        let value: i32 =
          base + rng.gen_range(0..=noise) + if far { side } else { 0 };
        *px = value.min(255) as u8;
      }
      let before = plane.clone();
      let mut expected = plane.clone();
      rust::filter_group(
        &mut expected.as_region_mut(),
        x,
        y,
        &edges,
        chroma,
        vertical,
        8,
      );
      filter_group(
        &mut plane.as_region_mut(),
        x,
        y,
        &edges,
        chroma,
        vertical,
        8,
      );
      changed += usize::from(plane.data[..] != before.data[..]);
      assert!(plane.data[..] == expected.data[..], "{x} {y} {vertical}");
    }
    assert!(changed > 8_000, "{changed} of 20000 filtered anything");
  }
}
