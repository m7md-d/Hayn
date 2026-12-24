// Hayn's own module, not part of upstream rav1e.

//! Fast decisions for pictures coded without references (Hayn, EXP-002).
//!
//! The usual search codes a block with every candidate (transform, quantize,
//! count the bits, reconstruct) and keeps the cheapest: about twenty codings
//! of a 4:4:4 block for the three that reach the file. Here a candidate is
//! only predicted, and scored by the Hadamard transform of what it leaves
//! (SATD) plus the price of naming it. The block is then coded once.
//!
//! In an animation's other frames the same decision proposes the intra modes
//! that compete with motion (`intra_choices`, EXP-011).
//!
//! Invariants of `encode_tile`:
//! - The frame has one CDEF strength and no loop restoration.
//! - Decisions read reconstructed neighbours, so blocks are decided and coded
//!   in bitstream order. Nothing is rolled back.
//! - Predictions are written into the block's own place in the
//!   reconstruction, which coding overwrites.

use crate::context::*;
use crate::dist::get_satd;
use crate::ec::*;
use crate::encoder::*;
use crate::frame::*;
use crate::mc::MotionVector;
use crate::partition::*;
use crate::predict::*;
use crate::rdo::*;
use crate::segmentation::select_segment;
use crate::stats::EncoderStats;
use crate::tiling::*;
use crate::transform::*;
use crate::util::*;
use arrayvec::ArrayVec;

// Fitted by BD-rate (SSIMULACRA2, SSIM, PSNR) on the pictures of
// `tool/avif_bench`; the best is flat around each.

/// What a block costs beside its residual, in bits.
const BLOCK_BITS: f64 = 6.0;
/// The same in an animation. Video is smooth with faint noise, which splitting
/// predicts well from the source but not from its reconstruction: key frames
/// came out up to 40% larger at 6.
const BLOCK_BITS_MOVING: f64 = 40.0;
/// What the signs and sizes of the two chroma-from-luma slopes cost, in bits.
const SLOPE_BITS: f64 = 5.0;
/// SATD measures 8×8 pieces whatever the block. A larger transform codes a
/// flat residual in fewer bits than that says but loses fine detail, a
/// smaller one the opposite: the net effect on a block's cost.
const WEIGHT_32: f64 = 1.1;
const WEIGHT_8: f64 = 0.85;
/// The modes tried for a block's luma beside `Plan::direction`: DC, H, V and
/// SMOOTH, the first of `RAV1E_INTRA_MODES`. More gained nothing.
const LUMA_MODES: usize = 4;
/// How far the gradients must agree, from 0 to 1, for a direction to count.
const COHERENCE: f64 = 0.5;

/// What is decided about a superblock from the source alone, before any of it
/// is coded. Blocks are found by their place in it.
#[derive(Default)]
struct Plan {
  /// Whether each 32×32 and 16×16 block is split.
  split_32: [bool; 4],
  split_16: [bool; 16],
  /// The gradients of each 8×8 block.
  tensors: Vec<Tensor>,
}

impl Plan {
  /// The place among blocks of `side` 4-pixel units, row by row.
  fn index(bo: TileBlockOffset, side: usize) -> usize {
    let (x, y) = (bo.0.x % 16, bo.0.y % 16);
    y / side * (16 / side) + x / side
  }

  fn splits(&self, bsize: BlockSize, bo: TileBlockOffset) -> bool {
    match bsize {
      BlockSize::BLOCK_64X64 => true,
      BlockSize::BLOCK_32X32 => self.split_32[Self::index(bo, 8)],
      BlockSize::BLOCK_16X16 => self.split_16[Self::index(bo, 4)],
      _ => false,
    }
  }

  fn set_split(&mut self, bsize: BlockSize, bo: TileBlockOffset, on: bool) {
    match bsize {
      BlockSize::BLOCK_32X32 => self.split_32[Self::index(bo, 8)] = on,
      _ => self.split_16[Self::index(bo, 4)] = on,
    }
  }

  /// The directional mode nearest to the way the block's edges run, if they
  /// run one way: found in one pass over the pixels, in place of predicting
  /// along the 56 directions there are.
  fn direction(
    &self, bsize: BlockSize, bo: TileBlockOffset,
  ) -> Option<(PredictionMode, i8)> {
    let first = Self::index(bo, 2);
    let side = bsize.width() / 8;
    let mut sum = Tensor::default();
    for row in 0..side {
      for tensor in &self.tensors[first + row * 8..][..side] {
        sum.xx += tensor.xx;
        sum.yy += tensor.yy;
        sum.xy += tensor.xy;
      }
    }
    sum.direction()
  }
}

/// Codes a tile. One CDEF strength for the frame and no loop restoration
/// leave nothing to be chosen after a superblock is coded, so its symbols go
/// straight to the range coder.
pub fn encode_tile<'a, T: Pixel>(
  fi: &FrameInvariants<T>, ts: &'a mut TileStateMut<'_, T>,
  fc: &'a mut CDFContext, blocks: &'a mut TileBlocksMut<'a>,
) -> (Vec<u8>, EncoderStats) {
  assert!(fi.cdef_bits == 0 && !fi.sequence.enable_restoration);
  let mut stats = EncoderStats::default();
  let mut w = WriterEncoder::new();
  let mut cw = ContextWriter::new(fc, BlockContext::new(blocks));
  for y in 0..ts.sb_height {
    cw.bc.reset_left_contexts(ts.input.planes.len());
    for x in 0..ts.sb_width {
      // The log is for rolling back, which nothing here does.
      cw.fc_log.clear();
      cw.bc.code_deltas = fi.delta_q_present;
      let sbo = TileSuperBlockOffset(SuperBlockOffset { x, y });
      let bo = sbo.block_offset(0, 0);

      let plan = plan_superblock(fi, ts, bo);
      let sb = BlockSize::BLOCK_64X64;
      encode_partition(fi, ts, &mut cw, &mut w, sb, bo, &plan, &mut stats);
    }
  }
  (w.done(), stats)
}

/// A block may stick out of the tile by less than half of itself only.
fn fits<T: Pixel>(
  ts: &TileStateMut<'_, T>, bsize: BlockSize, bo: TileBlockOffset,
) -> bool {
  let half = bsize.width_mi() / 2;
  bo.0.x + half < ts.mi_width && bo.0.y + half < ts.mi_height
}

/// Predicting from the source's neighbours in place of the reconstruction's
/// lets a whole superblock be planned before any of it is coded.
fn plan_superblock<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>, bo: TileBlockOffset,
) -> Plan {
  let mut plan = Plan::default();
  for i in 0..64 {
    let bo = bo.with_offset(i % 8 * 2, i / 8 * 2);
    plan.tensors.push(if bo.0.x < ts.mi_width && bo.0.y < ts.mi_height {
      let area = Area::BlockStartingAt { bo: bo.0 };
      let source = ts.input_tile.planes[0].subregion(area);
      Tensor::of((0..8).map(|y| &source[y][..8]))
    } else {
      Tensor::default()
    });
  }
  let half = BlockSize::BLOCK_32X32.width_mi() as isize;
  for (x, y) in [(0, 0), (half, 0), (0, half), (half, half)] {
    let bo = bo.with_offset(x, y);
    plan_block(fi, ts, BlockSize::BLOCK_32X32, bo, &mut plan);
  }
  plan
}

/// Decides whether to split the block, and returns what the cheaper way
/// costs.
fn plan_block<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>, bsize: BlockSize,
  bo: TileBlockOffset, plan: &mut Plan,
) -> f64 {
  if bo.0.x >= ts.mi_width || bo.0.y >= ts.mi_height {
    return 0.0;
  }
  // The least a block costs beside its residual.
  let bits =
    if fi.sequence.still_picture { BLOCK_BITS } else { BLOCK_BITS_MOVING };
  let naming = fi.me_lambda * bits;
  let whole = if fits(ts, bsize, bo) {
    let weight = match bsize {
      BlockSize::BLOCK_32X32 => WEIGHT_32,
      BlockSize::BLOCK_16X16 => 1.0,
      _ => WEIGHT_8,
    };
    weight * f64::from(source_satd(fi, ts, bsize, bo, plan)) + naming
  } else {
    f64::INFINITY
  };
  if bsize == BlockSize::BLOCK_8X8 {
    // Never sticks out by half or more: tiles are whole 8×8 blocks.
    return whole;
  }
  let quarter = bsize.subsize(PartitionType::PARTITION_SPLIT).unwrap();
  let half = bsize.width_mi() as isize / 2;
  let parts = [(0, 0), (half, 0), (0, half), (half, half)]
    .iter()
    .map(|&(x, y)| plan_block(fi, ts, quarter, bo.with_offset(x, y), plan))
    .sum::<f64>();
  plan.set_split(bsize, bo, parts < whole);
  parts.min(whole)
}

/// What DC prediction or the block's direction, whichever does better, leaves
/// of its luma when it is predicted from the source.
fn source_satd<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>, bsize: BlockSize,
  bo: TileBlockOffset, plan: &Plan,
) -> u32 {
  let tx_size = max_txsize_rect_lookup[bsize as usize];
  let mut edges = Aligned::uninit_array();
  let edges = get_intra_edges(
    &mut edges,
    &ts.input_tile.planes[0],
    bo,
    0,
    0,
    bsize,
    bo.plane_offset(ts.input_tile.planes[0].plane_cfg),
    tx_size,
    fi.sequence.bit_depth,
    None,
    fi.sequence.enable_intra_edge_filter,
    IntraParam::None,
  );
  [(PredictionMode::DC_PRED, 0)]
    .into_iter()
    .chain(plan.direction(bsize, bo))
    .map(|(mode, delta)| {
      let param = IntraParam::AngleDelta(delta);
      satd_of(fi, ts, 0, mode, bo, tx_size, &edges, &[], param)
    })
    .min()
    .unwrap()
}

/// Codes the part of the block at `bo` that lies inside the tile.
fn encode_partition<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>,
  cw: &mut ContextWriter, w: &mut impl Writer, bsize: BlockSize,
  bo: TileBlockOffset, plan: &Plan, stats: &mut EncoderStats,
) {
  if bo.0.x >= ts.mi_width || bo.0.y >= ts.mi_height {
    return;
  }
  if plan.splits(bsize, bo) {
    cw.write_partition(w, bo, PartitionType::PARTITION_SPLIT, bsize);
    let quarter = bsize.subsize(PartitionType::PARTITION_SPLIT).unwrap();
    let half = bsize.width_mi() as isize / 2;
    for (x, y) in [(0, 0), (half, 0), (0, half), (half, half)] {
      let bo = bo.with_offset(x, y);
      encode_partition(fi, ts, cw, w, quarter, bo, plan, stats);
    }
  } else {
    cw.write_partition(w, bo, PartitionType::PARTITION_NONE, bsize);
    encode_block(fi, ts, cw, w, bsize, bo, plan, stats);
    cw.bc.update_partition_context(bo, bsize, bsize);
  }
}

fn encode_block<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>,
  cw: &mut ContextWriter, w: &mut impl Writer, bsize: BlockSize,
  bo: TileBlockOffset, plan: &Plan, stats: &mut EncoderStats,
) {
  let segment = *select_segment(fi, ts, bo, bsize, false).start();
  cw.bc.blocks.set_segmentation_idx(bo, bsize, segment);
  let tx_size = max_txsize_rect_lookup[bsize as usize];
  let (luma, delta, left_y) =
    decide_luma(fi, ts, cw, bsize, bo, tx_size, plan.direction(bsize, bo));
  let (chroma, slopes, left_uv) =
    decide_chroma(fi, ts, cw, bsize, bo, (luma, delta));
  let angles =
    AngleDelta { y: delta, uv: if chroma == luma { delta } else { 0 } };
  // Skipping anything more shows as steps in smooth gradients.
  let skip = left_y == 0 && left_uv == 0;
  encode_block_pre_cdef(&fi.sequence, ts, cw, w, bsize, bo, skip);
  encode_block_post_cdef(
    fi,
    ts,
    cw,
    w,
    luma,
    chroma,
    angles,
    [RefType::INTRA_FRAME, RefType::NONE_FRAME],
    [MotionVector::default(); 2],
    bsize,
    bo,
    skip,
    slopes,
    tx_size,
    // Choosing ADST by the mode, as is done for chroma, cost 2 to 4%.
    TxType::DCT_DCT,
    0,
    &[],
    RDOType::PixelDistRealRate,
    true,
    Some(stats),
  );
}

/// Luma mode, chroma mode, angles and slopes.
pub type IntraChoice = (PredictionMode, PredictionMode, AngleDelta, CFLParams);

/// The intra modes worth coding to compare with the best motion of a block:
/// the one its SATD picks, that with chroma following luma, and the two flat
/// ones. SATD alone picks badly in video, whose noise it counts and the
/// quantizer drops.
pub fn intra_choices<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>, cw: &ContextWriter,
  bsize: BlockSize, bo: TileBlockOffset,
) -> ArrayVec<IntraChoice, 4> {
  let area = Area::BlockStartingAt { bo: bo.0 };
  let source = ts.input_tile.planes[0].subregion(area);
  let width = bsize.width().min(source.rect().width);
  let height = bsize.height().min(source.rect().height);
  let direction =
    Tensor::of((0..height).map(|y| &source[y][..width])).direction();

  let tx_size = max_txsize_rect_lookup[bsize as usize];
  let (luma, y, _) = decide_luma(fi, ts, cw, bsize, bo, tx_size, direction);
  let (chroma, slopes, _) = decide_chroma(fi, ts, cw, bsize, bo, (luma, y));
  let mut choices = ArrayVec::new();
  let uv = if chroma == luma { y } else { 0 };
  choices.push((luma, chroma, AngleDelta { y, uv }, slopes));
  if chroma != luma {
    choices.push((luma, luma, AngleDelta { y, uv: y }, CFLParams::default()));
  }
  for flat in [PredictionMode::DC_PRED, PredictionMode::SMOOTH_PRED] {
    choices.push((flat, flat, AngleDelta::default(), CFLParams::default()));
  }
  choices
}

/// The price in SATD units of a symbol with probability `p` of 512.
fn price(p: u16, lambda: f64) -> u32 {
  (lambda * -(f64::from(p.max(1)) / 512.0).log2()) as u32
}

/// The structure tensor of a block: the sums of its gradients' products,
/// which hold the direction its pixels change least along.
#[derive(Default)]
struct Tensor {
  xx: i64,
  yy: i64,
  xy: i64,
}

impl Tensor {
  fn of<'a, T: Pixel>(mut rows: impl Iterator<Item = &'a [T]>) -> Self {
    let mut sum = Tensor::default();
    let Some(mut above) = rows.next() else { return sum };
    for row in rows {
      let (mut xx, mut yy, mut xy) = (0i32, 0i32, 0i32);
      for (above, row) in above.windows(2).zip(row.windows(2)) {
        let [a, b] = [above[0], above[1]].map(|v| i32::cast_from(v));
        let [c, d] = [row[0], row[1]].map(|v| i32::cast_from(v));
        // Both of the point between the four pixels.
        let (gx, gy) = (b + d - a - c, c + d - a - b);
        xx += gx * gx;
        yy += gy * gy;
        xy += gx * gy;
      }
      sum.xx += i64::from(xx);
      sum.yy += i64::from(yy);
      sum.xy += i64::from(xy);
      above = row;
    }
    sum
  }

  /// The mode, and its delta in steps of 3°, nearest to the way the edges
  /// run, or `None` when they run no one way.
  fn direction(&self) -> Option<(PredictionMode, i8)> {
    let (difference, twice) =
      ((self.xx - self.yy) as f64, -2.0 * self.xy as f64);
    let strength = difference.hypot(twice);
    if strength <= COHERENCE * (self.xx + self.yy) as f64 {
      return None;
    }
    // The gradient's direction with y up; the edge runs across it.
    let gradient = 0.5 * twice.atan2(difference).to_degrees();
    let mut angle = (gradient + 90.0).rem_euclid(180.0);
    // AV1's angles run from 36° to 212°: the shallow ones are named past 180°.
    if angle < 34.5 {
      angle += 180.0;
    }
    const MODES: [(PredictionMode, f64); 8] = [
      (PredictionMode::D45_PRED, 45.0),
      (PredictionMode::D67_PRED, 67.0),
      (PredictionMode::V_PRED, 90.0),
      (PredictionMode::D113_PRED, 113.0),
      (PredictionMode::D135_PRED, 135.0),
      (PredictionMode::D157_PRED, 157.0),
      (PredictionMode::H_PRED, 180.0),
      (PredictionMode::D203_PRED, 203.0),
    ];
    let off = |mode: &(_, f64)| (angle - mode.1).abs();
    let &(mode, base) =
      MODES.iter().min_by(|a, b| off(a).total_cmp(&off(b))).unwrap();
    let delta = ((angle - base) / 3.0).round().clamp(-3.0, 3.0) as i8;
    Some((mode, delta))
  }
}

fn decide_luma<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>, cw: &ContextWriter,
  bsize: BlockSize, bo: TileBlockOffset, tx_size: TxSize,
  direction: Option<(PredictionMode, i8)>,
) -> (PredictionMode, i8, u32) {
  let lambda = fi.me_lambda;
  let odds = cdf_to_pdf(if fi.frame_type.has_inter() {
    cw.get_cdf_intra_mode(bsize)
  } else {
    cw.get_cdf_intra_mode_kf(bo)
  });
  let mut edges = Aligned::uninit_array();
  let edges = intra_edges(fi, ts, &mut edges, 0, bsize, bo, tx_size);
  RAV1E_INTRA_MODES[..LUMA_MODES]
    .iter()
    .map(|&mode| (mode, 0))
    .chain(direction)
    .map(|(mode, delta)| {
      let mut bits = price(odds[mode as usize], lambda);
      if mode.is_directional() {
        let cdf = &cw.fc.angle_delta_cdf
          [mode as usize - PredictionMode::V_PRED as usize];
        bits += price(cdf_to_pdf(cdf)[(delta + 3) as usize], lambda);
      }
      let param = IntraParam::AngleDelta(delta);
      let left = satd_of(fi, ts, 0, mode, bo, tx_size, &edges, &[], param);
      (left + bits, (mode, delta, left))
    })
    .min_by_key(|&(cost, _)| cost)
    .unwrap()
    .1
}

/// The chroma mode, and the slopes when it is predicted from luma. The
/// candidates are flat, the luma block's own mode, and from luma.
fn decide_chroma<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>, cw: &ContextWriter,
  bsize: BlockSize, bo: TileBlockOffset, (luma, delta): (PredictionMode, i8),
) -> (PredictionMode, CFLParams, u32) {
  let PlaneConfig { xdec, ydec, .. } = ts.input.planes[1].cfg;
  let sampling = fi.sequence.chroma_sampling;
  if !has_chroma(bo, bsize, xdec, ydec, sampling) {
    return (luma, CFLParams::default(), 0);
  }
  let tx_size = bsize.largest_chroma_tx_size(xdec, ydec);
  let mut buffers = [Aligned::uninit_array(), Aligned::uninit_array()];
  let [u, v] = &mut buffers;
  let edges = [
    intra_edges(fi, ts, u, 1, bsize, bo, tx_size),
    intra_edges(fi, ts, v, 2, bsize, bo, tx_size),
  ];
  let cost =
    |ts: &mut TileStateMut<'_, T>, mode, ac: &[i16], slopes: [i16; 2]| {
      (0..2)
        .map(|i| {
          let param = if ac.is_empty() {
            IntraParam::AngleDelta(if mode == luma { delta } else { 0 })
          } else {
            IntraParam::Alpha(slopes[i])
          };
          satd_of(fi, ts, i + 1, mode, bo, tx_size, &edges[i], ac, param)
        })
        .sum::<u32>()
    };
  let lambda = fi.me_lambda;
  let cfl_allowed = bsize.cfl_allowed();
  let mut odds = [0; UV_INTRA_MODES];
  if cfl_allowed {
    odds.copy_from_slice(&cdf_to_pdf(&cw.fc.uv_mode_cfl_cdf[luma as usize]));
  } else {
    let pdf = cdf_to_pdf(&cw.fc.uv_mode_cdf[luma as usize]);
    odds[..pdf.len()].copy_from_slice(&pdf);
  }

  let left = cost(ts, PredictionMode::DC_PRED, &[], [0; 2]);
  let mut best = (PredictionMode::DC_PRED, CFLParams::default(), left);
  let mut best_cost =
    left + price(odds[PredictionMode::DC_PRED as usize], lambda);
  if luma != PredictionMode::DC_PRED {
    let left = cost(ts, luma, &[], [0; 2]);
    let c = left + price(odds[luma as usize], lambda);
    if c < best_cost {
      (best, best_cost) = ((luma, CFLParams::default(), left), c);
    }
  }
  if cfl_allowed {
    let mut ac = Aligned::uninit_array();
    let ac =
      source_ac(&mut ac, ts, bsize, bo, xdec, ydec, fi.cpu_feature_level);
    let slopes = [1, 2].map(|p| cfl_slope(ts, p, bo, tx_size, ac));
    if slopes != [0; 2] {
      let left = cost(ts, PredictionMode::UV_CFL_PRED, ac, slopes);
      let c = left
        + price(odds[PredictionMode::UV_CFL_PRED as usize], lambda)
        + (lambda * SLOPE_BITS) as u32;
      if c < best_cost {
        let slopes = CFLParams::from_alpha(slopes[0], slopes[1]);
        best = (PredictionMode::UV_CFL_PRED, slopes, left);
      }
    }
  }
  best
}

/// The source's luma at the chroma's resolution, less its mean, in eighths:
/// what the decoder will compute from the reconstruction, which does not
/// exist yet when the mode is chosen.
fn source_ac<'a, T: Pixel>(
  ac: &'a mut Aligned<[std::mem::MaybeUninit<i16>; 32 * 32]>,
  ts: &TileStateMut<'_, T>, bsize: BlockSize, bo: TileBlockOffset,
  xdec: usize, ydec: usize, cpu: crate::cpu_features::CpuFeatureLevel,
) -> &'a [i16] {
  let size = bsize.subsampled_size(xdec, ydec).unwrap();
  let ac = &mut ac.data[..size.area()];
  let luma =
    ts.input_tile.planes[0].subregion(Area::BlockStartingAt { bo: bo.0 });
  (match (xdec, ydec) {
    (0, 0) => pred_cfl_ac::<T, 0, 0>,
    (1, 0) => pred_cfl_ac::<T, 1, 0>,
    (_, _) => pred_cfl_ac::<T, 1, 1>,
  })(ac, &luma, size, 0, 0, cpu);
  // SAFETY: `pred_cfl_ac` initializes the whole block.
  unsafe { slice_assume_init_mut(ac) }
}

/// The least-squares slope of chroma plane `p` over luma, in the eighths the
/// bitstream carries, at most 2.
fn cfl_slope<T: Pixel>(
  ts: &TileStateMut<'_, T>, p: usize, bo: TileBlockOffset, tx_size: TxSize,
  ac: &[i16],
) -> i16 {
  let chroma =
    ts.input_tile.planes[p].subregion(Area::BlockStartingAt { bo: bo.0 });
  let (mut covariance, mut variance) = (0i64, 0i64);
  for (row, ac) in chroma.rows_iter().zip(ac.chunks_exact(tx_size.width())) {
    for (&c, &l) in row.iter().zip(ac) {
      // `ac` has no mean, so neither needs the chroma's removed.
      covariance += i64::from(i32::cast_from(c)) * i64::from(l);
      variance += i64::from(l) * i64::from(l);
    }
  }
  if variance == 0 {
    return 0;
  }
  // `ac` is in eighths and so is the slope: 8 * 8.
  (64.0 * covariance as f64 / variance as f64).round().clamp(-16.0, 16.0)
    as i16
}

fn intra_edges<'a, T: Pixel>(
  fi: &FrameInvariants<T>, ts: &TileStateMut<'_, T>,
  buffer: &'a mut IntraEdgeBuffer<T>, p: usize, bsize: BlockSize,
  bo: TileBlockOffset, tx_size: TxSize,
) -> IntraEdge<'a, T> {
  let rec = ts.rec.planes[p].as_const();
  get_intra_edges(
    buffer,
    &rec,
    bo,
    0,
    0,
    bsize,
    bo.plane_offset(rec.plane_cfg),
    tx_size,
    fi.sequence.bit_depth,
    None,
    fi.sequence.enable_intra_edge_filter,
    IntraParam::None,
  )
}

/// Predicts plane `p` of the block with `mode` and measures what is left.
fn satd_of<T: Pixel>(
  fi: &FrameInvariants<T>, ts: &mut TileStateMut<'_, T>, p: usize,
  mode: PredictionMode, bo: TileBlockOffset, tx_size: TxSize,
  edges: &IntraEdge<T>, ac: &[i16], param: IntraParam,
) -> u32 {
  let PlaneConfig { xdec, ydec, .. } = ts.input.planes[p].cfg;
  let edge_filter = (mode.is_directional()
    && fi.sequence.enable_intra_edge_filter)
    .then(|| {
      IntraEdgeFilterParameters::new(
        p,
        ts.above_block_info(bo, xdec, ydec),
        ts.left_block_info(bo, xdec, ydec),
      )
    });
  let tile_rect = ts.tile_rect().decimated(xdec, ydec);
  let area = Area::BlockStartingAt { bo: bo.0 };
  let mut region = ts.rec.planes[p].subregion_mut(area);
  mode.predict_intra(
    tile_rect,
    &mut region,
    tx_size,
    fi.sequence.bit_depth,
    ac,
    param,
    edge_filter,
    edges,
    fi.cpu_feature_level,
  );
  get_satd(
    &ts.input_tile.planes[p].subregion(area),
    &region.as_const(),
    tx_size.width(),
    tx_size.height(),
    fi.sequence.bit_depth,
    fi.cpu_feature_level,
  )
}

#[cfg(test)]
mod test {
  use super::*;

  /// Stripes drawn along an angle are found again, whatever AV1 calls it.
  #[test]
  fn main_direction_follows_the_stripes() {
    for (degrees, mode, delta) in [
      (90.0f64, PredictionMode::V_PRED, 0),
      (0.0, PredictionMode::H_PRED, 0),
      (45.0, PredictionMode::D45_PRED, 0),
      (51.0, PredictionMode::D45_PRED, 2),
      (135.0, PredictionMode::D135_PRED, 0),
      (23.0, PredictionMode::D203_PRED, 0),
      (157.0, PredictionMode::D157_PRED, 0),
    ] {
      let (sin, cos) = degrees.to_radians().sin_cos();
      let rows: Vec<Vec<u8>> = (0..32)
        .map(|y| {
          (0..32)
            .map(|x| {
              // How far across the stripes, with y up.
              let across = f64::from(x) * sin + f64::from(y) * cos;
              (128.0 + 90.0 * (across * 0.5).sin()) as u8
            })
            .collect()
        })
        .collect();
      let tensor = Tensor::of(rows.iter().map(|r| r.as_slice()));
      assert_eq!(tensor.direction(), Some((mode, delta)), "{degrees}");
    }
    let flat = [[7u8; 16]; 16];
    assert_eq!(Tensor::of(flat.iter().map(|r| &r[..])).direction(), None);
  }
}
