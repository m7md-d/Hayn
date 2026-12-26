//! The drawn part of the corpus. Everything comes from a seeded generator, so
//! the same pixels come out on every run.

use darklib::engine::codec::Decoded;

pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Self {
        Rng(crate::fnv(&seed.to_le_bytes()) | 1)
    }
    pub fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0.wrapping_mul(0x2545f4914f6cdd1d)
    }
    /// Below `n`.
    pub fn below(&mut self, n: u32) -> u32 {
        (((self.next() >> 32) * n as u64) >> 32) as u32
    }
    pub fn unit(&mut self) -> f32 {
        (self.next() >> 40) as f32 / (1u64 << 24) as f32
    }
    /// Close to a normal value of deviation 1.
    fn normal(&mut self) -> f32 {
        (0..4).map(|_| self.unit()).sum::<f32>() * 1.732 - 3.464
    }
    fn colour(&mut self) -> [u8; 4] {
        let [r, g, b, ..] = self.next().to_le_bytes();
        [r, g, b, 255]
    }
}

fn blank(width: u32, height: u32, colour: [u8; 4]) -> Decoded {
    Decoded {
        width,
        height,
        rgba: colour.repeat((width * height) as usize),
    }
}

fn from_fn(width: u32, height: u32, mut f: impl FnMut(u32, u32) -> [f32; 3]) -> Decoded {
    let mut rgba = Vec::with_capacity((width * height * 4) as usize);
    for y in 0..height {
        for x in 0..width {
            rgba.extend(f(x, y).map(|v| v.round().clamp(0.0, 255.0) as u8));
            rgba.push(255);
        }
    }
    Decoded {
        width,
        height,
        rgba,
    }
}

/// Draws `colour` over a pixel with coverage `a`; a clear pixel takes it whole.
fn over(p: &mut [u8], colour: [u8; 4], a: f32) {
    if a <= 0.0 {
        return;
    }
    if p[3] == 0 {
        p.copy_from_slice(&colour);
        p[3] = (a * 255.0) as u8;
        return;
    }
    for (c, n) in p[..3].iter_mut().zip(colour) {
        *c = (*c as f32 + (n as f32 - *c as f32) * a) as u8;
    }
    p[3] = p[3].max((a * 255.0) as u8);
}

fn rect(img: &mut Decoded, [x, y, w, h]: [u32; 4], colour: [u8; 4]) {
    for row in y..(y + h).min(img.height) {
        let at = (row * img.width) as usize * 4;
        for p in img.rgba[at + x.min(img.width) as usize * 4..]
            [..(w.min(img.width.saturating_sub(x)) * 4) as usize]
            .as_chunks_mut::<4>()
            .0
        {
            *p = colour;
        }
    }
}

/// E T A O I N S H R D L U, five bits a row.
const LETTERS: [[u8; 7]; 12] = [
    [31, 16, 16, 30, 16, 16, 31],
    [31, 4, 4, 4, 4, 4, 4],
    [14, 17, 17, 31, 17, 17, 17],
    [14, 17, 17, 17, 17, 17, 14],
    [14, 4, 4, 4, 4, 4, 14],
    [17, 25, 21, 19, 17, 17, 17],
    [15, 16, 16, 14, 1, 1, 30],
    [17, 17, 17, 31, 17, 17, 17],
    [30, 17, 17, 30, 20, 18, 17],
    [30, 17, 17, 17, 17, 17, 30],
    [16, 16, 16, 16, 16, 16, 31],
    [17, 17, 17, 17, 17, 17, 14],
];

/// A line of words with softened letter edges, as a screen's text has.
fn text(img: &mut Decoded, rng: &mut Rng, [x, y, w]: [u32; 3], scale: u32, colour: [u8; 4]) {
    let mut at = x;
    while at + 6 * scale < (x + w).min(img.width) {
        if rng.below(6) == 0 {
            at += 4 * scale;
            continue;
        }
        let letter = LETTERS[rng.below(12) as usize];
        let on = |px: i32, py: i32| {
            let (c, r) = (px.div_euclid(scale as i32), py.div_euclid(scale as i32));
            (0..5).contains(&c) && (0..7).contains(&r) && letter[r as usize] >> (4 - c) & 1 == 1
        };
        for py in 0..7 * scale {
            if y + py >= img.height {
                break;
            }
            for px in 0..5 * scale {
                let near = [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)]
                    .iter()
                    .filter(|(dx, dy)| on(px as i32 + dx, py as i32 + dy))
                    .count();
                let i = ((y + py) * img.width + at + px) as usize * 4;
                over(&mut img.rgba[i..i + 4], colour, near as f32 / 5.0);
            }
        }
        at += 6 * scale;
    }
}

/// An app's screen: bars, cards, short lines of text, flat colour.
pub fn screen(seed: u64, width: u32, height: u32) -> Decoded {
    let mut rng = Rng::new(seed);
    let dark = rng.below(2) == 0;
    let (back, card, ink) = if dark {
        ([14, 15, 18, 255], [30, 32, 38, 255], [235, 236, 240, 255])
    } else {
        (
            [244, 245, 248, 255],
            [255, 255, 255, 255],
            [24, 26, 32, 255],
        )
    };
    let accent = rng.colour();
    let mut img = blank(width, height, back);
    let m = width / 24;
    text(
        &mut img,
        &mut rng,
        [m, m * 2, width / 2],
        width / 200 + 2,
        ink,
    );
    let mut y = m * 5;
    while y + m * 3 < height {
        let h = m * (3 + rng.below(6));
        rect(&mut img, [m, y, width - 2 * m, h], card);
        rect(&mut img, [2 * m, y + m, m, m], accent);
        for line in 0..(h / m).saturating_sub(1) {
            let w = width / 3 + rng.below(width / 3);
            text(
                &mut img,
                &mut rng,
                [4 * m, y + m / 2 + line * m, w],
                width / 400 + 1,
                ink,
            );
        }
        y += h + m / 2;
    }
    img
}

/// A page of dense text.
pub fn page(seed: u64, width: u32, height: u32) -> Decoded {
    let mut rng = Rng::new(seed);
    let mut img = blank(width, height, [255, 255, 255, 255]);
    let m = width / 12;
    let scale = 2 + rng.below(2);
    let mut y = m;
    while y + m < height {
        let w = if rng.below(7) == 0 {
            width / 3
        } else {
            width - 2 * m
        };
        text(&mut img, &mut rng, [m, y, w], scale, [20, 20, 20, 255]);
        y += scale * 11;
    }
    img
}

/// Overlapping flat discs with soft edges. With `clear`, nothing behind them.
pub fn vector(seed: u64, width: u32, height: u32, clear: bool) -> Decoded {
    let mut rng = Rng::new(seed);
    let back = if clear { [0; 4] } else { rng.colour() };
    let mut img = blank(width, height, back);
    for _ in 0..12 + rng.below(50) {
        let colour = rng.colour();
        let (cx, cy) = (rng.below(width) as f32, rng.below(height) as f32);
        let r = width.min(height) as f32 * (0.03 + rng.unit() * 0.2);
        let squash = 0.4 + rng.unit() * 1.2;
        let (x0, x1) = ((cx - r).max(0.0) as u32, ((cx + r + 1.0) as u32).min(width));
        let reach = r / squash;
        let (y0, y1) = (
            (cy - reach).max(0.0) as u32,
            ((cy + reach + 1.0) as u32).min(height),
        );
        for y in y0..y1 {
            for x in x0..x1 {
                let (dx, dy) = (x as f32 - cx, (y as f32 - cy) * squash);
                let a = (r - (dx * dx + dy * dy).sqrt()).clamp(0.0, 1.0);
                let i = (y * width + x) as usize * 4;
                over(&mut img.rgba[i..i + 4], colour, a);
            }
        }
    }
    img
}

/// Two crossing slopes of colour; `grain` levels of noise hide the banding.
pub fn gradient(seed: u64, width: u32, height: u32, grain: f32) -> Decoded {
    let mut rng = Rng::new(seed);
    let [a, b, c] = [rng.colour(), rng.colour(), rng.colour()];
    let bend = 0.5 + rng.unit() * 2.0;
    from_fn(width, height, |x, y| {
        let (u, v) = (
            x as f32 / width as f32,
            (y as f32 / height as f32).powf(bend),
        );
        let n = if grain > 0.0 {
            rng.normal() * grain
        } else {
            0.0
        };
        [0, 1, 2].map(|i| {
            let top = a[i] as f32 * (1.0 - u) + b[i] as f32 * u;
            top * (1.0 - v) + c[i] as f32 * v + n
        })
    })
}

/// Smooth noise in octaves; each finer one is `fall` times weaker, so `fall`
/// sets how much fine detail there is (leaves near 0.8, clouds near 0.4).
pub fn texture(seed: u64, width: u32, height: u32, fall: f32) -> Decoded {
    let mut rng = Rng::new(seed);
    let mut plane = vec![0f32; (width * height) as usize];
    let (mut cell, mut weight, mut sum) = (512u32, 1f32, 0f32);
    while cell >= 2 {
        let (gw, gh) = (width / cell + 2, height / cell + 2);
        let grid: Vec<f32> = (0..gw * gh).map(|_| rng.unit() - 0.5).collect();
        for y in 0..height {
            let (gy, fy) = (y / cell, (y % cell) as f32 / cell as f32);
            for x in 0..width {
                let (gx, fx) = (x / cell, (x % cell) as f32 / cell as f32);
                let g = |dx, dy| grid[((gy + dy) * gw + gx + dx) as usize];
                let top = g(0, 0) * (1.0 - fx) + g(1, 0) * fx;
                let low = g(0, 1) * (1.0 - fx) + g(1, 1) * fx;
                plane[(y * width + x) as usize] += (top * (1.0 - fy) + low * fy) * weight;
            }
        }
        sum += weight;
        weight *= fall;
        cell /= 2;
    }
    let tint = [
        0.7 + rng.unit() * 0.5,
        0.8 + rng.unit() * 0.4,
        0.5 + rng.unit() * 0.5,
    ];
    let gain = 420.0 / sum.sqrt();
    from_fn(width, height, |x, y| {
        let v = plane[(y * width + x) as usize] * gain + 120.0;
        tint.map(|t| v * t)
    })
}

/// A camera's noise at brightness `light`: mostly shared by the channels.
pub fn noisy(mut img: Decoded, seed: u64, light: f32, deviation: f32) -> Decoded {
    let mut rng = Rng::new(seed);
    for p in img.rgba.as_chunks_mut::<4>().0 {
        let shared = rng.normal() * deviation;
        for c in &mut p[..3] {
            let own = rng.normal() * deviation * 0.4;
            *c = (*c as f32 * light + shared + own).round().clamp(0.0, 255.0) as u8;
        }
    }
    img
}

/// Opaque inside a soft-edged disc, clear outside.
pub fn disc(mut img: Decoded) -> Decoded {
    let (w, h) = (img.width as i64, img.height as i64);
    let r2 = (w.min(h) * 45 / 100).pow(2).max(1);
    for (i, p) in img.rgba.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        let (x, y) = (i as i64 % w - w / 2, i as i64 / w - h / 2);
        p[3] = ((r2 - x * x - y * y) * 255 * 5 / r2).clamp(0, 255) as u8;
    }
    img
}
