use crate::coords::CanvasPos;
use crate::predictor::Predictor;

pub const PEN_WIDTH_PX: f32 = 3.0;
pub const HIGHLIGHTER_WIDTH_PX: f32 = 20.0;
pub const DEFAULT_PEN_COLOR: u32 = 0xFF20_2020;
pub const DEFAULT_HIGHLIGHTER_COLOR: u32 = 0xFFF5_C518;

/// Joins turning this much or more are round; gentler ones keep a miter within 1.08 half-widths.
/// One degree under 45° so float error cannot leave a 45° turn mitered.
const ROUND_JOIN_TURN: f32 = 44.0_f32.to_radians();
/// Corners turning this much or more split the spline so sharp turns stay crisp without overshoot.
const SHARP_CORNER_TURN: f32 = 75.0_f32.to_radians();
/// A curved piece strays at most this fraction of the stroke width from its true curve.
const CURVE_TOLERANCE: f32 = 0.02;
/// A gentle turn never splits into more pieces than one per this much turning.
const CURVE_STEP_TURN: f32 = 2.0_f32.to_radians();
const MAX_CURVE_PIECES: u32 = 24;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BrushKind {
    Pen,
    Highlight,
}

/// How a stroke is painted: its brush and its opaque ARGB color.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StrokeStyle {
    pub kind: BrushKind,
    pub color: u32,
}

impl StrokeStyle {
    pub const DEFAULT_PEN: Self = Self { kind: BrushKind::Pen, color: DEFAULT_PEN_COLOR };
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Point {
    pub x: f32,
    pub y: f32,
    pub width: f32,
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct MeshMark {
    pub(crate) index_start: usize,
    pub(crate) vertex_start: usize,
    pub(crate) outline_start: usize,
    pub(crate) outline_point_start: usize,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Mesh {
    pub vertices: Vec<f32>,
    pub indices: Vec<u32>,
    pub outline_points: Vec<f32>,
    pub outline_counts: Vec<u32>,
}

impl Mesh {
    pub fn clear(&mut self) {
        self.vertices.clear();
        self.indices.clear();
        self.outline_points.clear();
        self.outline_counts.clear();
    }

    pub(crate) fn mark(&self) -> MeshMark {
        MeshMark {
            index_start: self.indices.len(),
            vertex_start: self.vertices.len() / 2,
            outline_start: self.outline_counts.len(),
            outline_point_start: self.outline_points.len(),
        }
    }

    fn vertex(&mut self, x: f32, y: f32) -> u32 {
        let index = u32::try_from(self.vertices.len() / 2).expect("mesh too large");
        self.vertices.extend_from_slice(&[x, y]);
        index
    }

    fn edges(&mut self, p: Point, normal: [f32; 2], offset: [f32; 2]) -> u32 {
        let start = self.vertex(p.x + offset[0] - normal[0], p.y + offset[1] - normal[1]);
        self.vertex(p.x + offset[0] + normal[0], p.y + offset[1] + normal[1]);
        start
    }

    fn fan(&mut self, p: Point, offset: [f32; 2], start: f32, angle: f32) {
        let steps = (angle.abs() / (std::f32::consts::PI / 9.0)).ceil().max(2.0) as u32;
        let center = self.vertex(p.x + offset[0], p.y + offset[1]);
        for i in 0..=steps {
            let theta = start + angle * i as f32 / steps as f32;
            self.vertex(p.x + offset[0] + theta.cos() * p.width / 2.0,
                p.y + offset[1] + theta.sin() * p.width / 2.0);
            if i > 0 { self.indices.extend_from_slice(&[center, center + i, center + i + 1]); }
        }
    }

    pub fn append_points(&mut self, points: &[Point], offset: [f32; 2]) {
        let mut unique = Vec::<Point>::with_capacity(points.len());
        for &p in points {
            if unique.last().is_some_and(|last| last.x == p.x && last.y == p.y) {
                *unique.last_mut().unwrap() = p;
            } else { unique.push(p); }
        }
        let curve = curved(&unique);
        let points = curve.as_slice();
        let Some(&first) = points.first() else { return; };
        if points.len() == 1 {
            self.fan(first, offset, 0.0, std::f32::consts::TAU);
            self.append_single_outline(first, offset);
            return;
        }
        let normals: Vec<_> = points.windows(2).map(|pair| {
            let dx = pair[1].x - pair[0].x;
            let dy = pair[1].y - pair[0].y;
            let length = dx.hypot(dy);
            [-dy / length, dx / length]
        }).collect();
        let mut previous = self.edges(first,
            normals[0].map(|n| n * first.width / 2.0), offset);
        let miter_above = (ROUND_JOIN_TURN / 2.0).cos();
        for i in 1..points.len() {
            let p = points[i];
            let incoming = normals[i - 1];
            let mut outgoing = None;
            let normal = if i < normals.len() {
                let next = normals[i];
                let sum = [incoming[0] + next[0], incoming[1] + next[1]];
                let length = sum[0].hypot(sum[1]);
                let cosine = length / 2.0;
                if cosine > miter_above {
                    sum.map(|n| n / length * p.width / 2.0 / cosine)
                } else {
                    outgoing = Some(next);
                    incoming.map(|n| n * p.width / 2.0)
                }
            } else { incoming.map(|n| n * p.width / 2.0) };
            let current = self.edges(p, normal, offset);
            self.indices.extend_from_slice(&[previous, previous + 1, current,
                previous + 1, current + 1, current]);
            previous = current;
            if let Some(next) = outgoing {
                let turn = (incoming[0] * next[1] - incoming[1] * next[0])
                    .atan2(incoming[0] * next[0] + incoming[1] * next[1]);
                let side = if turn >= 0.0 { -1.0 } else { 1.0 };
                self.fan(p, offset, (incoming[1] * side).atan2(incoming[0] * side), turn);
                previous = self.edges(p, next.map(|n| n * p.width / 2.0), offset);
            }
        }
        self.fan(first, offset, normals[0][1].atan2(normals[0][0]), std::f32::consts::PI);
        let last = *points.last().unwrap();
        let normal = *normals.last().unwrap();
        self.fan(last, offset, (-normal[1]).atan2(-normal[0]), std::f32::consts::PI);
        self.append_strip_outline(points, &normals, offset);
    }

    fn append_single_outline(&mut self, center: Point, offset: [f32; 2]) {
        let radius = center.width / 2.0;
        let cx = center.x + offset[0];
        let cy = center.y + offset[1];
        for i in 0..18 {
            let theta = std::f32::consts::TAU * i as f32 / 18.0;
            self.outline_points.extend_from_slice(&[cx + theta.cos() * radius, cy + theta.sin() * radius]);
        }
        self.outline_counts.push(18);
    }

    fn push_outline_arc(&mut self, center: Point, offset: [f32; 2], start: f32, angle: f32, steps: u32) {
        let radius = center.width / 2.0;
        let cx = center.x + offset[0];
        let cy = center.y + offset[1];
        for i in 1..steps {
            let theta = start + angle * i as f32 / steps as f32;
            self.outline_points.extend_from_slice(&[cx + theta.cos() * radius, cy + theta.sin() * radius]);
        }
    }

    fn flush_outline_strip(
        &mut self,
        start: (Point, [f32; 2]),
        end: (Point, [f32; 2]),
        left: &[[f32; 2]],
        right: &[[f32; 2]],
        offset: [f32; 2],
    ) {
        if left.len() < 2 || right.len() < 2 {
            return;
        }
        let (start_point, start_normal) = start;
        let (end_point, end_normal) = end;
        let before = self.outline_points.len() / 2;
        for &[x, y] in left {
            self.outline_points.extend_from_slice(&[x, y]);
        }
        self.push_outline_arc(
            end_point,
            offset,
            (-end_normal[1]).atan2(-end_normal[0]),
            std::f32::consts::PI,
            9,
        );
        for &[x, y] in right.iter().rev() {
            self.outline_points.extend_from_slice(&[x, y]);
        }
        self.push_outline_arc(
            start_point,
            offset,
            start_normal[1].atan2(start_normal[0]),
            std::f32::consts::PI,
            9,
        );
        let count = self.outline_points.len() / 2 - before;
        self.outline_counts.push(u32::try_from(count).expect("outline too large"));
    }

    fn append_strip_outline(&mut self, points: &[Point], normals: &[[f32; 2]], offset: [f32; 2]) {
        let miter_above = (ROUND_JOIN_TURN / 2.0).cos();
        let edge_pair = |p: Point, normal: [f32; 2]| -> ([f32; 2], [f32; 2]) {
            (
                [p.x + offset[0] - normal[0], p.y + offset[1] - normal[1]],
                [p.x + offset[0] + normal[0], p.y + offset[1] + normal[1]],
            )
        };
        let mut strip_start = 0usize;
        let (l0, r0) = edge_pair(points[0], normals[0].map(|n| n * points[0].width / 2.0));
        let mut left = vec![l0];
        let mut right = vec![r0];
        for i in 1..points.len() - 1 {
            let p = points[i];
            let incoming = normals[i - 1];
            let next = normals[i];
            let dir_in = [incoming[1], -incoming[0]];
            let sum = [incoming[0] + next[0], incoming[1] + next[1]];
            let length = sum[0].hypot(sum[1]);
            let cosine = length / 2.0;
            let mut keep_strip = false;
            if cosine > miter_above {
                let miter = sum.map(|n| n / length * (p.width / 2.0) / cosine);
                let (cand_l, cand_r) = edge_pair(p, miter);
                let prev_l = *left.last().unwrap();
                let prev_r = *right.last().unwrap();
                let left_adv = (cand_l[0] - prev_l[0]) * dir_in[0] + (cand_l[1] - prev_l[1]) * dir_in[1];
                let right_adv = (cand_r[0] - prev_r[0]) * dir_in[0] + (cand_r[1] - prev_r[1]) * dir_in[1];
                let next_len = (points[i + 1].x - p.x).hypot(points[i + 1].y - p.y);
                let sin_half = (1.0 - cosine * cosine).max(0.0).sqrt();
                let retreat = (p.width / 2.0) * sin_half / cosine;
                if left_adv > 0.0 && right_adv > 0.0 && retreat < next_len * 0.85 {
                    left.push(cand_l);
                    right.push(cand_r);
                    keep_strip = true;
                }
            }
            if !keep_strip {
                let (end_l, end_r) = edge_pair(p, incoming.map(|n| n * p.width / 2.0));
                left.push(end_l);
                right.push(end_r);
                self.flush_outline_strip(
                    (points[strip_start], normals[strip_start]),
                    (p, incoming),
                    &left,
                    &right,
                    offset,
                );
                left.clear();
                right.clear();
                strip_start = i;
                let (start_l, start_r) = edge_pair(p, next.map(|n| n * p.width / 2.0));
                left.push(start_l);
                right.push(start_r);
            }
        }
        let last_idx = points.len() - 1;
        let last = points[last_idx];
        let end_normal = normals[last_idx - 1];
        let (end_l, end_r) = edge_pair(last, end_normal.map(|n| n * last.width / 2.0));
        left.push(end_l);
        right.push(end_r);
        self.flush_outline_strip(
            (points[strip_start], normals[strip_start]),
            (last, end_normal),
            &left,
            &right,
            offset,
        );
    }

}

fn dedup_points(points: &[Point]) -> Vec<Point> {
    let mut unique = Vec::with_capacity(points.len());
    for &p in points {
        if unique.last().is_some_and(|last: &Point| last.x == p.x && last.y == p.y) {
            *unique.last_mut().unwrap() = p;
        } else {
            unique.push(p);
        }
    }
    unique
}

fn turn_angle(before: Point, vertex: Point, after: Point) -> f32 {
    let incoming = [vertex.x - before.x, vertex.y - before.y];
    let outgoing = [after.x - vertex.x, after.y - vertex.y];
    (incoming[0] * outgoing[1] - incoming[1] * outgoing[0])
        .atan2(incoming[0] * outgoing[0] + incoming[1] * outgoing[1])
        .abs()
}

fn catmull_rom_point(p0: Point, p1: Point, p2: Point, p3: Point, knots: [f32; 4], u: f32) -> Point {
    let [t0, t1, t2, t3] = knots;
    let mix = |a: [f32; 2], b: [f32; 2], ta: f32, tb: f32| -> [f32; 2] {
        let span = tb - ta;
        if span <= 1e-6 {
            return a;
        }
        let w = (tb - u) / span;
        [w * a[0] + (1.0 - w) * b[0], w * a[1] + (1.0 - w) * b[1]]
    };
    let a1 = mix([p0.x, p0.y], [p1.x, p1.y], t0, t1);
    let a2 = mix([p1.x, p1.y], [p2.x, p2.y], t1, t2);
    let a3 = mix([p2.x, p2.y], [p3.x, p3.y], t2, t3);
    let b1 = mix(a1, a2, t0, t2);
    let b2 = mix(a2, a3, t1, t3);
    let c = mix(b1, b2, t1, t2);
    let alpha = if t2 > t1 { (u - t1) / (t2 - t1) } else { 0.0 };
    Point {
        x: c[0],
        y: c[1],
        width: p1.width + (p2.width - p1.width) * alpha,
    }
}

fn chord_deviation(p: Point, a: Point, b: Point) -> f32 {
    let dx = b.x - a.x;
    let dy = b.y - a.y;
    let len = dx.hypot(dy);
    if len <= 1e-6 {
        return 0.0;
    }
    ((p.x - a.x) * dy - (p.y - a.y) * dx).abs() / len
}

fn span_turn(points: &[Point], idx: usize) -> f32 {
    if idx > 0 && idx + 1 < points.len() {
        turn_angle(points[idx - 1], points[idx], points[idx + 1])
    } else {
        0.0
    }
}

fn push_catmull_span(
    chain: &[Point],
    j: usize,
    push: &mut impl FnMut(Point),
) {
    let p1 = chain[j];
    let p2 = chain[j + 1];
    let p0 = if j == 0 {
        Point { x: 2.0 * p1.x - p2.x, y: 2.0 * p1.y - p2.y, width: p1.width }
    } else {
        chain[j - 1]
    };
    let p3 = if j + 2 >= chain.len() {
        Point { x: 2.0 * p2.x - p1.x, y: 2.0 * p2.y - p1.y, width: p2.width }
    } else {
        chain[j + 2]
    };
    let knot = |t_prev: f32, a: Point, b: Point| -> f32 {
        t_prev + (b.x - a.x).hypot(b.y - a.y).sqrt()
    };
    let t0 = 0.0_f32;
    let t1 = knot(t0, p0, p1);
    let t2 = knot(t1, p1, p2);
    let t3 = knot(t2, p2, p3);
    let knots = [t0, t1, t2, t3];
    let avg_width = (0.5 * (p1.width + p2.width)).max(1e-6);
    let turn = span_turn(chain, j).max(span_turn(chain, j + 1));
    let bend = [0.25_f32, 0.5, 0.75]
        .into_iter()
        .map(|s| chord_deviation(catmull_rom_point(p0, p1, p2, p3, knots, t1 + s * (t2 - t1)), p1, p2))
        .fold(0.0, f32::max);
    let mut pieces = if bend <= 1e-4 * avg_width {
        1
    } else {
        ((bend / (CURVE_TOLERANCE * avg_width)).sqrt().ceil() as u32)
            .min(((turn / CURVE_STEP_TURN).ceil() as u32).max(1))
            .min(MAX_CURVE_PIECES)
    };
    if pieces <= 1 || t2 <= t1 {
        pieces = 1;
    }
    push(p1);
    for k in 1..pieces {
        let u = t1 + (t2 - t1) * (k as f32 / pieces as f32);
        push(catmull_rom_point(p0, p1, p2, p3, knots, u));
    }
    push(p2);
}

fn union_point_bounds(bounds: &mut [f32; 4], p: Point, offset: [f32; 2]) {
    bounds[0] = bounds[0].min(p.x - p.width / 2.0 + offset[0]);
    bounds[1] = bounds[1].min(p.y - p.width / 2.0 + offset[1]);
    bounds[2] = bounds[2].max(p.x + p.width / 2.0 + offset[0]);
    bounds[3] = bounds[3].max(p.y + p.width / 2.0 + offset[1]);
}

/// Interpolates smooth chains through every recorded sample with centripetal Catmull-Rom (`alpha = 0.5`),
/// splitting at sharp corners so corners keep exact straight approaches and zero overshoot. Straight spans
/// and dense curves add zero intermediate vertices.
fn curved(points: &[Point]) -> Vec<Point> {
    let unique = dedup_points(points);
    if unique.len() < 3 {
        return unique;
    }
    let mut curve = Vec::with_capacity(unique.len());
    let mut push = |p: Point| {
        if curve.last().is_none_or(|last: &Point| last.x != p.x || last.y != p.y) {
            curve.push(p);
        }
    };
    let mut start = 0usize;
    while start < unique.len() {
        let mut end = start + 1;
        while end + 1 < unique.len() {
            if turn_angle(unique[end - 1], unique[end], unique[end + 1]) + 1e-5 >= SHARP_CORNER_TURN {
                break;
            }
            end += 1;
        }
        let end = end.min(unique.len() - 1);
        let chain = &unique[start..=end];
        if chain.len() < 3 {
            for &p in chain {
                push(p);
            }
        } else {
            for j in 0..chain.len() - 1 {
                push_catmull_span(chain, j, &mut push);
            }
        }
        if end == unique.len() - 1 {
            break;
        }
        start = end;
    }
    curve
}

pub(crate) fn curve_bounds(points: &[Point], offset: [f32; 2]) -> [f32; 4] {
    let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
    for p in curved(points) {
        union_point_bounds(&mut bounds, p, offset);
    }
    bounds
}

fn tail_curve_bounds(points: &[Point], settled: usize) -> [f32; 4] {
    if points.len() <= 32 {
        return curve_bounds(points, [0.0, 0.0]);
    }
    let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
    let want_from = settled.saturating_sub(2);
    let mut chain_start = want_from;
    while chain_start > 0 {
        if chain_start + 1 < points.len()
            && turn_angle(points[chain_start - 1], points[chain_start], points[chain_start + 1]) + 1e-5
                >= SHARP_CORNER_TURN
        {
            break;
        }
        if want_from - chain_start >= 4 {
            // Only the 2 samples left of want_from are needed unless a sharp corner split closer.
            break;
        }
        chain_start -= 1;
    }
    let slice = dedup_points(&points[chain_start..]);
    if slice.len() >= 3 {
        let mut pos = 0usize;
        while pos < slice.len() {
            let mut end = pos + 1;
            while end + 1 < slice.len() {
                if turn_angle(slice[end - 1], slice[end], slice[end + 1]) + 1e-5 >= SHARP_CORNER_TURN {
                    break;
                }
                end += 1;
            }
            let end = end.min(slice.len() - 1);
            let chain = &slice[pos..=end];
            if chain.len() >= 3 {
                let first_span = if chain_start + pos == 0 {
                    0
                } else {
                    (want_from.saturating_sub(chain_start + pos)).min(chain.len() - 1)
                };
                for j in first_span..chain.len() - 1 {
                    push_catmull_span(chain, j, &mut |p| union_point_bounds(&mut bounds, p, [0.0, 0.0]));
                }
            }
            if end == slice.len() - 1 {
                break;
            }
            pos = end;
        }
    }
    for &p in &points[want_from..] {
        union_point_bounds(&mut bounds, p, [0.0, 0.0]);
    }
    bounds
}

/// Samples on each side of a point that full smoothing strength averages over.
pub const MAX_SMOOTHING: usize = 8;

#[derive(Debug)]
pub struct Stroke {
    pub anchor: CanvasPos,
    pub style: StrokeStyle,
    raw: Vec<Point>,
    points: Vec<Point>,
    pub bounds: [f32; 4],
    base_width: f32,
    /// Screen pixels per local unit when the stroke started; the predictor works in pixels.
    px_per_unit: f64,
    smoothing: usize,
    pressure: Option<f32>,
    finished: bool,
    predictor: Predictor,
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
            predictor: Predictor::default(),
        }
    }

    pub fn styled(mut self, style: StrokeStyle) -> Self {
        self.style = style;
        self
    }

    /// Averages each point with up to `samples` raw neighbors per side. The window shrinks
    /// near both ends, so the endpoints stay on their raw samples while the pen moves.
    pub fn smoothed(mut self, samples: usize) -> Self {
        self.smoothing = samples;
        self
    }

    pub fn points(&self) -> &[Point] { &self.points }
    pub(crate) fn into_points(self) -> std::sync::Arc<[Point]> { self.points.into() }
    pub(crate) fn px_per_unit(&self) -> f64 { self.px_per_unit }
    pub fn is_finished(&self) -> bool { self.finished }
    pub fn finish(&mut self) {
        self.finished = true;
        if !self.points.is_empty() {
            self.bounds = curve_bounds(&self.points, [0.0, 0.0]);
        }
    }

    pub fn push(&mut self, x: f32, y: f32, pressure: Option<f32>, t_us: u64) {
        if self.finished || !x.is_finite() || !y.is_finite() { return; }
        let pressure = pressure.filter(|p| p.is_finite() && self.style.kind == BrushKind::Pen)
            .map(|p| p.clamp(0.0, 1.0)).or(self.pressure);
        self.pressure = pressure;
        let width = self.base_width * pressure.unwrap_or(1.0);
        let point = Point { x, y, width };
        let px = self.px_per_unit;
        self.predictor.update([f64::from(x) * px, f64::from(y) * px], t_us);
        if self.raw.last() == Some(&point) { return; }
        self.raw.push(point);
        let settled = self.raw.len().saturating_sub(self.smoothing + 1);
        self.points.truncate(settled);
        for i in settled..self.raw.len() {
            let p = smooth(&self.raw, i, self.smoothing);
            self.bounds[0] = self.bounds[0].min(p.x - p.width / 2.0);
            self.bounds[1] = self.bounds[1].min(p.y - p.width / 2.0);
            self.bounds[2] = self.bounds[2].max(p.x + p.width / 2.0);
            self.bounds[3] = self.bounds[3].max(p.y + p.width / 2.0);
            self.points.push(p);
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

    pub fn mesh(&self, target: &mut Mesh, prediction_us: Option<u64>) {
        target.clear();
        if let Some(predicted) = prediction_us.and_then(|us| self.prediction(us)) {
            let mut points = self.points.clone();
            points.push(predicted);
            target.append_points(&points, [0.0; 2]);
        } else {
            target.append_points(&self.points, [0.0; 2]);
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
        let style = StrokeStyle { kind: BrushKind::Highlight, color: DEFAULT_HIGHLIGHTER_COLOR };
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
