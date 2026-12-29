use std::sync::Arc;
use crate::stroke::Point;

pub fn inside(polygon: &[[f64; 2]], p: [f64; 2]) -> bool {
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

fn picked_counted(polygon: &[[f64; 2]], points: &[Point]) -> (bool, usize) {
    if points.is_empty() || polygon.len() < 2 {
        return (false, 0);
    }
    let mut needed = points.len().div_ceil(2);
    let mut misses_left = points.len() - needed + 1;
    for (i, p) in points.iter().enumerate() {
        if inside(polygon, [f64::from(p.x), f64::from(p.y)]) {
            needed -= 1;
            if needed == 0 {
                return (true, i + 1);
            }
        } else {
            misses_left -= 1;
            if misses_left == 0 {
                return (false, i + 1);
            }
        }
    }
    (false, points.len())
}

pub fn picked(polygon: &[[f64; 2]], points: &[Point]) -> bool {
    picked_counted(polygon, points).0
}

pub fn transformed(offset: [f32; 2], points: &Arc<[Point]>, pu: [f64; 2], k: f64, theta: f64,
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
        let u = [[0.0, 0.0], [10.0, 0.0], [10.0, 10.0], [6.0, 10.0], [6.0, 2.0], [4.0, 2.0], [4.0, 10.0], [0.0, 10.0]];
        let dot = |x: f32, y: f32| [Point { x, y, width: 1.0 }];
        assert!(picked(&u, &dot(2.0, 5.0)));
        assert!(picked(&u, &dot(8.0, 5.0)));
        assert!(!picked(&u, &dot(5.0, 5.0)), "inside the notch");
        assert!(picked(&u, &dot(5.0, 1.0)), "below the notch");
        assert!(!picked(&u, &dot(11.0, 5.0)));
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
        let (o, p) = transformed([1.0, 1.0], &points, [0.0, 0.0], 2.0, 0.0, [0.0; 2]);
        let p = p.unwrap();
        close(at(o, &p, 0), [2.0, 2.0, 4.0]);
        close(at(o, &p, 1), [10.0, 2.0, 6.0]);
        let (o, p) = transformed([1.0, 1.0], &points, [1.0, 1.0], 1.0, std::f64::consts::FRAC_PI_2, [0.0; 2]);
        let p = p.unwrap();
        close(at(o, &p, 0), [1.0, 1.0, 2.0]);
        close(at(o, &p, 1), [1.0, 5.0, 3.0]);
        let (o, p) = transformed([1.0, 0.0], &points, [0.0, 0.0], 2.0, std::f64::consts::PI, [10.0, 0.0]);
        let p = p.unwrap();
        close(at(o, &p, 0), [8.0, 0.0, 4.0]);
        close(at(o, &p, 1), [0.0, 0.0, 6.0]);
    }

    fn pt(x: f32, y: f32) -> Point {
        Point { x, y, width: 1.0 }
    }

    fn baseline_picked(polygon: &[[f64; 2]], points: &[Point]) -> bool {
        let count = points.iter().filter(|p| inside(polygon, [f64::from(p.x), f64::from(p.y)])).count();
        !points.is_empty() && 2 * count >= points.len()
    }

    fn irregular_concave() -> [[f64; 2]; 16] {
        [
            [0.0, 0.0], [40.0, 0.0], [40.0, 40.0], [32.0, 40.0],
            [32.0, 12.0], [26.0, 12.0], [26.0, 34.0], [20.0, 34.0],
            [20.0, 8.0], [14.0, 8.0], [14.0, 36.0], [8.0, 36.0],
            [8.0, 16.0], [4.0, 20.0], [4.0, 40.0], [0.0, 40.0],
        ]
    }

    fn expected_visits(polygon: &[[f64; 2]], points: &[Point]) -> (bool, usize) {
        let n = points.len();
        if n == 0 || polygon.len() < 2 {
            return (false, 0);
        }
        let mut hits = 0usize;
        for (i, p) in points.iter().enumerate() {
            if inside(polygon, [f64::from(p.x), f64::from(p.y)]) {
                hits += 1;
                if 2 * hits >= n {
                    return (true, i + 1);
                }
            } else {
                let remaining = n - (i + 1);
                if 2 * (hits + remaining) < n {
                    return (false, i + 1);
                }
            }
        }
        (false, n)
    }

    fn assert_matches_baseline(polygon: &[[f64; 2]], points: &[Point], label: &str) {
        let expected = baseline_picked(polygon, points);
        let (actual, visited) = picked_counted(polygon, points);
        assert_eq!(picked(polygon, points), expected, "{label}");
        assert_eq!(actual, expected, "{label}");
        assert_eq!((actual, visited), expected_visits(polygon, points), "{label}");
        assert!(visited <= points.len(), "{label}");
    }

    #[test]
    fn ties_and_odd_even_thresholds_preserve_exact_boundary_decisions() {
        let rect = [[0.0, 0.0], [10.0, 0.0], [10.0, 10.0], [0.0, 10.0]];
        let hit = pt(5.0, 5.0);
        let miss = pt(15.0, 5.0);
        for len in [1usize, 2, 3, 4, 5, 6, 10, 11, 64, 65] {
            let need = len.div_ceil(2);
            let all_in = vec![hit; len];
            let all_out = vec![miss; len];
            assert_matches_baseline(&rect, &all_in, "all in");
            assert_matches_baseline(&rect, &all_out, "all out");
            assert!(picked(&rect, &all_in));
            assert!(!picked(&rect, &all_out));
            assert_eq!(picked_counted(&rect, &all_in), (true, need));
            assert_eq!(picked_counted(&rect, &all_out), (false, len - need + 1));

            let mut exact_hits_first = vec![hit; need];
            exact_hits_first.resize(len, miss);
            assert_matches_baseline(&rect, &exact_hits_first, "exact hits first");
            assert!(picked(&rect, &exact_hits_first));
            assert_eq!(picked_counted(&rect, &exact_hits_first), (true, need));

            let mut exact_misses_first = vec![miss; len - need];
            exact_misses_first.resize(len, hit);
            assert_matches_baseline(&rect, &exact_misses_first, "exact misses first");
            assert!(picked(&rect, &exact_misses_first));
            assert_eq!(picked_counted(&rect, &exact_misses_first), (true, len));

            let mut short_hits_first = vec![hit; need - 1];
            short_hits_first.resize(len, miss);
            assert_matches_baseline(&rect, &short_hits_first, "short hits first");
            assert!(!picked(&rect, &short_hits_first));
            assert_eq!(picked_counted(&rect, &short_hits_first), (false, len));

            let mut short_misses_first = vec![miss; len - need + 1];
            short_misses_first.resize(len, hit);
            assert_matches_baseline(&rect, &short_misses_first, "short misses first");
            assert!(!picked(&rect, &short_misses_first));
            assert_eq!(picked_counted(&rect, &short_misses_first), (false, len - need + 1));

            if len >= 2 {
                let mut worst_true: Vec<Point> = (0..len)
                    .map(|i| if i.is_multiple_of(2) { miss } else { hit })
                    .collect();
                if !len.is_multiple_of(2) {
                    worst_true[len - 1] = hit;
                } else {
                    worst_true[len - 1] = miss;
                    worst_true[len - 2] = hit;
                }
                let mut worst_false: Vec<Point> = (0..len)
                    .map(|i| if i.is_multiple_of(2) { hit } else { miss })
                    .collect();
                if len.is_multiple_of(2) {
                    worst_false[len - 1] = miss;
                    worst_false[len - 2] = miss;
                } else {
                    worst_false[len - 1] = miss;
                }
                assert_matches_baseline(&rect, &worst_true, "worst true");
                assert_matches_baseline(&rect, &worst_false, "worst false");
                assert!(picked(&rect, &worst_true));
                assert!(!picked(&rect, &worst_false));
                let expected_worst_true_visits = if len.is_multiple_of(2) { len - 1 } else { len };
                assert_eq!(picked_counted(&rect, &worst_true), (true, expected_worst_true_visits));
                assert_eq!(picked_counted(&rect, &worst_false), (false, len));
            }
        }
    }

    #[test]
    fn empty_and_degenerate_polygons_and_strokes_match_baseline() {
        let rect = [[0.0, 0.0], [10.0, 0.0], [10.0, 10.0], [0.0, 10.0]];
        let single_pt = [pt(5.0, 5.0)];
        let pair_pts = [pt(5.0, 5.0), pt(15.0, 5.0)];
        let degenerate_polys: [&[[f64; 2]]; 9] = [
            &[],
            &[[5.0, 5.0]],
            &[[f64::NAN, f64::NAN]],
            &[[0.0, 0.0], [1.0, 3.0]],
            &[[-0.3, 0.0], [0.6, 3.0]],
            &[[0.1, 0.0], [1.1, 3.0]],
            &[[0.0, 0.0], [0.0, 10.0]],
            &[[0.0, 0.0], [10.0, 0.0], [20.0, 0.0]],
            &[[5.0, 5.0], [5.0, 5.0], [5.0, 5.0]],
        ];
        assert_matches_baseline(&rect, &[], "empty stroke");
        assert!(!picked(&rect, &[]));
        assert_eq!(picked_counted(&rect, &[]), (false, 0));
        assert_eq!(picked_counted(&[], &single_pt), (false, 0));
        assert_eq!(picked_counted(&[[5.0, 5.0]], &single_pt), (false, 0));
        assert_eq!(picked_counted(&[[0.0, 0.0], [1.0, 3.0]], &pair_pts), (false, 2));
        for (idx, poly) in degenerate_polys.into_iter().enumerate() {
            assert_matches_baseline(poly, &[], &format!("degenerate {idx} empty"));
            assert_matches_baseline(poly, &single_pt, &format!("degenerate {idx} single"));
            assert_matches_baseline(poly, &pair_pts, &format!("degenerate {idx} pair"));
        }
        let seam_pts = [pt(0.0, 1.0), pt(0.0, 1.5), pt(0.3, 1.0), pt(0.6, 1.5), pt(1.0 / 3.0, 1.0)];
        for poly in [
            &[[0.0, 0.0], [1.0, 3.0]][..],
            &[[-0.3, 0.0], [0.6, 3.0]][..],
            &[[0.1, 0.0], [1.1, 3.0]][..],
        ] {
            for &p in &seam_pts {
                assert_matches_baseline(poly, &[p], "two-vertex seam single");
                assert_matches_baseline(poly, &[p, pt(9.0, 9.0)], "two-vertex seam pair");
                assert_matches_baseline(poly, &[pt(9.0, 9.0), p], "two-vertex seam reversed");
            }
        }
    }

    #[test]
    fn exact_edges_vertices_concave_notches_repeats_and_precision_match_baseline() {
        let rect = [[0.0, 0.0], [10.0, 0.0], [10.0, 10.0], [0.0, 10.0]];
        let boundary = [
            pt(0.0, 5.0), pt(10.0, 5.0), pt(5.0, 0.0), pt(5.0, 10.0),
            pt(0.0, 0.0), pt(10.0, 0.0), pt(10.0, 10.0), pt(0.0, 10.0),
        ];
        for &b in &boundary {
            assert_matches_baseline(&rect, &[b], "rect boundary single");
            assert_matches_baseline(&rect, &[b, pt(5.0, 5.0)], "rect boundary tie");
            assert_matches_baseline(&rect, &[pt(5.0, 5.0), b], "rect boundary tie rev");
        }
        assert_matches_baseline(&rect, &boundary, "rect all boundary");
        assert_matches_baseline(&rect, &[pt(5.0, 5.0); 5], "repeated inside point");
        assert_matches_baseline(&rect, &[pt(0.0, 5.0); 4], "repeated left edge point");
        assert_eq!(picked_counted(&rect, &[pt(5.0, 5.0); 5]), (true, 3));
        assert_eq!(picked_counted(&rect, &[pt(0.0, 5.0); 4]), (true, 2));

        let closed_repeated = [
            [0.0, 0.0], [0.0, 0.0], [10.0, 0.0], [10.0, 10.0],
            [10.0, 10.0], [0.0, 10.0], [0.0, 0.0],
        ];
        assert_matches_baseline(&closed_repeated, &[pt(5.0, 5.0), pt(0.0, 5.0)], "closed repeated tie");
        assert_matches_baseline(&closed_repeated, &[pt(0.0, 5.0), pt(10.0, 5.0), pt(5.0, 5.0)], "closed repeated edges");

        let concave = irregular_concave();
        let below = f32::from_bits(6.0_f32.to_bits() - 1);
        let above = f32::from_bits(6.0_f32.to_bits() + 1);
        let edge_pts = [
            pt(6.0, 18.0), pt(below, 18.0), pt(above, 18.0),
            pt(8.0, 16.0), pt(4.0, 20.0), pt(14.0, 8.0), pt(20.0, 8.0),
            pt(26.0, 12.0), pt(32.0, 12.0), pt(6.0, 25.0), pt(17.0, 25.0),
            pt(29.0, 25.0), pt(23.0, 37.0), pt(2.0, 30.0), pt(11.0, 25.0),
            pt(23.0, 25.0), pt(36.0, 25.0), pt(6.0, 17.0), pt(20.0, 4.0),
        ];
        for &p in &edge_pts {
            assert_matches_baseline(&concave, &[p], "concave single");
        }
        assert_matches_baseline(&concave, &[pt(below, 18.0), pt(6.0, 18.0)], "concave diagonal tie");
        assert_matches_baseline(&concave, &[pt(above, 18.0), pt(below, 18.0)], "concave diagonal rev");
        assert_matches_baseline(&concave, &[pt(6.0, 18.0), pt(above, 18.0)], "concave diagonal out");
        assert_eq!(picked_counted(&concave, &[pt(below, 18.0), pt(6.0, 18.0)]), (true, 1));
        assert_eq!(picked_counted(&concave, &[pt(above, 18.0), pt(below, 18.0)]), (true, 2));
        assert_eq!(picked_counted(&concave, &[pt(6.0, 18.0), pt(above, 18.0)]), (false, 2));
        assert_matches_baseline(&concave, &edge_pts, "concave all edge pts");

        let bow_tie = [[0.0, 0.0], [10.0, 10.0], [0.0, 10.0], [10.0, 0.0]];
        assert_matches_baseline(&bow_tie, &[pt(2.0, 5.0), pt(5.0, 5.0), pt(8.0, 5.0), pt(5.0, 2.0)], "bow tie");

        for [ox, oy] in [[1.0e6_f64, -1.0e6], [-1.0e6, 1.0e6]] {
            let shifted = rect.map(|[x, y]| [ox + x, oy + y]);
            let pts = [
                pt((ox + 5.0) as f32, (oy + 5.0) as f32),
                pt((ox + 0.0) as f32, (oy + 5.0) as f32),
                pt((ox + 10.0) as f32, (oy + 5.0) as f32),
                pt((ox + 5.0) as f32, (oy + 10.0) as f32),
                pt((ox + 11.0) as f32, (oy + 5.0) as f32),
            ];
            assert_matches_baseline(&shifted, &pts, "large shifted");
        }

        let tiny = [[0.0, 0.0], [1.0e-4, 0.0], [1.0e-4, 1.0e-4], [0.0, 1.0e-4]];
        let half = 0.5e-4_f32;
        let tiny_pts = [
            pt(-0.0, 0.0),
            pt(f32::MIN_POSITIVE, half),
            pt(f32::from_bits(half.to_bits() - 1), half),
            pt(f32::from_bits(half.to_bits() + 1), half),
            pt(1.0e-4, half),
        ];
        assert_matches_baseline(&tiny, &tiny_pts, "tiny precision");

        let non_finite = [pt(f32::NAN, 5.0), pt(f32::INFINITY, 5.0), pt(f32::NEG_INFINITY, 5.0), pt(5.0, 5.0)];
        assert_matches_baseline(&rect, &non_finite, "non finite points");
        let nan_poly = [[0.0, 0.0], [10.0, f64::NAN], [10.0, 10.0], [0.0, 10.0]];
        assert_matches_baseline(&nan_poly, &[pt(5.0, 5.0), pt(2.0, 2.0), pt(8.0, 8.0)], "nan poly");
    }

    #[test]
    fn exhaustive_bitmasks_up_to_twelve_points_match_baseline_and_exact_visits() {
        let rect = [[0.0, 0.0], [10.0, 0.0], [10.0, 10.0], [0.0, 10.0]];
        let hit = pt(5.0, 5.0);
        let miss = pt(15.0, 5.0);
        let mut buf = Vec::with_capacity(12);
        for len in 0..=12usize {
            let combos = 1usize << len;
            for mask in 0..combos {
                buf.clear();
                for bit in 0..len {
                    buf.push(if (mask >> bit) & 1 == 1 { hit } else { miss });
                }
                assert_matches_baseline(&rect, &buf, "exhaustive bitmask");
            }
        }
    }

    #[test]
    fn randomized_differential_against_baseline_covers_irregular_lassos_and_boundaries() {
        let mut seed = 0x9E37_79B9_7F4A_7C15_u64;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((seed >> 11) as f64) / ((1u64 << 53) as f64)
        };
        let origins = [[0.0_f64, 0.0], [1.0e4, -1.0e4], [-1.0e6, 1.0e6], [0.0, 0.0]];
        let poly_lens = [0usize, 1, 2, 3, 4, 7, 11, 16, 32];
        let stroke_lens = [0usize, 1, 2, 3, 4, 5, 8, 9, 16, 33, 64];
        let bump = |v: f32, dir: i32| {
            if !v.is_finite() {
                v
            } else if dir < 0 {
                f32::from_bits(v.to_bits().wrapping_sub(1))
            } else if dir > 0 {
                f32::from_bits(v.to_bits().wrapping_add(1))
            } else {
                v
            }
        };
        for case in 0..3_000usize {
            let [ox, oy] = origins[case % origins.len()];
            let scale = if case % origins.len() == 3 { 1.0e-3 } else { 40.0 };
            let plen = poly_lens[case % poly_lens.len()];
            let mut poly: Vec<[f64; 2]> = Vec::with_capacity(plen);
            for i in 0..plen {
                if i > 0 && case.is_multiple_of(7) && i == plen - 1 {
                    poly.push(poly[0]);
                } else if i > 0 && case.is_multiple_of(11) && i.is_multiple_of(3) {
                    poly.push(poly[i - 1]);
                } else if i > 0 && case.is_multiple_of(5) && i.is_multiple_of(2) {
                    poly.push([ox + (next() - 0.5) * scale, poly[i - 1][1]]);
                } else {
                    poly.push([ox + (next() - 0.5) * scale, oy + (next() - 0.5) * scale]);
                }
            }
            let slen = stroke_lens[(case / 3) % stroke_lens.len()];
            let mut pts = Vec::with_capacity(slen);
            for i in 0..slen {
                if i > 0 && case.is_multiple_of(13) && i.is_multiple_of(4) {
                    pts.push(pts[i - 1]);
                } else if !poly.is_empty() && (case + i).is_multiple_of(5) {
                    let v = poly[i % poly.len()];
                    pts.push(pt(v[0] as f32, v[1] as f32));
                } else if poly.len() >= 2 && (case + i).is_multiple_of(4) {
                    let a = poly[i % poly.len()];
                    let b = poly[(i + 1) % poly.len()];
                    let mx = ((a[0] + b[0]) * 0.5) as f32;
                    let my = ((a[1] + b[1]) * 0.5) as f32;
                    let dir = ((case + i) % 3) as i32 - 1;
                    pts.push(pt(bump(mx, dir), my));
                } else if !poly.is_empty() && (case + i).is_multiple_of(6) {
                    let v = poly[(case + i) % poly.len()];
                    pts.push(pt((ox + (next() - 0.5) * scale) as f32, v[1] as f32));
                } else {
                    pts.push(pt(
                        (ox + (next() - 0.5) * scale * 1.2) as f32,
                        (oy + (next() - 0.5) * scale * 1.2) as f32,
                    ));
                }
            }
            assert_matches_baseline(&poly, &pts, &format!("random case {case}"));
        }
    }

    #[test]
    fn lasso_paired_benchmark() {
        struct BenchCase<'a> {
            name: &'a str,
            strokes: Vec<Vec<Point>>,
            expected_picked: usize,
            expected_cand_visited: usize,
        }

        fn build_strokes(
            count: usize,
            len: usize,
            inside_pool: &[[f32; 2]],
            outside_pool: &[[f32; 2]],
            is_inside: impl Fn(usize, usize) -> bool,
        ) -> Vec<Vec<Point>> {
            (0..count)
                .map(|s| {
                    (0..len)
                        .map(|i| {
                            let pool = if is_inside(s, i) { inside_pool } else { outside_pool };
                            let [x, y] = pool[(s + i) % pool.len()];
                            pt(x, y)
                        })
                        .collect()
                })
                .collect()
        }

        let measure = std::env::var("CANVELIS_LASSO_BENCH").as_deref() == Ok("1");
        assert!(!measure || !cfg!(debug_assertions), "run lasso timings with --release");

        let poly = irregular_concave();
        let inside_pool: [[f32; 2]; 6] = [
            [2.0, 30.0], [11.0, 25.0], [23.0, 25.0], [36.0, 25.0], [6.0, 17.0], [20.0, 4.0],
        ];
        let outside_pool: [[f32; 2]; 6] = [
            [6.0, 25.0], [17.0, 25.0], [29.0, 25.0], [23.0, 37.0], [6.0, 18.0], [40.0, 20.0],
        ];
        for &[x, y] in &inside_pool {
            assert!(inside(&poly, [f64::from(x), f64::from(y)]));
        }
        for &[x, y] in &outside_pool {
            assert!(!inside(&poly, [f64::from(x), f64::from(y)]));
        }

        let strokes_long = if measure { 2_048usize } else { 16usize };
        let strokes_short = if measure { 16_384usize } else { 64usize };
        let groups_short = strokes_short / 4;

        let cases = [
            BenchCase {
                name: "definite_inside_even",
                strokes: build_strokes(strokes_long, 64, &inside_pool, &outside_pool, |_, _| true),
                expected_picked: strokes_long,
                expected_cand_visited: strokes_long * 32,
            },
            BenchCase {
                name: "definite_outside_even",
                strokes: build_strokes(strokes_long, 64, &inside_pool, &outside_pool, |_, _| false),
                expected_picked: 0,
                expected_cand_visited: strokes_long * 33,
            },
            BenchCase {
                name: "worst_true_even",
                strokes: build_strokes(strokes_long, 64, &inside_pool, &outside_pool, |_, i| !i.is_multiple_of(2)),
                expected_picked: strokes_long,
                expected_cand_visited: strokes_long * 64,
            },
            BenchCase {
                name: "worst_false_even",
                strokes: build_strokes(strokes_long, 64, &inside_pool, &outside_pool, |_, i| i.is_multiple_of(2) && i < 62),
                expected_picked: 0,
                expected_cand_visited: strokes_long * 64,
            },
            BenchCase {
                name: "definite_inside_odd",
                strokes: build_strokes(strokes_long, 65, &inside_pool, &outside_pool, |_, _| true),
                expected_picked: strokes_long,
                expected_cand_visited: strokes_long * 33,
            },
            BenchCase {
                name: "definite_outside_odd",
                strokes: build_strokes(strokes_long, 65, &inside_pool, &outside_pool, |_, _| false),
                expected_picked: 0,
                expected_cand_visited: strokes_long * 33,
            },
            BenchCase {
                name: "worst_true_odd",
                strokes: build_strokes(strokes_long, 65, &inside_pool, &outside_pool, |_, i| !i.is_multiple_of(2) || i == 64),
                expected_picked: strokes_long,
                expected_cand_visited: strokes_long * 65,
            },
            BenchCase {
                name: "worst_false_odd",
                strokes: build_strokes(strokes_long, 65, &inside_pool, &outside_pool, |_, i| i.is_multiple_of(2) && i < 64),
                expected_picked: 0,
                expected_cand_visited: strokes_long * 65,
            },
            BenchCase {
                name: "two_point_mixed",
                strokes: build_strokes(strokes_short, 2, &inside_pool, &outside_pool, |s, i| {
                    matches!((s % 4, i), (0, _) | (1, 0) | (2, 1))
                }),
                expected_picked: groups_short * 3,
                expected_cand_visited: groups_short * 6,
            },
        ];

        let run_baseline = |strokes: &[Vec<Point>]| -> (usize, usize, u128) {
            let start = std::time::Instant::now();
            let mut picked_total = 0usize;
            let mut visited = 0usize;
            let poly_ref = std::hint::black_box(poly.as_slice());
            for stroke in strokes {
                let stroke_ref = std::hint::black_box(stroke.as_slice());
                if std::hint::black_box(baseline_picked(poly_ref, stroke_ref)) {
                    picked_total += 1;
                }
                visited += stroke_ref.len();
            }
            (picked_total, visited, start.elapsed().as_nanos())
        };

        let run_candidate = |strokes: &[Vec<Point>]| -> (usize, usize, u128) {
            let start = std::time::Instant::now();
            let mut picked_total = 0usize;
            let mut visited = 0usize;
            let poly_ref = std::hint::black_box(poly.as_slice());
            for stroke in strokes {
                let stroke_ref = std::hint::black_box(stroke.as_slice());
                let (hit, seen) = std::hint::black_box(picked_counted(poly_ref, stroke_ref));
                if hit {
                    picked_total += 1;
                }
                visited += seen;
            }
            (picked_total, visited, start.elapsed().as_nanos())
        };

        for case in &cases {
            let (base_picked, base_visited, cold_base_ns) = run_baseline(&case.strokes);
            let (cand_picked, cand_visited, cold_cand_ns) = run_candidate(&case.strokes);
            let pts_per_stroke = case.strokes[0].len();
            let expected_base_visited = case.strokes.len() * pts_per_stroke;
            assert_eq!(base_picked, case.expected_picked, "{}", case.name);
            assert_eq!(cand_picked, case.expected_picked, "{}", case.name);
            assert_eq!(base_visited, expected_base_visited, "{}", case.name);
            assert_eq!(cand_visited, case.expected_cand_visited, "{}", case.name);
            for stroke in &case.strokes {
                let (hit, _) = picked_counted(&poly, stroke);
                assert_eq!(hit, baseline_picked(&poly, stroke), "{}", case.name);
            }
            if measure {
                for round in 0..10usize {
                    if round.is_multiple_of(2) {
                        let (bp, bv, _) = run_baseline(&case.strokes);
                        let (cp, cv, _) = run_candidate(&case.strokes);
                        assert_eq!((bp, bv), (base_picked, base_visited));
                        assert_eq!((cp, cv), (cand_picked, cand_visited));
                    } else {
                        let (cp, cv, _) = run_candidate(&case.strokes);
                        let (bp, bv, _) = run_baseline(&case.strokes);
                        assert_eq!((bp, bv), (base_picked, base_visited));
                        assert_eq!((cp, cv), (cand_picked, cand_visited));
                    }
                }
                let mut base_ns = Vec::with_capacity(50);
                let mut cand_ns = Vec::with_capacity(50);
                for round in 0..50usize {
                    let (bp, bv, bt, cp, cv, ct) = if round.is_multiple_of(2) {
                        let (bp, bv, bt) = run_baseline(&case.strokes);
                        let (cp, cv, ct) = run_candidate(&case.strokes);
                        (bp, bv, bt, cp, cv, ct)
                    } else {
                        let (cp, cv, ct) = run_candidate(&case.strokes);
                        let (bp, bv, bt) = run_baseline(&case.strokes);
                        (bp, bv, bt, cp, cv, ct)
                    };
                    assert_eq!((bp, bv), (base_picked, base_visited));
                    assert_eq!((cp, cv), (cand_picked, cand_visited));
                    base_ns.push(bt);
                    cand_ns.push(ct);
                }
                base_ns.sort_unstable();
                cand_ns.sort_unstable();
                println!(
                    "lasso case={} strokes={} pts_per_stroke={} picked={} baseline_visited={} candidate_visited={} visited_ratio={:.3} cold_base_ns={} cold_cand_ns={} warmup=10 n=50 base_p50_ns={} cand_p50_ns={} base_p95_ns={} cand_p95_ns={} base_worst_ns={} cand_worst_ns={}",
                    case.name,
                    case.strokes.len(),
                    pts_per_stroke,
                    cand_picked,
                    base_visited,
                    cand_visited,
                    cand_visited as f64 / base_visited as f64,
                    cold_base_ns,
                    cold_cand_ns,
                    base_ns[24],
                    cand_ns[24],
                    base_ns[47],
                    cand_ns[47],
                    base_ns[49],
                    cand_ns[49],
                );
            }
        }
    }
}
