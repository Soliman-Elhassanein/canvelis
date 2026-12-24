use std::f64::consts::{PI, TAU};

use super::*;
use crate::shape::curve;
use crate::stroke::Point;

struct Hand(u64);

impl Hand {
    fn chance(&mut self) -> f64 {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        (self.0 >> 33) as f64 / (1_u64 << 31) as f64
    }

    fn between(&mut self, low: f64, high: f64) -> f64 { low + (high - low) * self.chance() }

    fn draws(&mut self, path: &[Spot], shake: f64) -> Vec<Spot> {
        let mut drawn = Vec::new();
        let mut drift = [0.0; 2];
        let mut place = |hand: &mut Self, p: Spot| {
            for d in &mut drift { *d = *d * 0.75 + hand.between(-shake, shake) * 0.6; }
            drawn.push([p[0] + drift[0], p[1] + drift[1]]);
        };
        for pair in path.windows(2) {
            let steps = (apart(pair[0], pair[1]) / 3.0).ceil().max(1.0);
            for i in 0..steps as usize {
                place(self, [0, 1].map(|axis| pair[0][axis] + (pair[1][axis] - pair[0][axis]) * i as f64 / steps));
            }
        }
        let end = path[path.len() - 1];
        for _ in 0..40 {
            let tremble = end.map(|v| v + self.between(-1.5, 1.5));
            place(self, tremble);
        }
        drawn
    }
}

fn turned(p: Spot, angle: f64) -> Spot {
    let (sin, cos) = angle.sin_cos();
    [p[0] * cos - p[1] * sin, p[0] * sin + p[1] * cos]
}

fn going_around(corners: &[Spot], start: f64, share: f64) -> Vec<Spot> {
    let sides: Vec<(Spot, Spot)> = pairs(corners).collect();
    let around: f64 = sides.iter().map(|(a, b)| apart(*a, *b)).sum();
    let at = |along: f64| {
        let mut left = along.rem_euclid(around);
        for (a, b) in &sides {
            let side = apart(*a, *b);
            if left <= side { return [0, 1].map(|axis| a[axis] + (b[axis] - a[axis]) * left / side); }
            left -= side;
        }
        corners[0]
    };
    (0..=400).map(|i| at(around * (start + share * i as f64 / 400.0))).collect()
}

struct Rough {
    drawn: Vec<Spot>,
    size: [f64; 2],
    angle: f64,
    what: String,
}

fn roughly(corners: impl Fn([f64; 2]) -> Vec<Spot>, sides: std::ops::Range<f64>) -> Vec<Rough> {
    let mut hand = Hand(7);
    (0..240).map(|i| {
        let long = hand.between(40.0, 420.0);
        let size = [long, (long * hand.between(sides.start, sides.end)).max(30.0)];
        let angle = hand.between(-10.0, 10.0).to_radians();
        let start = hand.chance();
        let share = hand.between(0.95, 1.08) * if i % 2 == 0 { 1.0 } else { -1.0 };
        let shake = (long * 0.02).clamp(1.0, 4.0);
        let path: Vec<Spot> = going_around(&corners(size), start, share).into_iter().map(|p| turned(p, angle)).collect();
        let what = format!("sample {i}: {size:?} turned {:.0}° from {start:.2} by {share:.2}", angle.to_degrees());
        Rough { drawn: hand.draws(&path, shake), size, angle, what }
    }).collect()
}

fn near(a: f64, b: f64, rough: &Rough, found: &Figure) {
    let slack = 0.08 * rough.size[0].max(rough.size[1]) + 3.0;
    assert!((a - b).abs() < slack, "{}: {a} is not {b} in {found:?}", rough.what);
}

fn oval(size: [f64; 2]) -> Vec<Spot> {
    (0..90).map(|i| (TAU * f64::from(i) / 90.0).sin_cos()).map(|(y, x)| [x * size[0] / 2.0, y * size[1] / 2.0]).collect()
}

fn block([w, h]: [f64; 2]) -> Vec<Spot> { vec![[-w / 2.0, -h / 2.0], [w / 2.0, -h / 2.0], [w / 2.0, h / 2.0], [-w / 2.0, h / 2.0]] }

#[test]
fn rough_ellipses_and_circles_come_out_clean() {
    for rough in roughly(oval, 0.3..1.0) {
        let found = straighten(&rough.drawn);
        let Some(Figure::Ellipse { center, radii: [rx, ry], angle }) = found else { panic!("{} is {found:?}", rough.what) };
        let shown = found.unwrap();
        assert!(angle == 0.0 || (angle.abs() - rough.angle.abs()).abs() < 0.15, "{}: {shown:?}", rough.what);
        for (a, b) in [(center[0], 0.0), (center[1], 0.0), (rx * 2.0, rough.size[0]), (ry * 2.0, rough.size[1])] { near(a, b, &rough, &shown); }
    }
    for rough in roughly(oval, 1.0..1.0001) {
        let Some(Figure::Ellipse { radii: [rx, ry], .. }) = straighten(&rough.drawn) else { panic!("{}", rough.what) };
        assert_eq!(rx, ry, "{} is a circle", rough.what);
    }
}

#[test]
fn rough_rectangles_come_out_level_with_right_corners() {
    for rough in roughly(block, 0.3..1.0) {
        let found = straighten(&rough.drawn);
        let Some(Figure::Polygon(corners)) = &found else { panic!("{} is {found:?}", rough.what) };
        let [a, b, c, d] = corners[..] else { panic!("{} is {found:?}", rough.what) };
        assert_eq!([a[1], b[0], c[1], d[0]], [b[1], c[0], d[1], a[0]], "{}: {found:?}", rough.what);
        near(b[0] - a[0], rough.size[0], &rough, found.as_ref().unwrap());
        near(c[1] - b[1], rough.size[1], &rough, found.as_ref().unwrap());
    }
}

#[test]
fn a_rectangle_or_ellipse_drawn_at_a_slant_keeps_it() {
    let mut hand = Hand(3);
    for (corners, degrees) in [(block([200.0, 110.0]), 40.0_f64), (oval([200.0, 90.0]), 35.0)] {
        let path: Vec<Spot> = going_around(&corners, 0.1, 1.0).into_iter().map(|p| turned(p, degrees.to_radians())).collect();
        let tilt = match straighten(&hand.draws(&path, 2.0)) {
            Some(Figure::Polygon(found)) if found.len() == 4 => {
                pairs(&found).for_each(|(a, b)| assert!(apart(a, b) > 90.0));
                (found[1][1] - found[0][1]).atan2(found[1][0] - found[0][0]).to_degrees().rem_euclid(90.0)
            }
            Some(Figure::Ellipse { angle, .. }) => angle.to_degrees(),
            other => panic!("{other:?}"),
        };
        assert!((tilt - degrees).abs() < 4.0, "{tilt} is not {degrees}");
    }
}

#[test]
fn rough_triangles_come_out_with_their_corners() {
    let shapes: [fn([f64; 2]) -> Vec<Spot>; 3] = [
        |[w, h]| vec![[0.0, -h / 2.0], [w / 2.0, h / 2.0], [-w / 2.0, h / 2.0]],
        |[w, h]| vec![[-w / 2.0, -h / 2.0], [w / 2.0, h / 2.0], [-w / 2.0, h / 2.0]],
        |[w, h]| vec![[w / 5.0, -h / 2.0], [w / 2.0, h / 2.0], [-w / 2.0, h / 2.0]],
    ];
    for shape in shapes {
        for rough in roughly(shape, 0.6..1.1) {
            let found = straighten(&rough.drawn);
            let Some(Figure::Polygon(corners)) = &found else { panic!("{} is {found:?}", rough.what) };
            assert_eq!(corners.len(), 3, "{}: {found:?}", rough.what);
            for want in shape(rough.size).into_iter().map(|p| turned(p, rough.angle)) {
                let miss = corners.iter().map(|&corner| apart(corner, want)).fold(f64::INFINITY, f64::min);
                near(miss, 0.0, &rough, found.as_ref().unwrap());
            }
        }
    }
}

#[test]
fn rough_lines_come_out_straight_and_level_when_nearly_level() {
    let mut hand = Hand(11);
    for i in 0..240 {
        let long = hand.between(30.0, 700.0);
        let angle = TAU * f64::from(i) / 240.0;
        let bow = hand.between(-0.015, 0.015) * long;
        let path: Vec<Spot> = (0..=60).map(|k| f64::from(k) / 60.0).map(|t| turned([t * long, bow * (t * PI).sin()], angle)).collect();
        let found = straighten(&hand.draws(&path, (long * 0.015).clamp(0.8, 4.0)));
        let Some(Figure::Line(a, b)) = found else { panic!("{long} at {angle} is {found:?}") };
        assert!(apart(a, [0.0; 2]) < 8.0 && apart(b, turned([long, 0.0], angle)) < 0.05 * long + 8.0, "{long} at {angle}: {found:?}");
        let quarter = angle.rem_euclid(FRAC_PI_2);
        if quarter.min(FRAC_PI_2 - quarter) < 0.01 && long > 300.0 { assert!(a[0] == b[0] || a[1] == b[1], "{found:?}"); }
    }
}

const WRITING: &[(&str, &[[f64; 2]])] = &[
    ("a", &[[7., 1.], [4., 0.], [1., 2.], [0., 5.], [2., 8.], [5., 7.], [7., 3.], [7., 1.], [7., 6.], [8., 8.], [10., 7.]]),
    ("b", &[[1., 0.], [1., 6.], [1., 12.], [2., 8.], [5., 6.], [7., 8.], [6., 11.], [3., 12.], [1., 11.]]),
    ("c", &[[7., 2.], [5., 0.], [2., 1.], [0., 4.], [1., 7.], [4., 8.], [7., 6.]]),
    ("d", &[[6., 7.], [3., 5.], [0., 8.], [1., 12.], [4., 12.], [6., 9.], [7., 0.], [7., 8.], [8., 12.]]),
    ("e", &[[0., 4.], [4., 4.], [7., 3.], [5., 0.], [2., 0.], [0., 4.], [2., 8.], [5., 8.], [7., 6.]]),
    ("f", &[[7., 2.], [5., 0.], [3., 2.], [3., 7.], [3., 13.], [2., 9.], [1., 6.], [6., 6.]]),
    ("g", &[[7., 1.], [3., 0.], [0., 3.], [1., 7.], [4., 7.], [7., 2.], [7., 8.], [6., 13.], [2., 14.], [0., 12.]]),
    ("h", &[[1., 0.], [1., 12.], [1., 8.], [4., 5.], [6., 7.], [6., 12.]]),
    ("k", &[[0., 0.], [0., 12.], [0., 8.], [5., 4.], [1., 7.], [6., 12.]]),
    ("m", &[[0., 0.], [0., 8.], [0., 3.], [3., 0.], [4., 3.], [4., 8.], [4., 3.], [7., 0.], [8., 3.], [8., 8.]]),
    ("n", &[[0., 0.], [0., 8.], [0., 4.], [3., 0.], [6., 2.], [6., 8.]]),
    ("p", &[[0., 0.], [0., 13.], [0., 4.], [3., 0.], [6., 2.], [6., 6.], [3., 8.], [0., 6.]]),
    ("r", &[[0., 0.], [0., 8.], [0., 4.], [2., 1.], [5., 0.]]),
    ("s", &[[6., 1.], [3., 0.], [1., 2.], [3., 4.], [6., 6.], [4., 8.], [0., 7.]]),
    ("u", &[[0., 0.], [0., 6.], [3., 8.], [6., 5.], [6., 0.], [6., 8.]]),
    ("v", &[[0., 0.], [3., 8.], [6., 0.]]),
    ("w", &[[0., 0.], [2., 8.], [4., 2.], [6., 8.], [8., 0.]]),
    ("y", &[[0., 0.], [1., 6.], [5., 6.], [6., 0.], [6., 9.], [3., 13.], [0., 11.]]),
    ("z", &[[0., 0.], [7., 0.], [0., 8.], [7., 8.]]),
    ("L", &[[0., 0.], [0., 10.], [6., 10.]]),
    ("N", &[[0., 10.], [0., 0.], [6., 10.], [6., 0.]]),
    ("B", &[[0., 0.], [0., 12.], [0., 0.], [5., 1.], [5., 5.], [0., 6.], [6., 7.], [6., 11.], [0., 12.]]),
    ("&", &[[8., 12.], [2., 4.], [3., 0.], [6., 2.], [1., 8.], [2., 12.], [6., 11.], [9., 7.]]),
    ("@", &[[7., 4.], [4., 3.], [3., 7.], [6., 7.], [7., 4.], [8., 7.], [10., 5.], [8., 0.], [3., 0.], [0., 5.], [2., 10.], [8., 10.]]),
    ("Q", &[[8.5, 8.5], [5., 10.], [1.5, 8.5], [0., 5.], [1.5, 1.5], [5., 0.], [8.5, 1.5], [10., 5.], [8.5, 8.5], [11., 11.]]),
    ("2", &[[0., 2.], [3., 0.], [6., 2.], [4., 6.], [0., 10.], [7., 10.]]),
    ("3", &[[0., 1.], [4., 0.], [5., 3.], [2., 5.], [6., 7.], [4., 11.], [0., 10.]]),
    ("4", &[[4., 0.], [0., 7.], [7., 7.], [5., 7.], [5., 3.], [5., 12.]]),
    ("5", &[[6., 0.], [1., 0.], [0., 5.], [4., 4.], [6., 7.], [4., 11.], [0., 10.]]),
    ("6", &[[6., 0.], [2., 3.], [0., 8.], [2., 12.], [5., 11.], [6., 8.], [3., 6.], [0., 9.]]),
    ("7", &[[0., 0.], [7., 0.], [3., 12.]]),
    ("8", &[[5., 1.], [2., 0.], [1., 3.], [5., 7.], [5., 11.], [2., 12.], [0., 9.], [5., 4.], [6., 1.], [4., 0.]]),
    ("9", &[[6., 3.], [3., 0.], [0., 3.], [2., 6.], [6., 4.], [6., 1.], [6., 12.]]),
    ("hi", &[[0., 0.], [0., 12.], [1., 7.], [4., 6.], [5., 12.], [8., 10.], [9., 6.], [9., 12.], [11., 11.]]),
    ("lee", &[[0., 11.], [4., 4.], [3., 0.], [1., 5.], [3., 12.], [7., 9.], [7., 6.], [5., 8.], [7., 12.], [11., 9.], [11., 6.], [9., 8.], [11., 12.], [14., 10.]]),
    ("mum", &[[0., 0.], [0., 6.], [2., 1.], [3., 6.], [5., 1.], [6., 6.], [8., 1.], [9., 6.], [12., 5.], [12., 0.], [13., 6.], [15., 0.], [15., 6.], [17., 1.], [18., 6.], [20., 1.], [21., 6.]]),
    ("on", &[[4., 0.], [0., 3.], [2., 7.], [6., 5.], [5., 0.], [4., 0.], [8., 2.], [10., 0.], [10., 7.], [13., 1.], [15., 2.], [15., 7.]]),
    ("ب", &[[14., 0.], [14., 3.], [10., 5.], [4., 5.], [0., 3.], [0., 0.]]),
    ("ح", &[[0., 1.], [4., 0.], [8., 1.], [3., 3.], [0., 7.], [2., 12.], [7., 13.]]),
    ("ع", &[[6., 1.], [3., 0.], [1., 2.], [3., 4.], [7., 3.], [2., 6.], [0., 10.], [3., 14.], [8., 13.]]),
    ("م", &[[6., 4.], [3., 2.], [1., 4.], [3., 7.], [6., 5.], [2., 6.], [0., 9.], [0., 16.]]),
    ("و", &[[6., 4.], [3., 1.], [1., 3.], [2., 6.], [6., 5.], [6., 9.], [3., 13.], [0., 14.]]),
    ("ه", &[[8., 8.], [4., 5.], [1., 1.], [6., 0.], [8., 5.], [4., 9.], [0., 6.], [4., 4.], [10., 9.]]),
    ("ي", &[[8., 1.], [5., 0.], [3., 3.], [7., 5.], [8., 8.], [4., 11.], [0., 9.], [0., 6.]]),
    ("ل", &[[7., 0.], [7., 10.], [5., 14.], [1., 13.], [0., 9.]]),
    ("س", &[[14., 0.], [13., 4.], [11., 1.], [10., 4.], [8., 1.], [7., 6.], [4., 9.], [0., 7.], [0., 3.]]),
    ("ك", &[[8., 0.], [2., 4.], [8., 7.], [7., 11.], [0., 11.]]),
    ("محمد", &[[20., 3.], [18., 1.], [16., 3.], [19., 5.], [14., 5.], [15., 1.], [11., 0.], [14., 3.], [8., 5.], [9., 2.], [7., 3.], [8., 6.], [3., 6.], [4., 2.], [1., 8.], [0., 7.]]),
    ("لا", &[[8., 0.], [6., 8.], [2., 10.], [0., 7.], [3., 6.], [5., 9.], [0., 0.]]),
];

fn written(coarse: &[Spot], size: f64) -> Vec<Spot> {
    let [w, h] = [0, 1].map(|axis| coarse.iter().map(|p| p[axis]).fold(0.0, f64::max));
    let scale = size / w.max(h);
    let points: Vec<Point> = coarse.iter().map(|p| Point { x: (p[0] * scale) as f32, y: (p[1] * scale) as f32, width: 0.1 }).collect();
    let mut path = Vec::new();
    curve(&points, |p| path.push([f64::from(p.x), f64::from(p.y)]));
    path
}

#[test]
fn writing_is_never_changed() {
    let mut hand = Hand(5);
    let mut changed = Vec::new();
    for &(name, coarse) in WRITING {
        for i in 0..60 {
            let size = 26.0 + 4.0 * f64::from(i);
            let angle = hand.between(-15.0, 15.0).to_radians();
            let path: Vec<Spot> = written(coarse, size).into_iter().map(|p| turned(p, angle)).collect();
            if let Some(found) = straighten(&hand.draws(&path, (size * 0.015).clamp(0.4, 2.0))) { changed.push(format!("{name} at {size}: {found:?}")); }
        }
    }
    assert!(changed.is_empty(), "{} of {}: {:#?}", changed.len(), WRITING.len() * 60, changed);
}

#[test]
fn scribbles_spirals_and_open_curves_are_never_changed() {
    let circle = |from: f64, to: f64, radius: &dyn Fn(f64) -> f64| -> Vec<Spot> {
        (0..=300).map(|i| f64::from(i) / 300.0).map(|t| (from + (to - from) * t, t)).map(|(a, t)| [radius(t) * a.cos(), radius(t) * a.sin()]).collect()
    };
    let mut drawings: Vec<(String, Vec<Spot>)> = Vec::new();
    for size in [30.0, 80.0, 200.0, 400.0] {
        for degrees in [40.0_f64, 60.0, 90.0, 120.0, 180.0, 240.0, 270.0, 300.0] {
            let radius = size / 2.0 / (degrees.min(180.0) / 2.0).to_radians().sin();
            drawings.push((format!("{degrees}° arc of {size}"), circle(0.3, 0.3 + degrees.to_radians(), &|_| radius)));
        }
        for turns in [1.5, 2.0, 3.0, 5.0] {
            drawings.push((format!("spiral of {turns} at {size}"), circle(0.0, TAU * turns, &|t| size / 2.0 * (0.15 + 0.85 * t))));
            drawings.push((format!("inward spiral of {turns} at {size}"), circle(0.0, -TAU * turns, &|t| size / 2.0 * (1.0 - 0.8 * t))));
        }
        for waves in [1.0, 2.0, 4.0, 8.0] {
            for height in [0.08, 0.2, 0.5] {
                let height = size * height;
                if height < 8.0 { continue; }
                let wave = (0..=300).map(|i| f64::from(i) / 300.0).map(|t| [size * t, height / 2.0 * (t * waves * TAU).sin()]).collect();
                drawings.push((format!("{waves} waves {height} high at {size}"), wave));
            }
        }
        for lines in [4, 7, 12] {
            let zigzag = (0..=lines).map(|i| [if i % 2 == 0 { 0.0 } else { size }, size * f64::from(i) / f64::from(lines)]).collect();
            drawings.push((format!("{lines} hatches at {size}"), zigzag));
        }
        let mut wild = Hand(size as u64);
        for i in 0..20 {
            let coarse: Vec<Spot> = (0..12).map(|_| [wild.between(0.0, 10.0), wild.between(0.0, 10.0)]).collect();
            drawings.push((format!("scribble {i} at {size}"), written(&coarse, size)));
        }
    }
    let mut hand = Hand(9);
    let changed: Vec<_> = drawings.iter().filter_map(|(name, path)| {
        straighten(&hand.draws(path, 1.0)).map(|found| format!("{name}: {found:?}"))
    }).collect();
    assert!(changed.is_empty(), "{} of {}: {:#?}", changed.len(), drawings.len(), changed);
}

#[test]
fn strokes_too_small_or_too_short_to_mean_a_shape_are_left_alone() {
    let mut hand = Hand(2);
    for size in [4.0, 10.0, 17.0] {
        for corners in [oval([size; 2]), block([size; 2]), vec![[0.0; 2], [size, 0.0]]] {
            assert_eq!(straighten(&hand.draws(&going_around(&corners, 0.0, 1.0), 0.5)), None, "{size}");
        }
    }
    for few in [&[][..], &[[1.0, 2.0]], &[[1.0, 2.0]; 9]] { assert_eq!(straighten(few), None); }
}

#[test]
#[cfg(not(debug_assertions))]
fn a_stroke_of_five_thousand_points_is_judged_in_time() {
    let mut hand = Hand(4);
    for (what, corners) in [("rectangle", block([900.0, 600.0])), ("ellipse", oval([900.0, 600.0]))] {
        let path: Vec<Spot> = going_around(&corners, 0.2, 1.0);
        let drawn = hand.draws(&path, 2.0);
        let drawn: Vec<Spot> = (0..5_000).map(|i| drawn[i * drawn.len() / 5_000]).collect();
        let best = (0..20).map(|_| {
            let start = std::time::Instant::now();
            assert!(std::hint::black_box(straighten(std::hint::black_box(&drawn))).is_some());
            start.elapsed()
        }).min().unwrap();
        println!("{what}: {best:?}");
        assert!(best.as_micros() < 4_000, "{what} took {best:?}");
    }
}
