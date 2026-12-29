use super::{smooth, Point};
use std::collections::VecDeque;

const TAPER: f64 = 10.0;

#[derive(Clone, Debug)]
struct Sample {
    distance: f64,
    end: usize,
}

#[derive(Clone, Debug, Default)]
pub(super) struct Fountain {
    motion: VecDeque<(u64, f64, f64)>,
    samples: Vec<Sample>,
    tail: usize,
    previous_tail: usize,
}

impl Fountain {
    pub(super) fn merge(&mut self, x: f32, y: f32, raw: &mut Vec<Point>) {
        if raw.last().is_some_and(|last| (last.x, last.y) == (x, y)) {
            self.samples.pop();
            raw.pop();
            self.tail = self.previous_tail;
        }
    }

    pub(super) fn unchanging(&self) -> usize {
        self.tail.min(self.previous_tail).checked_sub(1).map_or(0, |i| self.samples[i].end)
    }

    fn speed(&mut self, time: u64, x: f64, y: f64) -> f64 {
        let start = time.saturating_sub(50_000);
        while self.motion.back().is_some_and(|m| m.0 >= time) {
            self.motion.pop_back();
        }
        self.motion.push_back((time, x, y));
        while self.motion.get(1).is_some_and(|m| m.0 <= start) {
            self.motion.pop_front();
        }
        let (t, mut a, mut b) = self.motion[0];
        if t < start {
            let (next, u, v) = self.motion[1];
            let f = (start - t) as f64 / (next - t) as f64;
            a += (u - a) * f;
            b += (v - b) * f;
        }
        (x - a).hypot(y - b) / ((time - t.max(start)) as f64 / 1000.0).max(1.0)
    }

    pub(super) fn width(&mut self, xy: [f64; 2], time: u64, pressure: f32, base: f32, floor: f32) -> f32 {
        let speed = self.speed(time, xy[0], xy[1]);
        floor + (base - floor) * (0.35 + 0.65 * pressure) / (1.0 + (speed / 0.85).powi(2)) as f32
    }

    pub(super) fn append(&mut self, raw: &[Point], points: &mut Vec<Point>, zoom: f64, floor: f32, smoothing: usize) -> usize {
        let last = raw.len() - 1;
        let total = self.samples.last().map_or(0.0, |s| {
            let a = raw[last - 1];
            let b = raw[last];
            s.distance + f64::from(b.x - a.x).hypot(f64::from(b.y - a.y)) * zoom
        });
        self.samples.push(Sample { distance: total, end: 0 });
        self.previous_tail = self.tail;
        let start = self.tail;
        let settled = if start == 0 { 0 } else { self.samples[start - 1].end };
        points.truncate(settled);
        for i in start..=last {
            let at = self.samples[i].distance;
            let p = smooth(raw, i, smoothing);
            let tapered = |mut point: Point, distance: f64| {
                let u = if total == 0.0 { 1.0 } else { (distance.min(total - distance) / TAPER).clamp(0.0, 1.0) as f32 };
                point.width = floor + (point.width - floor) * u * u * (3.0 - 2.0 * u);
                point
            };
            if i > 0 {
                let from = self.samples[i - 1].distance;
                let length = at - from;
                if length > TAPER {
                    let a = Point { width: raw[i - 1].width, ..*points.last().unwrap() };
                    let reach = TAPER.min(length / 2.0);
                    for step in (1_i32..=5).chain((1..=5).rev().map(|n| -n)) {
                        let d = reach * f64::from(step.abs()) / 5.0;
                        if step == -5 && length <= 2.0 * TAPER { continue; }
                        let offset = if step > 0 { d } else { length - d };
                        if (from + offset).min(total - from - offset) > TAPER { continue; }
                        let f = (offset / length) as f32;
                        points.push(tapered(Point {
                            x: a.x + (p.x - a.x) * f,
                            y: a.y + (p.y - a.y) * f,
                            width: a.width + (p.width - a.width) * f,
                        }, from + offset));
                    }
                }
            }
            points.push(tapered(p, at));
            self.samples[i].end = points.len();
            if total - at >= TAPER && last - i >= smoothing { self.tail = i + 1; }
        }
        settled
    }
}

#[cfg(test)]
mod tests {
    use crate::stroke::{PenKind, Stroke};

    fn pen(width: f32, zoom: f64) -> Stroke {
        Stroke::new(Default::default(), width / zoom as f32, zoom).with_pen(PenKind::Fountain)
    }

    #[test]
    fn fountain_dot_floor_pressure_and_settled_tail() {
        let mut s = pen(1.0, 1.0);
        s.push(0.0, 0.0, Some(0.5), 0);
        assert_eq!(s.points()[0].width, 0.75 + 0.25 * 0.675);
        s.push(0.0, 0.0, None, 0);
        assert_eq!(s.points().len(), 1);
        s.push(10.0, 0.0, None, 100_000);
        s.push(20.0, 0.0, Some(1.0), 200_000);
        let settled = s.points().to_vec();
        assert_eq!(settled[0].width, 0.75);
        assert_eq!(settled[2].width, 0.75);
        let expected = 0.75 + 0.25 * 0.675 / (1.0 + (0.1_f32 / 0.85).powi(2));
        assert!((settled[1].width - expected).abs() < 1e-6);
        s.push(89.0, 0.0, None, 201_000);
        assert_eq!(s.points()[..2], settled[..2]);
        assert_eq!(s.points().last().unwrap().width, 0.75);
    }

    #[test]
    fn fountain_keeps_every_place_that_shares_a_time() {
        let mut s = pen(3.0, 1.0);
        for x in [0.0, 4.0, 8.0] { s.push(x, 0.0, None, 0); }
        assert_eq!(s.points().iter().map(|p| p.x).collect::<Vec<_>>(), [0.0, 4.0, 8.0]);
    }

    #[test]
    fn fountain_smooths_fast_strokes_like_the_ballpoint_and_keeps_them_on_lift() {
        let mut pens = [PenKind::Fountain, PenKind::Ballpoint]
            .map(|kind| Stroke::new(Default::default(), 3.0, 1.0).smoothed(8).with_pen(kind));
        for i in 0_u64..30 {
            let y = if i % 2 == 0 { 0.0 } else { 6.0 };
            for pen in &mut pens { pen.push(i as f32 * 8.0, y, None, i * 8_000); }
        }
        let [fountain, ballpoint] = &mut pens;
        let placed: Vec<_> = fountain.points().iter().map(|p| (p.x, p.y)).collect();
        assert_eq!(placed, ballpoint.points().iter().map(|p| (p.x, p.y)).collect::<Vec<_>>());
        fountain.push(232.0, 6.0, None, 240_000);
        assert_eq!(placed, fountain.points().iter().map(|p| (p.x, p.y)).collect::<Vec<_>>());
    }

    #[test]
    fn a_fast_fountain_stroke_gains_points_only_at_its_ends() {
        let mut fast = pen(3.0, 1.0);
        for i in 0_u64..100 { fast.push(i as f32 * 25.0, 0.0, None, i * 8_000); }
        assert!(fast.points().len() <= 120, "{}", fast.points().len());
    }

    #[test]
    fn fountain_replay_at_two_rates_and_three_zooms() {
        for pressure in [true, false] {
            let mut min = [f32::INFINITY; 121];
            let mut max = [0.0_f32; 121];
            for zoom in [0.25, 1.0, 8.0] {
                for hz in [60, 120] {
                    let mut s = pen(3.0, zoom);
                    for i in 0..=hz {
                        let t = i as f64 / hz as f64;
                        let b = t * std::f64::consts::TAU;
                        let x = (420.0 * t - 35.0 * b.sin()) / zoom;
                        let y = 45.0 * (2.0 * b).sin() / zoom;
                        let p = pressure.then_some((0.5 + 0.48 * b.sin()) as f32);
                        s.push(x as f32, y as f32, p, (t * 1e6).round() as u64);
                    }
                    let samples = &s.fountain.as_ref().unwrap().samples;
                    assert_eq!(samples.len(), hz + 1);
                    let width = |j: usize| s.points()[samples[j].end - 1].width;
                    for i in 0..=120 {
                        let j = i * hz;
                        let w = (width(j / 120) + width(j.div_ceil(120))) * 0.5 * zoom as f32;
                        min[i] = min[i].min(w);
                        max[i] = max[i].max(w);
                    }
                }
            }
            let spread = (0..=120).map(|i| max[i] - min[i]).fold(0.0, f32::max);
            assert!(spread < 0.021, "{spread}");
        }
    }
}
