//! The crop window in H.264 and HEVC sequence parameter sets:
//! `frame_cropping` (H.264 7.3.2.1.1) and `conformance_window` (HEVC
//! 7.3.2.2.1). Reading gives the coded size and the current window; writing
//! replaces the window and copies every other bit of the SPS as it was.

use crate::error::{Error, Result};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Codec {
    Avc,
    Hevc,
}

/// The coded picture and its crop window, in pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Window {
    pub coded_w: u32,
    pub coded_h: u32,
    /// Pixel step of the window edges (chroma subsampling, field coding).
    pub unit_x: u32,
    pub unit_y: u32,
    pub left: u32,
    pub right: u32,
    pub top: u32,
    pub bottom: u32,
}

impl Window {
    pub fn width(&self) -> u32 {
        self.coded_w - self.left - self.right
    }
    pub fn height(&self) -> u32 {
        self.coded_h - self.top - self.bottom
    }
}

fn bad() -> Error {
    Error::Malformed("sequence parameter set")
}

/// NAL payload with emulation-prevention bytes removed.
fn to_rbsp(b: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(b.len());
    let mut zeros = 0;
    for &x in b {
        if zeros >= 2 && x == 3 {
            zeros = 0;
            continue;
        }
        zeros = if x == 0 { zeros + 1 } else { 0 };
        out.push(x);
    }
    out
}

fn to_ebsp(b: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(b.len() + 8);
    let mut zeros = 0;
    for &x in b {
        if zeros >= 2 && x <= 3 {
            out.push(3);
            zeros = 0;
        }
        zeros = if x == 0 { zeros + 1 } else { 0 };
        out.push(x);
    }
    out
}

struct Bits<'a> {
    b: &'a [u8],
    pos: usize,
}

impl Bits<'_> {
    fn bit(&mut self) -> Result<u32> {
        let byte = *self.b.get(self.pos / 8).ok_or_else(bad)?;
        let v = (byte >> (7 - self.pos % 8)) & 1;
        self.pos += 1;
        Ok(v as u32)
    }
    fn bits(&mut self, n: u32) -> Result<u32> {
        let mut v = 0u32;
        for _ in 0..n {
            v = (v << 1) | self.bit()?;
        }
        Ok(v)
    }
    fn skip(&mut self, n: usize) -> Result<()> {
        if self.pos + n > self.b.len() * 8 {
            return Err(bad());
        }
        self.pos += n;
        Ok(())
    }
    fn ue(&mut self) -> Result<u32> {
        let mut zeros = 0;
        while self.bit()? == 0 {
            zeros += 1;
            if zeros > 31 {
                return Err(bad());
            }
        }
        Ok(((1u64 << zeros) - 1 + self.bits(zeros)? as u64) as u32)
    }
    fn se(&mut self) -> Result<i32> {
        let k = self.ue()? as i64;
        Ok(if k % 2 == 1 { (k + 1) / 2 } else { -(k / 2) } as i32)
    }
}

#[derive(Default)]
struct Writer {
    out: Vec<u8>,
    n: usize,
}

impl Writer {
    fn bit(&mut self, v: u32) {
        if self.n.is_multiple_of(8) {
            self.out.push(0);
        }
        if v != 0 {
            *self.out.last_mut().unwrap() |= 0x80 >> (self.n % 8);
        }
        self.n += 1;
    }
    fn ue(&mut self, v: u32) {
        let x = v as u64 + 1;
        let len = 64 - x.leading_zeros();
        for _ in 0..len - 1 {
            self.bit(0);
        }
        for i in (0..len).rev() {
            self.bit(((x >> i) & 1) as u32);
        }
    }
}

/// Where the window sits in the RBSP, and its values.
struct Parsed {
    /// Bit position of the crop flag.
    flag_at: usize,
    /// Bit position right after the window fields.
    after: usize,
    window: Window,
}

fn parse_avc(r: &[u8]) -> Result<Parsed> {
    let mut b = Bits { b: r, pos: 8 }; // past the NAL header
    let profile = b.bits(8)?;
    b.skip(16)?; // constraint flags, level
    b.ue()?; // seq_parameter_set_id
    let mut chroma = 1;
    if matches!(
        profile,
        100 | 110 | 122 | 244 | 44 | 83 | 86 | 118 | 128 | 138 | 139 | 134 | 135
    ) {
        chroma = b.ue()?;
        if chroma == 3 {
            b.skip(1)?;
        }
        b.ue()?;
        b.ue()?; // bit depths
        b.skip(1)?; // qpprime_y_zero_transform_bypass
        if b.bit()? == 1 {
            for i in 0..if chroma != 3 { 8 } else { 12 } {
                if b.bit()? == 1 {
                    let size = if i < 6 { 16 } else { 64 };
                    let (mut last, mut next) = (8i32, 8i32);
                    for _ in 0..size {
                        if next != 0 {
                            next = (last + b.se()? + 256) % 256;
                        }
                        if next != 0 {
                            last = next;
                        }
                    }
                }
            }
        }
    }
    b.ue()?; // log2_max_frame_num_minus4
    match b.ue()? {
        0 => {
            b.ue()?;
        }
        1 => {
            b.skip(1)?;
            b.se()?;
            b.se()?;
            for _ in 0..b.ue()? {
                b.se()?;
            }
        }
        _ => {}
    }
    b.ue()?; // max_num_ref_frames
    b.skip(1)?;
    let w_mbs = b.ue()? as u64 + 1;
    let h_units = b.ue()? as u64 + 1;
    let frame_mbs_only = b.bit()?;
    if frame_mbs_only == 0 {
        b.skip(1)?;
    }
    b.skip(1)?; // direct_8x8_inference
    let flag_at = b.pos;
    let (sub_w, sub_h) = match chroma {
        1 => (2, 2),
        2 => (2, 1),
        _ => (1, 1),
    };
    let (unit_x, unit_y) = if chroma == 0 {
        (1, 2 - frame_mbs_only)
    } else {
        (sub_w, sub_h * (2 - frame_mbs_only))
    };
    let mut c = [0u32; 4];
    if b.bit()? == 1 {
        for v in &mut c {
            *v = b.ue()?;
        }
    }
    let coded_w = w_mbs * 16;
    let coded_h = h_units * 16 * (2 - frame_mbs_only as u64);
    window(flag_at, b.pos, coded_w, coded_h, unit_x, unit_y, c)
}

fn window(
    flag_at: usize,
    after: usize,
    w: u64,
    h: u64,
    ux: u32,
    uy: u32,
    c: [u32; 4],
) -> Result<Parsed> {
    let px = |v: u32, u: u32| (v as u64) * u as u64;
    let (l, r, t, bm) = (px(c[0], ux), px(c[1], ux), px(c[2], uy), px(c[3], uy));
    if w > 65536 || h > 65536 || l + r >= w || t + bm >= h {
        return Err(bad());
    }
    Ok(Parsed {
        flag_at,
        after,
        window: Window {
            coded_w: w as u32,
            coded_h: h as u32,
            unit_x: ux,
            unit_y: uy,
            left: l as u32,
            right: r as u32,
            top: t as u32,
            bottom: bm as u32,
        },
    })
}

fn parse_hevc(r: &[u8]) -> Result<(Parsed, u32)> {
    let mut b = Bits { b: r, pos: 16 }; // past the 2-byte NAL header
    b.skip(4)?; // sps_video_parameter_set_id
    let max_sub_layers_minus1 = b.bits(3)?;
    b.skip(1)?;
    // profile_tier_level(1, max_sub_layers_minus1)
    b.skip(96)?;
    let mut present = Vec::new();
    for _ in 0..max_sub_layers_minus1 {
        present.push((b.bit()?, b.bit()?));
    }
    if max_sub_layers_minus1 > 0 {
        b.skip(2 * (8 - max_sub_layers_minus1 as usize))?;
    }
    for (profile, level) in present {
        if profile == 1 {
            b.skip(88)?;
        }
        if level == 1 {
            b.skip(8)?;
        }
    }
    b.ue()?; // sps_seq_parameter_set_id
    let chroma = b.ue()?;
    if chroma == 3 {
        b.skip(1)?;
    }
    let w = b.ue()? as u64;
    let h = b.ue()? as u64;
    let flag_at = b.pos;
    let (ux, uy) = match chroma {
        1 => (2, 2),
        2 => (2, 1),
        _ => (1, 1),
    };
    let mut c = [0u32; 4];
    if b.bit()? == 1 {
        for v in &mut c {
            *v = b.ue()?;
        }
    }
    Ok((
        window(flag_at, b.pos, w, h, ux, uy, c)?,
        max_sub_layers_minus1,
    ))
}

fn parse(codec: Codec, rbsp: &[u8]) -> Result<Parsed> {
    match codec {
        Codec::Avc => parse_avc(rbsp),
        Codec::Hevc => Ok(parse_hevc(rbsp)?.0),
    }
}

/// transfer_characteristics and matrix_coeffs from the SPS VUI (H.264 and
/// H.265 Annex E): `None` when the stream signals none (no VUI, no colour description), an
/// error when this is not an SPS that can be read (REV-03).
pub(crate) fn colour(codec: Codec, nal: &[u8]) -> Result<Option<(u8, u8)>> {
    match codec {
        Codec::Avc => {
            if !is_sps(codec, nal) {
                return Err(bad());
            }
            let rbsp = to_rbsp(nal);
            let header = parse_avc(&rbsp)?;
            vui_colour(&mut Bits {
                b: &rbsp,
                pos: header.after,
            })
        }
        Codec::Hevc => hevc_colour(nal),
    }
}

/// Only the base-layer SPS uses the header layout parsed above.
fn hevc_colour(nal: &[u8]) -> Result<Option<(u8, u8)>> {
    if !matches!(nal, [0x42, layer_and_temporal_id, ..] if layer_and_temporal_id & 0xf8 == 0) {
        return Err(bad());
    }
    let rbsp = to_rbsp(nal);
    let (header, max_sub_layer) = parse_hevc(&rbsp)?;
    let mut b = Bits {
        b: &rbsp,
        pos: header.after,
    };
    b.ue()?; // bit_depth_luma_minus8
    b.ue()?; // bit_depth_chroma_minus8
    let log2_poc_minus4 = b.ue()?;
    if log2_poc_minus4 > 12 {
        return Err(bad());
    }
    let first_layer = if b.bit()? == 1 { 0 } else { max_sub_layer };
    for _ in first_layer..=max_sub_layer {
        b.ue()?; // sps_max_dec_pic_buffering_minus1
        b.ue()?; // sps_max_num_reorder_pics
        b.ue()?; // sps_max_latency_increase_plus1
    }
    for _ in 0..6 {
        b.ue()?; // coding/transform block sizes and transform hierarchy depths
    }
    if b.bit()? == 1 && b.bit()? == 1 {
        // scaling_list_enabled / data_present
        skip_hevc_scaling_lists(&mut b)?;
    }
    b.skip(2)?; // amp_enabled, sample_adaptive_offset_enabled
    if b.bit()? == 1 {
        // pcm_enabled
        b.skip(8)?; // PCM sample bit depths
        b.ue()?;
        b.ue()?; // PCM coding block sizes
        b.skip(1)?; // pcm_loop_filter_disabled
    }
    skip_hevc_short_term_ref_pic_sets(&mut b)?;
    if b.bit()? == 1 {
        // long_term_ref_pics_present
        let count = b.ue()?;
        if count > 32 {
            return Err(bad());
        }
        b.skip((count * (log2_poc_minus4 + 5)) as usize)?;
    }
    b.skip(2)?; // sps_temporal_mvp_enabled, strong_intra_smoothing_enabled
    vui_colour(&mut b)
}

/// From vui_parameters_present_flag to matrix_coeffs: the same
/// fields in H.264 and H.265.
fn vui_colour(b: &mut Bits<'_>) -> Result<Option<(u8, u8)>> {
    if b.bit()? == 0 {
        // vui_parameters_present
        return Ok(None);
    }
    if b.bit()? == 1 && b.bits(8)? == 255 {
        // aspect_ratio_info_present, Extended_SAR
        b.skip(32)?;
    }
    if b.bit()? == 1 {
        // overscan_info_present
        b.skip(1)?;
    }
    if b.bit()? == 0 {
        // video_signal_type_present
        return Ok(None);
    }
    b.skip(4)?; // video_format, video_full_range_flag
    if b.bit()? == 0 {
        // colour_description_present
        return Ok(None);
    }
    b.skip(8)?; // colour_primaries
    let transfer = b.bits(8)? as u8;
    let matrix = b.bits(8)? as u8;
    Ok(Some((transfer, matrix)))
}

fn skip_hevc_scaling_lists(b: &mut Bits<'_>) -> Result<()> {
    for size in 0..4 {
        let matrices = if size == 3 { 2 } else { 6 };
        for _ in 0..matrices {
            if b.bit()? == 0 {
                // scaling_list_pred_mode_flag
                b.ue()?; // scaling_list_pred_matrix_id_delta
            } else {
                if size > 1 {
                    b.se()?; // scaling_list_dc_coef_minus8
                }
                let coefficients = if size == 0 { 16 } else { 64 };
                for _ in 0..coefficients {
                    b.se()?;
                }
            }
        }
    }
    Ok(())
}

fn skip_hevc_short_term_ref_pic_sets(b: &mut Bits<'_>) -> Result<()> {
    let count = b.ue()?;
    if count > 64 {
        return Err(bad());
    }
    // SPS sets predict from the previous set. Keep its POC deltas so a
    // prediction that lands on zero does not count as a reference.
    let mut previous = Vec::<i64>::new();
    for index in 0..count {
        if index > 0 && b.bit()? == 1 {
            let sign = if b.bit()? == 1 { -1 } else { 1 };
            let delta = sign * (i64::from(b.ue()?) + 1);
            let mut predicted = Vec::new();
            for poc in previous.into_iter().chain([0]) {
                let keep = b.bit()? == 1 || b.bit()? == 1; // used_by_curr_pic / use_delta
                if keep && poc + delta != 0 {
                    predicted.push(poc + delta);
                }
            }
            if predicted.len() > 15 {
                return Err(bad());
            }
            predicted.sort_unstable_by_key(|&poc| (poc > 0, poc.unsigned_abs()));
            previous = predicted;
        } else {
            let negatives = b.ue()?;
            let positives = b.ue()?;
            if u64::from(negatives) + u64::from(positives) > 15 {
                return Err(bad());
            }
            previous.clear();
            for (count, sign) in [(negatives, -1), (positives, 1)] {
                let mut poc = 0;
                for _ in 0..count {
                    poc += sign * (i64::from(b.ue()?) + 1);
                    b.skip(1)?; // used_by_curr_pic_s0/s1_flag
                    previous.push(poc);
                }
            }
        }
    }
    Ok(())
}

/// True when `nal` (header included) is a sequence parameter set.
pub fn is_sps(codec: Codec, nal: &[u8]) -> bool {
    match (codec, nal.first()) {
        (Codec::Avc, Some(h)) => h & 0x1f == 7,
        (Codec::Hevc, Some(h)) => (h >> 1) & 0x3f == 33,
        _ => false,
    }
}

pub fn read_window(codec: Codec, nal: &[u8]) -> Result<Window> {
    Ok(parse(codec, &to_rbsp(nal))?.window)
}

/// The SPS with its crop window replaced by `w` (left/right/top/bottom in
/// pixels, multiples of the unit).
pub fn with_window(codec: Codec, nal: &[u8], w: &Window) -> Result<Vec<u8>> {
    let rbsp = to_rbsp(nal);
    let p = parse(codec, &rbsp)?;
    let old = p.window;
    if (w.coded_w, w.coded_h, w.unit_x, w.unit_y)
        != (old.coded_w, old.coded_h, old.unit_x, old.unit_y)
        || !w.left.is_multiple_of(w.unit_x)
        || !w.right.is_multiple_of(w.unit_x)
        || !w.top.is_multiple_of(w.unit_y)
        || !w.bottom.is_multiple_of(w.unit_y)
        || w.left + w.right >= w.coded_w
        || w.top + w.bottom >= w.coded_h
    {
        return Err(Error::Unsupported("crop window"));
    }
    // The stop bit: the last set bit of the RBSP.
    let last = rbsp.iter().rposition(|&x| x != 0).ok_or_else(bad)?;
    let stop = last * 8 + 7 - rbsp[last].trailing_zeros() as usize;
    if stop < p.after {
        return Err(bad());
    }
    let mut src = Bits { b: &rbsp, pos: 0 };
    let mut out = Writer::default();
    for _ in 0..p.flag_at {
        out.bit(src.bit()?);
    }
    let fields = [
        w.left / w.unit_x,
        w.right / w.unit_x,
        w.top / w.unit_y,
        w.bottom / w.unit_y,
    ];
    if fields.iter().any(|&f| f != 0) {
        out.bit(1);
        fields.iter().for_each(|&f| out.ue(f));
    } else {
        out.bit(0);
    }
    src.pos = p.after;
    while src.pos < stop {
        out.bit(src.bit()?);
    }
    out.bit(1);
    while out.n % 8 != 0 {
        out.bit(0);
    }
    // The NAL header bytes are never escaped; the payload is.
    let header = match codec {
        Codec::Avc => 1,
        Codec::Hevc => 2,
    };
    let mut nal_out = out.out[..header].to_vec();
    nal_out.extend_from_slice(&to_ebsp(&out.out[header..]));
    let check = read_window(codec, &nal_out)?;
    if check != *w {
        return Err(bad());
    }
    Ok(nal_out)
}

#[cfg(test)]
mod tests {
    use super::*;

    // x264 High profile SPS for 1280x720 4:2:0 (frame_cropping off).
    const AVC_720: &[u8] = &[
        0x67, 0x64, 0x00, 0x1f, 0xac, 0xd9, 0x40, 0x50, 0x05, 0xbb, 0x01, 0x10, 0x00, 0x00, 0x03,
        0x00, 0x10, 0x00, 0x00, 0x03, 0x03, 0xc0, 0xf1, 0x83, 0x19, 0x60,
    ];

    // VideoToolbox HEVC Main SPS for 1280x720 (docs/27 samples).
    const HEVC_720: &[u8] = &[
        0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0xb0, 0x00, 0x00, 0x03, 0x00, 0x00,
        0x03, 0x00, 0x5d, 0xa0, 0x02, 0x80, 0x80, 0x2d, 0x16, 0x20, 0x5e, 0x49, 0x16, 0x45, 0x5c,
        0xb9, 0x72, 0xeb, 0x01, 0x6a, 0x04, 0x04, 0x04, 0x01,
    ];
    // VideoToolbox H.264 Main SPS for 1280x720.
    const AVC_VT_720: &[u8] = &[0x27, 0x64, 0x00, 0x1f, 0xac, 0x56, 0x80, 0x50, 0x05, 0xb9];

    #[test]
    fn hevc_window_rewrite() {
        let w = read_window(Codec::Hevc, HEVC_720).unwrap();
        assert_eq!((w.width(), w.height(), w.unit_x), (1280, 720, 2));
        let mut n = w;
        n.left = 320;
        n.top = 100;
        let out = with_window(Codec::Hevc, HEVC_720, &n).unwrap();
        let r = read_window(Codec::Hevc, &out).unwrap();
        assert_eq!((r.width(), r.height(), r.left, r.top), (960, 620, 320, 100));
        assert_eq!(with_window(Codec::Hevc, &out, &w).unwrap(), HEVC_720);
    }

    #[test]
    fn hevc_vui_failure_does_not_require_a_different_window_parser() {
        let rbsp = to_rbsp(HEVC_720);
        let (header, _) = parse_hevc(&rbsp).unwrap();
        let mut truncated = rbsp[..2].to_vec();
        truncated.extend(to_ebsp(&rbsp[2..header.after.div_ceil(8)]));
        assert_eq!(read_window(Codec::Hevc, &truncated).unwrap(), header.window);
        assert!(hevc_colour(&truncated).is_err());
    }

    #[test]
    fn hevc_predicted_reference_sets_drop_zero_delta_before_the_next_set() {
        let mut sps = Writer::default();
        sps.ue(3);
        sps.ue(1); // one negative POC (-1)
        sps.ue(1); // one positive POC (+2)
        sps.ue(0);
        sps.bit(1);
        sps.ue(1);
        sps.bit(1);

        sps.bit(1); // predict with +1
        sps.bit(0);
        sps.ue(0);
        sps.bit(1); // -1 + 1 drops out even though used_by_curr_pic is set
        sps.bit(0);
        sps.bit(1); // keep +2 + 1 via use_delta_flag
        sps.bit(0);
        sps.bit(0); // drop the standalone +1

        sps.bit(1); // predict with -1 from the single +3 POC
        sps.bit(1);
        sps.ue(0);
        sps.bit(1);
        sps.bit(1);
        for bit in [1, 0, 0, 1] {
            sps.bit(bit);
        }
        let mut b = Bits {
            b: &sps.out,
            pos: 0,
        };
        skip_hevc_short_term_ref_pic_sets(&mut b).unwrap();
        assert_eq!(b.bits(4).unwrap(), 0b1001);
    }

    #[test]
    fn avc_main_profile_sps() {
        let w = read_window(Codec::Avc, AVC_VT_720).unwrap();
        assert_eq!((w.width(), w.height()), (1280, 720));
        assert!(is_sps(Codec::Avc, AVC_VT_720));
        assert!(is_sps(Codec::Hevc, HEVC_720));
    }

    #[test]
    fn rbsp_round_trip() {
        let raw = [0u8, 0, 0, 0, 0, 1, 0, 0, 2, 9];
        assert_eq!(to_rbsp(&to_ebsp(&raw)), raw);
        assert_eq!(to_ebsp(&[0, 0, 1]), vec![0, 0, 3, 1]);
    }

    #[test]
    fn avc_window_rewrite() {
        let w = read_window(Codec::Avc, AVC_720).unwrap();
        assert_eq!(
            (w.coded_w, w.coded_h, w.width(), w.height()),
            (1280, 720, 1280, 720)
        );
        let mut n = w;
        n.left = 320;
        n.bottom = 16;
        let out = with_window(Codec::Avc, AVC_720, &n).unwrap();
        let r = read_window(Codec::Avc, &out).unwrap();
        assert_eq!((r.width(), r.height(), r.left), (960, 704, 320));
        // Back to no window: the original bytes.
        let back = with_window(Codec::Avc, &out, &w).unwrap();
        assert_eq!(back, AVC_720);
    }

    #[test]
    fn odd_edges_are_refused_for_420() {
        let mut w = read_window(Codec::Avc, AVC_720).unwrap();
        w.left = 3;
        assert!(with_window(Codec::Avc, AVC_720, &w).is_err());
    }
}
