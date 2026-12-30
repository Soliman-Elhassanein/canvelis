use std::ops::Range;

use crate::stroke::Point;

mod growing;
pub use growing::GrowingMesh;

const ROUND_JOIN_TURN: f32 = 44.0_f32.to_radians();
const SHARP_CORNER_TURN: f32 = 75.0_f32.to_radians();
const CURVE_TOLERANCE: f32 = 0.02;
const CURVE_STEP_TURN: f32 = 2.0_f32.to_radians();
const MAX_CURVE_PIECES: u32 = 24;

#[derive(Clone, Copy, Debug, Default)]
pub struct MeshMark {
    pub index_start: usize,
    pub vertex_start: usize,
    pub outline_start: usize,
    pub outline_point_start: usize,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Mesh {
    pub vertices: Vec<f32>,
    pub indices: Vec<u32>,
    pub outline_points: Vec<f32>,
    pub outline_counts: Vec<u32>,
}

#[derive(Clone, Debug, Default)]
struct OutlineStrip {
    start: usize,
    from: usize,
    left: Vec<[f32; 2]>,
    right: Vec<[f32; 2]>,
}

impl OutlineStrip {
    fn restart(&mut self, start: usize, (left, right): ([f32; 2], [f32; 2])) {
        self.start = start;
        self.from = self.left.len();
        self.push((left, right));
    }

    fn push(&mut self, (left, right): ([f32; 2], [f32; 2])) {
        self.left.push(left);
        self.right.push(right);
    }
}

fn edge_pair(p: Point, normal: [f32; 2], offset: [f32; 2]) -> ([f32; 2], [f32; 2]) {
    (
        [p.x + offset[0] - normal[0], p.y + offset[1] - normal[1]],
        [p.x + offset[0] + normal[0], p.y + offset[1] + normal[1]],
    )
}

impl Mesh {
    pub fn clear(&mut self) {
        self.vertices.clear();
        self.indices.clear();
        self.outline_points.clear();
        self.outline_counts.clear();
    }

    pub fn mark(&self) -> MeshMark {
        MeshMark {
            index_start: self.indices.len(),
            vertex_start: self.vertices.len() / 2,
            outline_start: self.outline_counts.len(),
            outline_point_start: self.outline_points.len(),
        }
    }

    pub(crate) fn rewind(&mut self, mark: MeshMark) {
        self.indices.truncate(mark.index_start);
        self.vertices.truncate(mark.vertex_start * 2);
        self.outline_counts.truncate(mark.outline_start);
        self.outline_points.truncate(mark.outline_point_start);
    }

    pub fn append(&mut self, other: &Mesh) -> MeshMark {
        let mark = self.mark();
        let base = u32::try_from(mark.vertex_start).expect("mesh too large");
        self.vertices.extend_from_slice(&other.vertices);
        self.indices.extend(other.indices.iter().map(|index| base + index));
        self.outline_points.extend_from_slice(&other.outline_points);
        self.outline_counts.extend_from_slice(&other.outline_counts);
        mark
    }

    pub fn append_transformed(&mut self, src: &Mesh, linear: [f64; 4], translate: [f64; 2], flip_winding: bool) {
        let base_vertex = u32::try_from(self.vertices.len() / 2).expect("mesh too large");
        let [m00, m01, m10, m11] = linear;
        let [tx, ty] = translate;
        self.vertices.reserve(src.vertices.len());
        for pair in src.vertices.as_chunks::<2>().0 {
            let x = f64::from(pair[0]);
            let y = f64::from(pair[1]);
            self.vertices.push((m00 * x + m01 * y + tx) as f32);
            self.vertices.push((m10 * x + m11 * y + ty) as f32);
        }
        self.indices.reserve(src.indices.len());
        if flip_winding {
            for tri in src.indices.as_chunks::<3>().0 {
                self.indices.push(base_vertex + tri[0]);
                self.indices.push(base_vertex + tri[2]);
                self.indices.push(base_vertex + tri[1]);
            }
        } else {
            for &idx in &src.indices {
                self.indices.push(base_vertex + idx);
            }
        }
        self.outline_points.reserve(src.outline_points.len());
        self.outline_counts.reserve(src.outline_counts.len());
        let mut cursor = 0usize;
        for &count in &src.outline_counts {
            let n = count as usize;
            self.outline_counts.push(count);
            let slice = &src.outline_points[cursor..cursor + n * 2];
            if flip_winding {
                for pair in slice.as_chunks::<2>().0.iter().rev() {
                    let x = f64::from(pair[0]);
                    let y = f64::from(pair[1]);
                    self.outline_points.push((m00 * x + m01 * y + tx) as f32);
                    self.outline_points.push((m10 * x + m11 * y + ty) as f32);
                }
            } else {
                for pair in slice.as_chunks::<2>().0 {
                    let x = f64::from(pair[0]);
                    let y = f64::from(pair[1]);
                    self.outline_points.push((m00 * x + m01 * y + tx) as f32);
                    self.outline_points.push((m10 * x + m11 * y + ty) as f32);
                }
            }
            cursor += n * 2;
        }
    }

    pub fn append_fill(&mut self, points: &[Point], offset: [f32; 2], outlines_only: bool) {
        if points.len() < 4 || points.first() != points.last() { return; }
        let area = points.windows(2).map(|edge| {
            f64::from(edge[0].x) * f64::from(edge[1].y) - f64::from(edge[1].x) * f64::from(edge[0].y)
        }).sum::<f64>();
        if area == 0.0 { return; }
        let count = points.len() - 1;
        let base = u32::try_from(self.vertices.len() / 2).expect("mesh too large");
        for i in 0..count {
            let p = points[if area < 0.0 { count - 1 - i } else { i }];
            let xy = [p.x + offset[0], p.y + offset[1]];
            self.outline_points.extend(xy);
            if !outlines_only {
                let end = self.vertex(xy[0], xy[1]);
                if i >= 2 { self.indices.extend([base, end - 1, end]); }
            }
        }
        self.outline_counts.push(count as u32);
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

    pub fn append_ink(&mut self, points: &[Point], offset: [f32; 2], dash: Option<crate::dash::Dash>, outlines_only: bool) {
        if let Some(dash) = dash {
            dash.runs(points, |run| self.append_run(run, offset, outlines_only));
        } else if outlines_only {
            self.append_outline(points, offset);
        } else {
            self.append_points(points, offset);
        }
    }

    pub(crate) fn append_run(&mut self, run: &[Point], offset: [f32; 2], outlines_only: bool) {
        let normals = normals(run);
        if !outlines_only { self.append_triangles(run, &normals, offset); }
        self.append_curve_outline(run, &normals, offset);
    }

    pub fn append_points(&mut self, points: &[Point], offset: [f32; 2]) {
        let curve = curved(points);
        let normals = normals(&curve);
        self.append_triangles(&curve, &normals, offset);
        self.append_curve_outline(&curve, &normals, offset);
    }

    pub fn append_outline(&mut self, points: &[Point], offset: [f32; 2]) {
        let curve = curved(points);
        self.append_curve_outline(&curve, &normals(&curve), offset);
    }

    fn append_curve_outline(&mut self, points: &[Point], normals: &[[f32; 2]], offset: [f32; 2]) {
        match points {
            [] => {}
            [dot] => self.append_single_outline(*dot, offset),
            _ => self.append_strip_outline(points, normals, offset),
        }
    }

    fn append_triangles(&mut self, points: &[Point], normals: &[[f32; 2]], offset: [f32; 2]) {
        let Some(&first) = points.first() else { return; };
        if points.len() == 1 {
            self.fan(first, offset, 0.0, std::f32::consts::TAU);
            return;
        }
        let previous = self.start_triangles(first, normals[0], offset);
        self.join_triangles(points, normals, offset, 1..points.len(), previous);
        self.cap_triangles(points, normals, offset);
    }

    fn start_triangles(&mut self, first: Point, normal: [f32; 2], offset: [f32; 2]) -> u32 {
        self.edges(first, normal.map(|n| n * first.width / 2.0), offset)
    }

    fn join_triangles(&mut self, points: &[Point], normals: &[[f32; 2]], offset: [f32; 2], range: Range<usize>, mut previous: u32) -> u32 {
        let miter_above = (ROUND_JOIN_TURN / 2.0).cos();
        for i in range {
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
        previous
    }

    fn cap_triangles(&mut self, points: &[Point], normals: &[[f32; 2]], offset: [f32; 2]) {
        self.fan(points[0], offset, normals[0][1].atan2(normals[0][0]), std::f32::consts::PI);
        let last = *points.last().unwrap();
        let normal = *normals.last().unwrap();
        self.fan(last, offset, (-normal[1]).atan2(-normal[0]), std::f32::consts::PI);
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

    fn flush_outline_strip(&mut self, strip: &OutlineStrip, start: (Point, [f32; 2]), end: (Point, [f32; 2]), offset: [f32; 2]) {
        let (left, right) = (&strip.left[strip.from..], &strip.right[strip.from..]);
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
        let mut strip = OutlineStrip::default();
        strip.restart(0, edge_pair(points[0], normals[0].map(|n| n * points[0].width / 2.0), offset));
        self.join_outline(points, normals, offset, 1..points.len() - 1, &mut strip);
        self.finish_outline(points, normals, offset, &mut strip);
    }

    fn join_outline(&mut self, points: &[Point], normals: &[[f32; 2]], offset: [f32; 2], range: Range<usize>, strip: &mut OutlineStrip) {
        let miter_above = (ROUND_JOIN_TURN / 2.0).cos();
        for i in range {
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
                let (cand_l, cand_r) = edge_pair(p, miter, offset);
                let prev_l = *strip.left.last().unwrap();
                let prev_r = *strip.right.last().unwrap();
                let left_adv = (cand_l[0] - prev_l[0]) * dir_in[0] + (cand_l[1] - prev_l[1]) * dir_in[1];
                let right_adv = (cand_r[0] - prev_r[0]) * dir_in[0] + (cand_r[1] - prev_r[1]) * dir_in[1];
                let next_len = (points[i + 1].x - p.x).hypot(points[i + 1].y - p.y);
                let sin_half = (1.0 - cosine * cosine).max(0.0).sqrt();
                let retreat = (p.width / 2.0) * sin_half / cosine;
                if left_adv > 0.0 && right_adv > 0.0 && retreat < next_len * 0.85 {
                    strip.push((cand_l, cand_r));
                    keep_strip = true;
                }
            }
            if !keep_strip {
                strip.push(edge_pair(p, incoming.map(|n| n * p.width / 2.0), offset));
                self.flush_outline_strip(strip, (points[strip.start], normals[strip.start]), (p, incoming), offset);
                strip.restart(i, edge_pair(p, next.map(|n| n * p.width / 2.0), offset));
            }
        }
    }

    fn finish_outline(&mut self, points: &[Point], normals: &[[f32; 2]], offset: [f32; 2], strip: &mut OutlineStrip) {
        let last_idx = points.len() - 1;
        let last = points[last_idx];
        let end_normal = normals[last_idx - 1];
        strip.push(edge_pair(last, end_normal.map(|n| n * last.width / 2.0), offset));
        self.flush_outline_strip(strip, (points[strip.start], normals[strip.start]), (last, end_normal), offset);
    }
}

fn normals(points: &[Point]) -> Vec<[f32; 2]> {
    let mut normals = Vec::with_capacity(points.len().saturating_sub(1));
    extend_normals(points, &mut normals);
    normals
}

fn extend_normals(points: &[Point], normals: &mut Vec<[f32; 2]>) {
    normals.extend(points[normals.len()..].windows(2).map(|pair| {
        let dx = pair[1].x - pair[0].x;
        let dy = pair[1].y - pair[0].y;
        let length = dx.hypot(dy);
        [-dy / length, dx / length]
    }));
}

pub(crate) fn push_unique(unique: &mut Vec<Point>, p: Point) {
    match unique.last_mut() {
        Some(last) if last.x == p.x && last.y == p.y => *last = p,
        _ => unique.push(p),
    }
}

fn dedup_points(points: &[Point]) -> Vec<Point> {
    let mut unique = Vec::with_capacity(points.len());
    extend_unique(&mut unique, points.iter().copied());
    unique
}

fn extend_unique(unique: &mut Vec<Point>, points: impl Iterator<Item = Point>) {
    for p in points { push_unique(unique, p); }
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
    turn: f32,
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

fn sharp_corner(unique: &[Point], i: usize) -> bool {
    i > 0 && i + 1 < unique.len()
        && turn_angle(unique[i - 1], unique[i], unique[i + 1]) + 1e-5 >= SHARP_CORNER_TURN
}

pub(crate) fn append_spans(unique: &[Point], spans: std::ops::Range<usize>, curve: &mut Vec<Point>) {
    let mut push = |p: Point| {
        if curve.last().is_none_or(|last| last.x != p.x || last.y != p.y) {
            curve.push(p);
        }
    };
    let mut starts_chain = spans.start == 0 || sharp_corner(unique, spans.start);
    for j in spans {
        let ends_chain = j + 2 >= unique.len() || sharp_corner(unique, j + 1);
        if starts_chain && ends_chain {
            push(unique[j]);
            push(unique[j + 1]);
        } else {
            let from = if starts_chain { j } else { j - 1 };
            let to = if ends_chain { j + 1 } else { j + 2 };
            let chain = &unique[from..=to];
            let index = j - from;
            let turn = span_turn(chain, index).max(span_turn(chain, index + 1));
            push_catmull_span(chain, index, turn, &mut push);
        }
        starts_chain = ends_chain;
    }
}

pub(crate) fn curved(points: &[Point]) -> Vec<Point> {
    let unique = dedup_points(points);
    if unique.len() < 3 {
        return unique;
    }
    let mut curve = Vec::with_capacity(unique.len());
    append_spans(&unique, 0..unique.len() - 1, &mut curve);
    curve
}

pub fn curve_bounds(points: &[Point], offset: [f32; 2]) -> [f32; 4] {
    let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
    curve(points, |p| union_point_bounds(&mut bounds, p, offset));
    bounds
}

pub fn curve(points: &[Point], push: impl FnMut(Point)) {
    if points.len() <= 2 {
        let same_place = matches!(points, [a, b] if a.x == b.x && a.y == b.y);
        points[usize::from(same_place)..].iter().copied().for_each(push);
    } else {
        curved(points).into_iter().for_each(push);
    }
}

pub(crate) fn tail_curve_bounds(points: &[Point], settled: usize) -> [f32; 4] {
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
                    let turn = span_turn(chain, j).max(span_turn(chain, j + 1));
                    push_catmull_span(chain, j, turn, &mut |p| union_point_bounds(&mut bounds, p, [0.0, 0.0]));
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

#[derive(Default)]
pub struct OutlinePrefix {
    source: Option<std::sync::Arc<[Point]>>,
    count: usize,
    unique: Vec<Point>,
    curve: Vec<Point>,
    settled_spans: usize,
    settled_points: usize,
}

impl OutlinePrefix {
    pub fn outline(&mut self, source: &std::sync::Arc<[Point]>, count: usize, offset: [f32; 2]) -> Mesh {
        let count = count.min(source.len());
        if count < self.count || !self.source.as_ref().is_some_and(|old| std::sync::Arc::ptr_eq(old, source)) {
            self.source = Some(source.clone());
            self.count = 0;
            self.unique.clear();
            self.settled_spans = 0;
            self.settled_points = 0;
        }
        for &point in &source[self.count..count] {
            push_unique(&mut self.unique, point);
        }
        self.count = count;
        let mut mesh = Mesh::default();
        if self.unique.len() < 3 {
            mesh.append_run(&self.unique, offset, true);
            return mesh;
        }
        self.curve.truncate(self.settled_points);
        let settled = self.unique.len() - 3;
        append_spans(&self.unique, self.settled_spans..settled, &mut self.curve);
        self.settled_spans = settled;
        self.settled_points = self.curve.len();
        append_spans(&self.unique, settled..self.unique.len() - 1, &mut self.curve);
        mesh.append_run(&self.curve, offset, true);
        mesh
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn through_curve(points: &[Point], offset: [f32; 2]) -> [f32; 4] {
        let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        for p in curved(points) {
            union_point_bounds(&mut bounds, p, offset);
        }
        bounds
    }

    #[test]
    fn short_strokes_have_the_bounds_their_curve_gives() {
        let p = |x: f32, y: f32, width: f32| Point { x, y, width };
        let cases: Vec<Vec<Point>> = vec![
            vec![],
            vec![p(1.5, -2.0, 3.0)],
            vec![p(f32::NAN, 2.0, 1.0)],
            vec![p(0.0, 0.0, 1.0), p(4.0, 3.0, 2.0)],
            vec![p(5.0, 5.0, 8.0), p(5.0, 5.0, 2.0)],
            vec![p(5.0, 5.0, 2.0), p(5.0, 5.0, 8.0)],
            vec![p(0.0, 1.0, 6.0), p(-0.0, 1.0, 1.0)],
            vec![p(f32::NAN, 1.0, 6.0), p(f32::NAN, 1.0, 1.0)],
            vec![p(1.0e7, -1.0e7, 0.5), p(1.0e7, -1.0e7, 0.25)],
            vec![p(3.0, 3.0, f32::INFINITY), p(3.0, 4.0, 1.0)],
        ];
        for points in &cases {
            for offset in [[0.0, 0.0], [-7.25, 1.0e6]] {
                assert_eq!(curve_bounds(points, offset).map(f32::to_bits), through_curve(points, offset).map(f32::to_bits),
                    "{points:?} at {offset:?}");
            }
        }
    }

    fn curve_by_whole_chains(points: &[Point]) -> Vec<Point> {
        let unique = dedup_points(points);
        if unique.len() < 3 { return unique; }
        let mut curve: Vec<Point> = Vec::new();
        let mut push = |p: Point| {
            if curve.last().is_none_or(|last: &Point| last.x != p.x || last.y != p.y) { curve.push(p); }
        };
        let mut start = 0;
        while start < unique.len() {
            let mut end = start + 1;
            while end + 1 < unique.len() {
                if turn_angle(unique[end - 1], unique[end], unique[end + 1]) + 1e-5 >= SHARP_CORNER_TURN { break; }
                end += 1;
            }
            let end = end.min(unique.len() - 1);
            let chain = &unique[start..=end];
            if chain.len() < 3 {
                chain.iter().copied().for_each(&mut push);
            } else {
                for j in 0..chain.len() - 1 {
                    let turn = span_turn(chain, j).max(span_turn(chain, j + 1));
                    push_catmull_span(chain, j, turn, &mut push);
                }
            }
            if end == unique.len() - 1 { break; }
            start = end;
        }
        curve
    }

    #[test]
    fn spans_match_whole_chains_through_corners_repeats_and_pressure() {
        let bits = |line: &[Point]| line.iter().map(|p| [p.x, p.y, p.width].map(f32::to_bits)).collect::<Vec<_>>();
        for turn in [0.0_f32, 5.0, 40.0, 74.999, 75.0, 75.001, 120.0, 180.0] {
            for every in [1, 2, 3, 7] {
                let mut points: Vec<Point> = Vec::new();
                let (mut x, mut y, mut angle) = (0.0_f32, 0.0_f32, 0.3_f32);
                for i in 0..60 {
                    let width = 1.0 + (i % 5) as f32 * 0.5;
                    points.push(Point { x, y, width });
                    if i % 11 == 4 { points.push(Point { x, y, width: width + 0.25 }); }
                    assert_eq!(bits(&curved(&points)), bits(&curve_by_whole_chains(&points)), "{turn}, {every}, {i}");
                    let degrees = if i % every == 0 { turn } else { 9.0 };
                    angle += degrees.to_radians();
                    x += angle.cos() * (0.5 + (i % 4) as f32 * 3.0);
                    y += angle.sin() * (0.5 + (i % 4) as f32 * 3.0);
                }
            }
        }
    }
}
