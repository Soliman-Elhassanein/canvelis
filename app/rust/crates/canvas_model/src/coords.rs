use num_traits::{FromPrimitive, ToPrimitive};

pub use num_bigint::BigInt;

pub const LEVEL_SCALE: f64 = 65536.0;
pub const NORMAL_MIN_MAG: f64 = 0.10;
pub const NORMAL_MAX_MAG: f64 = 16.0;

#[derive(Clone, Debug, PartialEq)]
pub struct CanvasPos {
    pub level: i64,
    pub cell: [BigInt; 2],
    pub offset: [f32; 2],
}

impl Default for CanvasPos {
    fn default() -> Self {
        Self { level: 0, cell: [0.into(), 0.into()], offset: [0.0; 2] }
    }
}

pub fn scaled_integer(value: &BigInt, exponent: f64) -> f64 {
    if value.bits() == 0 { return 0.0; }
    let shift = value.bits().saturating_sub(53) as usize;
    let head = (value.magnitude() >> shift).to_f64().unwrap();
    let head_exponent = (value.bits() - 1 - shift as u64) as f64;
    let scaled = (head / head_exponent.exp2()) *
        (exponent + shift as f64 + head_exponent).exp2();
    if value.sign() == num_bigint::Sign::Minus { -scaled } else { scaled }
}

enum Whole {
    Small(i128),
    Big(BigInt),
}

fn relative_axis(whole: Whole, fraction: f64, exponent: f64) -> f64 {
    let near = match &whole {
        Whole::Small(value) => i64::try_from(*value).ok(),
        Whole::Big(value) => value.to_i64(),
    };
    if let Some(value) = near.filter(|value| value.abs_diff(0) < (1 << 20)) {
        let local = value as f64 + fraction;
        if local == 0.0 { return 0.0; }
        let power = local.abs().log2().floor();
        return (local / power.exp2()) * (exponent + power).exp2();
    }
    let whole = match whole {
        Whole::Small(value) => BigInt::from(value),
        Whole::Big(value) => value,
    };
    let shifted = scaled_integer(&whole, exponent);
    if !shifted.is_finite() || fraction == 0.0 { return shifted; }
    shifted + fraction * exponent.exp2()
}

pub fn cell_scale(level: i64, view_level: i64, zoom: f64) -> f64 {
    (16.0 * (view_level as i128 - level as i128) as f64 + zoom.log2()).exp2()
}

impl CanvasPos {
    pub fn normalize(&mut self) {
        for axis in 0..2 {
            let whole = self.offset[axis].floor();
            assert!(whole.is_finite());
            self.cell[axis] += BigInt::from_f32(whole).unwrap();
            self.offset[axis] -= whole;
        }
    }

    pub fn refine(&mut self, level: i64) {
        while self.level < level {
            for axis in 0..2 {
                self.cell[axis] <<= 16;
                self.offset[axis] *= LEVEL_SCALE as f32;
            }
            self.normalize();
            self.level += 1;
        }
    }

    pub fn shifted(&self, delta: [f64; 2]) -> Self {
        let mut result = self.clone();
        for (axis, distance) in delta.into_iter().enumerate() {
            assert!(distance.is_finite());
            let whole = distance.floor();
            result.cell[axis] += BigInt::from_f64(whole).unwrap();
            result.offset[axis] += (distance - whole) as f32;
        }
        result.normalize();
        result
    }

    pub fn relative_to(&self, origin: &Self, view_level: i64, zoom: f64) -> [f64; 2] {
        let level = self.level.max(origin.level);
        let exponent = 16.0 * (view_level as i128 - level as i128) as f64 + zoom.log2();
        if self.level == origin.level {
            return std::array::from_fn(|axis| {
                let small = self.cell[axis].to_i64().zip(origin.cell[axis].to_i64())
                    .map(|(a, b)| i128::from(a) - i128::from(b));
                let fraction = f64::from(self.offset[axis]) - f64::from(origin.offset[axis]);
                match small {
                    Some(value) => relative_axis(Whole::Small(value), fraction, exponent),
                    None => relative_axis(Whole::Big(&self.cell[axis] - &origin.cell[axis]), fraction, exponent),
                }
            });
        }
        let mut a = self.clone();
        let mut b = origin.clone();
        a.refine(level);
        b.refine(level);
        std::array::from_fn(|axis| {
            let fraction = f64::from(a.offset[axis]) - f64::from(b.offset[axis]);
            relative_axis(Whole::Big(&a.cell[axis] - &b.cell[axis]), fraction, exponent)
        })
    }

    pub fn shifted_from_level(&self, delta: [f64; 2], level: i64) -> Self {
        assert!(delta.iter().all(|distance| distance.is_finite()));
        if delta == [0.0; 2] { return self.clone(); }
        let terms = delta.map(|distance| {
            let bits = distance.to_bits();
            let exponent_field = ((bits >> 52) & 0x7ff) as i32;
            let fraction = bits & ((1 << 52) - 1);
            let (significand, exponent) = if exponent_field == 0 {
                (fraction, -1074)
            } else {
                (fraction | (1 << 52), exponent_field - 1075)
            };
            if significand == 0 { return (0_i64, 0); }
            let zeros = significand.trailing_zeros();
            let signed = (significand >> zeros) as i64;
            let mantissa = if distance.is_sign_negative() { -signed } else { signed };
            (mantissa, exponent + zeros as i32)
        });
        let min_exponent = terms.iter().map(|(_, exponent)| *exponent).min().unwrap();
        let fine_level = self.level.max(level + i64::from(((-min_exponent).max(0) + 15) / 16));
        let mut result = self.clone();
        result.refine(fine_level);
        for (axis, (mantissa, exponent)) in terms.into_iter().enumerate() {
            if mantissa == 0 { continue; }
            let shift = (i128::from(fine_level) - i128::from(level)) * 16 + i128::from(exponent);
            result.cell[axis] += BigInt::from(mantissa) << usize::try_from(shift).unwrap();
        }
        result
    }

    pub fn at_level(&self, level: i64) -> Self {
        if level >= self.level {
            let mut result = self.clone();
            result.refine(level);
            return result;
        }
        let shift = usize::try_from((self.level as i128 - level as i128) * 16).unwrap();
        let mut result = Self { level, ..Self::default() };
        for axis in 0..2 {
            result.cell[axis] = &self.cell[axis] >> shift;
            let remainder = &self.cell[axis] - (&result.cell[axis] << shift);
            let offset = scaled_integer(&remainder, -(shift as f64))
                + self.offset[axis] as f64 * (-(shift as f64)).exp2();
            result.offset[axis] = offset as f32;
        }
        result.normalize();
        result
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Camera {
    pub pos: CanvasPos,
    pub view_level: i64,
    pub zoom: f64,
}

impl Default for Camera {
    fn default() -> Self {
        Self { pos: CanvasPos::default(), view_level: 0, zoom: 1.0 }
    }
}

impl Camera {
    pub fn screen_to_canvas(&self, x: f64, y: f64, width: f64, height: f64) -> CanvasPos {
        self.pos.shifted_from_level([(x - width / 2.0) / self.zoom, (y - height / 2.0) / self.zoom], self.view_level)
    }

    pub fn canvas_to_screen(&self, pos: &CanvasPos, width: f64, height: f64) -> [f64; 2] {
        let delta = pos.relative_to(&self.pos, self.view_level, self.zoom);
        [delta[0] + width / 2.0, delta[1] + height / 2.0]
    }

    pub fn pan(&mut self, dx: f64, dy: f64) {
        if !dx.is_finite() || !dy.is_finite() { return; }
        self.pos = self.pos.shifted_from_level([-dx / self.zoom, -dy / self.zoom], self.view_level);
    }

    pub fn zoom_at(&mut self, x: f64, y: f64, factor: f64, width: f64, height: f64) {
        if !factor.is_finite() || factor <= 0.0 || !x.is_finite() || !y.is_finite() { return; }
        let mut zoom = self.zoom;
        let mut level = self.view_level;
        let mut remaining = factor;
        while remaining >= LEVEL_SCALE {
            level = level.checked_add(1).expect("level overflow");
            remaining /= LEVEL_SCALE;
        }
        zoom *= remaining;
        while zoom >= LEVEL_SCALE {
            level = level.checked_add(1).expect("level overflow");
            zoom /= LEVEL_SCALE;
        }
        while zoom < 1.0 {
            level = level.checked_sub(1).expect("level overflow");
            zoom *= LEVEL_SCALE;
        }
        self.pos.refine(level);
        let anchor = self.screen_to_canvas(x, y, width, height);
        self.view_level = level;
        self.zoom = zoom;
        self.pos = anchor.shifted_from_level([-(x - width / 2.0) / zoom, -(y - height / 2.0) / zoom], level);
    }
}

pub fn normalize_scale_to_camera(
    center_world: [f64; 2],
    ref_origin: &CanvasPos,
    ref_level: i64,
    mut scale: f64,
) -> Camera {
    if !scale.is_finite() || scale <= 0.0 {
        scale = 1.0;
    }
    let mut level = ref_level;
    while scale >= LEVEL_SCALE {
        let Some(next) = level.checked_add(1).filter(|l| *l <= 4000) else { break; };
        level = next;
        scale /= LEVEL_SCALE;
    }
    while scale < 1.0 {
        let Some(prev) = level.checked_sub(1).filter(|l| *l >= -4000) else { break; };
        level = prev;
        scale *= LEVEL_SCALE;
    }
    let zoom = scale.clamp(1.0, LEVEL_SCALE - 1e-6);
    let pos = ref_origin.shifted_from_level(center_world, ref_level).at_level(level);
    Camera { pos, view_level: level, zoom }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn near(a: [f64; 2], b: [f64; 2]) {
        for axis in 0..2 { assert!((a[axis] - b[axis]).abs() <= 0.5, "{a:?} != {b:?}"); }
    }

    #[test]
    fn scaling_keeps_representable_subnormal_cell_distances() {
        let value = BigInt::from(1) << 52usize;
        assert_eq!(scaled_integer(&value, -1126.0), f64::from_bits(1));
    }

    #[test]
    fn equal_fractional_offsets_do_not_make_infinite_distances_nan() {
        let origin = CanvasPos::default();
        let distant = origin.shifted([1.0, 0.0]);
        assert_eq!(distant.relative_to(&origin, 80, 1.0), [f64::INFINITY, 0.0]);
    }

    #[test]
    fn draw_and_pan_at_three_depths() {
        for factor in [1.0, 1e50, 1e100] {
            let mut camera = Camera::default();
            camera.pan(-231.25, 77.5);
            camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
            let point = camera.screen_to_canvas(271.25, 583.75, 1000.0, 800.0);
            near(camera.canvas_to_screen(&point, 1000.0, 800.0), [271.25, 583.75]);
            camera.pan(73.5, -91.25);
            near(camera.canvas_to_screen(&point, 1000.0, 800.0), [344.75, 492.5]);
        }
    }

    #[test]
    fn negative_normalization_and_exact_refinement() {
        let mut pos = CanvasPos { offset: [-0.25, -1.5], ..CanvasPos::default() };
        pos.normalize();
        assert_eq!(pos.cell, [(-1).into(), (-2).into()]);
        assert_eq!(pos.offset, [0.75, 0.5]);
        let before = pos.clone();
        pos.refine(21);
        assert_eq!(pos.relative_to(&before, 0, 1.0), [0.0; 2]);
    }

    #[test]
    fn crossings_preserve_anchor_and_both_stroke_levels() {
        let mut camera = Camera::default();
        camera.zoom_at(500.0, 400.0, 65000.0, 1000.0, 800.0);
        let coarse = camera.screen_to_canvas(620.0, 310.0, 1000.0, 800.0);
        let anchor = camera.screen_to_canvas(620.0, 310.0, 1000.0, 800.0);
        camera.zoom_at(620.0, 310.0, 1.02, 1000.0, 800.0);
        assert_eq!(camera.view_level, 1);
        let fine = camera.screen_to_canvas(620.0, 310.0, 1000.0, 800.0);
        near(camera.canvas_to_screen(&anchor, 1000.0, 800.0), [620.0, 310.0]);
        camera.zoom_at(620.0, 310.0, 1.0 / 1.02, 1000.0, 800.0);
        assert_eq!(camera.view_level, 0);
        assert!(camera.pos.level >= 1);
        near(camera.canvas_to_screen(&coarse, 1000.0, 800.0), [620.0, 310.0]);
        near(camera.canvas_to_screen(&fine, 1000.0, 800.0), [620.0, 310.0]);
    }

    #[test]
    fn zoom_out_and_back_keeps_deep_address() {
        let mut camera = Camera::default();
        camera.zoom_at(0.0, 0.0, 1e100, 0.0, 0.0);
        camera.pan(-0.375, 0.8125);
        let before = camera.pos.clone();
        camera.zoom_at(0.0, 0.0, 1e-100, 0.0, 0.0);
        assert_eq!(camera.pos, before);
        camera.zoom_at(0.0, 0.0, 1e100, 0.0, 0.0);
        near(camera.canvas_to_screen(&before, 0.0, 0.0), [0.0, 0.0]);
    }

    #[test]
    fn retained_address_can_pan_beyond_float_exponent_range() {
        let mut camera = Camera::default();
        for _ in 0..4 { camera.zoom_at(0.0, 0.0, 1e100, 0.0, 0.0); }
        let level = camera.pos.level;
        for _ in 0..4 { camera.zoom_at(0.0, 0.0, 1e-100, 0.0, 0.0); }
        let point = camera.screen_to_canvas(100.0, -50.0, 0.0, 0.0);
        camera.pan(20.0, 30.0);
        assert_eq!(camera.pos.level, level);
        near(camera.canvas_to_screen(&point, 0.0, 0.0), [120.0, -20.0]);
    }

    fn original_relative_to(a_pos: &CanvasPos, origin: &CanvasPos, view_level: i64, zoom: f64) -> [f64; 2] {
        let level = a_pos.level.max(origin.level);
        let mut a = a_pos.clone();
        let mut b = origin.clone();
        a.refine(level);
        b.refine(level);
        let exponent = 16.0 * (view_level as i128 - level as i128) as f64 + zoom.log2();
        std::array::from_fn(|axis| {
            let whole = &a.cell[axis] - &b.cell[axis];
            let fraction = f64::from(a.offset[axis]) - f64::from(b.offset[axis]);
            if let Some(value) = whole.to_i64().filter(|value| value.abs_diff(0) < (1 << 20)) {
                let local = value as f64 + fraction;
                if local == 0.0 { return 0.0; }
                let power = local.abs().log2().floor();
                return (local / power.exp2()) * (exponent + power).exp2();
            }
            let shifted = scaled_integer(&whole, exponent);
            if !shifted.is_finite() || fraction == 0.0 { return shifted; }
            shifted + fraction * exponent.exp2()
        })
    }

    #[test]
    fn relative_to_fast_path_matches_original_bit_for_bit() {
        let big_pos: BigInt = BigInt::from(1u64) << 120usize;
        let big_near: BigInt = &big_pos + BigInt::from(42);
        let big_neg: BigInt = -(BigInt::from(1u64) << 130usize);
        let samples = [
            CanvasPos { level: 0, cell: [0.into(), 0.into()], offset: [0.0, 0.0] },
            CanvasPos { level: 0, cell: [((1i64 << 20) - 1).into(), (-(1i64 << 20) + 1).into()], offset: [0.999_999_94, 0.0] },
            CanvasPos { level: 0, cell: [(1i64 << 20).into(), (-(1i64 << 20)).into()], offset: [0.5, 0.25] },
            CanvasPos { level: 0, cell: [i64::MAX.into(), i64::MIN.into()], offset: [0.75, 0.125] },
            CanvasPos { level: 0, cell: [i64::MIN.into(), i64::MAX.into()], offset: [0.0, 0.999_999_94] },
            CanvasPos { level: 0, cell: [big_pos.clone(), big_neg.clone()], offset: [0.375, 0.625] },
            CanvasPos { level: 0, cell: [big_near.clone(), &big_neg + 10], offset: [0.375, 0.625] },
            CanvasPos { level: 3, cell: [12345.into(), (-98765).into()], offset: [0.1, 0.9] },
            CanvasPos { level: 3, cell: [12345.into(), (-98765).into()], offset: [0.1, 0.9] },
            CanvasPos { level: 5, cell: [big_pos, (-1).into()], offset: [0.25, 0.75] },
            CanvasPos { level: -2, cell: [(-500).into(), 500.into()], offset: [0.5, 0.5] },
        ];
        let views = [(0, 1.0), (0, 2.5), (3, 1.0), (-5, 0.5), (60, 1.0), (-60, 1.0), (0, 1e-200), (0, 1e200)];
        for a in &samples {
            for b in &samples {
                for &(vl, z) in &views {
                    let got = a.relative_to(b, vl, z);
                    let exp = original_relative_to(a, b, vl, z);
                    for axis in 0..2 {
                        if exp[axis].is_nan() {
                            assert!(got[axis].is_nan(), "expected NaN for a={a:?} b={b:?} vl={vl} z={z}");
                        } else {
                            assert_eq!(got[axis].to_bits(), exp[axis].to_bits(),
                                "mismatch axis {axis} for a={a:?} b={b:?} vl={vl} z={z}: got={} exp={}",
                                got[axis], exp[axis]);
                        }
                    }
                }
            }
        }
    }
}
