use std::sync::Arc;

use canvas_model::dash::Dash;
use canvas_model::mind_map::MAX_MAP_POINTS;
use canvas_model::stroke::{Point, StrokeStyle};

type Xy = [f64; 2];

#[derive(Clone, Copy, PartialEq)]
struct Sample {
    xy: Xy,
    width: f64,
}

fn sample(p: Point) -> Sample {
    Sample { xy: [f64::from(p.x), f64::from(p.y)], width: f64::from(p.width) }
}

fn point(s: Sample) -> Point {
    Point { x: s.xy[0] as f32, y: s.xy[1] as f32, width: s.width as f32 }
}

fn xy(p: Point) -> Xy { [f64::from(p.x), f64::from(p.y)] }

fn delta(a: Xy, b: Xy) -> Xy { [b[0] - a[0], b[1] - a[1]] }

fn length([x, y]: Xy) -> f64 { (x * x + y * y).sqrt() }

fn mix(a: Xy, b: Xy, t: f64) -> Xy {
    [a[0] * (1. - t) + b[0] * t, a[1] * (1. - t) + b[1] * t]
}

fn turn(knots: &[Sample], i: usize) -> f64 {
    if i + 1 == knots.len() { return 0.; }
    let [x, y] = delta(knots[i - 1].xy, knots[i].xy);
    let [u, v] = delta(knots[i].xy, knots[i + 1].xy);
    let angle = (x * v - y * u).atan2(x * u + y * v).abs();
    if angle + 1e-5 >= 75_f64.to_radians() { 0. } else { angle }
}

fn interpolate(a: Sample, b: Sample, t: f64) -> Sample {
    Sample { xy: mix(a.xy, b.xy, t), width: a.width + (b.width - a.width) * t }
}

fn curve(points: &[Point], fitted: bool, tip: &mut Option<u32>) -> Vec<Sample> {
    *tip = tip.and_then(|i| points.get(..=i as usize)).map(|prefix| {
        prefix.windows(2).filter(|pair| xy(pair[0]) != xy(pair[1])).count() as u32
    });
    let mut knots: Vec<_> = points.iter().map(|p| sample(*p)).collect();
    knots.dedup_by(|next, previous| {
        if next.xy != previous.xy { return false; }
        *previous = *next;
        true
    });
    if fitted || knots.len() < 3 { return knots; }
    let knot = *tip;
    let mut line = Vec::with_capacity(knots.len());
    line.push(knots[0]);
    let mut remaining = MAX_MAP_POINTS;
    let mut before = 0_f64;
    for i in 1..knots.len() {
        if remaining == 0 {
            line.extend_from_slice(&knots[i..]);
            break;
        }
        let after = turn(&knots, i);
        let a = knots[i - 1].xy;
        let b = knots[i].xy;
        let d = delta(a, b);
        let distance = length(d);
        if before + after > 0. && distance > 1e-6 {
            let p = if before == 0. { mix(a, b, -1.) } else { knots[i - 2].xy };
            let q = if after == 0. { mix(a, b, 2.) } else { knots[i + 1].xy };
            let start = length(delta(p, a)).sqrt();
            let span = distance.sqrt();
            let end = start + span;
            let last = end + length(delta(b, q)).sqrt();
            let at = |t: f64| {
                let u = start + t * span;
                let left = mix(p, a, u / start);
                let middle = mix(a, b, t);
                let right = mix(b, q, (u - end) / (last - end));
                mix(mix(left, middle, u / end), mix(middle, right, (u - start) / (last - start)), t)
            };
            let bend = [0.25, 0.5, 0.75].into_iter().map(|t| {
                let [x, y] = delta(a, at(t));
                (x * d[1] - y * d[0]).abs() / distance
            }).fold(0., f64::max);
            let width = (knots[i - 1].width + knots[i].width) / 2.;
            let limit = (before.max(after) * 90. / std::f64::consts::PI).ceil() as usize;
            let pieces = ((bend / (0.02 * width.max(1e-6))).sqrt().ceil() as usize)
                .min(limit).min(24).min(remaining + 1);
            for j in 1..pieces {
                let t = j as f64 / pieces as f64;
                line.push(Sample { xy: at(t), width: interpolate(knots[i - 1], knots[i], t).width });
                if knot.is_some_and(|index| index as usize >= i) {
                    *tip = tip.map(|index| index + 1);
                }
                remaining -= 1;
            }
        }
        line.push(knots[i]);
        before = after;
    }
    line
}

fn sides(s: Sample, [left, top, right, bottom]: [f64; 4]) -> [f64; 4] {
    let [x, y] = s.xy;
    let r = s.width / 2.;
    [x + r - left, y + r - top, right - x + r, bottom - y + r]
}

fn interval(a: Sample, b: Sample, clip: [f64; 4]) -> Option<(f64, f64)> {
    let (mut start, mut end) = (0_f64, 1_f64);
    for (u, v) in sides(a, clip).into_iter().zip(sides(b, clip)) {
        if u <= 0. && v <= 0. { return None; }
        if u <= 0. { start = start.max(u / (u - v)); }
        if v <= 0. { end = end.min(u / (u - v)); }
    }
    (start < end).then_some((start, end))
}

fn clipped_runs(line: &[Sample], clip: [f64; 4], mut emit: impl FnMut(f64, usize, usize, Vec<Sample>)) {
    if let [p] = line {
        if interval(*p, *p, clip).is_some() { emit(0., 0, 0, vec![*p]); }
        return;
    }
    let mut run = Vec::new();
    let mut at = 0_f64;
    let mut prefix = 0_f64;
    let mut first = 0;
    let mut last = 0;
    for (i, pair) in line.windows(2).enumerate() {
        let (a, b) = (pair[0], pair[1]);
        let len = length(delta(a.xy, b.xy));
        let visible = interval(a, b, clip);
        if let Some((start, end)) = visible {
            if run.is_empty() {
                first = i;
                prefix = at + start * len;
                run.push(interpolate(a, b, start));
            }
            last = i + usize::from(end == 1.);
            run.push(interpolate(a, b, end));
        }
        at += len;
        if visible.is_some_and(|(_, end)| end == 1.) { continue; }
        if !run.is_empty() { emit(prefix, first, last, std::mem::take(&mut run)); }
    }
    if !run.is_empty() { emit(prefix, first, last, run); }
}

pub(super) fn project(
    style: StrokeStyle,
    points: &Arc<[Point]>,
    clip: [f64; 4],
    preview: bool,
    mut emit: impl FnMut(StrokeStyle, Arc<[Point]>),
) {
    let mut tip = style.dash.and_then(|d| d.solid_from);
    let line = curve(points, style.dash.is_some_and(|d| d.fitted), &mut tip);
    let inside = |s: &Sample| sides(*s, clip).into_iter().all(|v| v > 0.);
    let solid = Dash { fitted: true, solid_from: Some(0), ..Default::default() };
    let fitted_dash = || style.dash.map(|mut dash| {
        dash.solid_from = tip;
        dash.fitted = true;
        dash
    });
    if line.iter().all(inside) {
        if preview && points.windows(2).any(|pair| xy(pair[0]) == xy(pair[1])) {
            let fitted = StrokeStyle { dash: Some(fitted_dash().unwrap_or(solid)), ..style };
            let flat: Vec<_> = line.iter().map(|s| point(*s)).collect();
            emit(fitted, flat.into());
        } else {
            emit(style, Arc::clone(points));
        }
        return;
    }
    if style.fill_opacity > 0 || !preview {
        if line.iter().any(inside) || line.windows(2).any(|p| interval(p[0], p[1], clip).is_some())
            || style.fill_opacity > 0 && surrounds(&line, clip)
        {
            emit(style, Arc::clone(points));
        }
        return;
    }
    let fitted = StrokeStyle { dash: Some(solid), ..style };
    if let Some(dash) = fitted_dash() {
        let origin = line.first().map_or(0., |s| s.width);
        let mut remaining = crate::preview::MAX_MAP_PREVIEW_POINTS;
        clipped_runs(&line, clip, |prefix, first, last, run| {
            let mut piece = dash;
            let stroke: Vec<_> = run.iter().map(|s| point(*s)).collect();
            piece.phase = Dash::phase_at(dash.phase * origin + prefix, origin as f32);
            piece.solid_from = dash.solid_from.filter(|&i| i as usize <= last)
                .map(|i| i.saturating_sub(first as u32));
            piece.clipped_preview(&stroke, origin as f32, &mut remaining, |part| {
                emit(fitted, part.into());
            });
        });
    } else {
        clipped_runs(&line, clip, |_, _, _, run| {
            let flat: Vec<_> = run.iter().map(|s| point(*s)).collect();
            emit(fitted, flat.into());
        });
    }
}

fn surrounds(line: &[Sample], [left, top, right, bottom]: [f64; 4]) -> bool {
    let x = (left + right) / 2.;
    let y = (top + bottom) / 2.;
    let mut winding = 0;
    for pair in line.windows(2) {
        let [a, b] = pair[0].xy;
        let [c, d] = pair[1].xy;
        if (b > y) != (d > y) && a + (c - a) * (y - b) / (d - b) > x {
            winding += if d > b { 1 } else { -1 };
        }
    }
    winding != 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renderer_knots_take_the_last_width_and_skip_fitted_or_sharp_spans() {
        let a = Point { x: 102., y: 10., width: 2. };
        let b = Point { y: 70., ..a };
        let c = Point { x: 162., y: 100., ..a };
        let repeated = [a, Point { width: 5., ..b }, b, c];
        assert!(curve(&repeated, true, &mut None) == [sample(a), sample(b), sample(c)]);
        assert!(curve(&repeated[..3], false, &mut None) == [sample(a), sample(b)]);
        let corner = [a, b, Point { y: 70., ..c }];
        assert!(curve(&corner, false, &mut None) == corner.map(sample));
        let min_x = curve(&repeated, false, &mut None).iter().map(|s| s.xy[0]).fold(f64::INFINITY, f64::min);
        assert!((97.7..98.2).contains(&min_x));
    }

    #[test]
    fn curve_keeps_all_original_knots_when_subdivision_runs_out() {
        let points: Vec<_> = (0..24_000).map(|i| Point {
            x: i as f32 / 2., y: (i % 2) as f32 * 0.25, width: 0.0001,
        }).collect();
        let line = curve(&points, false, &mut None);
        assert_eq!(line.len(), points.len() + 200_000);
        let tail: Vec<_> = points[23_000..].iter().map(|p| sample(*p)).collect();
        assert!(line.ends_with(&tail));
    }

    #[test]
    fn a_visible_dash_interval_that_is_all_gap_is_never_solidified() {
        let points: Arc<[Point]> = [
            Point { x: -1804., y: 20., width: 1. },
            Point { x: 1., y: 20., width: 1. },
        ].into();
        let runs = |phase: f64| {
            let style = StrokeStyle {
                dash: Some(Dash { phase, ..Default::default() }),
                ..StrokeStyle::DEFAULT_PEN
            };
            let mut emitted = Vec::new();
            project(style, &points, [0., 0., 100., 100.], true, |_, part| emitted.push(part));
            emitted
        };
        assert!(runs(0.).is_empty());
        let ink = runs(2.5);
        assert_eq!(ink.len(), 1);
        assert!(ink[0].iter().all(|p| p.y == 20. && p.x >= -1. && p.x <= 1.5));
    }

    #[test]
    fn f64_curve_samples_survive_clip_edges_that_f32_rounds_away() {
        let points: Arc<[Point]> = [
            Point { x: 102., y: 10., width: 1.8 },
            Point { x: 102., y: 70., width: 1.8 },
            Point { x: 138., y: 118., width: 1.8 },
        ].into();
        let mut emitted = Vec::new();
        project(
            StrokeStyle::DEFAULT_PEN, &points,
            [-1000., -1000., 98.433334, 1000.], true,
            |_, part| emitted.push(part),
        );
        assert!(!emitted.is_empty());
        assert!(emitted.iter().all(|part| part.len() >= 2));
    }

    fn clipped_dashes(knots: &[(f32, f32)], solid_from: Option<u32>) -> Vec<Arc<[Point]>> {
        let points = knots.iter().map(|&(x, width)| Point { x, y: 20., width }).collect();
        let style = StrokeStyle {
            dash: Some(Dash { fitted: true, solid_from, phase: 0. }),
            ..StrokeStyle::DEFAULT_PEN
        };
        let mut runs = Vec::new();
        project(style, &points, [0., 0., 100., 100.], true, |_, run| runs.push(run));
        runs
    }

    #[test]
    fn clipped_dash_period_uses_original_width_without_replacing_edge_pressure() {
        let runs = clipped_dashes(&[(-12.75, 2.), (11.25, 1.)], None);
        assert_eq!(runs[0][0].width, 1.5);
        assert_eq!(runs[0].last().unwrap().x, 5.25);
        let widening = clipped_dashes(&[(-12., 2.), (0., 0.), (10., 2.)], None);
        assert_eq!(widening[0][0].width, 0.);
        assert_eq!(widening[0].last().unwrap().x, 6.);
    }

    #[test]
    fn clipped_solid_tail_keeps_its_original_vertex_even_after_reentry() {
        let runs = clipped_dashes(&[(-10., 2.), (30., 2.), (120., 2.), (50., 2.)], Some(0));
        assert_eq!(runs.len(), 2);
        assert_eq!(runs[1].last().unwrap().x, 50.);
        let looped = clipped_dashes(&[(-13., 2.), (5., 2.), (17., 2.), (5., 2.), (40., 2.)], Some(3));
        assert!(looped.len() > 2);
        assert_eq!(looped.last().unwrap().last().unwrap().x, 40.);
    }
}
