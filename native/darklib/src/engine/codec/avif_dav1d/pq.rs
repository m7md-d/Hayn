use std::sync::OnceLock;

use crate::engine::error::{DarkError, Result};
use crate::engine::metadata::isobmff;

const BT2020: u32 = 9;
const ST2084: u32 = 16;
/// CICP "unspecified": the AV1 sequence header carries no colour description.
const UNSPECIFIED: u32 = 2;
const HDR_REFERENCE_WHITE_NITS: f32 = 203.0;
const LUT_SIZE: usize = 4096;

/// The container's supported BT.2020 PQ signal. The decoder verifies all four
/// CICP fields against the AV1 stream before touching the colour samples; a
/// stream that leaves its colour unspecified follows the container.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct Colour {
    matrix: u32,
    full_range: bool,
}

impl Colour {
    pub(super) fn of_item(bytes: &[u8], id: u32) -> Result<Option<Self>> {
        let props = isobmff::item_properties(bytes, id)
            .ok_or(DarkError::Malformed("unreadable PQ AVIF properties"))?;
        let mut found = None;
        for prop in props.iter().filter(|p| p.get(4..8) == Some(b"colr")) {
            let Some([b'n', b'c', b'l', b'x', 0, 9, 0, 16, 0, matrix @ (0 | 9), range]) =
                prop.get(8..19)
            else {
                return Err(DarkError::Unsupported("PQ AVIF colour profile"));
            };
            let colour = Self {
                matrix: u32::from(*matrix),
                full_range: range & 0x80 != 0,
            };
            if colour.matrix == 0 && !colour.full_range {
                return Err(DarkError::Unsupported("limited-range PQ RGB"));
            }
            if found.is_some_and(|previous| previous != colour) {
                return Err(DarkError::Unsupported("conflicting PQ AVIF profiles"));
            }
            found = Some(colour);
        }
        Ok(found)
    }

    /// The matrix and range to decode with: the stream's, which must agree
    /// with the container. A stream without a colour description (CICP 2/2/2,
    /// as libavif 1.3 writes) takes the container's matrix: `colr` governs
    /// (ISO/IEC 23000-22), and its range must still match the stream's.
    pub(super) fn check_stream(
        self,
        primaries: u32,
        transfer: u32,
        matrix: u32,
        full_range: bool,
        depth: u8,
    ) -> Result<(u32, bool)> {
        let described = (primaries, transfer, matrix) != (UNSPECIFIED, UNSPECIFIED, UNSPECIFIED);
        let agrees = if described {
            (primaries, transfer, matrix) == (BT2020, ST2084, self.matrix)
        } else {
            true
        };
        if !agrees || full_range != self.full_range || !matches!(depth, 10 | 12) {
            return Err(DarkError::Unsupported(
                "PQ AVIF container and stream colour differ",
            ));
        }
        Ok((self.matrix, self.full_range))
    }
}

/// Transfer LUTs shared by the row workers. No full-frame float buffer.
pub(super) struct ToneMapper {
    nits: Vec<f32>,
    srgb: Vec<f32>,
}

impl ToneMapper {
    pub(super) fn shared() -> &'static Self {
        static MAPPER: OnceLock<ToneMapper> = OnceLock::new();
        MAPPER.get_or_init(|| Self {
            nits: Self::table(|pq| {
                let power = pq.powf(32.0 / 2523.0);
                let linear = ((power - 3424.0 / 4096.0).max(0.0)
                    / (2413.0 / 128.0 - 2392.0 / 128.0 * power))
                    .powf(16384.0 / 2610.0);
                10_000.0 * linear
            }),
            srgb: Self::table(|linear| {
                if linear <= 0.003_130_8 {
                    12.92 * linear
                } else {
                    1.055 * linear.powf(1.0 / 2.4) - 0.055
                }
            }),
        })
    }

    fn table(f: impl Fn(f64) -> f64) -> Vec<f32> {
        (0..=LUT_SIZE)
            .map(|i| f(i as f64 / LUT_SIZE as f64) as f32)
            .collect()
    }

    fn lookup(table: &[f32], value: f32) -> f32 {
        let index = value.clamp(0.0, 1.0) * LUT_SIZE as f32;
        let i = (index as usize).min(LUT_SIZE - 1);
        table[i] + (table[i + 1] - table[i]) * (index - i as f32)
    }

    pub(super) fn to_srgb(&self, pq: [f32; 3]) -> [u8; 3] {
        let [r, g, b] = pq.map(|v| Self::lookup(&self.nits, v));
        let luminance = 0.2627 * r + 0.6780 * g + 0.0593 * b;
        if luminance <= 0.0 {
            return [0; 3];
        }
        let neutral = 1.0 - (-luminance / HDR_REFERENCE_WHITE_NITS).exp2();
        let scale = neutral / luminance;
        // BT.2020 to linear sRGB, both D65. Bring out-of-gamut colours towards
        // a neutral of equal luminance before applying the output transfer.
        let rgb = [
            1.660491 * r - 0.587641 * g - 0.072850 * b,
            -0.124550 * r + 1.132_9 * g - 0.008349 * b,
            -0.018151 * r - 0.100579 * g + 1.118_73 * b,
        ]
        .map(|v| v * scale);
        let saturation = rgb.iter().fold(1.0_f32, |s, &v| {
            s.min(if v < 0.0 {
                neutral / (neutral - v)
            } else if v > 1.0 {
                (1.0 - neutral) / (v - neutral)
            } else {
                1.0
            })
        });
        rgb.map(|v| {
            let linear = neutral + (v - neutral) * saturation;
            super::to_u8(Self::lookup(&self.srgb, linear))
        })
    }
}
