use std::sync::Arc;
use crate::stroke::Point;

/// Even-odd test: whether `p` lies inside the closed `polygon`.
pub(crate) fn inside(polygon: &[[f64; 2]], p: [f64; 2]) -> bool {
    let mut result = false;
    let mut j = polygon.len().wrapping_sub(1);
    for i in 0..polygon.len() {
        let (a, b) = (polygon[i], polygon[j]);
        if (a[1] > p[1]) != (b[1] > p[1]) && p[0] < (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0] {
            result = !result;
        }
        j = i;
    }
    result
}

/// A stroke is selected when at least half of its points lie inside (Q1). `polygon` and `points`
/// are in the same units, with the stroke's offset already removed.
pub(crate) fn picked(polygon: &[[f64; 2]], points: &[Point]) -> bool {
    let count = points.iter().filter(|p| inside(polygon, [f64::from(p.x), f64::from(p.y)])).count();
    !points.is_empty() && 2 * count >= points.len()
}

/// Scales by `k` and turns by `theta` about pivot `pu`, then moves by `d`, all in the stroke's tile
/// units. Returns the new offset, and new points unless they are unchanged (shared, not copied).
pub(crate) fn transformed(offset: [f32; 2], points: &Arc<[Point]>, pu: [f64; 2], k: f64, theta: f64,
    d: [f64; 2]) -> ([f32; 2], Option<Arc<[Point]>>) {
    let (sin, cos) = theta.sin_cos();
    let turn = |[x, y]: [f64; 2]| [k * (cos * x - sin * y), k * (sin * x + cos * y)];
    let o = turn([f64::from(offset[0]) - pu[0], f64::from(offset[1]) - pu[1]]);
    let new_offset = [(pu[0] + o[0] + d[0]) as f32, (pu[1] + o[1] + d[1]) as f32];
    if k == 1.0 && theta == 0.0 { return (new_offset, None); }
    let new_points = points.iter().map(|p| {
        let [x, y] = turn([f64::from(p.x), f64::from(p.y)]);
        Point { x: x as f32, y: y as f32, width: (f64::from(p.width) * k) as f32 }
    }).collect();
    (new_offset, Some(new_points))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(start: f32, count: usize, y: f32) -> Vec<Point> {
        (0..count).map(|i| Point { x: start + i as f32, y, width: 2.0 }).collect()
    }

    #[test]
    fn rectangle_picks_strokes_with_at_least_half_their_points_inside() {
        let rect = [[0.0, 0.0], [10.25, 0.0], [10.25, 10.0], [0.0, 10.0]];
        let mut cases = 0;
        for step in -30..=30 {
            let start = step as f32 * 0.5 + 0.25;
            let points = row(start, 10, 5.0);
            let expected = points.iter().filter(|p| p.x > 0.0 && p.x < 10.25).count() * 2 >= 10;
            assert_eq!(picked(&rect, &points), expected, "row starting at {start}");
            cases += 1;
        }
        assert!(cases >= 50);
        assert!(!picked(&rect, &row(0.5, 10, 12.0)), "a row above the rectangle");
        assert!(!picked(&rect, &[]), "an empty stroke");
    }

    #[test]
    fn concave_lasso_and_single_points() {
        // A U shape: the notch between x 4..6 above y 2 is outside.
        let u = [[0.0, 0.0], [10.0, 0.0], [10.0, 10.0], [6.0, 10.0], [6.0, 2.0], [4.0, 2.0], [4.0, 10.0], [0.0, 10.0]];
        let dot = |x: f32, y: f32| [Point { x, y, width: 1.0 }];
        assert!(picked(&u, &dot(2.0, 5.0)));
        assert!(picked(&u, &dot(8.0, 5.0)));
        assert!(!picked(&u, &dot(5.0, 5.0)), "inside the notch");
        assert!(picked(&u, &dot(5.0, 1.0)), "below the notch");
        assert!(!picked(&u, &dot(11.0, 5.0)));
        // 5 of 10 points in the left arm: exactly half is picked.
        let half: Vec<Point> = (0..10).map(|i| Point { x: if i < 5 { 2.0 } else { 5.0 }, y: 3.0 + i as f32 * 0.5, width: 1.0 }).collect();
        assert!(picked(&u, &half));
        let less: Vec<Point> = (0..10).map(|i| Point { x: if i < 4 { 2.0 } else { 5.0 }, y: 3.0 + i as f32 * 0.5, width: 1.0 }).collect();
        assert!(!picked(&u, &less));
    }

    fn at(offset: [f32; 2], points: &[Point], i: usize) -> [f32; 3] {
        [offset[0] + points[i].x, offset[1] + points[i].y, points[i].width]
    }

    fn close(a: [f32; 3], b: [f32; 3]) {
        assert!(a.iter().zip(b).all(|(a, b)| (a - b).abs() < 1e-4), "{a:?} != {b:?}");
    }

    #[test]
    fn move_shares_points_and_shifts_the_offset() {
        let points: Arc<[Point]> = row(0.0, 3, 0.0).into();
        let (offset, new) = transformed([5.0, 5.0], &points, [100.0, 100.0], 1.0, 0.0, [3.0, -2.0]);
        assert_eq!(offset, [8.0, 3.0]);
        assert!(new.is_none());
    }

    #[test]
    fn scale_rotate_and_move_about_a_pivot() {
        let points: Arc<[Point]> = vec![Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 4.0, y: 0.0, width: 3.0 }].into();
        // Scale 2 about (0, 0): offset (1, 1) → (2, 2), points and widths double.
        let (o, p) = transformed([1.0, 1.0], &points, [0.0, 0.0], 2.0, 0.0, [0.0; 2]);
        let p = p.unwrap();
        close(at(o, &p, 0), [2.0, 2.0, 4.0]);
        close(at(o, &p, 1), [10.0, 2.0, 6.0]);
        // Rotate 90° about (1, 1): the point (5, 1) goes to (1, 5); widths unchanged.
        let (o, p) = transformed([1.0, 1.0], &points, [1.0, 1.0], 1.0, std::f64::consts::FRAC_PI_2, [0.0; 2]);
        let p = p.unwrap();
        close(at(o, &p, 0), [1.0, 1.0, 2.0]);
        close(at(o, &p, 1), [1.0, 5.0, 3.0]);
        // All three: scale 2, rotate 180° about (0, 0), then move (10, 0).
        let (o, p) = transformed([1.0, 0.0], &points, [0.0, 0.0], 2.0, std::f64::consts::PI, [10.0, 0.0]);
        let p = p.unwrap();
        close(at(o, &p, 0), [8.0, 0.0, 4.0]);
        close(at(o, &p, 1), [0.0, 0.0, 6.0]);
    }
}
