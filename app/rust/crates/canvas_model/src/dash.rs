use crate::erase::{lerp, Eraser};
use crate::shape::curved;
use crate::stroke::Point;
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
        !length.is_finite() || length > MAX_RUNS as f64 * PERIOD * f64::from(line[0].width)
    }

    fn suffix(self, start: f64, head: Option<Point>, piece: &[Point]) -> Self {
        let phase = Self::phase_at(self.phase * f64::from(piece[0].width) + start, piece[0].width);
        let solid_from = head.and_then(|tip| piece.iter().position(|&p| p == tip)).map(|i| i as u32);
        Self { phase, solid_from, fitted: true }
    }

    pub(crate) fn erase<T>(self, points: &[Point], eraser: Eraser, shields: &[[f64; 4]], whole: bool,
        keep: impl Fn(Option<Self>, Vec<Point>) -> T) -> Option<Vec<T>> {
        let line = self.line(points);
        let tip = self.solid_from.and_then(|i| points.get(i as usize)).copied();
        if Self::overlong(&line) {
            if whole { return eraser.hits(&line, shields).then(Vec::new); }
            return eraser.cut_with(points, shields, |piece, _, _| keep(None, piece));
        }
        let head = tip.and_then(|tip| line.iter().position(|&p| p == tip));
        let fitted = Self { fitted: true, solid_from: head.map(|i| i as u32), ..self };
        let mut hit = false;
        fitted.runs(&line, |run| hit = hit || eraser.hits(run, shields));
        if !hit { return None; }
        if whole { return Some(Vec::new()); }
        let mut at = 0;
        let mut length = 0.0;
        let pieces = eraser.cut_with(&line, shields, |piece, index, fraction| {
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

    pub fn preview_runs(self, points: &[Point], remaining: &mut usize, mut emit: impl FnMut(&[Point])) {
        let Some(first) = points.first() else { return; };
        let length = points.windows(2).map(|pair| distance(pair[0], pair[1])).sum::<f64>();
        let periods = (length / (PERIOD * f64::from(first.width))).ceil() as usize;
        let cost = periods.saturating_mul(2).saturating_add(points.len());
        if cost > *remaining { return emit(points); }
        *remaining -= cost;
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
        let tip = self.solid_from.and_then(|i| points.get(i as usize));
        let mut solid = tip == Some(first);
        let phase = Self::phase_at(self.phase * width, first.width);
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
                if ink {
                    emit(&run);
                    run.clear();
                }
                ink = !ink;
                edge += Self::run(first.width);
            }
            if Some(&b) == tip {
                solid = true;
                ink = true;
            }
            if ink && run.last() != Some(&b) { run.push(b); }
            at = end;
        }
        if !run.is_empty() { emit(&run); }
    }
}
