use crate::stroke::Point;

#[derive(Clone, Copy, Debug)]
pub struct Eraser {
    pub a: [f64; 2],
    pub b: [f64; 2],
    pub radius: f64,
}

impl Eraser {
    pub fn bounds(&self) -> [f64; 4] {
        [self.a[0].min(self.b[0]) - self.radius, self.a[1].min(self.b[1]) - self.radius,
            self.a[0].max(self.b[0]) + self.radius, self.a[1].max(self.b[1]) + self.radius]
    }

    fn distance(&self, p: [f64; 2]) -> f64 {
        let d = [self.b[0] - self.a[0], self.b[1] - self.a[1]];
        let length = d[0] * d[0] + d[1] * d[1];
        let t = if length > 0.0 {
            (((p[0] - self.a[0]) * d[0] + (p[1] - self.a[1]) * d[1]) / length).clamp(0.0, 1.0)
        } else { 0.0 };
        (p[0] - self.a[0] - d[0] * t).hypot(p[1] - self.a[1] - d[1] * t)
    }

    fn clearance(&self, p: Point) -> f64 {
        self.distance([f64::from(p.x), f64::from(p.y)]) - self.radius - f64::from(p.width) / 2.0
    }

    fn covered(&self, a: Point, b: Point) -> Option<(f64, f64)> {
        let reach = self.radius + f64::from(a.width.max(b.width)) / 2.0;
        let e = self.bounds();
        if f64::from(a.x.max(b.x)) < e[0] - reach || f64::from(a.x.min(b.x)) > e[2] + reach
            || f64::from(a.y.max(b.y)) < e[1] - reach || f64::from(a.y.min(b.y)) > e[3] + reach {
            return None;
        }
        let f = |t: f64| self.clearance(lerp(a, b, t));
        let (mut low, mut high) = (0.0, 1.0);
        const GOLDEN: f64 = 0.381_966_011_250_105;
        for _ in 0..60 {
            let left = low + (high - low) * GOLDEN;
            let right = high - (high - low) * GOLDEN;
            if f(left) < f(right) { high = right; } else { low = left; }
        }
        let lowest = [0.0, (low + high) / 2.0, 1.0].into_iter()
            .min_by(|&s, &t| f(s).total_cmp(&f(t))).unwrap();
        if f(lowest) >= 0.0 { return None; }
        let edge = |mut outside: f64, mut inside: f64| {
            for _ in 0..60 {
                let middle = (outside + inside) / 2.0;
                if f(middle) < 0.0 { inside = middle; } else { outside = middle; }
            }
            outside
        };
        let start = if f(0.0) < 0.0 { 0.0 } else { edge(0.0, lowest) };
        let end = if f(1.0) < 0.0 { 1.0 } else { edge(1.0, lowest) };
        Some((start, end))
    }

    fn erased_at(&self, p: Point, shields: &[[f64; 4]]) -> bool {
        self.clearance(p) < 0.0 && !in_shield(p, shields)
    }

    fn collect_cuts(a: Point, b: Point, e0: f64, e1: f64, shields: &[[f64; 4]], slack: bool, cuts: &mut Vec<(f64, f64)>) {
        cuts.clear();
        for &rect in shields {
            if let Some((s0, s1)) = segment_in_rect(a, b, rect, slack) {
                let lo = s0.max(e0);
                let hi = s1.min(e1);
                if hi > lo { cuts.push((lo, hi)); }
            }
        }
    }

    fn subtract_cuts(e0: f64, e1: f64, cuts: &mut [(f64, f64)], out: &mut Vec<(f64, f64)>) {
        out.clear();
        if cuts.is_empty() {
            out.push((e0, e1));
            return;
        }
        cuts.sort_unstable_by(|x, y| x.0.total_cmp(&y.0));
        let mut cursor = e0;
        for &(lo, hi) in cuts.iter() {
            if lo > cursor { out.push((cursor, lo)); }
            cursor = cursor.max(hi);
        }
        if e1 > cursor { out.push((cursor, e1)); }
    }

    fn exposed_slack(&self, a: Point, b: Point, shields: &[[f64; 4]], cuts: &mut Vec<(f64, f64)>, slack_spans: &mut Vec<(f64, f64)>) -> Option<(f64, f64)> {
        let (e0, e1) = self.covered(a, b)?;
        if e0 == e1 {
            return (!in_shield(lerp(a, b, e0), shields)).then_some((e0, e1));
        }
        Self::collect_cuts(a, b, e0, e1, shields, true, cuts);
        Self::subtract_cuts(e0, e1, cuts, slack_spans);
        (!slack_spans.is_empty()).then_some((e0, e1))
    }

    fn erased_spans(&self, a: Point, b: Point, shields: &[[f64; 4]], out: &mut Vec<(f64, f64)>, cuts: &mut Vec<(f64, f64)>, slack_spans: &mut Vec<(f64, f64)>) {
        out.clear();
        let Some((e0, e1)) = self.exposed_slack(a, b, shields, cuts, slack_spans) else { return; };
        if e0 == e1 {
            out.push((e0, e1));
            return;
        }
        Self::collect_cuts(a, b, e0, e1, shields, false, cuts);
        Self::subtract_cuts(e0, e1, cuts, out);
        out.retain(|&(u0, u1)| slack_spans.iter().any(|&(v0, v1)| u0 < v1 && v0 < u1));
    }

    pub fn hits(&self, points: &[Point], shields: &[[f64; 4]]) -> bool {
        match points {
            [] => false,
            [p] => self.erased_at(*p, shields),
            _ if shields.is_empty() => points.windows(2).any(|pair| self.covered(pair[0], pair[1]).is_some()),
            _ => {
                let (mut cuts, mut slack_spans) = (Vec::new(), Vec::new());
                points.windows(2).any(|pair| {
                    self.exposed_slack(pair[0], pair[1], shields, &mut cuts, &mut slack_spans).is_some()
                })
            }
        }
    }

    pub fn cut(&self, points: &[Point], shields: &[[f64; 4]]) -> Option<Vec<Vec<Point>>> {
        self.cut_with(points, shields, |piece, _, _| piece)
    }

    pub(crate) fn cut_with<T>(&self, points: &[Point], shields: &[[f64; 4]], mut keep: impl FnMut(Vec<Point>, usize, f64) -> T) -> Option<Vec<T>> {
        let (mut segment, mut fraction) = (0, 0.0);
        let first = *points.first()?;
        if points.len() == 1 {
            return self.erased_at(first, shields).then(Vec::new);
        }
        let mut pieces = Vec::new();
        let mut piece = Vec::new();
        let mut touched = false;
        if shields.is_empty() {
            if self.clearance(first) >= 0.0 { piece.push(first); }
            for (index, pair) in points.windows(2).enumerate() {
                if let Some((start, end)) = self.covered(pair[0], pair[1]) {
                    touched = true;
                    if start > 0.0 { piece.push(lerp(pair[0], pair[1], start)); }
                    if !piece.is_empty() { pieces.push(keep(std::mem::take(&mut piece), segment, fraction)); }
                    (segment, fraction) = (index, end);
                    if end < 1.0 { piece.push(lerp(pair[0], pair[1], end)); }
                }
                if self.clearance(pair[1]) >= 0.0 { piece.push(pair[1]); }
            }
        } else {
            let (mut spans, mut cuts, mut slack_spans) = (Vec::new(), Vec::new(), Vec::new());
            if !self.erased_at(first, shields) { piece.push(first); }
            for (index, pair) in points.windows(2).enumerate() {
                self.erased_spans(pair[0], pair[1], shields, &mut spans, &mut cuts, &mut slack_spans);
                for &(start, end) in &spans {
                    touched = true;
                    if start > 0.0 { piece.push(lerp(pair[0], pair[1], start)); }
                    if !piece.is_empty() { pieces.push(keep(std::mem::take(&mut piece), segment, fraction)); }
                    (segment, fraction) = (index, end);
                    if end < 1.0 { piece.push(lerp(pair[0], pair[1], end)); }
                }
                if !self.erased_at(pair[1], shields) { piece.push(pair[1]); }
            }
        }
        if !piece.is_empty() { pieces.push(keep(piece, segment, fraction)); }
        touched.then_some(pieces)
    }
}

const SHIELD_SLACK: f64 = 4.0 * (f32::EPSILON as f64);
const MIN_SLACK: f64 = f32::MIN_POSITIVE as f64;

fn edge_lo(edge: f64, k: f64, m: f64) -> f64 {
    if edge.is_finite() { edge - k * edge.abs() - m } else { edge }
}

fn edge_hi(edge: f64, k: f64, m: f64) -> f64 {
    if edge.is_finite() { edge + k * edge.abs() + m } else { edge }
}

fn in_shield_rect(p: Point, r: [f64; 4], slack: bool) -> bool {
    let (k, m) = if slack { (SHIELD_SLACK, MIN_SLACK) } else { (0.0, 0.0) };
    let (x, y) = (f64::from(p.x), f64::from(p.y));
    let h = f64::from(p.width).max(0.0) * 0.5 * (1.0 - k);
    x - h >= edge_lo(r[0], k, m)
        && x + h <= edge_hi(r[2], k, m)
        && y - h >= edge_lo(r[1], k, m)
        && y + h <= edge_hi(r[3], k, m)
}

fn in_shield(p: Point, shields: &[[f64; 4]]) -> bool {
    shields.iter().any(|&r| in_shield_rect(p, r, true))
}

fn clip_ge(t0: &mut f64, t1: &mut f64, u0: f64, u1: f64) -> bool {
    if u0.is_nan() || u1.is_nan() { return false; }
    if u0 >= 0.0 && u1 >= 0.0 { return true; }
    if u0 < 0.0 && u1 < 0.0 { return false; }
    let du = u1 - u0;
    if du == 0.0 { return u0 >= 0.0; }
    let root = (-u0 / du).clamp(0.0, 1.0);
    if du > 0.0 { *t0 = t0.max(root); } else { *t1 = t1.min(root); }
    *t0 <= *t1
}

fn segment_in_rect(a: Point, b: Point, r: [f64; 4], slack: bool) -> Option<(f64, f64)> {
    let (k, m) = if slack { (SHIELD_SLACK, MIN_SLACK) } else { (0.0, 0.0) };
    let (ax, ay) = (f64::from(a.x), f64::from(a.y));
    let (bx, by) = (f64::from(b.x), f64::from(b.y));
    let ha = f64::from(a.width).max(0.0) * 0.5 * (1.0 - k);
    let hb = f64::from(b.width).max(0.0) * 0.5 * (1.0 - k);
    let (left, top, right, bottom) = (
        edge_lo(r[0], k, m),
        edge_lo(r[1], k, m),
        edge_hi(r[2], k, m),
        edge_hi(r[3], k, m),
    );
    let (mut t0, mut t1) = (0.0_f64, 1.0_f64);
    if !clip_ge(&mut t0, &mut t1, (ax - ha) - left, (bx - hb) - left) { return None; }
    if !clip_ge(&mut t0, &mut t1, right - (ax + ha), right - (bx + hb)) { return None; }
    if !clip_ge(&mut t0, &mut t1, (ay - ha) - top, (by - hb) - top) { return None; }
    if !clip_ge(&mut t0, &mut t1, bottom - (ay + ha), bottom - (by + hb)) { return None; }
    Some((t0, t1))
}

pub(crate) fn lerp(a: Point, b: Point, t: f64) -> Point {
    let mix = |from: f32, to: f32| (f64::from(from) + (f64::from(to) - f64::from(from)) * t) as f32;
    Point { x: mix(a.x, b.x), y: mix(a.y, b.y), width: mix(a.width, b.width) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(from: f32, to: f32, steps: usize, width: f32) -> Vec<Point> {
        (0..=steps).map(|i| Point { x: from + (to - from) * i as f32 / steps as f32, y: 0.0, width }).collect()
    }

    #[test]
    fn partial_cut_keeps_untouched_points_and_ends_at_the_eraser_edge() {
        let points = line(0.0, 100.0, 10, 2.0);
        let eraser = Eraser { a: [45.0, -20.0], b: [45.0, 20.0], radius: 3.5 };
        let pieces = eraser.cut(&points, &[]).unwrap();
        assert_eq!(pieces.len(), 2);
        assert_eq!(&pieces[0][..5], &points[..5]);
        assert_eq!(&pieces[1][1..], &points[5..]);
        assert!((pieces[0][5].x - 40.5).abs() < 1e-4, "{:?}", pieces[0][5]);
        assert!((pieces[1][0].x - 49.5).abs() < 1e-4, "{:?}", pieces[1][0]);
        assert!(pieces.iter().flatten().all(|p| p.width == 2.0));
    }

    #[test]
    fn a_miss_changes_nothing_and_a_full_cover_leaves_no_pieces() {
        let points = line(0.0, 10.0, 5, 1.0);
        let far = Eraser { a: [5.0, 30.0], b: [6.0, 30.0], radius: 4.0 };
        assert!(far.cut(&points, &[]).is_none());
        assert!(!far.hits(&points, &[]));
        let near = Eraser { a: [5.0, 4.4], b: [5.0, 4.4], radius: 4.0 };
        assert!(near.hits(&points, &[]), "the eraser reaches the stroke's half width");
        let all = Eraser { a: [-5.0, 0.0], b: [15.0, 0.0], radius: 2.0 };
        assert_eq!(all.cut(&points, &[]).unwrap(), Vec::<Vec<Point>>::new());
        let dot = [Point { x: 0.0, y: 0.0, width: 2.0 }];
        assert!(Eraser { a: [4.5, 0.0], b: [4.5, 0.0], radius: 4.0 }.cut(&dot, &[]).unwrap().is_empty());
        assert!(Eraser { a: [5.5, 0.0], b: [5.5, 0.0], radius: 4.0 }.cut(&dot, &[]).is_none());
    }

    #[test]
    fn a_sweep_between_samples_cuts_a_stroke_it_crosses_mid_segment() {
        let points = vec![Point { x: 0.0, y: 0.0, width: 1.0 }, Point { x: 100.0, y: 0.0, width: 3.0 }];
        let eraser = Eraser { a: [50.0, -50.0], b: [50.0, 50.0], radius: 1.0 };
        let pieces = eraser.cut(&points, &[]).unwrap();
        assert_eq!(pieces.len(), 2);
        let [left, right] = [pieces[0][1], pieces[1][0]];
        assert!((left.x - (49.0 - left.width / 2.0)).abs() < 1e-3, "{left:?}");
        assert!((right.x - (51.0 + right.width / 2.0)).abs() < 1e-3, "{right:?}");
        assert!(left.width > 1.0 && left.width < 3.0);
        assert_eq!(pieces[0][0], points[0]);
        assert_eq!(pieces[1][1], points[1]);
    }

    #[test]
    fn shields_protect_covered_parts_and_allow_erasing_outside_edges() {
        let points = line(0.0, 100.0, 10, 2.0);
        let shields = [[30.0, -10.0, 70.0, 10.0]];

        let inside = Eraser { a: [50.0, 0.0], b: [50.0, 0.0], radius: 5.0 };
        assert!(!inside.hits(&points, &shields));
        assert!(inside.cut(&points, &shields).is_none());

        let edge = Eraser { a: [32.0, 0.0], b: [32.0, 0.0], radius: 8.0 };
        assert!(edge.hits(&points, &shields));
        let edge_pieces = edge.cut(&points, &shields).unwrap();
        assert_eq!(edge_pieces.len(), 2);
        assert!((edge_pieces[0].last().unwrap().x - 23.0).abs() < 1e-4, "{:?}", edge_pieces[0]);
        assert!((edge_pieces[1][0].x - 31.0).abs() < 1e-4, "{:?}", edge_pieces[1]);
        assert!((edge_pieces[1].last().unwrap().x - 100.0).abs() < 1e-4);

        let single_seg = [Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 100.0, y: 0.0, width: 2.0 }];
        let wide = Eraser { a: [10.0, 0.0], b: [90.0, 0.0], radius: 2.0 };
        let pieces = wide.cut(&single_seg, &shields).unwrap();
        assert_eq!(pieces.len(), 3);
        assert!((pieces[0].last().unwrap().x - 7.0).abs() < 1e-4, "{pieces:?}");
        assert!((pieces[1][0].x - 31.0).abs() < 1e-4 && (pieces[1].last().unwrap().x - 69.0).abs() < 1e-4, "{pieces:?}");
        assert!((pieces[2][0].x - 93.0).abs() < 1e-4, "{pieces:?}");
    }

    #[test]
    fn several_overlapping_and_disjoint_shields_over_one_line_and_dots() {
        let single_seg = [Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 100.0, y: 0.0, width: 2.0 }];
        let shields = [[65.0, -10.0, 80.0, 10.0], [15.0, -10.0, 30.0, 10.0], [25.0, -10.0, 45.0, 10.0]];
        let all = Eraser { a: [-10.0, 0.0], b: [110.0, 0.0], radius: 5.0 };
        let pieces = all.cut(&single_seg, &shields).unwrap();
        assert_eq!(pieces.len(), 2);
        assert!((pieces[0][0].x - 16.0).abs() < 1e-4 && (pieces[0][1].x - 44.0).abs() < 1e-4, "{pieces:?}");
        assert!((pieces[1][0].x - 66.0).abs() < 1e-4 && (pieces[1][1].x - 79.0).abs() < 1e-4, "{pieces:?}");

        let shielded_dot = [Point { x: 35.0, y: 0.0, width: 2.0 }];
        let edge_eraser = Eraser { a: [32.0, 0.0], b: [32.0, 0.0], radius: 8.0 };
        assert!(!edge_eraser.hits(&shielded_dot, &shields));
        assert!(edge_eraser.cut(&shielded_dot, &shields).is_none());

        let outside_dot = [Point { x: 28.0, y: 0.0, width: 2.0 }];
        let outside_shields = [[30.0, -10.0, 70.0, 10.0]];
        assert!(edge_eraser.hits(&outside_dot, &outside_shields));
        assert_eq!(edge_eraser.cut(&outside_dot, &outside_shields).unwrap(), Vec::<Vec<Point>>::new());

        let peeking_dot = [Point { x: 30.5, y: 0.0, width: 2.0 }];
        assert!(edge_eraser.hits(&peeking_dot, &outside_shields));
        assert_eq!(edge_eraser.cut(&peeking_dot, &outside_shields).unwrap(), Vec::<Vec<Point>>::new());

        let inf_shields = [[f64::NEG_INFINITY, f64::NEG_INFINITY, 50.0, f64::INFINITY]];
        let inf_pieces = all.cut(&single_seg, &inf_shields).unwrap();
        assert_eq!(inf_pieces.len(), 1);
        assert!((inf_pieces[0][0].x - 0.0).abs() < 1e-4 && (inf_pieces[0][1].x - 49.0).abs() < 1e-4, "{inf_pieces:?}");
    }

    #[test]
    fn edge_cut_is_idempotent_across_edges_slopes_widths_corners_and_far_origins() {
        let slack = |edge: f64, half: f64| {
            4.0 * f64::from(f32::EPSILON) * (edge.abs() + half) + f64::from(f32::MIN_POSITIVE)
        };
        let mut seed = 0x9E37_79B9_7F4A_7C15_u64;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((seed >> 11) as f64) / ((1u64 << 53) as f64)
        };
        let origins = [[0.0, 0.0], [1.0e4, -1.0e4], [-1.0e5, 1.0e5], [1.0e6, -1.0e6]];
        let widths = [(0.5_f32, 0.5_f32), (2.0, 2.0), (6.0, 6.0), (12.0, 12.0), (20.0, 20.0), (2.0, 10.0), (8.0, 1.0)];
        let mut cases = 0usize;
        for case in 0..5_200usize {
            let [ox, oy] = origins[case % origins.len()];
            let half_w = 50.0 + next() * 60.0;
            let half_h = 50.0 + next() * 60.0;
            let shield = [ox - half_w, oy - half_h, ox + half_w, oy + half_h];
            let (w0, w1) = widths[(case / origins.len()) % widths.len()];
            let mode = case % 6;
            let (p0, p1, edge_pt) = match mode {
                0 => {
                    let y = oy + (next() - 0.5) * half_h * 1.4;
                    let dy = (next() - 0.5) * 40.0;
                    let x_in = ox + next() * half_w * 0.4;
                    let x_out = shield[0] - 40.0 - next() * 40.0;
                    ([x_out, y - dy], [x_in, y + dy], [shield[0], y])
                }
                1 => {
                    let y = oy + (next() - 0.5) * half_h * 1.4;
                    let dy = (next() - 0.5) * 40.0;
                    let x_in = ox - next() * half_w * 0.4;
                    let x_out = shield[2] + 40.0 + next() * 40.0;
                    ([x_in, y - dy], [x_out, y + dy], [shield[2], y])
                }
                2 => {
                    let x = ox + (next() - 0.5) * half_w * 1.4;
                    let dx = (next() - 0.5) * 40.0;
                    let y_in = oy + next() * half_h * 0.4;
                    let y_out = shield[1] - 40.0 - next() * 40.0;
                    ([x - dx, y_out], [x + dx, y_in], [x, shield[1]])
                }
                3 => {
                    let x = ox + (next() - 0.5) * half_w * 1.4;
                    let dx = (next() - 0.5) * 40.0;
                    let y_in = oy - next() * half_h * 0.4;
                    let y_out = shield[3] + 40.0 + next() * 40.0;
                    ([x - dx, y_in], [x + dx, y_out], [x, shield[3]])
                }
                4 => {
                    let dx = 30.0 + next() * 50.0;
                    let dy = 30.0 + next() * 50.0;
                    ([shield[0] - dx, shield[1] + dy * 0.4], [shield[0] + dx * 0.8, shield[1] - dy], [shield[0] + 5.0, shield[1] + 5.0])
                }
                _ => {
                    let angle = next() * std::f64::consts::TAU;
                    let len = half_w.hypot(half_h) + 30.0 + next() * 50.0;
                    let cx = ox + (next() - 0.5) * 20.0;
                    let cy = oy + (next() - 0.5) * 20.0;
                    let (sin, cos) = angle.sin_cos();
                    ([cx - cos * len, cy - sin * len], [cx + cos * len, cy + sin * len], [cx - cos * half_w, cy - sin * half_h])
                }
            };
            let steps = if case % 3 == 0 { 1 } else { 4 };
            let pts: Vec<Point> = (0..=steps).map(|i| {
                let t = i as f64 / steps as f64;
                Point {
                    x: (p0[0] + (p1[0] - p0[0]) * t) as f32,
                    y: (p0[1] + (p1[1] - p0[1]) * t) as f32,
                    width: (f64::from(w0) + (f64::from(w1) - f64::from(w0)) * t) as f32,
                }
            }).collect();
            let shields = [shield];
            let edge_eraser = Eraser { a: edge_pt, b: edge_pt, radius: 14.0 };
            if let Some(pieces) = edge_eraser.cut(&pts, &shields) {
                for piece in &pieces {
                    if piece.iter().all(|&p| in_shield(p, &shields)) {
                        assert!(!edge_eraser.hits(piece, &shields), "case {case} mode {mode}: hits hidden piece after edge cut");
                        assert!(edge_eraser.cut(piece, &shields).is_none(), "case {case} mode {mode}: recut hidden piece after edge cut");
                    }
                }
            }
            let wide = Eraser { a: p0, b: p1, radius: 24.0 };
            let rest = wide.cut(&pts, &shields).expect("wide sweep touches exposed ink");
            for piece in &rest {
                assert!(!wide.hits(piece, &shields), "case {case} mode {mode}: wide hits hidden rest");
                assert!(wide.cut(piece, &shields).is_none(), "case {case} mode {mode}: wide recuts hidden rest");
                assert!(!edge_eraser.hits(piece, &shields), "case {case} mode {mode}: edge hits hidden rest");
                assert!(edge_eraser.cut(piece, &shields).is_none(), "case {case} mode {mode}: edge recuts hidden rest");
                let pin_edge = Eraser { a: [shield[0], piece[0].y as f64], b: [shield[2], piece.last().unwrap().y as f64], radius: 30.0 };
                assert!(!pin_edge.hits(piece, &shields), "case {case} mode {mode}: other sweep hits hidden rest");
                assert!(pin_edge.cut(piece, &shields).is_none(), "case {case} mode {mode}: other sweep recuts hidden rest");
                for p in piece {
                    let h = f64::from(p.width) * 0.5;
                    let (x, y) = (f64::from(p.x), f64::from(p.y));
                    assert!(x - h >= shield[0] - slack(shield[0], h), "case {case}: left stickout x={x} h={h} l={}", shield[0]);
                    assert!(x + h <= shield[2] + slack(shield[2], h), "case {case}: right stickout x={x} h={h} r={}", shield[2]);
                    assert!(y - h >= shield[1] - slack(shield[1], h), "case {case}: top stickout y={y} h={h} t={}", shield[1]);
                    assert!(y + h <= shield[3] + slack(shield[3], h), "case {case}: bottom stickout y={y} h={h} b={}", shield[3]);
                }
            }
            cases += 1;
        }
        assert!(cases >= 5_000);
    }

    #[test]
    fn line_along_edge_half_in_view_can_be_erased() {
        let shields = [[30.0, 20.0, 130.0, 120.0]];
        let edges = [
            ([31.0_f32, 40.0], [31.0_f32, 100.0], [28.0_f64, 70.0]),
            ([129.0, 40.0], [129.0, 100.0], [132.0, 70.0]),
            ([50.0, 21.0], [110.0, 21.0], [80.0, 18.0]),
            ([50.0, 119.0], [110.0, 119.0], [80.0, 122.0]),
        ];
        for (a, b, wipe) in edges {
            let line = [Point { x: a[0], y: a[1], width: 6.0 }, Point { x: b[0], y: b[1], width: 6.0 }];
            let eraser = Eraser { a: [f64::from(a[0]), f64::from(a[1])], b: [f64::from(b[0]), f64::from(b[1])], radius: 6.0 };
            assert!(eraser.hits(&line, &shields), "visible half must be hit: {a:?}..{b:?}");
            assert_eq!(eraser.cut(&line, &shields).unwrap(), Vec::<Vec<Point>>::new(), "visible half erases whole line: {a:?}..{b:?}");
            let outside = Eraser { a: wipe, b: wipe, radius: 3.0 };
            assert!(outside.hits(&line, &shields), "outside eraser touches visible half: {wipe:?}");
        }
        let hidden = [Point { x: 33.0, y: 40.0, width: 6.0 }, Point { x: 33.0, y: 100.0, width: 6.0 }];
        let along = Eraser { a: [33.0, 40.0], b: [33.0, 100.0], radius: 6.0 };
        assert!(!along.hits(&hidden, &shields));
        assert!(along.cut(&hidden, &shields).is_none());
    }
}
