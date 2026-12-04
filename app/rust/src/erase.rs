use crate::stroke::Point;

/// The area an eraser sweeps between two samples, in one stroke's local units.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Eraser {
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

    /// Negative where the eraser touches the ink drawn around `p`.
    fn clearance(&self, p: Point) -> f64 {
        self.distance([f64::from(p.x), f64::from(p.y)]) - self.radius - f64::from(p.width) / 2.0
    }

    /// The part of segment `a`→`b` the eraser touches, as parameters in 0..=1. The clearance
    /// along a segment is convex (distance to a convex set minus a linear width), so the
    /// touched part is a single interval around its minimum.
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

    pub fn hits(&self, points: &[Point]) -> bool {
        match points {
            [] => false,
            [p] => self.clearance(*p) < 0.0,
            _ => points.windows(2).any(|pair| self.covered(pair[0], pair[1]).is_some()),
        }
    }

    /// The pieces of `points` left after erasing, or `None` when the eraser misses them.
    /// Untouched points are kept as they are; each cut adds one interpolated point.
    pub fn cut(&self, points: &[Point]) -> Option<Vec<Vec<Point>>> {
        let first = *points.first()?;
        if points.len() == 1 {
            return (self.clearance(first) < 0.0).then(Vec::new);
        }
        let mut pieces = Vec::new();
        let mut piece = Vec::new();
        let mut touched = false;
        if self.clearance(first) >= 0.0 { piece.push(first); }
        for pair in points.windows(2) {
            if let Some((start, end)) = self.covered(pair[0], pair[1]) {
                touched = true;
                if start > 0.0 { piece.push(lerp(pair[0], pair[1], start)); }
                if !piece.is_empty() { pieces.push(std::mem::take(&mut piece)); }
                if end < 1.0 { piece.push(lerp(pair[0], pair[1], end)); }
            }
            if self.clearance(pair[1]) >= 0.0 { piece.push(pair[1]); }
        }
        if !piece.is_empty() { pieces.push(piece); }
        touched.then_some(pieces)
    }
}

fn lerp(a: Point, b: Point, t: f64) -> Point {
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
        let pieces = eraser.cut(&points).unwrap();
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
        assert!(far.cut(&points).is_none());
        assert!(!far.hits(&points));
        let near = Eraser { a: [5.0, 4.4], b: [5.0, 4.4], radius: 4.0 };
        assert!(near.hits(&points), "the eraser reaches the stroke's half width");
        let all = Eraser { a: [-5.0, 0.0], b: [15.0, 0.0], radius: 2.0 };
        assert_eq!(all.cut(&points).unwrap(), Vec::<Vec<Point>>::new());
        let dot = [Point { x: 0.0, y: 0.0, width: 2.0 }];
        assert!(Eraser { a: [4.5, 0.0], b: [4.5, 0.0], radius: 4.0 }.cut(&dot).unwrap().is_empty());
        assert!(Eraser { a: [5.5, 0.0], b: [5.5, 0.0], radius: 4.0 }.cut(&dot).is_none());
    }

    #[test]
    fn a_sweep_between_samples_cuts_a_stroke_it_crosses_mid_segment() {
        let points = vec![Point { x: 0.0, y: 0.0, width: 1.0 }, Point { x: 100.0, y: 0.0, width: 3.0 }];
        let eraser = Eraser { a: [50.0, -50.0], b: [50.0, 50.0], radius: 1.0 };
        let pieces = eraser.cut(&points).unwrap();
        assert_eq!(pieces.len(), 2);
        let [left, right] = [pieces[0][1], pieces[1][0]];
        assert!((left.x - (49.0 - left.width / 2.0)).abs() < 1e-3, "{left:?}");
        assert!((right.x - (51.0 + right.width / 2.0)).abs() < 1e-3, "{right:?}");
        assert!(left.width > 1.0 && left.width < 3.0);
        assert_eq!(pieces[0][0], points[0]);
        assert_eq!(pieces[1][1], points[1]);
    }
}
