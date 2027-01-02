//! Artwork palette for Glow (FR-GL-05). Pixels stay in memory.

/// Two glow colours extracted from artwork, plus a fallback pair.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct GlowPalette {
    pub color_a: [f32; 3],
    pub color_b: [f32; 3],
}

impl GlowPalette {
    pub const FALLBACK: Self = Self {
        color_a: [0.42, 0.62, 0.98],
        color_b: [0.92, 0.48, 0.78],
    };
}

/// Extract two contrasting colours from packed RGB8 pixels.
/// Empty or tiny input returns the fallback palette.
pub fn extract_palette_rgb8(pixels: &[u8]) -> GlowPalette {
    if pixels.len() < 9 {
        return GlowPalette::FALLBACK;
    }
    let count = pixels.len() / 3;
    let step = (count / 256).max(1);
    let mut buckets = [Bucket::default(); 12];
    let mut i = 0;
    while i < count {
        let o = i * 3;
        let r = pixels[o] as f32 / 255.0;
        let g = pixels[o + 1] as f32 / 255.0;
        let b = pixels[o + 2] as f32 / 255.0;
        let (h, s, l) = rgb_to_hsl(r, g, b);
        if l > 0.08 && l < 0.92 && s > 0.12 {
            let idx = ((h * 12.0).floor() as usize).min(11);
            buckets[idx].add(r, g, b, s * (1.0 - (l - 0.5).abs()));
        }
        i += step;
    }

    let mut ranked: Vec<(usize, f32)> = buckets
        .iter()
        .enumerate()
        .filter(|(_, bucket)| bucket.weight > 0.0)
        .map(|(idx, bucket)| (idx, bucket.weight))
        .collect();
    ranked.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));

    let color_a = ranked
        .first()
        .map(|(idx, _)| buckets[*idx].mean())
        .unwrap_or(GlowPalette::FALLBACK.color_a);
    let color_b = ranked
        .iter()
        .skip(1)
        .find(|(idx, _)| hue_distance(*idx, ranked[0].0) >= 2)
        .or_else(|| ranked.get(1))
        .map(|(idx, _)| buckets[*idx].mean())
        .unwrap_or_else(|| complement(color_a));

    GlowPalette {
        color_a: saturate(color_a),
        color_b: saturate(color_b),
    }
}

/// Linear interpolation used by the 600–1000 ms track-change cross-fade.
pub fn lerp_palette(from: GlowPalette, to: GlowPalette, t: f32) -> GlowPalette {
    let t = t.clamp(0.0, 1.0);
    GlowPalette {
        color_a: lerp3(from.color_a, to.color_a, t),
        color_b: lerp3(from.color_b, to.color_b, t),
    }
}

/// Cross-fade duration in the FR-GL-05 window.
pub const PALETTE_CROSSFADE_MS: u64 = 800;

fn lerp3(a: [f32; 3], b: [f32; 3], t: f32) -> [f32; 3] {
    [
        a[0] + (b[0] - a[0]) * t,
        a[1] + (b[1] - a[1]) * t,
        a[2] + (b[2] - a[2]) * t,
    ]
}

#[derive(Clone, Copy, Default)]
struct Bucket {
    r: f32,
    g: f32,
    b: f32,
    weight: f32,
}

impl Bucket {
    fn add(&mut self, r: f32, g: f32, b: f32, w: f32) {
        self.r += r * w;
        self.g += g * w;
        self.b += b * w;
        self.weight += w;
    }

    fn mean(self) -> [f32; 3] {
        if self.weight <= 0.0 {
            return GlowPalette::FALLBACK.color_a;
        }
        [self.r / self.weight, self.g / self.weight, self.b / self.weight]
    }
}

fn rgb_to_hsl(r: f32, g: f32, b: f32) -> (f32, f32, f32) {
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let l = (max + min) * 0.5;
    let d = max - min;
    if d < 1e-5 {
        return (0.0, 0.0, l);
    }
    let s = if l > 0.5 {
        d / (2.0 - max - min)
    } else {
        d / (max + min)
    };
    let h = if (max - r).abs() < 1e-5 {
        ((g - b) / d + if g < b { 6.0 } else { 0.0 }) / 6.0
    } else if (max - g).abs() < 1e-5 {
        ((b - r) / d + 2.0) / 6.0
    } else {
        ((r - g) / d + 4.0) / 6.0
    };
    (h, s, l)
}

fn hue_distance(a: usize, b: usize) -> usize {
    let d = a.abs_diff(b);
    d.min(12 - d)
}

fn complement(c: [f32; 3]) -> [f32; 3] {
    [
        (1.0 - c[0]).clamp(0.15, 0.95),
        (1.0 - c[1]).clamp(0.15, 0.95),
        (1.0 - c[2]).clamp(0.15, 0.95),
    ]
}

fn saturate(c: [f32; 3]) -> [f32; 3] {
    let (h, s, l) = rgb_to_hsl(c[0], c[1], c[2]);
    hsl_to_rgb(h, (s * 1.15).min(0.85).max(0.35), l.clamp(0.38, 0.68))
}

fn hsl_to_rgb(h: f32, s: f32, l: f32) -> [f32; 3] {
    if s < 1e-5 {
        return [l, l, l];
    }
    let q = if l < 0.5 { l * (1.0 + s) } else { l + s - l * s };
    let p = 2.0 * l - q;
    [
        hue_to_rgb(p, q, h + 1.0 / 3.0),
        hue_to_rgb(p, q, h),
        hue_to_rgb(p, q, h - 1.0 / 3.0),
    ]
}

fn hue_to_rgb(p: f32, q: f32, mut t: f32) -> f32 {
    if t < 0.0 {
        t += 1.0;
    }
    if t > 1.0 {
        t -= 1.0;
    }
    if t < 1.0 / 6.0 {
        p + (q - p) * 6.0 * t
    } else if t < 0.5 {
        q
    } else if t < 2.0 / 3.0 {
        p + (q - p) * (2.0 / 3.0 - t) * 6.0
    } else {
        p
    }
}
