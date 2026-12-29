//! PSNR and SSIM on luma, SSIMULACRA2 on colour, and the alpha's error.

use crate::Res;
use darklib::engine::codec::Decoded;
use ssimulacra2::{compute_frame_ssimulacra2, ColorPrimaries, Rgb, TransferCharacteristic};
use std::io::Write;
use std::process::{Command, Stdio};

/// `psnr,ssim,ssimu2,alpha_err`, transparent pictures compared over white.
pub fn quality(a: &Decoded, b: &Decoded) -> Res<String> {
    if (a.width, a.height) != (b.width, b.height) {
        return Err("the decoded picture has another size".into());
    }
    let alpha_err = a
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .zip(b.rgba.as_chunks::<4>().0)
        .map(|(p, q)| p[3].abs_diff(q[3]))
        .max()
        .unwrap_or(0);
    let (psnr, ssim, ssimu2) = scores(a, b)?;
    Ok(format!("{psnr:.2},{ssim:.5},{ssimu2:.2},{alpha_err}"))
}

fn scores(a: &Decoded, b: &Decoded) -> Res<(f64, f64, f64)> {
    let (w, h) = (a.width as usize, a.height as usize);
    let (x, y) = (over_white(a), over_white(b));
    let (lx, ly) = (luma(&x), luma(&y));
    let mse = lx
        .iter()
        .zip(&ly)
        .map(|(p, q)| ((p - q) as f64).powi(2))
        .sum::<f64>()
        / lx.len() as f64;
    let psnr = if mse == 0.0 {
        99.0
    } else {
        10.0 * (255.0f64.powi(2) / mse).log10()
    };
    let rgb = |px: Vec<[f32; 3]>| {
        Rgb::new(
            px,
            w,
            h,
            TransferCharacteristic::SRGB,
            ColorPrimaries::BT709,
        )
        .map_err(|e| format!("{e:?}"))
    };
    let ssimu2 = compute_frame_ssimulacra2(rgb(x)?, rgb(y)?).map_err(|e| format!("{e:?}"))?;
    Ok((psnr, ssim(&lx, &ly, w, h), ssimu2))
}

fn over_white(img: &Decoded) -> Vec<[f32; 3]> {
    img.rgba
        .as_chunks::<4>()
        .0
        .iter()
        .map(|p| {
            let a = p[3] as f32 / 255.0;
            [0, 1, 2].map(|c| p[c] as f32 / 255.0 * a + 1.0 - a)
        })
        .collect()
}

fn luma(px: &[[f32; 3]]) -> Vec<f32> {
    px.iter()
        .map(|[r, g, b]| 255.0 * (0.299 * r + 0.587 * g + 0.114 * b))
        .collect()
}

/// Wang et al. 2004: an 11-tap Gaussian window of 1.5, whole windows only.
fn ssim(a: &[f32], b: &[f32], w: usize, h: usize) -> f64 {
    if w < 11 || h < 11 {
        return f64::NAN;
    }
    let product = |x: &[f32], y: &[f32]| x.iter().zip(y).map(|(p, q)| p * q).collect::<Vec<f32>>();
    let (aa, bb, ab) = (product(a, a), product(b, b), product(a, b));
    let [ma, mb, saa, sbb, sab] = [a, b, &aa, &bb, &ab].map(|p| blur(p, w, h));
    let (c1, c2) = ((0.01 * 255.0f64).powi(2), (0.03 * 255.0f64).powi(2));
    let sum: f64 = (0..ma.len())
        .map(|i| {
            let (x, y) = (ma[i] as f64, mb[i] as f64);
            let (vx, vy) = (saa[i] as f64 - x * x, sbb[i] as f64 - y * y);
            let cov = sab[i] as f64 - x * y;
            (2.0 * x * y + c1) * (2.0 * cov + c2) / ((x * x + y * y + c1) * (vx + vy + c2))
        })
        .sum();
    sum / ma.len() as f64
}

fn blur(p: &[f32], w: usize, h: usize) -> Vec<f32> {
    let mut k = [0f32; 11];
    for (i, v) in k.iter_mut().enumerate() {
        *v = (-(i as f32 - 5.0).powi(2) / 4.5).exp();
    }
    let total: f32 = k.iter().sum();
    k = k.map(|v| v / total);
    let nw = w - 10;
    let rows: Vec<f32> = p
        .chunks_exact(w)
        .flat_map(|r| {
            r.windows(11)
                .map(|v| v.iter().zip(&k).map(|(x, y)| x * y).sum())
        })
        .collect();
    let mut out = vec![0f32; nw * (h - 10)];
    for (y, line) in out.chunks_exact_mut(nw).enumerate() {
        for (i, weight) in k.iter().enumerate() {
            for (o, v) in line.iter_mut().zip(&rows[(y + i) * nw..]) {
                *o += v * weight;
            }
        }
    }
    out
}

/// The scores of an 8-bit full-range BT.601 4:4:4 IVF against its frames,
/// averaged. FFmpeg decodes it, so the reader is not the writer's code.
pub fn sequence_quality(frames: &[Decoded], ivf: &[u8]) -> Res<String> {
    let mut ffmpeg = Command::new("ffmpeg")
        .args([
            "-v", "error", "-i", "-", "-f", "rawvideo", "-pix_fmt", "yuv444p", "-",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut input = ffmpeg.stdin.take().ok_or("no pipe")?;
    let ivf = ivf.to_vec();
    let feed = std::thread::spawn(move || input.write_all(&ivf));
    let out = ffmpeg.wait_with_output()?;
    feed.join().map_err(|_| "ffmpeg pipe")??;
    let n = (frames[0].width * frames[0].height) as usize;
    if !out.status.success() || out.stdout.len() != n * 3 * frames.len() {
        return Err("ffmpeg did not give back every frame".into());
    }
    let mut sum = (0.0, 0.0, 0.0);
    for (frame, yuv) in frames.iter().zip(out.stdout.chunks_exact(n * 3)) {
        let rgba = (0..n)
            .flat_map(|i| {
                let [y, u, v] = [
                    yuv[i] as f32,
                    yuv[n + i] as f32 - 128.0,
                    yuv[2 * n + i] as f32 - 128.0,
                ];
                let (r, b) = (y + 1.402 * v, y + 1.772 * u);
                let g = (y - 0.299 * r - 0.114 * b) / 0.587;
                [r, g, b, 255.0].map(|c| c.round().clamp(0.0, 255.0) as u8)
            })
            .collect();
        let got = Decoded {
            width: frame.width,
            height: frame.height,
            rgba,
        };
        let s = scores(frame, &got)?;
        sum = (sum.0 + s.0, sum.1 + s.1, sum.2 + s.2);
    }
    let count = frames.len() as f64;
    Ok(format!(
        "{:.2},{:.5},{:.2},",
        sum.0 / count,
        sum.1 / count,
        sum.2 / count
    ))
}

/// Bjøntegaard rate difference in percent between two curves of
/// (score, ln bytes): straight lines between the points, over the scores both
/// cover. `None` when they share none.
pub fn bd_rate(mut a: Vec<(f64, f64)>, mut b: Vec<(f64, f64)>) -> Option<f64> {
    for c in [&mut a, &mut b] {
        c.sort_by(|p, q| p.0.total_cmp(&q.0));
    }
    let (lo, hi) = (a.first()?.0.max(b.first()?.0), a.last()?.0.min(b.last()?.0));
    if hi <= lo {
        return None;
    }
    let at = |c: &[(f64, f64)], x: f64| {
        let i = c.partition_point(|p| p.0 < x).clamp(1, c.len() - 1);
        let ((x0, y0), (x1, y1)) = (c[i - 1], c[i]);
        if x1 == x0 {
            y0
        } else {
            y0 + (y1 - y0) * (x - x0) / (x1 - x0)
        }
    };
    const STEPS: usize = 1000;
    let mean = (0..STEPS)
        .map(|i| lo + (hi - lo) * (i as f64 + 0.5) / STEPS as f64)
        .map(|x| at(&b, x) - at(&a, x))
        .sum::<f64>()
        / STEPS as f64;
    Some((mean.exp() - 1.0) * 100.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ramp(offset: u8) -> Decoded {
        let rgba = (0..64 * 64u32)
            .flat_map(|i| {
                [
                    (i % 64 * 3) as u8 + offset,
                    (i / 64 * 3) as u8 + offset,
                    90 + offset,
                    255,
                ]
            })
            .collect();
        Decoded {
            width: 64,
            height: 64,
            rgba,
        }
    }

    #[test]
    fn scores_of_known_pictures() {
        let (psnr, ssim, ssimu2) = scores(&ramp(0), &ramp(0)).unwrap();
        assert!(psnr == 99.0 && (ssim - 1.0).abs() < 1e-6 && (ssimu2 - 100.0).abs() < 1e-6);
        // Every channel 5 levels up is a luma error of 5.
        let (psnr, ssim, ssimu2) = scores(&ramp(0), &ramp(5)).unwrap();
        assert!(
            (psnr - 20.0 * (255.0f64 / 5.0).log10()).abs() < 0.01,
            "{psnr}"
        );
        assert!(ssim < 1.0 && ssimu2 < 100.0);
    }

    #[test]
    fn bd_rate_of_a_uniformly_smaller_curve() {
        let old: Vec<_> = [(40.0, 100.0f64), (60.0, 200.0), (80.0, 500.0)]
            .map(|(s, b)| (s, b.ln()))
            .into();
        let new: Vec<_> = old.iter().map(|(s, b)| (*s, b + 0.9f64.ln())).collect();
        assert!((bd_rate(old.clone(), new).unwrap() + 10.0).abs() < 1e-6);
        assert!(bd_rate(old, vec![(90.0, 1.0), (95.0, 2.0)]).is_none());
    }
}
