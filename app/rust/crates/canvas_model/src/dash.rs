use crate::erase::{lerp, Eraser};
use crate::shape::{append_spans, curved, push_unique, Mesh, MeshMark};
use crate::stroke::{Point, Stroke, MAX_SMOOTHING};
use std::borrow::Cow;

const RUN: f64 = 3.0;
const PERIOD: f64 = RUN * 2.0;
const MAX_RUNS: usize = 32_768;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Dash {
    pub phase: f64,
    pub solid_from: Option<u32>,
    pub fitted: bool,
}

fn distance(a: Point, b: Point) -> f64 {
    (f64::from(b.x) - f64::from(a.x)).hypot(f64::from(b.y) - f64::from(a.y))
}

fn too_long(length: f64, width: f32) -> bool {
    !length.is_finite() || length > MAX_RUNS as f64 * PERIOD * f64::from(width)
}

fn reserve(length: f64, width: f32, count: usize, remaining: &mut usize) -> bool {
    let periods = (length / (PERIOD * f64::from(width))).ceil() as usize;
    let cost = periods.saturating_mul(2).saturating_add(count);
    if cost > *remaining { return false; }
    *remaining -= cost;
    true
}

#[derive(Clone, Debug)]
struct Walk {
    solid: bool,
    ink: bool,
    step: f64,
    edge: f64,
    at: f64,
    run: Vec<Point>,
}

impl Walk {
    fn new(dash: Dash, first: Point, period_width: f32, solid: bool) -> Self {
        let width = f64::from(period_width);
        let phase = Dash::phase_at(dash.phase * width, period_width);
        let ink = phase < RUN || solid;
        let edge = (if ink { RUN } else { PERIOD } - phase) * width;
        let run = if ink { vec![first] } else { Vec::new() };
        Self { solid, ink, step: Dash::run(period_width), edge, at: 0.0, run }
    }

    fn step(&mut self, a: Point, b: Point, reaches_tip: bool, emit: &mut impl FnMut(&[Point])) {
        let len = distance(a, b);
        if len == 0.0 { return; }
        let end = self.at + len;
        while !self.solid && self.edge < end {
            let p = lerp(a, b, (self.edge - self.at) / len);
            if self.run.last() != Some(&p) { self.run.push(p); }
            if self.ink {
                emit(&self.run);
                self.run.clear();
            }
            self.ink = !self.ink;
            self.edge += self.step;
        }
        if reaches_tip {
            self.solid = true;
            self.ink = true;
        }
        if self.ink && self.run.last() != Some(&b) { self.run.push(b); }
        self.at = end;
    }

    fn finish(self, mut emit: impl FnMut(&[Point])) {
        if !self.run.is_empty() { emit(&self.run); }
    }
}

impl Dash {
    pub fn run(width: f32) -> f64 { RUN * f64::from(width) }

    pub fn line(self, points: &[Point]) -> Cow<'_, [Point]> {
        if self.fitted { return Cow::Borrowed(points); }
        Cow::Owned(curved(points))
    }

    pub fn phase_at(distance: f64, width: f32) -> f64 {
        let width = f64::from(width);
        let phase = distance.rem_euclid(PERIOD * width) / width;
        if phase >= PERIOD { 0.0 } else { phase }
    }

    fn overlong(line: &[Point]) -> bool {
        let length = line.windows(2).map(|pair| distance(pair[0], pair[1])).sum::<f64>();
        too_long(length, line[0].width)
    }

    fn suffix(self, start: f64, head: Option<Point>, piece: &[Point]) -> Self {
        let phase = Self::phase_at(self.phase * f64::from(piece[0].width) + start, piece[0].width);
        let solid_from = head.and_then(|tip| piece.iter().position(|&p| p == tip)).map(|i| i as u32);
        Self { phase, solid_from, fitted: true }
    }

    pub fn erase_with<T>(self, points: &[Point], eraser: Eraser, shields: &[[f64; 4]], whole: bool,
        keep: impl Fn(Option<Self>, Vec<Point>) -> T) -> Option<Vec<T>> {
        points.first()?;
        self.erase(points, eraser, crate::erase::Shields { rects: shields, fills: &[] }, whole, keep)
    }

    pub(crate) fn erase<T>(self, points: &[Point], eraser: Eraser, shields: crate::erase::Shields<'_>, whole: bool,
        keep: impl Fn(Option<Self>, Vec<Point>) -> T) -> Option<Vec<T>> {
        let line = self.line(points);
        let tip = self.solid_from.and_then(|i| points.get(i as usize)).copied();
        if Self::overlong(&line) {
            if whole { return eraser.hits_visible(&line, shields).then(Vec::new); }
            return eraser.cut_visible(points, shields, |piece, _, _| keep(None, piece));
        }
        let head = tip.and_then(|tip| line.iter().position(|&p| p == tip));
        let fitted = Self { fitted: true, solid_from: head.map(|i| i as u32), ..self };
        let mut hit = false;
        fitted.runs(&line, |run| hit = hit || eraser.hits_visible(run, shields));
        if !hit { return None; }
        if whole { return Some(Vec::new()); }
        let mut at = 0;
        let mut length = 0.0;
        let pieces = eraser.cut_visible(&line, shields, |piece, index, fraction| {
            if head.is_some_and(|i| index >= i) { return Some(keep(None, piece)); }
            while at < index {
                length += distance(line[at], line[at + 1]);
                at += 1;
            }
            let start = length + fraction * distance(line[index], line[index + 1]);
            let dash = self.suffix(start, tip, &piece);
            let mut visible = false;
            dash.runs(&piece, |_| visible = true);
            visible.then(|| keep(Some(dash), piece))
        })?;
        Some(pieces.into_iter().flatten().collect())
    }

    pub fn clipped_preview(self, points: &[Point], width: f32, remaining: &mut usize, mut emit: impl FnMut(&[Point])) {
        let Some(first) = points.first() else { return; };
        if width <= 0. || !width.is_finite() { return; }
        let length = points.windows(2).map(|pair| distance(pair[0], pair[1])).sum::<f64>();
        if too_long(length, width) || !reserve(length, width, points.len(), remaining) { return; }
        let mut walk = Walk::new(self, *first, width, self.solid_from == Some(0));
        for (i, pair) in points.windows(2).enumerate() {
            walk.step(pair[0], pair[1], self.solid_from == Some((i + 1) as u32), &mut emit);
        }
        walk.finish(emit);
    }

    pub fn preview_runs(self, points: &[Point], remaining: &mut usize, mut emit: impl FnMut(&[Point])) {
        let Some(first) = points.first() else { return; };
        let length = points.windows(2).map(|pair| distance(pair[0], pair[1])).sum::<f64>();
        if !reserve(length, first.width, points.len(), remaining) { return emit(points); }
        self.runs(points, emit);
    }

    pub fn runs(self, points: &[Point], mut emit: impl FnMut(&[Point])) {
        let Some(first) = points.first() else { return; };
        let width = f64::from(first.width);
        if width <= 0.0 || !width.is_finite() { return; }
        let line = self.line(points);
        if Self::overlong(&line) {
            emit(&line);
            return;
        }
        let tip = self.solid_from.and_then(|i| points.get(i as usize)).copied();
        let mut walk = Walk::new(self, *first, first.width, tip == Some(*first));
        for pair in line.windows(2) { walk.step(pair[0], pair[1], tip == Some(pair[1]), &mut emit); }
        walk.finish(emit);
    }
}

#[derive(Clone, Debug)]
struct Trace {
    knots: Vec<Point>,
    next: usize,
    line: Vec<Point>,
    line_width: f32,
    walk: Walk,
}

impl Trace {
    fn new(dash: Dash, first: Point) -> Self {
        Self { knots: Vec::new(), next: 0, line: Vec::new(), line_width: first.width, walk: Walk::new(dash, first, first.width, false) }
    }

    fn advance(&mut self, end: usize, mesh: &mut Mesh) -> bool {
        if end <= self.next { return true; }
        if self.next == 0 { self.line_width = self.knots[0].width; }
        append_spans(&self.knots, self.next..end, &mut self.line);
        let length = self.line.windows(2).fold(self.walk.at, |sum, pair| sum + distance(pair[0], pair[1]));
        if too_long(length, self.line_width) { return false; }
        for pair in self.line.windows(2) {
            self.walk.step(pair[0], pair[1], false, &mut |run: &[Point]| mesh.append_run(run, [0.0; 2], true));
        }
        self.line.drain(..self.line.len() - 1);
        self.knots.drain(..end - 1);
        self.next = 1;
        true
    }
}

#[derive(Debug, Default)]
pub struct LiveDashes {
    mesh: Mesh,
    dash: Dash,
    settled: Vec<Point>,
    trace: Option<Trace>,
    mark: Option<MeshMark>,
}

impl LiveDashes {
    pub fn draw(&mut self, stroke: &Stroke, prediction_us: Option<u64>) -> &Mesh {
        let predicted = prediction_us.and_then(|us| stroke.prediction(us));
        if !self.extend(stroke.style.dash, stroke.points(), predicted) {
            stroke.mesh_ink(&mut self.mesh, prediction_us, true);
        }
        &self.mesh
    }

    fn continues(&self, dash: Dash, points: &[Point]) -> bool {
        let bits = |p: &Point| [p.x, p.y, p.width].map(f32::to_bits);
        !self.settled.is_empty() && self.dash == dash
            && points.get(..self.settled.len()).is_some_and(|start| start.iter().map(bits).eq(self.settled.iter().map(bits)))
    }

    fn extend(&mut self, dash: Option<Dash>, points: &[Point], predicted: Option<Point>) -> bool {
        let dash = dash.filter(|dash| !dash.fitted && dash.solid_from.is_none());
        let first = points.first().filter(|first| first.width > 0.0 && first.width.is_finite());
        let (Some(dash), Some(&first)) = (dash, first) else {
            self.settled.clear();
            return false;
        };
        if !self.continues(dash, points) {
            self.dash = dash;
            self.settled.clear();
            self.trace = Some(Trace::new(dash, first));
            self.mark = None;
        }
        let Some(trace) = &mut self.trace else { return false; };
        match self.mark {
            Some(mark) => self.mesh.rewind(mark),
            None => self.mesh.clear(),
        }
        let settled = points.len().saturating_sub(MAX_SMOOTHING).max(self.settled.len());
        let fresh = &points[self.settled.len()..settled];
        for &p in fresh { push_unique(&mut trace.knots, p); }
        self.settled.extend_from_slice(fresh);
        let mut whole = !trace.advance(trace.knots.len().saturating_sub(3), &mut self.mesh);
        if !whole {
            self.mark = Some(self.mesh.mark());
            let mut tail = trace.clone();
            for p in points[settled..].iter().copied().chain(predicted) { push_unique(&mut tail.knots, p); }
            whole = !tail.advance(tail.knots.len() - 1, &mut self.mesh);
            if whole { self.settled.clear(); }
            if !whole { tail.walk.finish(|run: &[Point]| self.mesh.append_run(run, [0.0; 2], true)); }
        }
        if whole { self.trace = None; }
        !whole
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reference_runs(dash: Dash, points: &[Point]) -> Vec<Vec<Point>> {
        let mut runs = Vec::new();
        let first = &points[0];
        let width = f64::from(first.width);
        let line = dash.line(points);
        let tip = dash.solid_from.and_then(|i| points.get(i as usize));
        let mut solid = tip == Some(first);
        let phase = Dash::phase_at(dash.phase * width, first.width);
        let mut ink = phase < RUN || solid;
        let mut edge = (if ink { RUN } else { PERIOD } - phase) * width;
        let mut run = Vec::new();
        if ink { run.push(*first); }
        let mut at = 0.0;
        for pair in line.windows(2) {
            let (a, b) = (pair[0], pair[1]);
            let len = distance(a, b);
            if len == 0.0 { continue; }
            let end = at + len;
            while !solid && edge < end {
                let p = lerp(a, b, (edge - at) / len);
                if run.last() != Some(&p) { run.push(p); }
                if ink { runs.push(std::mem::take(&mut run)); }
                ink = !ink;
                edge += Dash::run(first.width);
            }
            if Some(&b) == tip {
                solid = true;
                ink = true;
            }
            if ink && run.last() != Some(&b) { run.push(b); }
            at = end;
        }
        if !run.is_empty() { runs.push(run); }
        runs
    }

    fn bits(runs: &[Vec<Point>]) -> Vec<Vec<[u32; 3]>> {
        runs.iter().map(|run| run.iter().map(|p| [p.x, p.y, p.width].map(f32::to_bits)).collect()).collect()
    }

    fn mesh_bits(mesh: &Mesh) -> [Vec<u32>; 4] {
        let floats = |values: &[f32]| values.iter().map(|v| v.to_bits()).collect();
        [floats(&mesh.vertices), mesh.indices.clone(), floats(&mesh.outline_points), mesh.outline_counts.clone()]
    }

    fn wander(count: usize) -> Vec<Point> {
        let (mut x, mut y, mut angle) = (-0.0_f32, 0.0_f32, 0.2_f32);
        (0..count).map(|i| {
            if i % 13 != 5 {
                angle += if i % 17 == 8 { 1.7 } else { (i as f32 * 0.37).sin() * 0.5 };
                x += angle.cos() * (0.2 + (i % 5) as f32 * 2.3);
                y += angle.sin() * (0.2 + (i % 5) as f32 * 2.3);
            }
            Point { x, y, width: 3.0 + (i % 4) as f32 * 0.5 }
        }).collect()
    }

    #[test]
    fn runs_keep_every_bit_across_phase_fitted_ends_and_pressure() {
        let points = wander(180);
        for phase in [0.0, 1.5, 3.0, 5.999] {
            for fitted in [false, true] {
                for solid_from in [None, Some(0), Some(90), Some(900)] {
                    let dash = Dash { phase, solid_from, fitted };
                    for count in [1, 2, 3, 40, 180] {
                        let mut runs = Vec::new();
                        dash.runs(&points[..count], |run| runs.push(run.to_vec()));
                        assert_eq!(bits(&runs), bits(&reference_runs(dash, &points[..count])), "{dash:?}, {count}");
                    }
                }
            }
        }
    }

    #[test]
    fn a_growing_line_matches_a_full_rebuild_and_keeps_only_a_short_tail_open() {
        let points = wander(600);
        for phase in [0.0, 1.5, 4.25] {
            let dash = Dash { phase, ..Dash::default() };
            let mut live = LiveDashes::default();
            for count in 1..=points.len() {
                let last = points[count - 1];
                let ahead = Point { x: last.x + 11.0, y: last.y - 7.0, ..last };
                for predicted in [None, Some(ahead), Some(last), None] {
                    let line: Vec<Point> = points[..count].iter().copied().chain(predicted).collect();
                    let mut full = Mesh::default();
                    full.append_ink(&line, [0.0; 2], Some(dash), true);
                    assert!(live.extend(Some(dash), &points[..count], predicted));
                    assert_eq!(mesh_bits(&live.mesh), mesh_bits(&full), "{phase}, {count}, {predicted:?}");
                }
                assert_eq!(live.settled.len(), count.saturating_sub(MAX_SMOOTHING));
                assert!(live.trace.as_ref().unwrap().knots.len() <= 4);
                assert!(live.trace.as_ref().unwrap().line.len() <= 1);
            }
            assert!(live.mark.unwrap().outline_start > 60);
        }
    }

    #[test]
    fn a_run_that_looked_complete_moves_when_the_next_sample_bends_its_span() {
        let p = |x: f32, y: f32| Point { x, y, width: 3.0 };
        let points = [p(0.0, 0.0), p(6.0, 0.0), p(12.0, 0.0), p(15.0, 4.0)];
        let before = reference_runs(Dash::default(), &points[..3]);
        let after = reference_runs(Dash::default(), &points);
        assert_eq!(before[0].last(), Some(&p(9.0, 0.0)));
        assert_ne!(after[0].last().unwrap().y, 0.0);
    }

    #[test]
    fn crossing_the_run_limit_turns_the_whole_line_solid_and_back_with_prediction() {
        let p = |x: f32| Point { x, y: 0.0, width: 3.0 };
        let limit = (MAX_RUNS as f64 * PERIOD * 3.0) as f32;
        let mut points: Vec<Point> = (0..40).map(|i| p(i as f32 * limit / 40.0)).collect();
        let mut live = LiveDashes::default();
        let mut check = |points: &[Point], predicted: Option<Point>, reused: bool| {
            let line: Vec<Point> = points.iter().copied().chain(predicted).collect();
            let mut full = Mesh::default();
            full.append_ink(&line, [0.0; 2], Some(Dash::default()), true);
            assert_eq!(live.extend(Some(Dash::default()), points, predicted), reused);
            if reused { assert_eq!(mesh_bits(&live.mesh), mesh_bits(&full)); }
            full.outline_counts.len()
        };
        assert!(check(&points, None, true) > 1);
        assert_eq!(check(&points, Some(p(limit * 1.01)), false), 1);
        assert!(check(&points, None, true) > 1);
        points.push(p(limit * 1.01));
        assert_eq!(check(&points, None, false), 1);
        assert!(check(&points[1..], None, true) > 1);
    }
}
