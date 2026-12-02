use num_bigint::BigInt;
use num_traits::{FromPrimitive, ToPrimitive};

pub const LEVEL_SCALE: f64 = 65536.0;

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

pub(crate) fn scaled_integer(value: &BigInt, exponent: f64) -> f64 {
    if value.bits() == 0 { return 0.0; }
    let shift = value.bits().saturating_sub(53) as usize;
    let head = (value >> shift).to_f64().unwrap();
    head * (exponent + shift as f64).exp2()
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
        let mut a = self.clone();
        let mut b = origin.clone();
        a.refine(level);
        b.refine(level);
        let exponent = 16.0 * (view_level as i128 - level as i128) as f64 + zoom.log2();
        std::array::from_fn(|axis| {
            scaled_integer(&(&a.cell[axis] - &b.cell[axis]), exponent)
                + (a.offset[axis] as f64 - b.offset[axis] as f64) * exponent.exp2()
        })
    }

    fn shifted_from_level(&self, delta: [f64; 2], level: i64) -> Self {
        let mut shift = Self { level, ..Self::default() }.shifted(delta);
        shift.refine(self.level);
        let mut result = self.clone();
        for axis in 0..2 {
            result.cell[axis] += &shift.cell[axis];
            result.offset[axis] += shift.offset[axis];
        }
        result.normalize();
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

#[derive(Clone, Debug)]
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

#[cfg(test)]
mod tests {
    use super::*;

    fn near(a: [f64; 2], b: [f64; 2]) {
        for axis in 0..2 { assert!((a[axis] - b[axis]).abs() <= 0.5, "{a:?} != {b:?}"); }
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
        assert_eq!(camera.pos.level, 1);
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
}
