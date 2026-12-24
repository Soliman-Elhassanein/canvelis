use std::f64::consts::{FRAC_PI_2, TAU};

use crate::figure::{apart, leveled, Figure, Spot};

const SMALLEST_PX: f64 = 24.0;
const TREMBLE_PX: f64 = 6.0;
const STEPS_ACROSS: f64 = 48.0;
const LEAST_STEP_PX: f64 = 1.5;
const LONGEST_PATH: f64 = 5.2;
const UNSHAKEN_STRIDE: usize = 4;
const CORNER_SPOTS: usize = 64;
const LEVEL_WITHIN: f64 = 12.0_f64.to_radians();

pub fn straighten(drawn: &[Spot]) -> Option<Figure> {
    let path = settled(drawn);
    let size = reach(&path);
    if size <= 0.0 {
        return None;
    }
    let path = evenly(&path, size)?;
    line(&path).or_else(|| closed(&path, size))
}

fn reach(path: &[Spot]) -> f64 {
    let sides = [0, 1].map(|axis| {
        let [low, high] = path.iter().fold([f64::INFINITY, f64::NEG_INFINITY], |[low, high], p| [low.min(p[axis]), high.max(p[axis])]);
        high - low
    });
    sides[0].max(sides[1])
}

fn middle(spots: &[Spot]) -> Spot {
    [0, 1].map(|axis| spots.iter().map(|p| p[axis]).sum::<f64>() / spots.len() as f64)
}

fn settled(drawn: &[Spot]) -> Vec<Spot> {
    let (Some(&first), Some(&last)) = (drawn.first(), drawn.last()) else { return Vec::new() };
    let start = drawn.iter().position(|&p| apart(first, p) > TREMBLE_PX).unwrap_or(drawn.len());
    let end = drawn.iter().rposition(|&p| apart(last, p) > TREMBLE_PX).map_or(0, |at| at + 1);
    if start >= end {
        return Vec::new();
    }
    let mut path = vec![middle(&drawn[..start])];
    path.extend_from_slice(&drawn[start..end]);
    path.push(middle(&drawn[end..]));
    path
}

fn evenly(path: &[Spot], size: f64) -> Option<Vec<Spot>> {
    let step = (size / STEPS_ACROSS).max(LEAST_STEP_PX);
    let most = (LONGEST_PATH * size / step) as usize;
    let mut even = vec![path[0]];
    let mut last = path[0];
    for &next in &path[1..] {
        loop {
            let away = apart(last, next);
            if away < step {
                break;
            }
            last = [0, 1].map(|axis| last[axis] + (next[axis] - last[axis]) * step / away);
            even.push(last);
            if even.len() > most {
                return None;
            }
        }
    }
    let end = *path.last()?;
    if apart(last, end) > step / 2.0 {
        even.push(end);
    } else if let Some(at) = even.last_mut() {
        *at = end;
    }
    Some(even)
}

fn length(path: &[Spot]) -> f64 {
    let sparse: Vec<Spot> = path.iter().step_by(UNSHAKEN_STRIDE).chain(path.last()).copied().collect();
    sparse.windows(2).map(|pair| apart(pair[0], pair[1])).sum()
}

fn line(path: &[Spot]) -> Option<Figure> {
    let (a, b) = (path[0], *path.last()?);
    let chord = apart(a, b);
    if chord < SMALLEST_PX || length(path) > 1.15 * chord {
        return None;
    }
    let along = [(b[0] - a[0]) / chord, (b[1] - a[1]) / chord];
    let off: Vec<[f64; 2]> = path.iter().map(|p| {
        let [x, y] = [p[0] - a[0], p[1] - a[1]];
        [2.0 * (x * along[0] + y * along[1]) / chord - 1.0, x * along[1] - y * along[0]]
    }).collect();
    let bow = |t: f64| 1.5 * t * t - 0.5;
    let bend = 1.5 * off.iter().map(|[t, d]| d * bow(*t)).sum::<f64>() / off.iter().map(|[t, _]| bow(*t).powi(2)).sum::<f64>();
    let widest = off.iter().fold(0.0, |most: f64, [t, d]| most.max((d - bend / 1.5 * bow(*t)).abs()));
    (bend.abs() < 0.045 * chord && widest < 0.025 * chord + 3.0).then(|| Figure::Line(a, leveled(a, b, false)))
}

fn closed(path: &[Spot], size: f64) -> Option<Figure> {
    if size < SMALLEST_PX {
        return None;
    }
    let ring = joined(path, size)?;
    let round = Round::of(&ring);
    let sides = Sides::of(&ring)?;
    let least = round.off.min(sides[0].off).min(sides[1].off);
    if least > 0.045 {
        return None;
    }
    if round.off <= least * 1.1 {
        return round.figure(&ring);
    }
    let [three, four] = sides;
    if three.off <= (2.2 * four.off).max(0.03) { three.figure(&ring) } else { four.figure(&ring) }
}

fn joined(path: &[Spot], size: f64) -> Option<Vec<Spot>> {
    let quarter = path.len() / 4;
    let step = length(path) / path.len() as f64;
    let last = path.len() - 1;
    let (cost, from, to) = (0..=quarter).flat_map(|i| (last - quarter..=last).map(move |j| (i, j)))
        .map(|(i, j)| (apart(path[i], path[j]) + 0.6 * step * (i + last - j) as f64, i, j))
        .min_by(|a, b| a.0.total_cmp(&b.0))?;
    let ring = &path[from..=to];
    let retraced = path[..from].iter().chain(&path[to..]).all(|&p| ring.iter().any(|&q| apart(p, q) < 0.1 * size));
    (cost < 0.3 * size && retraced).then(|| ring.to_vec())
}

fn pairs(ring: &[Spot]) -> impl Iterator<Item = (Spot, Spot)> + '_ {
    ring.iter().copied().zip(ring.iter().copied().cycle().skip(1))
}

struct Round {
    center: Spot,
    radii: [f64; 2],
    angle: f64,
    scale: f64,
    off: f64,
}

impl Round {
    fn of(ring: &[Spot]) -> Self {
        let base = middle(ring);
        let [mut area, mut x, mut y, mut xx, mut xy, mut yy] = [0.0; 6];
        for (a, b) in pairs(ring) {
            let [[ax, ay], [bx, by]] = [a, b].map(|p| [p[0] - base[0], p[1] - base[1]]);
            let cross = ax * by - bx * ay;
            area += cross / 2.0;
            x += cross * (ax + bx) / 6.0;
            y += cross * (ay + by) / 6.0;
            xx += cross * (ax * ax + ax * bx + bx * bx) / 12.0;
            yy += cross * (ay * ay + ay * by + by * by) / 12.0;
            xy += cross * (2.0 * ax * ay + ax * by + bx * ay + 2.0 * bx * by) / 24.0;
        }
        let [x, y] = [x / area, y / area];
        let [xx, yy, xy] = [xx / area - x * x, yy / area - y * y, xy / area - x * y];
        let half = ((xx - yy) / 2.0).hypot(xy);
        let radii = |a: f64, b: f64| [2.0 * a.sqrt(), 2.0 * b.sqrt()];
        let turned = Self {
            center: [base[0] + x, base[1] + y],
            radii: radii((xx + yy) / 2.0 + half, (xx + yy) / 2.0 - half),
            angle: (2.0 * xy).atan2(xx - yy) / 2.0,
            scale: area.abs().sqrt(),
            off: 0.0,
        };
        let level = Self { radii: radii(xx, yy), angle: 0.0, ..turned };
        let [turned, level] = [turned, level].map(|round| Self { off: round.off(ring), ..round });
        if level.off <= (1.4 * turned.off).max(0.03) { level } else { turned }
    }

    fn off(&self, ring: &[Spot]) -> f64 {
        let (sin, cos) = self.angle.sin_cos();
        let total: f64 = ring.iter().map(|p| {
            let [x, y] = [p[0] - self.center[0], p[1] - self.center[1]];
            let out = ((x * cos + y * sin) / self.radii[0]).hypot((y * cos - x * sin) / self.radii[1]);
            (x.hypot(y) * (1.0 - 1.0 / out)).powi(2)
        }).sum();
        (total / ring.len() as f64).sqrt() / self.scale
    }

    fn figure(&self, ring: &[Spot]) -> Option<Figure> {
        let [rx, ry] = self.radii;
        let once = goes_around_once(ring, self.center) && (0.85..1.2).contains(&(length(ring) / round_length(self.radii)));
        let circle = (rx - ry).abs() < 0.12 * rx.max(ry);
        let radii = if circle { [(rx + ry) / 2.0; 2] } else { self.radii };
        (once && rx.min(ry) > 0.1 * rx.max(ry)).then_some(Figure::Ellipse { center: self.center, radii, angle: self.angle })
    }
}

fn round_length([a, b]: [f64; 2]) -> f64 {
    let h = ((a - b) / (a + b)).powi(2);
    TAU / 2.0 * (a + b) * (1.0 + 3.0 * h / (10.0 + (4.0 - 3.0 * h).sqrt()))
}

fn goes_around_once(ring: &[Spot], center: Spot) -> bool {
    let turned: f64 = pairs(ring).map(|(a, b)| {
        let [[ax, ay], [bx, by]] = [a, b].map(|p| [p[0] - center[0], p[1] - center[1]]);
        (ax * by - bx * ay).atan2(ax * bx + ay * by)
    }).sum();
    (turned.abs() - TAU).abs() < 0.1
}

#[derive(Clone, Copy, Default)]
struct Sums([f64; 6]);

impl Sums {
    fn with(mut self, [x, y]: Spot) -> Self {
        for (sum, value) in self.0.iter_mut().zip([1.0, x, y, x * x, x * y, y * y]) { *sum += value; }
        self
    }

    fn since(self, before: Self) -> Side {
        let [n, x, y, xx, xy, yy] = std::array::from_fn(|i| self.0[i] - before.0[i]);
        let [xx, xy, yy] = [xx - x * x / n, xy - x * y / n, yy - y * y / n];
        let half = ((xx - yy) / 2.0).hypot(xy);
        Side {
            through: [x / n, y / n],
            angle: (2.0 * xy).atan2(xx - yy) / 2.0,
            error: ((xx + yy) / 2.0 - half).max(0.0),
        }
    }
}

#[derive(Clone, Copy)]
struct Side {
    through: Spot,
    angle: f64,
    error: f64,
}

struct Sides {
    corners: Vec<Spot>,
    through: Vec<Spot>,
    off: f64,
}

impl Sides {
    fn of(ring: &[Spot]) -> Option<[Self; 2]> {
        let center = middle(ring);
        let count = ring.len().min(CORNER_SPOTS);
        let spots: Vec<Spot> = (0..count).map(|i| ring[i * ring.len() / count]).map(|p| [p[0] - center[0], p[1] - center[1]]).collect();
        let far = (0..count).max_by(|&i, &j| apart(spots[i], [0.0; 2]).total_cmp(&apart(spots[j], [0.0; 2])))?;
        let area: f64 = pairs(&spots).map(|(a, b)| (a[0] * b[1] - b[0] * a[1]) / 2.0).sum();
        let mut best: [Option<(f64, Vec<Side>)>; 2] = [None, None];
        for start in far + count - 2..=far + count + 2 {
            let around: Vec<Spot> = (0..=count).map(|i| spots[(start + i) % count]).collect();
            for (best, found) in best.iter_mut().zip(corners_of(&around)) {
                if best.as_ref().is_none_or(|(error, _)| found.0 < *error) { *best = Some(found); }
            }
        }
        let [three, four] = best.map(|found| {
            let (error, sides) = found?;
            let corners = (0..sides.len()).map(|i| crossing(&sides[(i + sides.len() - 1) % sides.len()], &sides[i])).collect::<Option<Vec<_>>>();
            let off = if corners.is_some() { (error / count as f64).sqrt() / area.abs().sqrt() } else { f64::INFINITY };
            let back = |p: Spot| [p[0] + center[0], p[1] + center[1]];
            Some(Self {
                corners: corners.unwrap_or_default().into_iter().map(back).collect(),
                through: sides.iter().map(|side| back(side.through)).collect(),
                off,
            })
        });
        Some([three?, four?])
    }

    fn figure(self, ring: &[Spot]) -> Option<Figure> {
        let count = self.corners.len();
        let size = reach(ring);
        let around: f64 = pairs(&self.corners).map(|(a, b)| apart(a, b)).sum();
        let kept = self.corners.iter().all(|&corner| ring.iter().any(|&p| apart(p, corner) < 0.15 * size));
        if !kept || !(0.8..1.2).contains(&(length(ring) / around)) || !goes_around_once(ring, middle(&self.corners)) {
            return None;
        }
        let ways: Vec<(f64, f64)> = pairs(&self.corners).map(|(a, b)| (apart(a, b), (b[1] - a[1]).atan2(b[0] - a[0]))).collect();
        let turns: Vec<f64> = (0..count).map(|i| {
            let turn = (ways[(i + 1) % count].1 - ways[i].1).rem_euclid(TAU);
            if turn > TAU / 2.0 { turn - TAU } else { turn }
        }).collect();
        if ways.iter().any(|(side, _)| *side < 0.1 * size) || turns.iter().any(|turn| turn.abs() < 0.4 || turn.signum() != turns[0].signum()) {
            return None;
        }
        if count == 3 || turns.iter().any(|turn| (turn.abs() - FRAC_PI_2).abs() > 0.35) {
            return Some(Figure::Polygon(self.corners));
        }
        let (sin, cos) = ways.iter().fold((0.0, 0.0), |(sin, cos), (side, way)| (sin + side * (4.0 * way).sin(), cos + side * (4.0 * way).cos()));
        let tilt = sin.atan2(cos) / 4.0;
        Some(self.rectangle(if tilt.abs() < LEVEL_WITHIN { 0.0 } else { tilt }))
    }

    fn rectangle(&self, tilt: f64) -> Figure {
        let (sin, cos) = tilt.sin_cos();
        let flat: Vec<Spot> = self.through.iter().map(|p| [p[0] * cos + p[1] * sin, p[1] * cos - p[0] * sin]).collect();
        let across = |i: usize, axis: usize| (flat[i][axis] - flat[i + 2][axis]).abs();
        let upright = across(0, 0) > across(1, 0);
        let (x, y) = if upright { (0, 1) } else { (1, 0) };
        let center = [(flat[x][0] + flat[x + 2][0]) / 2.0, (flat[y][1] + flat[y + 2][1]) / 2.0];
        let mut half = [across(x, 0) / 2.0, across(y, 1) / 2.0];
        if (half[0] - half[1]).abs() < 0.1 * half[0].max(half[1]) { half = [(half[0] + half[1]) / 2.0; 2]; }
        Figure::Polygon([[-1.0, -1.0], [1.0, -1.0], [1.0, 1.0], [-1.0, 1.0]].map(|[a, b]: Spot| {
            let [x, y] = [center[0] + a * half[0], center[1] + b * half[1]];
            [x * cos - y * sin, x * sin + y * cos]
        }).to_vec())
    }
}

fn crossing(one: &Side, other: &Side) -> Option<Spot> {
    let ([sin, cos], [ds, dc]) = ([one.angle.sin(), one.angle.cos()], [other.angle.sin(), other.angle.cos()]);
    let across = cos * ds - sin * dc;
    let gap = [other.through[0] - one.through[0], other.through[1] - one.through[1]];
    let along = (gap[0] * ds - gap[1] * dc) / across;
    (across.abs() > 0.2).then(|| [one.through[0] + along * cos, one.through[1] + along * sin])
}

fn corners_of(around: &[Spot]) -> [(f64, Vec<Side>); 2] {
    let count = around.len();
    let mut sums = vec![Sums::default()];
    for &p in around { sums.push(sums[sums.len() - 1].with(p)); }
    let side = |from: usize, to: usize| sums[to + 1].since(sums[from]);
    let mut error = vec![0.0; count * count];
    for from in 0..count {
        for to in from + 2..count { error[from * count + to] = side(from, to).error; }
    }
    let mut reached = vec![vec![(f64::INFINITY, 0); count]; 5];
    reached[0][0].0 = 0.0;
    for sides in 1..5 {
        for to in 2 * sides..count {
            reached[sides][to] = (0..to - 1).map(|from| (reached[sides - 1][from].0 + error[from * count + to], from))
                .min_by(|a, b| a.0.total_cmp(&b.0)).unwrap_or((f64::INFINITY, 0));
        }
    }
    [3, 4].map(|sides| {
        let mut found = Vec::with_capacity(sides);
        let mut to = count - 1;
        for left in (1..=sides).rev() {
            let from = reached[left][to].1;
            found.push(side(from, to));
            to = from;
        }
        found.reverse();
        (reached[sides][count - 1].0, found)
    })
}

#[cfg(test)]
mod tests;
