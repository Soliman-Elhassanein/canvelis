mod fountain;

use crate::coords::CanvasPos;
use crate::figure::{apart, Figure, ShapeKind, Spot};
use crate::predictor::Predictor;
use crate::shape::{curve_bounds, tail_curve_bounds, GrowingMesh, Mesh};
use crate::straighten::straighten;

pub const PEN_WIDTH_PX: f32 = 3.0;
pub const HIGHLIGHTER_WIDTH_PX: f32 = 20.0;
pub const DEFAULT_PEN_COLOR: u32 = 0xFF20_2020;
pub const DEFAULT_HIGHLIGHTER_COLOR: u32 = 0xFFF5_C518;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BrushKind {
    Pen,
    Highlight,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct StrokeStyle {
    pub fill_opacity: u8,
    pub dash: Option<crate::dash::Dash>,
    pub kind: BrushKind,
    pub color: u32,
}

impl StrokeStyle {
    pub fn fill_color(self) -> Option<u32> {
        let alpha = (u32::from(self.fill_opacity) * 255 + 50) / 100;
        (alpha != 0).then_some((alpha << 24) | (self.color & 0x00ff_ffff))
    }

    pub const DEFAULT_PEN: Self = Self { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: DEFAULT_PEN_COLOR };
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Point {
    pub x: f32,
    pub y: f32,
    pub width: f32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PenKind { Pressure, Fountain, Ballpoint, Dashed }

pub const MAX_SMOOTHING: usize = 8;

#[derive(Clone, Debug)]
pub struct Stroke {
    pub anchor: CanvasPos,
    pub style: StrokeStyle,
    raw: Vec<Point>,
    points: Vec<Point>,
    pub bounds: [f32; 4],
    base_width: f32,
    px_per_unit: f64,
    smoothing: usize,
    pressure: Option<f32>,
    finished: bool,
    predictor: Predictor,
    kind: PenKind,
    fountain: Option<Box<fountain::Fountain>>,
}

impl Stroke {
    pub fn new(anchor: CanvasPos, base_width: f32, px_per_unit: f64) -> Self {
        assert!(base_width.is_finite() && base_width > 0.0);
        assert!(px_per_unit.is_finite() && px_per_unit > 0.0);
        Self {
            anchor, style: StrokeStyle::DEFAULT_PEN, raw: Vec::with_capacity(128),
            points: Vec::with_capacity(128),
            bounds: [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY],
            base_width, px_per_unit, smoothing: 0, pressure: None, finished: false,
            predictor: Predictor::default(), kind: PenKind::Pressure, fountain: None,
        }
    }

    pub fn with_pen(mut self, kind: PenKind) -> Self {
        self.kind = kind;
        self.style.dash = (kind == PenKind::Dashed).then(Default::default);
        self.fountain = (kind == PenKind::Fountain).then(Box::default);
        self
    }

    pub fn styled(mut self, style: StrokeStyle) -> Self {
        self.style = style;
        self
    }

    pub fn smoothed(mut self, samples: usize) -> Self {
        self.smoothing = samples;
        self
    }

    pub fn points(&self) -> &[Point] { &self.points }
    pub fn into_points(self) -> std::sync::Arc<[Point]> { self.points.into() }
    pub fn px_per_unit(&self) -> f64 { self.px_per_unit }
    pub fn is_finished(&self) -> bool { self.finished }
    pub fn finish(&mut self) {
        self.finished = true;
        if !self.points.is_empty() {
            self.bounds = curve_bounds(&self.points, [0.0, 0.0]);
        }
    }

    pub fn redraw(&mut self, figure: Option<&Figure>) {
        self.points = figure.map(|figure| figure.points(self.base_width, self.px_per_unit)).unwrap_or_default();
        if let Some(dash) = &mut self.style.dash {
            dash.solid_from = match figure {
                Some(Figure::Arrow(_, tip)) => {
                    let [x, y] = tip.map(|v| (v / self.px_per_unit) as f32);
                    self.points.iter().position(|p| p.x == x && p.y == y).map(|i| i as u32)
                }
                _ => None,
            };
        }
        self.finish();
    }

    pub fn straightened_highlight(&self, recorded: bool) -> Option<Self> {
        let spot = |p: &Point| [p.x, p.y].map(|v| f64::from(v) * self.px_per_unit);
        let (from, to) = (spot(self.points.first()?), spot(self.points.last()?));
        if apart(from, to) <= 6.0 { return None; }
        let mut clean = Self::new(self.anchor.clone(), self.base_width, self.px_per_unit).styled(self.style);
        clean.redraw(Some(&ShapeKind::Line.between(from, to, false)));
        if recorded && self.points.len() > 2 {
            let (a, b) = (clean.points[0], clean.points[1]);
            let lengths = self.points.windows(2).map(|pair| apart(spot(&pair[0]), spot(&pair[1])));
            let total = lengths.clone().sum::<f64>();
            let mut travelled = 0.;
            clean.points.truncate(1);
            for length in lengths.take(self.points.len() - 2) {
                travelled += length;
                clean.points.push(crate::erase::lerp(a, b, travelled / total));
            }
            clean.points.push(b);
            clean.finish();
        }
        Some(clean)
    }

    pub fn straightened(&self) -> Option<Self> {
        let path: Vec<Spot> = self.points.iter().map(|p| [p.x, p.y].map(|v| f64::from(v) * self.px_per_unit)).collect();
        let figure = straighten(&path)?;
        let base_width = self.points.iter().map(|p| p.width).sum::<f32>() / self.points.len() as f32;
        let mut clean = Self::new(self.anchor.clone(), base_width, self.px_per_unit).styled(self.style);
        clean.redraw(Some(&figure));
        Some(clean)
    }

    pub fn push(&mut self, x: f32, y: f32, pressure: Option<f32>, t_us: u64) {
        if self.finished || !x.is_finite() || !y.is_finite() { return; }
        let pressure = pressure.filter(|p| p.is_finite() && self.style.kind == BrushKind::Pen)
            .map(|p| p.clamp(0.0, 1.0)).or(self.pressure);
        self.pressure = pressure;
        let px = self.px_per_unit;
        let xy = [f64::from(x) * px, f64::from(y) * px];
        self.predictor.update(xy, t_us);
        let floor = (0.75 / px) as f32;
        let floor = floor.max(self.base_width * 0.32);
        let width = match &mut self.fountain {
            Some(nib) => {
                nib.merge(x, y, &mut self.raw);
                nib.width(xy, t_us, pressure.unwrap_or(1.0), self.base_width, floor)
            }
            None if matches!(self.kind, PenKind::Ballpoint | PenKind::Dashed) => self.base_width,
            None => self.base_width * pressure.unwrap_or(1.0),
        };
        let point = Point { x, y, width };
        if self.fountain.is_none() && self.raw.last() == Some(&point) { return; }
        self.raw.push(point);
        let settled = if let Some(nib) = &mut self.fountain {
            nib.append(&self.raw, &mut self.points, px, floor, self.smoothing)
        } else {
            let start = self.raw.len().saturating_sub(self.smoothing + 1);
            self.points.truncate(start);
            self.points.extend((start..self.raw.len()).map(|i| smooth(&self.raw, i, self.smoothing)));
            start
        };
        for p in &self.points[settled..] {
            self.bounds[0] = self.bounds[0].min(p.x - p.width / 2.0);
            self.bounds[1] = self.bounds[1].min(p.y - p.width / 2.0);
            self.bounds[2] = self.bounds[2].max(p.x + p.width / 2.0);
            self.bounds[3] = self.bounds[3].max(p.y + p.width / 2.0);
        }
        let tail_bounds = tail_curve_bounds(&self.points, settled);
        for i in 0..2 {
            self.bounds[i] = self.bounds[i].min(tail_bounds[i]);
            self.bounds[i + 2] = self.bounds[i + 2].max(tail_bounds[i + 2]);
        }
    }

    pub fn prediction(&self, frame_interval_us: u64) -> Option<Point> {
        if frame_interval_us == 0 || self.finished { return None; }
        let last = *self.points.last()?;
        let px = self.px_per_unit;
        let [x, y] = self.predictor.predict(frame_interval_us)?.map(|v| (v / px) as f32);
        Some(Point { x, y, width: last.width })
    }

    pub fn live_mesh<'a>(&self, growing: &'a mut GrowingMesh, prediction_us: Option<u64>) -> &'a Mesh {
        let unchanging = match &self.fountain {
            Some(nib) => nib.unchanging(),
            None => self.points.len().saturating_sub(self.smoothing),
        };
        growing.follow(&self.points, unchanging, prediction_us.and_then(|us| self.prediction(us)), self.style.dash)
    }

    pub fn mesh(&self, target: &mut Mesh, prediction_us: Option<u64>) {
        self.mesh_ink(target, prediction_us, false);
    }

    pub fn mesh_ink(&self, target: &mut Mesh, prediction_us: Option<u64>, outlines_only: bool) {
        target.clear();
        if let Some(predicted) = prediction_us.and_then(|us| self.prediction(us)) {
            let mut points = self.points.clone();
            points.push(predicted);
            target.append_ink(&points, [0.0; 2], self.style.dash, outlines_only);
        } else {
            target.append_ink(&self.points, [0.0; 2], self.style.dash, outlines_only);
        }
    }
}

fn smooth(raw: &[Point], i: usize, samples: usize) -> Point {
    let reach = samples.min(i).min(raw.len() - 1 - i);
    if reach == 0 { return raw[i]; }
    let sigma = samples as f32 / 2.0;
    let (mut x, mut y, mut total) = (0.0, 0.0, 0.0);
    for offset in 0..=2 * reach {
        let p = raw[i - reach + offset];
        let d = offset as f32 - reach as f32;
        let weight = (-d * d / (2.0 * sigma * sigma)).exp();
        x += p.x * weight;
        y += p.y * weight;
        total += weight;
    }
    Point { x: x / total, y: y / total, width: raw[i].width }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shape::*;

    fn covers(mesh: &Mesh, p: [f32; 2]) -> bool {
        mesh.indices.as_chunks::<3>().0.iter().any(|triangle| {
            let v: Vec<_> = triangle.iter().map(|&i| {
                [mesh.vertices[i as usize * 2], mesh.vertices[i as usize * 2 + 1]]
            }).collect();
            let cross = |a: [f32; 2], b: [f32; 2]| {
                (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0])
            };
            let sides = [cross(v[0], v[1]), cross(v[1], v[2]), cross(v[2], v[0])];
            sides.iter().all(|&x| x >= -1e-5) || sides.iter().all(|&x| x <= 1e-5)
        })
    }

    #[test]
    fn right_and_sharp_turns_cover_the_polyline_near_the_join() {
        for degrees in [90.0_f32, 170.0] {
            let angle = degrees.to_radians();
            let mut stroke = Stroke::new(CanvasPos::default(), 1.0, 1.0);
            stroke.push(-10.0, 0.0, None, 0);
            stroke.push(0.0, 0.0, None, 10);
            stroke.push(10.0 * angle.cos(), 10.0 * angle.sin(), None, 20);
            let mut mesh = Mesh::default();
            stroke.mesh(&mut mesh, None);
            assert!(mesh.indices.iter().all(|&i| (i as usize) < mesh.vertices.len() / 2));
            for step in 0..=100 {
                let t = step as f32 / 100.0;
                for side in [-1.0, 1.0] {
                    for radius in [0.0, 0.25, 0.49] {
                        assert!(covers(&mesh, [-t, side * radius]), "incoming {degrees}: {t}");
                        assert!(covers(&mesh, [t * angle.cos() - side * radius * angle.sin(),
                            t * angle.sin() + side * radius * angle.cos()]), "outgoing {degrees}: {t}");
                    }
                }
            }
            for step in 0..360 {
                let theta = (step as f32).to_radians();
                assert!(covers(&mesh, [0.49 * theta.cos(), 0.49 * theta.sin()]));
            }
        }
    }

    fn two_wide_turn(degrees: f32) -> (Mesh, [[f32; 2]; 3]) {
        let angle = degrees.to_radians();
        let line = [[-10.0, 0.0], [0.0, 0.0], [10.0 * angle.cos(), 10.0 * angle.sin()]];
        let mut stroke = Stroke::new(CanvasPos::default(), 2.0, 1.0);
        for (t, [x, y]) in line.into_iter().enumerate() { stroke.push(x, y, None, t as u64); }
        let mut mesh = Mesh::default();
        stroke.mesh(&mut mesh, None);
        (mesh, line)
    }

    fn farthest_from_line(mesh: &Mesh, line: &[[f32; 2]]) -> f32 {
        mesh.vertices.as_chunks::<2>().0.iter().map(|&[x, y]| {
            line.windows(2).map(|pair| {
                let [a, b] = [pair[0], pair[1]];
                let d = [b[0] - a[0], b[1] - a[1]];
                let t = (((x - a[0]) * d[0] + (y - a[1]) * d[1]) / (d[0] * d[0] + d[1] * d[1])).clamp(0.0, 1.0);
                (x - a[0] - t * d[0]).hypot(y - a[1] - t * d[1])
            }).fold(f32::INFINITY, f32::min)
        }).fold(0.0, f32::max)
    }

    #[test]
    fn sharp_turns_stay_round_and_gentle_curves_keep_their_miter() {
        for degrees in [75.0_f32, 90.0, 119.0, 121.0, 170.0] {
            let (mesh, line) = two_wide_turn(degrees);
            let reach = farthest_from_line(&mesh, &line);
            assert!(reach <= 1.0 + 1e-4, "a {degrees}° turn pokes {reach} half-widths out");
        }
        let angle = 22.5_f32.to_radians();
        let (stroke, mesh) = meshed(&[[-10.0, 0.0], [0.0, 0.0], [10.0 * angle.cos(), 10.0 * angle.sin()]], 2.0);
        let strip = mesh.vertices.len() / 2 - 22;
        assert!(strip > 6, "a 22.5° turn curves through more than its three samples");
        assert_eq!(mesh.indices.len(), 3 * strip - 6 + 2 * 27, "a 22.5° turn joins without a fan");
        assert!(within(&mesh, stroke.bounds, 0.08), "a 22.5° curve pokes past {:?}", stroke.bounds);
    }

    fn meshed(line: &[[f32; 2]], width: f32) -> (Stroke, Mesh) {
        let mut stroke = Stroke::new(CanvasPos::default(), width, 1.0);
        for (t, &[x, y]) in line.iter().enumerate() { stroke.push(x, y, None, t as u64); }
        let mut mesh = Mesh::default();
        stroke.mesh(&mut mesh, None);
        (stroke, mesh)
    }

    fn outer_radius(mesh: &Mesh, degrees: f32) -> f32 {
        let ray = [degrees.to_radians().cos(), degrees.to_radians().sin()];
        let v = |i: u32| [mesh.vertices[i as usize * 2], mesh.vertices[i as usize * 2 + 1]];
        mesh.indices.as_chunks::<3>().0.iter().flat_map(|t| [(t[0], t[1]), (t[1], t[2]), (t[2], t[0])])
            .filter_map(|(a, b)| {
                let [a, b] = [v(a), v(b)];
                let e = [b[0] - a[0], b[1] - a[1]];
                let denominator = ray[0] * e[1] - ray[1] * e[0];
                if denominator.abs() < 1e-3 * e[0].hypot(e[1]) { return None; }
                let distance = (a[0] * e[1] - a[1] * e[0]) / denominator;
                let s = (a[0] * ray[1] - a[1] * ray[0]) / denominator;
                (distance > 0.0 && (0.0..=1.0).contains(&s)).then_some(distance)
            }).fold(0.0, f32::max)
    }

    fn spiral(turn_degrees: f32, steps: usize, radius: impl Fn(f32) -> f32) -> Vec<[f32; 2]> {
        (0..=steps).map(|i| {
            let theta = (i as f32 * turn_degrees).to_radians();
            [radius(theta) * theta.cos(), radius(theta) * theta.sin()]
        }).collect()
    }

    #[test]
    fn a_sparse_fast_circle_meshes_round_instead_of_as_a_polygon() {
        for (turn_deg, steps) in [(30.0_f32, 12), (45.0, 8), (60.0, 6)] {
            let samples = spiral(turn_deg, steps, |_| 100.0);
            let (stroke, mesh) = meshed(&samples, 2.0);
            for &sample in &samples {
                assert!(covers(&mesh, sample), "{turn_deg}° curve missed recorded sample {sample:?}");
            }
            let radii: Vec<f32> = (30..=330).map(|d| outer_radius(&mesh, d as f32)).collect();
            let spread = radii.iter().fold(0.0, |m: f32, &r| m.max(r))
                - radii.iter().fold(f32::INFINITY, |m, &r| m.min(r));
            let interior_radii: Vec<f32> = (turn_deg as i32..=(360 - turn_deg as i32))
                .map(|d| outer_radius(&mesh, d as f32))
                .collect();
            let interior_spread = interior_radii.iter().fold(0.0, |m: f32, &r| m.max(r))
                - interior_radii.iter().fold(f32::INFINITY, |m, &r| m.min(r));
            let max_spread = if turn_deg <= 30.0 { 1.0 } else if turn_deg <= 45.0 { 3.5 } else { 9.0 };
            let max_interior = if turn_deg <= 30.0 { 1.0 } else if turn_deg <= 45.0 { 1.5 } else { 3.0 };
            assert!(spread < max_spread, "{turn_deg}° circle wanders {spread} units");
            assert!(interior_spread < max_interior, "{turn_deg}° interior circle wanders {interior_spread} units");
            assert!(within(&mesh, stroke.bounds, 0.08), "{turn_deg}° circle escaped {:?}", stroke.bounds);
        }
    }

    #[test]
    fn unequally_spaced_points_have_no_cusps_or_overshoots() {
        let samples = [[0.0_f32, 0.0], [1.0, 0.0], [60.0, 30.0], [61.0, 31.0]];
        let (stroke, mesh) = meshed(&samples, 2.0);
        assert!(within(&mesh, stroke.bounds, 0.08), "escaped {:?}", stroke.bounds);
        for &sample in &samples {
            assert!(covers(&mesh, sample), "missed sample {sample:?}");
        }
        assert!(farthest_from_line(&mesh, &samples) <= 4.0, "centripetal spline overshot between segments");
    }

    #[test]
    fn a_sparse_fast_spiral_has_no_kinks_between_samples() {
        let (_, mesh) = meshed(&spiral(35.0, 20, |theta| 40.0 + 10.0 * theta / std::f32::consts::PI), 2.0);
        let kink = (30..=330).map(|d| {
            let d = d as f32;
            (outer_radius(&mesh, d + 1.0) - 2.0 * outer_radius(&mesh, d) + outer_radius(&mesh, d - 1.0)).abs()
        }).fold(0.0, f32::max);
        assert!(kink < 0.15, "the outer edge bends {kink} units within two degrees");
    }

    fn within(mesh: &Mesh, bounds: [f32; 4], slack: f32) -> bool {
        mesh.vertices.as_chunks::<2>().0.iter().all(|&[x, y]| {
            x >= bounds[0] - slack && y >= bounds[1] - slack && x <= bounds[2] + slack && y <= bounds[3] + slack
        })
    }

    #[test]
    fn sharp_corners_stay_crisp_and_never_overshoot_their_bounds() {
        let square = [[0.0, 0.0], [20.0, 0.0], [40.0, 0.0], [40.0, 20.0], [40.0, 40.0], [20.0, 40.0],
            [0.0, 40.0], [0.0, 20.0], [0.0, 1.0]];
        let v_turn = [[0.0, 0.0], [20.0, 2.0], [40.0, 4.0], [20.0, 6.0], [0.0, 8.0]];
        let near_corner = [[0.0, 0.0], [20.0, 0.0], [35.0, 12.0], [35.0, 30.0]];
        for line in [&square[..], &v_turn, &near_corner] {
            let (stroke, mesh) = meshed(line, 2.0);
            assert!(within(&mesh, stroke.bounds, 0.08), "{line:?} pokes past {:?}", stroke.bounds);
        }
        for line in [&square[..], &v_turn] {
            assert!(farthest_from_line(&meshed(line, 2.0).1, line) <= 1.0 + 1e-4, "{line:?} bulges off its corners");
        }
        let (_, mesh) = meshed(&square, 2.0);
        for corner in [[40.0, 0.0], [40.0, 40.0], [0.0, 40.0]] {
            for step in 0..360 {
                let theta = (step as f32).to_radians();
                assert!(covers(&mesh, [corner[0] + 0.98 * theta.cos(), corner[1] + 0.98 * theta.sin()]));
            }
        }
    }

    #[test]
    fn curves_stay_inside_their_bounds_and_straight_or_dense_ink_adds_no_vertices() {
        for line in [spiral(30.0, 12, |_| 100.0), spiral(35.0, 20, |theta| 40.0 + 10.0 * theta)] {
            let (stroke, mesh) = meshed(&line, 2.0);
            assert!(within(&mesh, stroke.bounds, 0.08), "a curve pokes past {:?}", stroke.bounds);
        }
        let straight: Vec<_> = [0.0, 1.0, 3.0, 7.0, 30.0, 31.0, 100.0].map(|x| [x, x * 0.5]).into();
        let dense = spiral(1.0, 359, |_| 100.0);
        for line in [straight, dense] {
            let (_, mesh) = meshed(&line, 3.0);
            assert_eq!(mesh.vertices.len() / 2, 2 * line.len() + 22, "{} samples", line.len());
        }
    }

    #[test]
    fn repeated_points_make_a_disc_or_a_finite_strip() {
        let mut stroke = Stroke::new(CanvasPos::default(), 2.0, 1.0);
        stroke.push(0.0, 0.0, None, 0);
        stroke.push(0.0, 0.0, None, 1);
        let mut mesh = Mesh::default();
        stroke.mesh(&mut mesh, None);
        assert!(!mesh.indices.is_empty());
        stroke.push(10.0, 0.0, None, 2);
        stroke.mesh(&mut mesh, None);
        assert!(mesh.vertices.iter().all(|v| v.is_finite()));
        assert!(mesh.indices.iter().all(|&i| (i as usize) < mesh.vertices.len() / 2));
    }

    #[test]
    fn pressure_and_constant_width_mesh_and_bounds() {
        let mut stroke = Stroke::new(CanvasPos::default(), 4.0, 1.0);
        stroke.push(0.0, 0.0, Some(0.5), 0);
        stroke.push(10.0, 0.0, Some(1.0), 10);
        assert_eq!(stroke.points()[0].width, 2.0);
        assert_eq!(stroke.points()[1].width, 4.0);
        assert_eq!(stroke.bounds, [-1.0, -2.0, 12.0, 2.0]);
        let mut mesh = Mesh::default();
        stroke.mesh(&mut mesh, None);
        assert_eq!(&mesh.vertices[..8], &[0.0, -1.0, 0.0, 1.0, 10.0, -2.0, 10.0, 2.0]);
        assert_eq!(mesh.indices.len(), 60);
        stroke.push(20.0, 0.0, None, 20);
        assert_eq!(stroke.points()[2].width, 4.0);
        let mut light = Stroke::new(CanvasPos::default(), 4.0, 1.0);
        light.push(0.0, 0.0, Some(0.25), 0);
        light.push(10.0, 0.0, None, 10);
        assert_eq!(light.points()[1].width, 1.0, "a sample without pressure keeps the last pressure");
        let mut mouse = Stroke::new(CanvasPos::default(), 4.0, 1.0);
        mouse.push(0.0, 0.0, None, 0);
        mouse.push(10.0, 0.0, None, 10);
        assert!(mouse.points().iter().all(|p| p.width == 4.0));
    }

    #[test]
    fn long_stroke_grows_and_finished_ink_is_immutable() {
        let mut stroke = Stroke::new(CanvasPos::default(), 2.0, 1.0);
        for i in 0..10_000 { stroke.push(i as f32, 0.0, None, i); }
        assert_eq!(stroke.points().len(), 10_000);
        stroke.finish();
        let bounds = stroke.bounds;
        stroke.push(20_000.0, 0.0, None, 20_000);
        assert_eq!(stroke.points().len(), 10_000);
        assert_eq!(stroke.bounds, bounds);
        let mut mesh = Mesh::default();
        stroke.mesh(&mut mesh, None);
        assert_eq!(mesh.indices.len(), 9999 * 6 + 54);
        assert!(mesh.indices.iter().all(|i| (*i as usize) < mesh.vertices.len() / 2));
        let ptr = mesh.vertices.as_ptr();
        stroke.mesh(&mut mesh, None);
        assert_eq!(ptr, mesh.vertices.as_ptr());
    }

    #[test]
    fn prediction_runs_ahead_in_pixels_is_temporary_and_ends_with_the_stroke() {
        let mut stroke = Stroke::new(CanvasPos::default(), 0.03, 100.0);
        for i in 0..30u64 { stroke.push(i as f32 * 0.04, 0.0, None, i * 4000); }
        let last = stroke.points().last().unwrap().x;
        let predicted = stroke.prediction(16_000).unwrap();
        assert!((predicted.x - (last + 0.16)).abs() < 0.005, "{predicted:?}");
        let mut mesh = Mesh::default();
        stroke.mesh(&mut mesh, Some(16_000));
        assert_eq!(stroke.points().len(), 30);
        assert!(covers(&mesh, [last + 0.15, 0.0]));
        stroke.mesh(&mut mesh, None);
        assert!(!covers(&mesh, [last + 0.15, 0.0]));
        stroke.finish();
        assert!(stroke.prediction(16_000).is_none());
    }

    #[test]
    fn highlighter_ignores_pressure_and_keeps_its_full_width() {
        let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Highlight, color: DEFAULT_HIGHLIGHTER_COLOR };
        let mut stroke = Stroke::new(CanvasPos::default(), 20.0, 1.0).styled(style);
        stroke.push(0.0, 0.0, Some(0.1), 0);
        stroke.push(10.0, 0.0, Some(0.5), 10);
        stroke.push(20.0, 0.0, None, 20);
        assert!(stroke.points().iter().all(|p| p.width == 20.0), "{:?}", stroke.points());
        assert_eq!(stroke.bounds, [-10.0, -10.0, 30.0, 10.0]);
    }

    #[test]
    fn prediction_is_the_same_on_screen_for_every_width() {
        let zoom = 2.0;
        let mut expected = None;
        for width_px in [1.5_f32, 3.0, 8.0, 20.0, 40.0] {
            let mut stroke = Stroke::new(CanvasPos::default(), width_px / zoom as f32, zoom);
            for i in 0..30u64 { stroke.push(i as f32 * 0.5, 0.0, None, i * 4000); }
            let predicted = stroke.prediction(16_000).unwrap();
            let ahead_px = f64::from(predicted.x - stroke.points().last().unwrap().x) * zoom;
            assert!(ahead_px > 1.0, "{width_px}: {ahead_px}");
            let first = *expected.get_or_insert(ahead_px);
            assert!((ahead_px - first).abs() < 1e-3, "{width_px}: {ahead_px} != {first}");
        }
    }

    fn contour_slices(mesh: &Mesh) -> Vec<&[[f32; 2]]> {
        let pts = mesh.outline_points.as_chunks::<2>().0;
        let mut out = Vec::with_capacity(mesh.outline_counts.len());
        let mut idx = 0usize;
        for &count in &mesh.outline_counts {
            let next = idx + count as usize;
            out.push(&pts[idx..next]);
            idx = next;
        }
        assert_eq!(idx, pts.len());
        out
    }

    fn signed_area(poly: &[[f32; 2]]) -> f32 {
        poly.iter().enumerate().map(|(i, a)| {
            let b = poly[(i + 1) % poly.len()];
            a[0] * b[1] - b[0] * a[1]
        }).sum::<f32>() * 0.5
    }

    #[test]
    fn outline_contours_stay_clockwise_for_dots_curves_and_tight_hairpins() {
        let (_, dot) = meshed(&[[5.0, 7.0]], 4.0);
        let dot_polys = contour_slices(&dot);
        assert_eq!(dot_polys.len(), 1);
        assert_eq!(dot_polys[0].len(), 18);
        assert!(signed_area(dot_polys[0]) > 10.0);

        let circle = spiral(25.0, 14, |_| 100.0);
        let (stroke, smooth) = meshed(&circle, 3.0);
        let smooth_polys = contour_slices(&smooth);
        assert_eq!(smooth_polys.len(), 1);
        assert!(signed_area(smooth_polys[0]) > 0.0);
        for &[x, y] in smooth_polys[0] {
            assert!(
                x >= stroke.bounds[0] - 0.08 && y >= stroke.bounds[1] - 0.08
                    && x <= stroke.bounds[2] + 0.08 && y <= stroke.bounds[3] + 0.08,
                "outline point ({x}, {y}) escaped {:?}",
                stroke.bounds
            );
        }

        let mut hairpin = Vec::new();
        for i in 0..=20 {
            hairpin.push([i as f32 * 0.5, 0.0]);
        }
        for i in 1..=20 {
            hairpin.push([10.0 - i as f32 * 0.5, 0.5]);
        }
        let (_, hp_mesh) = meshed(&hairpin, 20.0);
        let hp_polys = contour_slices(&hp_mesh);
        assert!(hp_polys.len() >= 2, "tight U-turn splits cleanly instead of bowing inside out");
        for poly in hp_polys {
            assert!(signed_area(poly) > 0.0, "contour had non-positive signed area: {}", signed_area(poly));
        }
    }
}
