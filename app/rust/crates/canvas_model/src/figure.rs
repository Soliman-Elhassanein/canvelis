use std::f64::consts::{FRAC_PI_2, PI, TAU};

use crate::stroke::Point;

pub type Spot = [f64; 2];

const LEVEL_WITHIN: f64 = 3.0_f64.to_radians();
const EXACT_STEP: f64 = PI / 12.0;
const EVEN_SIDES_WITHIN: f64 = 0.05;
const HEAD_ANGLE: f64 = 0.5;
const HEAD_PX: f64 = 20.0;
const HEAD_WIDTHS: f64 = 4.0;
const HEAD_SHARE: f64 = 0.4;
const SMOOTH_AT_ZOOM: f64 = 100.0;
const SMOOTH_WITHIN_PX: f64 = 0.5;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ShapeKind {
    Line,
    Arrow,
    Rectangle,
    Ellipse,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Figure {
    Line(Spot, Spot),
    Arrow(Spot, Spot),
    Polygon(Vec<Spot>),
    Ellipse { center: Spot, radii: [f64; 2], angle: f64 },
}

pub(crate) fn apart(a: Spot, b: Spot) -> f64 { (b[0] - a[0]).hypot(b[1] - a[1]) }

pub(crate) fn leveled(a: Spot, b: Spot, exact: bool) -> Spot {
    let angle = (b[1] - a[1]).atan2(b[0] - a[0]);
    let step = if exact { EXACT_STEP } else { FRAC_PI_2 };
    let snapped = (angle / step).round() * step;
    if !exact && (angle - snapped).abs() > LEVEL_WITHIN {
        return b;
    }
    let quarter = snapped / FRAC_PI_2;
    if (quarter - quarter.round()).abs() < 1e-9 {
        let length = apart(a, b);
        return match (quarter.round() as i64).rem_euclid(4) {
            0 => [a[0] + length, a[1]],
            1 => [a[0], a[1] + length],
            2 => [a[0] - length, a[1]],
            _ => [a[0], a[1] - length],
        };
    }
    beyond(a, snapped, apart(a, b))
}

fn beyond(from: Spot, angle: f64, length: f64) -> Spot {
    let (sin, cos) = angle.sin_cos();
    [from[0] + length * cos, from[1] + length * sin]
}

impl ShapeKind {
    pub fn between(self, from: Spot, to: Spot, exact: bool) -> Figure {
        match self {
            Self::Line => Figure::Line(from, leveled(from, to, exact)),
            Self::Arrow => Figure::Arrow(from, leveled(from, to, exact)),
            Self::Rectangle | Self::Ellipse => {
                let mut size = [to[0] - from[0], to[1] - from[1]];
                let [w, h] = size.map(f64::abs);
                let side = w.max(h);
                if exact || (w - h).abs() < side * EVEN_SIDES_WITHIN {
                    size = size.map(|v| side.copysign(v));
                }
                let to = [from[0] + size[0], from[1] + size[1]];
                if self == Self::Rectangle {
                    return Figure::Polygon(vec![from, [to[0], from[1]], to, [from[0], to[1]]]);
                }
                Figure::Ellipse {
                    center: [0, 1].map(|axis| (from[axis] + to[axis]) / 2.0),
                    radii: size.map(|v| v.abs() / 2.0),
                    angle: 0.0,
                }
            }
        }
    }
}

impl Figure {
    pub fn points(&self, width: f32, px_per_unit: f64) -> Vec<Point> {
        let line = self.line(f64::from(width) * px_per_unit);
        line.into_iter().map(|[x, y]| Point { x: (x / px_per_unit) as f32, y: (y / px_per_unit) as f32, width }).collect()
    }

    fn line(&self, width: f64) -> Vec<Spot> {
        match self {
            &Self::Line(a, b) => vec![a, b],
            &Self::Arrow(a, tip) => {
                let back = (a[1] - tip[1]).atan2(a[0] - tip[0]);
                let length = HEAD_PX.max(HEAD_WIDTHS * width).min(HEAD_SHARE * apart(a, tip));
                let [one, other] = [-HEAD_ANGLE, HEAD_ANGLE].map(|turn| beyond(tip, back + turn, length));
                sharp(&[a, tip, one, tip, other], width)
            }
            Self::Polygon(corners) => {
                let around: Vec<Spot> = corners.iter().chain(corners.first()).copied().collect();
                sharp(&around, width)
            }
            &Self::Ellipse { center, radii: [rx, ry], angle } => {
                let (sin, cos) = angle.sin_cos();
                let bend = (rx.max(ry) * SMOOTH_AT_ZOOM / (8.0 * SMOOTH_WITHIN_PX)).sqrt();
                let steps = (TAU * bend).ceil().max(64.0) as usize;
                (0..=steps).map(|i| {
                    let (up, along) = (TAU * (i % steps) as f64 / steps as f64).sin_cos();
                    let [x, y] = [rx * along, ry * up];
                    [center[0] + x * cos - y * sin, center[1] + x * sin + y * cos]
                }).collect()
            }
        }
    }
}

fn sharp(corners: &[Spot], width: f64) -> Vec<Spot> {
    let toward = |corner: Spot, other: Spot| {
        let length = apart(corner, other);
        let near = (width / 8.0).min(length / 4.0) / length;
        (length > 0.0).then(|| [0, 1].map(|axis| corner[axis] + (other[axis] - corner[axis]) * near))
    };
    let mut line = Vec::with_capacity(corners.len() * 3);
    for (i, &corner) in corners.iter().enumerate() {
        line.extend(i.checked_sub(1).and_then(|before| toward(corner, corners[before])));
        line.push(corner);
        line.extend(corners.get(i + 1).and_then(|&after| toward(corner, after)));
    }
    line
}

#[cfg(test)]
mod tests;
