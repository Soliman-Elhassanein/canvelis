use crate::stroke::Point;

#[derive(Clone, Copy, Debug)]
pub struct Eraser {
    pub a: [f64; 2],
    pub b: [f64; 2],
    pub radius: f64,
}

pub(crate) struct FillRegion {
    pub vertices: Vec<[f64; 2]>,
    pub outline: f64,
    pub dashes: Vec<Eraser>,
}

impl FillRegion {
    fn cross([x, y]: [f64; 2], b: [f64; 2], p: [f64; 2]) -> f64 {
        (b[0] - x) * (p[1] - y) - (b[1] - y) * (p[0] - x)
    }

    fn winding(&self) -> Option<f64> {
        let first = *self.vertices.first()?;
        let area = self.vertices.windows(2).map(|pair| Self::cross(first, pair[0], pair[1])).sum::<f64>();
        (area != 0. && area.is_finite()).then_some(area.signum())
    }

    pub fn clip(&self, a: [f64; 2], b: [f64; 2], margins: [f64; 2]) -> Option<(f64, f64)> {
        let winding = self.winding()?;
        let (mut lo, mut hi) = (0., 1.);
        for pair in self.vertices.windows(2) {
            let side = |p| winding * Self::cross(pair[0], pair[1], p);
            let length = (pair[1][0] - pair[0][0]).hypot(pair[1][1] - pair[0][1]);
            if !clip_ge(&mut lo, &mut hi, side(a) + margins[0] * length, side(b) + margins[1] * length) { return None; }
        }
        Some((lo, hi))
    }

    pub fn hide_area(points: &[Point], regions: &[Self]) -> bool {
        let polygon = points.iter().map(|p| [f64::from(p.x), f64::from(p.y)]).collect::<Vec<_>>();
        let mut remaining = vec![polygon];
        for region in regions {
            region.subtract_area(&mut remaining);
            if remaining.is_empty() { return true; }
        }
        for segment in regions.iter().flat_map(Self::outline_segments) {
            let bounds = segment.bounds();
            if remaining.iter().all(|piece| (0..2).any(|axis| {
                piece.iter().all(|p| p[axis] < bounds[axis]) || piece.iter().all(|p| p[axis] > bounds[axis + 2])
            })) { continue; }
            segment.painted_area().subtract_area(&mut remaining);
            if remaining.is_empty() { return true; }
        }
        false
    }

    fn outline_segments(&self) -> impl Iterator<Item = Eraser> + '_ {
        let solid = self.vertices.windows(2).take_while(move |_| self.outline > 0.)
            .map(move |edge| Eraser { a: edge[0], b: edge[1], radius: self.outline });
        solid.chain(self.dashes.iter().copied())
    }

    fn subtract_area(&self, remaining: &mut Vec<Vec<[f64; 2]>>) {
        let Some(winding) = self.winding() else { return; };
        let mut next = Vec::new();
        for mut piece in remaining.drain(..) {
            if self.vertices.windows(2).any(|edge| piece.iter().all(|&p| winding * Self::cross(edge[0], edge[1], p) < 0.)) {
                next.push(piece);
                continue;
            }
            for edge in self.vertices.windows(2) {
                let Some(&last) = piece.last() else { break; };
                let side = |p| winding * Self::cross(edge[0], edge[1], p);
                if piece.iter().all(|&p| side(p) >= 0.) { continue; }
                let mut outside = Vec::new();
                let mut inside = Vec::new();
                let mut prev = last;
                for &point in &piece {
                    let (a, b) = (side(prev), side(point));
                    if (a < 0.) != (b < 0.) {
                        let t = a / (a - b);
                        let hit = std::array::from_fn(|i| prev[i] + (point[i] - prev[i]) * t);
                        inside.push(hit);
                        outside.push(hit);
                    }
                    if b < 0. { outside.push(point); } else { inside.push(point); }
                    prev = point;
                }
                if outside.len() >= 3 { next.push(outside); }
                piece = inside;
            }
        }
        *remaining = next;
    }

    pub fn spans(&self, a: [f64; 2], b: [f64; 2], radii: [f64; 2]) -> impl Iterator<Item = (f64, f64)> + '_ {
        let margins = radii.map(|r| self.outline - r);
        let extends_outside = margins.iter().any(|&m| m > 0.);
        let interior = if !extends_outside {
            self.clip(a, b, margins)
        } else if margins.iter().all(|&m| m >= 0.) {
            self.clip(a, b, [0.; 2])
        } else {
            self.clip(a, b, [0.; 2]).and_then(|(lo, hi)| {
                let (start, end) = self.clip(a, b, margins)?;
                let span = (lo.max(start), hi.min(end));
                (span.0 <= span.1).then_some(span)
            })
        };
        let check_edges = interior != Some((0., 1.)) && (extends_outside || !self.dashes.is_empty());
        let boundary = self.outline_segments().take_while(move |_| check_edges)
            .filter_map(move |segment| segment.shielded_span(a, b, radii));
        interior.into_iter().chain(boundary)
    }

    fn ink_spans(&self, a: Point, b: Point) -> impl Iterator<Item = (f64, f64)> + '_ {
        let [start, end] = [a, b].map(|p| [f64::from(p.x), f64::from(p.y)]);
        self.spans(start, end, [a, b].map(|p| f64::from(p.width) * 0.5))
    }

    pub fn hide_line(points: &[Point], regions: &[Self]) -> bool {
        if regions.is_empty() { return false; }
        let mut cuts = Vec::new();
        let mut exposed = Vec::new();
        points.iter().zip(points.iter().skip(1).chain(points.last())).all(|(&a, &b)| {
            cuts.clear();
            cuts.extend(regions.iter().flat_map(|region| region.ink_spans(a, b)));
            Eraser::subtract_cuts(0., 1., &mut cuts, &mut exposed);
            exposed.is_empty()
        })
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Shields<'a> {
    pub rects: &'a [[f64; 4]],
    pub fills: &'a [FillRegion],
}

impl Shields<'_> {
    fn is_empty(self) -> bool { self.rects.is_empty() && self.fills.is_empty() }

    fn contains(self, p: Point) -> bool {
        in_shield(p, self.rects) || self.fills.iter().any(|fill| fill.ink_spans(p, p).next().is_some())
    }
}

impl Eraser {
    pub fn bounds(&self) -> [f64; 4] {
        [self.a[0].min(self.b[0]) - self.radius, self.a[1].min(self.b[1]) - self.radius,
            self.a[0].max(self.b[0]) + self.radius, self.a[1].max(self.b[1]) + self.radius]
    }

    pub(crate) fn exposed_fill(&self, (start, end): (f64, f64), shields: Shields<'_>,
        mut visible: impl FnMut(f64) -> bool, blockers: impl FnOnce() -> Vec<(f64, f64)>) -> bool {
        let mut cuts = Vec::new();
        let mut add = |(lo, hi): (f64, f64)| {
            let span = (lo.max(start), hi.min(end));
            if span.0 <= span.1 { cuts.push(span); }
        };
        for fill in shields.fills {
            for span in fill.spans(self.a, self.b, [0.; 2]) { add(span); }
        }
        for &[x0, y0, x1, y1] in shields.rects {
            let (mut lo, mut hi) = (0., 1.);
            if clip_ge(&mut lo, &mut hi, self.a[0] - x0, self.b[0] - x0)
                && clip_ge(&mut lo, &mut hi, x1 - self.a[0], x1 - self.b[0])
                && clip_ge(&mut lo, &mut hi, self.a[1] - y0, self.b[1] - y0)
                && clip_ge(&mut lo, &mut hi, y1 - self.a[1], y1 - self.b[1]) {
                add((lo, hi));
            }
        }
        let mut spans = Vec::new();
        Self::subtract_cuts(start, end, &mut cuts, &mut spans);
        if spans.iter().any(|&(lo, hi)| visible(lo.midpoint(hi))) { return true; }
        if spans.is_empty() || start == end || self.a == self.b { return false; }
        for (lo, hi) in blockers() {
            let span = (lo.max(start), hi.min(end));
            if span.0 < span.1 { cuts.push(span); }
        }
        Self::subtract_cuts(start, end, &mut cuts, &mut spans);
        spans.iter().any(|&(lo, hi)| visible(lo.midpoint(hi)))
    }

    pub(crate) fn blocked_spans(&self, points: &[Point], out: &mut Vec<(f64, f64)>) {
        let (dx, dy) = (self.b[0] - self.a[0], self.b[1] - self.a[1]);
        let length = dx.hypot(dy);
        if length == 0. || !length.is_finite() { return; }
        let (ux, uy) = (dx / length, dy / length);
        let project = |p: Point| {
            let (x, y) = (f64::from(p.x) - self.a[0], f64::from(p.y) - self.a[1]);
            (x * ux + y * uy, y * ux - x * uy, self.radius + f64::from(p.width) * 0.5)
        };
        let bounds = self.bounds();
        for (&a, &b) in points.iter().zip(points.iter().skip(1).chain(points.last())) {
            if self.out_of_reach(bounds, a, b) { continue; }
            let (ax, ay, ar) = project(a);
            let (bx, by, br) = project(b);
            let (mut lo, mut hi) = (f64::INFINITY, f64::NEG_INFINITY);
            for (x, y, r) in [(ax, ay, ar), (bx, by, br)] {
                if y.abs() > r { continue; }
                let reach = ((r - y) * (r + y)).sqrt();
                lo = lo.min(x - reach);
                hi = hi.max(x + reach);
            }
            let (vx, vy) = (bx - ax, by - ay);
            let distance = vx.hypot(vy);
            if distance > (ar - br).abs() {
                let cosine = (ar - br) / distance;
                let sine = (1. - cosine * cosine).sqrt();
                for side in [-sine, sine] {
                    let nx = (cosine * vx - side * vy) / distance;
                    let ny = (cosine * vy + side * vx) / distance;
                    let (y0, y1) = (ay + ar * ny, by + br * ny);
                    if (y0 < 0.) == (y1 < 0.) { continue; }
                    let x = ax + ar * nx + (vx + (br - ar) * nx) * y0 / (y0 - y1);
                    lo = lo.min(x);
                    hi = hi.max(x);
                }
            }
            if lo < hi && hi > 0. && lo < length { out.push((lo / length, hi / length)); }
        }
    }

    fn distance(&self, p: [f64; 2]) -> f64 {
        let d = [self.b[0] - self.a[0], self.b[1] - self.a[1]];
        let length = d[0] * d[0] + d[1] * d[1];
        let t = if length > 0.0 {
            (((p[0] - self.a[0]) * d[0] + (p[1] - self.a[1]) * d[1]) / length).clamp(0.0, 1.0)
        } else { 0.0 };
        (p[0] - self.a[0] - d[0] * t).hypot(p[1] - self.a[1] - d[1] * t)
    }

    fn clearance(&self, p: Point) -> f64 {
        self.distance([f64::from(p.x), f64::from(p.y)]) - self.radius - f64::from(p.width) / 2.0
    }

    fn out_of_reach(&self, e: [f64; 4], a: Point, b: Point) -> bool {
        let reach = self.radius + f64::from(a.width.max(b.width)) / 2.0;
        f64::from(a.x.max(b.x)) < e[0] - reach || f64::from(a.x.min(b.x)) > e[2] + reach
            || f64::from(a.y.max(b.y)) < e[1] - reach || f64::from(a.y.min(b.y)) > e[3] + reach
    }

    fn lowest_t(f: impl Fn(f64) -> f64, inside: impl Fn(f64) -> bool) -> Option<f64> {
        let (mut low, mut high) = (0.0, 1.0);
        const GOLDEN: f64 = 0.381_966_011_250_105;
        for _ in 0..60 {
            let left = low + (high - low) * GOLDEN;
            let right = high - (high - low) * GOLDEN;
            if f(left) < f(right) { high = right; } else { low = left; }
        }
        let lowest = [0.0, (low + high) / 2.0, 1.0].into_iter()
            .min_by(|&s, &t| f(s).total_cmp(&f(t))).unwrap();
        inside(f(lowest)).then_some(lowest)
    }

    fn covered(&self, a: Point, b: Point) -> Option<(f64, f64)> {
        if self.out_of_reach(self.bounds(), a, b) { return None; }
        Self::contact_span(|t| self.clearance(lerp(a, b, t)), |gap| gap < 0.)
    }

    fn painted_area(&self) -> FillRegion {
        let normal = (self.b[0] - self.a[0]).atan2(self.a[1] - self.b[1]);
        let mut vertices = Vec::with_capacity(21);
        for (center, start) in [(self.a, normal), (self.b, normal + std::f64::consts::PI)] {
            for step in 0..=9 {
                let (sin, cos) = (start + std::f64::consts::PI * f64::from(step) / 9.).sin_cos();
                vertices.push([center[0] + self.radius * cos, center[1] + self.radius * sin]);
            }
        }
        vertices.push(vertices[0]);
        FillRegion { vertices, outline: 0., dashes: Vec::new() }
    }

    fn shielded_span(&self, a: [f64; 2], b: [f64; 2], radii: [f64; 2]) -> Option<(f64, f64)> {
        let bounds = self.bounds();
        if (0..2).any(|i| a[i].max(b[i]) < bounds[i] || a[i].min(b[i]) > bounds[i + 2]) { return None; }
        if self.distance(a) + radii[0] <= self.radius && self.distance(b) + radii[1] <= self.radius {
            return Some((0., 1.));
        }
        if a == b && radii[0] == radii[1] { return None; }
        Self::contact_span(|t| {
            let at = std::array::from_fn(|i| a[i] + t * (b[i] - a[i]));
            self.distance(at) + radii[0] + t * (radii[1] - radii[0]) - self.radius
        }, |gap| gap <= 0.)
    }

    fn contact_span(f: impl Fn(f64) -> f64, contains: impl Fn(f64) -> bool) -> Option<(f64, f64)> {
        let lowest = Self::lowest_t(&f, &contains)?;
        let edge = |mut outside: f64, mut inside: f64| {
            for _ in 0..60 {
                let middle = (outside + inside) / 2.0;
                if contains(f(middle)) { inside = middle; } else { outside = middle; }
            }
            outside
        };
        let start = if contains(f(0.0)) { 0.0 } else { edge(0.0, lowest) };
        let end = if contains(f(1.0)) { 1.0 } else { edge(1.0, lowest) };
        Some((start, end))
    }

    fn erased_at(&self, p: Point, shields: Shields<'_>) -> bool {
        self.clearance(p) < 0.0 && !shields.contains(p)
    }

    fn collect_cuts(a: Point, b: Point, e0: f64, e1: f64, shields: Shields<'_>, slack: bool, cuts: &mut Vec<(f64, f64)>) {
        cuts.clear();
        for fill in shields.fills {
            for (lo, hi) in fill.ink_spans(a, b) {
                let span = (lo.max(e0), hi.min(e1));
                if span.0 < span.1 { cuts.push(span); }
            }
        }
        for &rect in shields.rects {
            if let Some((s0, s1)) = segment_in_rect(a, b, rect, slack) {
                let lo = s0.max(e0);
                let hi = s1.min(e1);
                if hi > lo { cuts.push((lo, hi)); }
            }
        }
    }

    fn subtract_cuts(e0: f64, e1: f64, cuts: &mut [(f64, f64)], out: &mut Vec<(f64, f64)>) {
        out.clear();
        if cuts.is_empty() {
            out.push((e0, e1));
            return;
        }
        cuts.sort_unstable_by(|x, y| x.0.total_cmp(&y.0));
        let mut cursor = e0;
        for &(lo, hi) in cuts.iter() {
            if lo > cursor { out.push((cursor, lo)); }
            cursor = cursor.max(hi);
        }
        if e1 > cursor { out.push((cursor, e1)); }
    }

    fn exposed_slack(&self, a: Point, b: Point, shields: Shields<'_>, cuts: &mut Vec<(f64, f64)>, slack_spans: &mut Vec<(f64, f64)>) -> Option<(f64, f64)> {
        let (e0, e1) = self.covered(a, b)?;
        if e0 == e1 {
            return (!shields.contains(lerp(a, b, e0))).then_some((e0, e1));
        }
        Self::collect_cuts(a, b, e0, e1, shields, true, cuts);
        Self::subtract_cuts(e0, e1, cuts, slack_spans);
        (!slack_spans.is_empty()).then_some((e0, e1))
    }

    fn erased_spans(&self, a: Point, b: Point, shields: Shields<'_>, out: &mut Vec<(f64, f64)>, cuts: &mut Vec<(f64, f64)>, slack_spans: &mut Vec<(f64, f64)>) {
        out.clear();
        let Some((e0, e1)) = self.exposed_slack(a, b, shields, cuts, slack_spans) else { return; };
        if e0 == e1 {
            out.push((e0, e1));
            return;
        }
        Self::collect_cuts(a, b, e0, e1, shields, false, cuts);
        Self::subtract_cuts(e0, e1, cuts, out);
        out.retain(|&(u0, u1)| slack_spans.iter().any(|&(v0, v1)| u0 < v1 && v0 < u1));
    }

    pub fn hits(&self, points: &[Point], shields: &[[f64; 4]]) -> bool {
        self.hits_visible(points, Shields { rects: shields, fills: &[] })
    }

    pub(crate) fn hits_visible(&self, points: &[Point], shields: Shields<'_>) -> bool {
        match points {
            [] => false,
            [p] => self.erased_at(*p, shields),
            _ if shields.is_empty() => points.windows(2).any(|pair| {
                let (a, b) = (pair[0], pair[1]);
                !self.out_of_reach(self.bounds(), a, b)
                    && (self.clearance(lerp(a, b, 0.0)) < 0.0 || self.clearance(lerp(a, b, 1.0)) < 0.0
                        || Self::lowest_t(|t| self.clearance(lerp(a, b, t)), |gap| gap < 0.).is_some())
            }),
            _ => {
                let (mut cuts, mut slack_spans) = (Vec::new(), Vec::new());
                points.windows(2).any(|pair| {
                    self.exposed_slack(pair[0], pair[1], shields, &mut cuts, &mut slack_spans).is_some()
                })
            }
        }
    }

    pub fn cut(&self, points: &[Point], shields: &[[f64; 4]]) -> Option<Vec<Vec<Point>>> {
        self.cut_with(points, shields, |piece, _, _| piece)
    }

    pub fn cut_with<T>(&self, points: &[Point], shields: &[[f64; 4]], keep: impl FnMut(Vec<Point>, usize, f64) -> T) -> Option<Vec<T>> {
        self.cut_visible(points, Shields { rects: shields, fills: &[] }, keep)
    }

    pub(crate) fn cut_visible<T>(&self, points: &[Point], shields: Shields<'_>, mut keep: impl FnMut(Vec<Point>, usize, f64) -> T) -> Option<Vec<T>> {
        let (mut segment, mut fraction) = (0, 0.0);
        let first = *points.first()?;
        if points.len() == 1 {
            return self.erased_at(first, shields).then(Vec::new);
        }
        let mut pieces = Vec::new();
        let mut piece = Vec::new();
        let mut touched = false;
        if shields.is_empty() {
            if self.clearance(first) >= 0.0 { piece.push(first); }
            for (index, pair) in points.windows(2).enumerate() {
                if let Some((start, end)) = self.covered(pair[0], pair[1]) {
                    touched = true;
                    if start > 0.0 { piece.push(lerp(pair[0], pair[1], start)); }
                    if !piece.is_empty() { pieces.push(keep(std::mem::take(&mut piece), segment, fraction)); }
                    (segment, fraction) = (index, end);
                    if end < 1.0 { piece.push(lerp(pair[0], pair[1], end)); }
                }
                if self.clearance(pair[1]) >= 0.0 { piece.push(pair[1]); }
            }
        } else {
            let (mut spans, mut cuts, mut slack_spans) = (Vec::new(), Vec::new(), Vec::new());
            if !self.erased_at(first, shields) { piece.push(first); }
            for (index, pair) in points.windows(2).enumerate() {
                self.erased_spans(pair[0], pair[1], shields, &mut spans, &mut cuts, &mut slack_spans);
                for &(start, end) in &spans {
                    touched = true;
                    if start > 0.0 { piece.push(lerp(pair[0], pair[1], start)); }
                    if !piece.is_empty() { pieces.push(keep(std::mem::take(&mut piece), segment, fraction)); }
                    (segment, fraction) = (index, end);
                    if end < 1.0 { piece.push(lerp(pair[0], pair[1], end)); }
                }
                if !self.erased_at(pair[1], shields) { piece.push(pair[1]); }
            }
        }
        if !piece.is_empty() { pieces.push(keep(piece, segment, fraction)); }
        touched.then_some(pieces)
    }
}

const SHIELD_SLACK: f64 = 4.0 * (f32::EPSILON as f64);
const MIN_SLACK: f64 = f32::MIN_POSITIVE as f64;

fn edge_lo(edge: f64, k: f64, m: f64) -> f64 {
    if edge.is_finite() { edge - k * edge.abs() - m } else { edge }
}

fn edge_hi(edge: f64, k: f64, m: f64) -> f64 {
    if edge.is_finite() { edge + k * edge.abs() + m } else { edge }
}

fn in_shield_rect(p: Point, r: [f64; 4], slack: bool) -> bool {
    let (k, m) = if slack { (SHIELD_SLACK, MIN_SLACK) } else { (0.0, 0.0) };
    let (x, y) = (f64::from(p.x), f64::from(p.y));
    let h = f64::from(p.width).max(0.0) * 0.5 * (1.0 - k);
    x - h >= edge_lo(r[0], k, m)
        && x + h <= edge_hi(r[2], k, m)
        && y - h >= edge_lo(r[1], k, m)
        && y + h <= edge_hi(r[3], k, m)
}

fn in_shield(p: Point, shields: &[[f64; 4]]) -> bool {
    shields.iter().any(|&r| in_shield_rect(p, r, true))
}

fn clip_ge(t0: &mut f64, t1: &mut f64, u0: f64, u1: f64) -> bool {
    if u0.is_nan() || u1.is_nan() { return false; }
    if u0 >= 0.0 && u1 >= 0.0 { return true; }
    if u0 < 0.0 && u1 < 0.0 { return false; }
    let du = u1 - u0;
    if du == 0.0 { return u0 >= 0.0; }
    let root = (-u0 / du).clamp(0.0, 1.0);
    if du > 0.0 { *t0 = t0.max(root); } else { *t1 = t1.min(root); }
    *t0 <= *t1
}

fn segment_in_rect(a: Point, b: Point, r: [f64; 4], slack: bool) -> Option<(f64, f64)> {
    let (k, m) = if slack { (SHIELD_SLACK, MIN_SLACK) } else { (0.0, 0.0) };
    let (ax, ay) = (f64::from(a.x), f64::from(a.y));
    let (bx, by) = (f64::from(b.x), f64::from(b.y));
    let ha = f64::from(a.width).max(0.0) * 0.5 * (1.0 - k);
    let hb = f64::from(b.width).max(0.0) * 0.5 * (1.0 - k);
    let (left, top, right, bottom) = (
        edge_lo(r[0], k, m),
        edge_lo(r[1], k, m),
        edge_hi(r[2], k, m),
        edge_hi(r[3], k, m),
    );
    let (mut t0, mut t1) = (0.0_f64, 1.0_f64);
    if !clip_ge(&mut t0, &mut t1, (ax - ha) - left, (bx - hb) - left) { return None; }
    if !clip_ge(&mut t0, &mut t1, right - (ax + ha), right - (bx + hb)) { return None; }
    if !clip_ge(&mut t0, &mut t1, (ay - ha) - top, (by - hb) - top) { return None; }
    if !clip_ge(&mut t0, &mut t1, bottom - (ay + ha), bottom - (by + hb)) { return None; }
    Some((t0, t1))
}

pub(crate) fn lerp(a: Point, b: Point, t: f64) -> Point {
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
    fn flush_shield_spans_include_both_ends_but_tool_contact_stays_strict() {
        for vertical in [false, true] {
            let at = |x, y| if vertical { [y, x] } else { [x, y] };
            let segment = Eraser { a: at(5., 0.), b: at(15., 0.), radius: 5. };
            let tool = Eraser { radius: 3., ..segment };
            for (a, b) in [(0., 20.), (20., 0.)] {
                let (lo, hi) = segment.shielded_span(at(a, 4.), at(b, 4.), [1.; 2]).unwrap();
                assert!((lo - 0.25).abs() < 1e-7 && (hi - 0.75).abs() < 1e-7);
                let points = [a, b].map(|x| {
                    let [x, y] = at(x, 4.);
                    Point { x: x as f32, y: y as f32, width: 2. }
                });
                assert!(!tool.hits(&points, &[]));
                assert!(tool.cut(&points, &[]).is_none());
            }
        }
    }

    #[test]
    fn partial_cut_keeps_untouched_points_and_ends_at_the_eraser_edge() {
        let points = line(0.0, 100.0, 10, 2.0);
        let eraser = Eraser { a: [45.0, -20.0], b: [45.0, 20.0], radius: 3.5 };
        let pieces = eraser.cut(&points, &[]).unwrap();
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
        assert!(far.cut(&points, &[]).is_none());
        assert!(!far.hits(&points, &[]));
        let near = Eraser { a: [5.0, 4.4], b: [5.0, 4.4], radius: 4.0 };
        assert!(near.hits(&points, &[]), "the eraser reaches the stroke's half width");
        let all = Eraser { a: [-5.0, 0.0], b: [15.0, 0.0], radius: 2.0 };
        assert_eq!(all.cut(&points, &[]).unwrap(), Vec::<Vec<Point>>::new());
        let dot = [Point { x: 0.0, y: 0.0, width: 2.0 }];
        assert!(Eraser { a: [4.5, 0.0], b: [4.5, 0.0], radius: 4.0 }.cut(&dot, &[]).unwrap().is_empty());
        assert!(Eraser { a: [5.5, 0.0], b: [5.5, 0.0], radius: 4.0 }.cut(&dot, &[]).is_none());
    }

    #[test]
    fn a_sweep_between_samples_cuts_a_stroke_it_crosses_mid_segment() {
        let points = vec![Point { x: 0.0, y: 0.0, width: 1.0 }, Point { x: 100.0, y: 0.0, width: 3.0 }];
        let eraser = Eraser { a: [50.0, -50.0], b: [50.0, 50.0], radius: 1.0 };
        let pieces = eraser.cut(&points, &[]).unwrap();
        assert_eq!(pieces.len(), 2);
        let [left, right] = [pieces[0][1], pieces[1][0]];
        assert!((left.x - (49.0 - left.width / 2.0)).abs() < 1e-3, "{left:?}");
        assert!((right.x - (51.0 + right.width / 2.0)).abs() < 1e-3, "{right:?}");
        assert!(left.width > 1.0 && left.width < 3.0);
        assert_eq!(pieces[0][0], points[0]);
        assert_eq!(pieces[1][1], points[1]);
    }

    #[test]
    fn shields_protect_covered_parts_and_allow_erasing_outside_edges() {
        let points = line(0.0, 100.0, 10, 2.0);
        let shields = [[30.0, -10.0, 70.0, 10.0]];

        let inside = Eraser { a: [50.0, 0.0], b: [50.0, 0.0], radius: 5.0 };
        assert!(!inside.hits(&points, &shields));
        assert!(inside.cut(&points, &shields).is_none());

        let edge = Eraser { a: [32.0, 0.0], b: [32.0, 0.0], radius: 8.0 };
        assert!(edge.hits(&points, &shields));
        let edge_pieces = edge.cut(&points, &shields).unwrap();
        assert_eq!(edge_pieces.len(), 2);
        assert!((edge_pieces[0].last().unwrap().x - 23.0).abs() < 1e-4, "{:?}", edge_pieces[0]);
        assert!((edge_pieces[1][0].x - 31.0).abs() < 1e-4, "{:?}", edge_pieces[1]);
        assert!((edge_pieces[1].last().unwrap().x - 100.0).abs() < 1e-4);

        let single_seg = [Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 100.0, y: 0.0, width: 2.0 }];
        let wide = Eraser { a: [10.0, 0.0], b: [90.0, 0.0], radius: 2.0 };
        let pieces = wide.cut(&single_seg, &shields).unwrap();
        assert_eq!(pieces.len(), 3);
        assert!((pieces[0].last().unwrap().x - 7.0).abs() < 1e-4, "{pieces:?}");
        assert!((pieces[1][0].x - 31.0).abs() < 1e-4 && (pieces[1].last().unwrap().x - 69.0).abs() < 1e-4, "{pieces:?}");
        assert!((pieces[2][0].x - 93.0).abs() < 1e-4, "{pieces:?}");
    }

    #[test]
    fn several_overlapping_and_disjoint_shields_over_one_line_and_dots() {
        let single_seg = [Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 100.0, y: 0.0, width: 2.0 }];
        let shields = [[65.0, -10.0, 80.0, 10.0], [15.0, -10.0, 30.0, 10.0], [25.0, -10.0, 45.0, 10.0]];
        let all = Eraser { a: [-10.0, 0.0], b: [110.0, 0.0], radius: 5.0 };
        let pieces = all.cut(&single_seg, &shields).unwrap();
        assert_eq!(pieces.len(), 2);
        assert!((pieces[0][0].x - 16.0).abs() < 1e-4 && (pieces[0][1].x - 44.0).abs() < 1e-4, "{pieces:?}");
        assert!((pieces[1][0].x - 66.0).abs() < 1e-4 && (pieces[1][1].x - 79.0).abs() < 1e-4, "{pieces:?}");

        let shielded_dot = [Point { x: 35.0, y: 0.0, width: 2.0 }];
        let edge_eraser = Eraser { a: [32.0, 0.0], b: [32.0, 0.0], radius: 8.0 };
        assert!(!edge_eraser.hits(&shielded_dot, &shields));
        assert!(edge_eraser.cut(&shielded_dot, &shields).is_none());

        let outside_dot = [Point { x: 28.0, y: 0.0, width: 2.0 }];
        let outside_shields = [[30.0, -10.0, 70.0, 10.0]];
        assert!(edge_eraser.hits(&outside_dot, &outside_shields));
        assert_eq!(edge_eraser.cut(&outside_dot, &outside_shields).unwrap(), Vec::<Vec<Point>>::new());

        let peeking_dot = [Point { x: 30.5, y: 0.0, width: 2.0 }];
        assert!(edge_eraser.hits(&peeking_dot, &outside_shields));
        assert_eq!(edge_eraser.cut(&peeking_dot, &outside_shields).unwrap(), Vec::<Vec<Point>>::new());

        let inf_shields = [[f64::NEG_INFINITY, f64::NEG_INFINITY, 50.0, f64::INFINITY]];
        let inf_pieces = all.cut(&single_seg, &inf_shields).unwrap();
        assert_eq!(inf_pieces.len(), 1);
        assert!((inf_pieces[0][0].x - 0.0).abs() < 1e-4 && (inf_pieces[0][1].x - 49.0).abs() < 1e-4, "{inf_pieces:?}");
    }

    #[test]
    fn edge_cut_is_idempotent_across_edges_slopes_widths_corners_and_far_origins() {
        let slack = |edge: f64, half: f64| {
            4.0 * f64::from(f32::EPSILON) * (edge.abs() + half) + f64::from(f32::MIN_POSITIVE)
        };
        let mut seed = 0x9E37_79B9_7F4A_7C15_u64;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((seed >> 11) as f64) / ((1u64 << 53) as f64)
        };
        let origins = [[0.0, 0.0], [1.0e4, -1.0e4], [-1.0e5, 1.0e5], [1.0e6, -1.0e6]];
        let widths = [(0.5_f32, 0.5_f32), (2.0, 2.0), (6.0, 6.0), (12.0, 12.0), (20.0, 20.0), (2.0, 10.0), (8.0, 1.0)];
        let mut cases = 0usize;
        for case in 0..5_200usize {
            let [ox, oy] = origins[case % origins.len()];
            let half_w = 50.0 + next() * 60.0;
            let half_h = 50.0 + next() * 60.0;
            let shield = [ox - half_w, oy - half_h, ox + half_w, oy + half_h];
            let (w0, w1) = widths[(case / origins.len()) % widths.len()];
            let mode = case % 6;
            let (p0, p1, edge_pt) = match mode {
                0 => {
                    let y = oy + (next() - 0.5) * half_h * 1.4;
                    let dy = (next() - 0.5) * 40.0;
                    let x_in = ox + next() * half_w * 0.4;
                    let x_out = shield[0] - 40.0 - next() * 40.0;
                    ([x_out, y - dy], [x_in, y + dy], [shield[0], y])
                }
                1 => {
                    let y = oy + (next() - 0.5) * half_h * 1.4;
                    let dy = (next() - 0.5) * 40.0;
                    let x_in = ox - next() * half_w * 0.4;
                    let x_out = shield[2] + 40.0 + next() * 40.0;
                    ([x_in, y - dy], [x_out, y + dy], [shield[2], y])
                }
                2 => {
                    let x = ox + (next() - 0.5) * half_w * 1.4;
                    let dx = (next() - 0.5) * 40.0;
                    let y_in = oy + next() * half_h * 0.4;
                    let y_out = shield[1] - 40.0 - next() * 40.0;
                    ([x - dx, y_out], [x + dx, y_in], [x, shield[1]])
                }
                3 => {
                    let x = ox + (next() - 0.5) * half_w * 1.4;
                    let dx = (next() - 0.5) * 40.0;
                    let y_in = oy - next() * half_h * 0.4;
                    let y_out = shield[3] + 40.0 + next() * 40.0;
                    ([x - dx, y_in], [x + dx, y_out], [x, shield[3]])
                }
                4 => {
                    let dx = 30.0 + next() * 50.0;
                    let dy = 30.0 + next() * 50.0;
                    ([shield[0] - dx, shield[1] + dy * 0.4], [shield[0] + dx * 0.8, shield[1] - dy], [shield[0] + 5.0, shield[1] + 5.0])
                }
                _ => {
                    let angle = next() * std::f64::consts::TAU;
                    let len = half_w.hypot(half_h) + 30.0 + next() * 50.0;
                    let cx = ox + (next() - 0.5) * 20.0;
                    let cy = oy + (next() - 0.5) * 20.0;
                    let (sin, cos) = angle.sin_cos();
                    ([cx - cos * len, cy - sin * len], [cx + cos * len, cy + sin * len], [cx - cos * half_w, cy - sin * half_h])
                }
            };
            let steps = if case % 3 == 0 { 1 } else { 4 };
            let pts: Vec<Point> = (0..=steps).map(|i| {
                let t = i as f64 / steps as f64;
                Point {
                    x: (p0[0] + (p1[0] - p0[0]) * t) as f32,
                    y: (p0[1] + (p1[1] - p0[1]) * t) as f32,
                    width: (f64::from(w0) + (f64::from(w1) - f64::from(w0)) * t) as f32,
                }
            }).collect();
            let shields = [shield];
            let edge_eraser = Eraser { a: edge_pt, b: edge_pt, radius: 14.0 };
            if let Some(pieces) = edge_eraser.cut(&pts, &shields) {
                for piece in &pieces {
                    if piece.iter().all(|&p| in_shield(p, &shields)) {
                        assert!(!edge_eraser.hits(piece, &shields), "case {case} mode {mode}: hits hidden piece after edge cut");
                        assert!(edge_eraser.cut(piece, &shields).is_none(), "case {case} mode {mode}: recut hidden piece after edge cut");
                    }
                }
            }
            let wide = Eraser { a: p0, b: p1, radius: 24.0 };
            let rest = wide.cut(&pts, &shields).expect("wide sweep touches exposed ink");
            for piece in &rest {
                assert!(!wide.hits(piece, &shields), "case {case} mode {mode}: wide hits hidden rest");
                assert!(wide.cut(piece, &shields).is_none(), "case {case} mode {mode}: wide recuts hidden rest");
                assert!(!edge_eraser.hits(piece, &shields), "case {case} mode {mode}: edge hits hidden rest");
                assert!(edge_eraser.cut(piece, &shields).is_none(), "case {case} mode {mode}: edge recuts hidden rest");
                let pin_edge = Eraser { a: [shield[0], piece[0].y as f64], b: [shield[2], piece.last().unwrap().y as f64], radius: 30.0 };
                assert!(!pin_edge.hits(piece, &shields), "case {case} mode {mode}: other sweep hits hidden rest");
                assert!(pin_edge.cut(piece, &shields).is_none(), "case {case} mode {mode}: other sweep recuts hidden rest");
                for p in piece {
                    let h = f64::from(p.width) * 0.5;
                    let (x, y) = (f64::from(p.x), f64::from(p.y));
                    assert!(x - h >= shield[0] - slack(shield[0], h), "case {case}: left stickout x={x} h={h} l={}", shield[0]);
                    assert!(x + h <= shield[2] + slack(shield[2], h), "case {case}: right stickout x={x} h={h} r={}", shield[2]);
                    assert!(y - h >= shield[1] - slack(shield[1], h), "case {case}: top stickout y={y} h={h} t={}", shield[1]);
                    assert!(y + h <= shield[3] + slack(shield[3], h), "case {case}: bottom stickout y={y} h={h} b={}", shield[3]);
                }
            }
            cases += 1;
        }
        assert!(cases >= 5_000);
    }

    #[test]
    fn line_along_edge_half_in_view_can_be_erased() {
        let shields = [[30.0, 20.0, 130.0, 120.0]];
        let edges = [
            ([31.0_f32, 40.0], [31.0_f32, 100.0], [28.0_f64, 70.0]),
            ([129.0, 40.0], [129.0, 100.0], [132.0, 70.0]),
            ([50.0, 21.0], [110.0, 21.0], [80.0, 18.0]),
            ([50.0, 119.0], [110.0, 119.0], [80.0, 122.0]),
        ];
        for (a, b, wipe) in edges {
            let line = [Point { x: a[0], y: a[1], width: 6.0 }, Point { x: b[0], y: b[1], width: 6.0 }];
            let eraser = Eraser { a: [f64::from(a[0]), f64::from(a[1])], b: [f64::from(b[0]), f64::from(b[1])], radius: 6.0 };
            assert!(eraser.hits(&line, &shields), "visible half must be hit: {a:?}..{b:?}");
            assert_eq!(eraser.cut(&line, &shields).unwrap(), Vec::<Vec<Point>>::new(), "visible half erases whole line: {a:?}..{b:?}");
            let outside = Eraser { a: wipe, b: wipe, radius: 3.0 };
            assert!(outside.hits(&line, &shields), "outside eraser touches visible half: {wipe:?}");
        }
        let hidden = [Point { x: 33.0, y: 40.0, width: 6.0 }, Point { x: 33.0, y: 100.0, width: 6.0 }];
        let along = Eraser { a: [33.0, 40.0], b: [33.0, 100.0], radius: 6.0 };
        assert!(!along.hits(&hidden, &shields));
        assert!(along.cut(&hidden, &shields).is_none());
    }

    fn baseline_hits(eraser: &Eraser, points: &[Point], shields: &[[f64; 4]]) -> bool {
        match points {
            [] => false,
            [p] => eraser.erased_at(*p, Shields { rects: shields, fills: &[] }),
            _ if shields.is_empty() => points.windows(2).any(|pair| eraser.covered(pair[0], pair[1]).is_some()),
            _ => {
                let (mut cuts, mut slack_spans) = (Vec::new(), Vec::new());
                points.windows(2).any(|pair| {
                    eraser.exposed_slack(pair[0], pair[1], Shields { rects: shields, fills: &[] }, &mut cuts, &mut slack_spans).is_some()
                })
            }
        }
    }

    fn assert_erasure_matches_baseline(eraser: &Eraser, points: &[Point], shields: &[[f64; 4]], label: &str) {
        let expected = baseline_hits(eraser, points, shields);
        assert_eq!(eraser.hits(points, shields), expected, "{label}: hits disagreed with baseline");
        assert_eq!(eraser.cut(points, shields).is_some(), expected, "{label}: cut.is_some disagreed with baseline");
    }

    #[test]
    fn hits_and_cut_match_baseline_on_tangent_and_near_tangent_segments() {
        let horizontal = [Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 100.0, y: 0.0, width: 2.0 }];
        let dot_tangent = Eraser { a: [50.0, 5.0], b: [50.0, 5.0], radius: 4.0 };
        assert!(!dot_tangent.hits(&horizontal, &[]));
        assert_erasure_matches_baseline(&dot_tangent, &horizontal, &[], "dot tangent");

        let dot_outside = Eraser { a: [50.0, 5.0 + 1e-9], b: [50.0, 5.0 + 1e-9], radius: 4.0 };
        assert!(!dot_outside.hits(&horizontal, &[]));
        assert_erasure_matches_baseline(&dot_outside, &horizontal, &[], "dot outside");

        let dot_inside = Eraser { a: [50.0, 5.0 - 1e-9], b: [50.0, 5.0 - 1e-9], radius: 4.0 };
        assert!(dot_inside.hits(&horizontal, &[]));
        let dot_pieces = dot_inside.cut(&horizontal, &[]).unwrap();
        assert_eq!(dot_pieces.len(), 2);
        assert_erasure_matches_baseline(&dot_inside, &horizontal, &[], "dot inside");

        let sweep_tangent = Eraser { a: [20.0, 5.0], b: [80.0, 5.0], radius: 4.0 };
        assert!(!sweep_tangent.hits(&horizontal, &[]));
        assert_erasure_matches_baseline(&sweep_tangent, &horizontal, &[], "sweep tangent");

        let sweep_inside = Eraser { a: [20.0, 5.0 - 1e-9], b: [80.0, 5.0 - 1e-9], radius: 4.0 };
        assert!(sweep_inside.hits(&horizontal, &[]));
        assert_eq!(sweep_inside.cut(&horizontal, &[]).unwrap().len(), 2);
        assert_erasure_matches_baseline(&sweep_inside, &horizontal, &[], "sweep inside");

        for (x, expect_hit) in [(-5.0, false), (-5.0 + 1e-9, true), (105.0, false), (105.0 - 1e-9, true)] {
            let e = Eraser { a: [x, 0.0], b: [x, 0.0], radius: 4.0 };
            assert_eq!(e.hits(&horizontal, &[]), expect_hit, "endpoint x={x}");
            assert_erasure_matches_baseline(&e, &horizontal, &[], "endpoint tangent");
        }

        let zero_reach_line = [Point { x: 0.0, y: 0.0, width: 0.0 }, Point { x: 100.0, y: 0.0, width: 0.0 }];
        let zero_radius = Eraser { a: [50.0, -10.0], b: [50.0, 10.0], radius: 0.0 };
        assert!(!zero_radius.hits(&zero_reach_line, &[]));
        assert_erasure_matches_baseline(&zero_radius, &zero_reach_line, &[], "zero radius zero width crossing");

        let inv_norm = 1.0 / 2.0_f64.hypot(1.0);
        let normal = [-inv_norm, 2.0 * inv_norm];
        let dir = [2.0 * inv_norm, inv_norm];
        let offsets = [-1e-3, -1e-5, -1e-6, -1e-7, -1e-9, 0.0, 1e-9, 1e-7, 1e-6, 1e-5, 1e-3];
        for [ox, oy] in [[0.0_f64, 0.0], [1.0e4, -1.0e4], [1.0e6, -1.0e6]] {
            let diag = [
                Point { x: ox as f32, y: oy as f32, width: 2.0 },
                Point { x: (ox + 100.0) as f32, y: (oy + 50.0) as f32, width: 2.0 },
            ];
            let mid = [ox + 50.0, oy + 25.0];
            for offset in offsets {
                let d = 5.0 + offset;
                let center = [mid[0] + normal[0] * d, mid[1] + normal[1] * d];
                let dot = Eraser { a: center, b: center, radius: 4.0 };
                assert_erasure_matches_baseline(&dot, &diag, &[], "diagonal dot near tangent");
                let swept = Eraser {
                    a: [center[0] - dir[0] * 10.0, center[1] - dir[1] * 10.0],
                    b: [center[0] + dir[0] * 10.0, center[1] + dir[1] * 10.0],
                    radius: 4.0,
                };
                assert_erasure_matches_baseline(&swept, &diag, &[], "diagonal sweep near tangent");
            }
        }
    }

    #[test]
    fn hits_and_cut_match_baseline_on_zero_length_segments_and_erasers() {
        let same = [Point { x: 10.0, y: 20.0, width: 4.0 }, Point { x: 10.0, y: 20.0, width: 4.0 }];
        for (eraser, expect_hit) in [
            (Eraser { a: [10.0, 24.0], b: [10.0, 24.0], radius: 3.0 }, true),
            (Eraser { a: [10.0, 25.0], b: [10.0, 25.0], radius: 3.0 }, false),
            (Eraser { a: [10.0, 25.0 - 1e-9], b: [10.0, 25.0 - 1e-9], radius: 3.0 }, true),
            (Eraser { a: [10.0, 25.0 + 1e-9], b: [10.0, 25.0 + 1e-9], radius: 3.0 }, false),
            (Eraser { a: [10.0, 29.0], b: [10.0, 29.0], radius: 3.0 }, false),
            (Eraser { a: [0.0, 25.0], b: [20.0, 25.0], radius: 3.0 }, false),
            (Eraser { a: [0.0, 22.0], b: [20.0, 22.0], radius: 3.0 }, true),
        ] {
            assert_eq!(eraser.hits(&same, &[]), expect_hit);
            assert_erasure_matches_baseline(&eraser, &same, &[], "zero length identical");
            if expect_hit {
                assert!(eraser.cut(&same, &[]).unwrap().is_empty());
            }
        }

        let grow = [Point { x: 10.0, y: 20.0, width: 1.0 }, Point { x: 10.0, y: 20.0, width: 8.0 }];
        let shrink = [grow[1], grow[0]];
        for pts in [&grow[..], &shrink[..]] {
            for (y, expect_hit) in [(24.0, true), (26.0, false), (26.0 - 1e-9, true), (29.0, false)] {
                let dot = Eraser { a: [10.0, y], b: [10.0, y], radius: 2.0 };
                assert_eq!(dot.hits(pts, &[]), expect_hit);
                assert_erasure_matches_baseline(&dot, pts, &[], "zero length variable width dot");
                let swept = Eraser { a: [0.0, y], b: [20.0, y], radius: 2.0 };
                assert_eq!(swept.hits(pts, &[]), expect_hit);
                assert_erasure_matches_baseline(&swept, pts, &[], "zero length variable width sweep");
            }
        }

        let repeated = [
            Point { x: 0.0, y: 0.0, width: 2.0 },
            Point { x: 0.0, y: 0.0, width: 2.0 },
            Point { x: 50.0, y: 0.0, width: 2.0 },
            Point { x: 50.0, y: 0.0, width: 2.0 },
            Point { x: 100.0, y: 0.0, width: 2.0 },
        ];
        for eraser in [
            Eraser { a: [25.0, 0.0], b: [25.0, 0.0], radius: 3.0 },
            Eraser { a: [25.0, -10.0], b: [25.0, 10.0], radius: 3.0 },
            Eraser { a: [50.0, 5.0], b: [50.0, 5.0], radius: 4.0 },
            Eraser { a: [75.0, 10.0], b: [80.0, 10.0], radius: 2.0 },
        ] {
            assert_erasure_matches_baseline(&eraser, &repeated, &[], "repeated polyline");
        }

        let long_seg = [Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 100.0, y: 0.0, width: 2.0 }];
        let dot_mid = Eraser { a: [50.0, 3.0], b: [50.0, 3.0], radius: 4.0 };
        assert!(dot_mid.hits(&long_seg, &[]));
        let dot_pieces = dot_mid.cut(&long_seg, &[]).unwrap();
        assert_eq!(dot_pieces.len(), 2);
        assert!((dot_pieces[0][1].x - 46.0).abs() < 1e-4, "{dot_pieces:?}");
        assert!((dot_pieces[1][0].x - 54.0).abs() < 1e-4, "{dot_pieces:?}");

        let cross_mid = Eraser { a: [50.0, -20.0], b: [50.0, 20.0], radius: 4.0 };
        assert!(cross_mid.hits(&long_seg, &[]));
        let cross_pieces = cross_mid.cut(&long_seg, &[]).unwrap();
        assert_eq!(cross_pieces.len(), 2);
        assert!((cross_pieces[0][1].x - 45.0).abs() < 1e-4, "{cross_pieces:?}");
        assert!((cross_pieces[1][0].x - 55.0).abs() < 1e-4, "{cross_pieces:?}");

        assert!(!dot_mid.hits(&[], &[]));
        assert!(dot_mid.cut(&[], &[]).is_none());
        let single = [Point { x: 50.0, y: 0.0, width: 2.0 }];
        assert!(dot_mid.hits(&single, &[]));
        assert!(dot_mid.cut(&single, &[]).unwrap().is_empty());
    }

    #[test]
    fn hits_and_cut_match_baseline_on_variable_pressure_strokes() {
        let ramp = [Point { x: 0.0, y: 0.0, width: 0.0 }, Point { x: 10.0, y: 0.0, width: 14.0 }];
        let reverse_ramp = [ramp[1], ramp[0]];
        let interior_hit = Eraser { a: [0.0, 5.0], b: [0.0, 5.0], radius: 3.6 };
        let interior_miss = Eraser { a: [0.0, 5.0], b: [0.0, 5.0], radius: 3.5 };
        for pts in [&ramp[..], &reverse_ramp[..]] {
            assert!(interior_hit.clearance(pts[0]) > 0.0);
            assert!(interior_hit.clearance(pts[1]) > 0.0);
            assert!(interior_hit.hits(pts, &[]));
            assert_erasure_matches_baseline(&interior_hit, pts, &[], "variable pressure interior hit");
            let pieces = interior_hit.cut(pts, &[]).unwrap();
            assert_eq!(pieces.len(), 2);
            let cut_a = pieces[0][1];
            let cut_b = pieces[1][0];
            assert!(cut_a.width > 0.0 && cut_a.width < 14.0);
            assert!(cut_b.width > 0.0 && cut_b.width < 14.0);
            assert!(interior_hit.clearance(cut_a).abs() < 1e-3, "{cut_a:?}");
            assert!(interior_hit.clearance(cut_b).abs() < 1e-3, "{cut_b:?}");

            assert!(!interior_miss.hits(pts, &[]));
            assert_erasure_matches_baseline(&interior_miss, pts, &[], "variable pressure interior miss");
        }

        let tapered = [Point { x: 0.0, y: 0.0, width: 0.5 }, Point { x: 100.0, y: 0.0, width: 16.0 }];
        let cross = Eraser { a: [50.0, -30.0], b: [50.0, 30.0], radius: 2.0 };
        assert!(cross.hits(&tapered, &[]));
        let pieces = cross.cut(&tapered, &[]).unwrap();
        assert_eq!(pieces.len(), 2);
        assert!(cross.clearance(pieces[0][1]).abs() < 1e-3, "{:?}", pieces[0][1]);
        assert!(cross.clearance(pieces[1][0]).abs() < 1e-3, "{:?}", pieces[1][0]);
        assert!(pieces[0][1].width < pieces[1][0].width);

        let wave: Vec<Point> = (0..=20).map(|i| Point {
            x: i as f32 * 5.0,
            y: if i % 2 == 0 { 0.0 } else { 4.0 },
            width: if i % 3 == 0 { 0.5 } else if i % 3 == 1 { 6.0 } else { 12.0 },
        }).collect();
        for x in [12.0, 37.5, 62.0, 88.0] {
            for y in [-8.0, -2.0, 2.0, 9.0, 14.0] {
                let dot = Eraser { a: [x, y], b: [x, y], radius: 3.0 };
                assert_erasure_matches_baseline(&dot, &wave, &[], "variable pressure wave dot");
                let swept = Eraser { a: [x - 4.0, y - 3.0], b: [x + 4.0, y + 3.0], radius: 3.0 };
                assert_erasure_matches_baseline(&swept, &wave, &[], "variable pressure wave sweep");
            }
        }
    }

    #[test]
    fn hits_and_cut_match_baseline_on_covered_and_partially_covered_strokes() {
        let shields = [[30.0, -10.0, 70.0, 10.0]];
        let constant = line(0.0, 100.0, 10, 2.0);
        let variable = [Point { x: 0.0, y: 0.0, width: 1.0 }, Point { x: 100.0, y: 0.0, width: 10.0 }];
        let erasers = [
            Eraser { a: [50.0, 0.0], b: [50.0, 0.0], radius: 6.0 },
            Eraser { a: [40.0, -8.0], b: [60.0, 8.0], radius: 4.0 },
            Eraser { a: [15.0, -5.0], b: [15.0, 5.0], radius: 4.0 },
            Eraser { a: [32.0, -10.0], b: [32.0, 10.0], radius: 8.0 },
            Eraser { a: [10.0, 0.0], b: [90.0, 0.0], radius: 3.0 },
        ];
        for eraser in erasers {
            assert_erasure_matches_baseline(&eraser, &constant, &shields, "covered constant");
            assert_erasure_matches_baseline(&eraser, &variable, &shields, "covered variable");
            assert_erasure_matches_baseline(&eraser, &constant, &[], "unshielded constant");
            assert_erasure_matches_baseline(&eraser, &variable, &[], "unshielded variable");
        }

        let hidden_only = Eraser { a: [50.0, -5.0], b: [50.0, 5.0], radius: 5.0 };
        assert!(!hidden_only.hits(&constant, &shields));
        assert!(hidden_only.cut(&constant, &shields).is_none());
        assert!(hidden_only.hits(&constant, &[]));
        assert_eq!(hidden_only.cut(&constant, &[]).unwrap().len(), 2);

        let multi_shields = [[15.0, -10.0, 35.0, 10.0], [30.0, -10.0, 55.0, 10.0], [70.0, -10.0, 90.0, 10.0]];
        let span = Eraser { a: [20.0, 0.0], b: [80.0, 0.0], radius: 4.0 };
        assert_erasure_matches_baseline(&span, &constant, &multi_shields, "multi shields constant");
        assert_erasure_matches_baseline(&span, &variable, &multi_shields, "multi shields variable");
    }

    #[test]
    fn hits_matches_baseline_across_randomized_sweeps_and_cut_preserves_splits() {
        let mut seed = 0xD1B5_4A32_D192_ED03_u64;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((seed >> 11) as f64) / ((1u64 << 53) as f64)
        };
        let origins = [[0.0_f64, 0.0], [1.0e4, -1.0e4], [-1.0e6, 1.0e6]];
        for case in 0..3_000usize {
            let [ox, oy] = origins[case % origins.len()];
            let count = match case % 5 {
                0 => 1,
                1 => 2,
                2 => 3,
                3 => 6,
                _ => 12,
            };
            let mut pts = Vec::with_capacity(count);
            for i in 0..count {
                if i > 0 && case % 7 == 0 && i == 1 {
                    pts.push(pts[0]);
                    continue;
                }
                let x = (ox + (next() - 0.5) * 80.0) as f32;
                let y = (oy + (next() - 0.5) * 80.0) as f32;
                let width = if case % 4 == 0 {
                    2.0
                } else {
                    (next() * 12.0) as f32
                };
                pts.push(Point { x, y, width });
            }
            let ax = ox + (next() - 0.5) * 90.0;
            let ay = oy + (next() - 0.5) * 90.0;
            let dot_eraser = case % 3 == 0;
            let (bx, by) = if dot_eraser {
                (ax, ay)
            } else {
                (ox + (next() - 0.5) * 90.0, oy + (next() - 0.5) * 90.0)
            };
            let radius = if case % 11 == 0 { 0.0 } else { 0.5 + next() * 14.0 };
            let eraser = Eraser { a: [ax, ay], b: [bx, by], radius };
            let shielded = case % 6 == 0;
            let shields = if shielded {
                let sx = ox + (next() - 0.5) * 60.0;
                let sy = oy + (next() - 0.5) * 60.0;
                vec![[sx - 20.0, sy - 20.0, sx + 20.0, sy + 20.0]]
            } else {
                Vec::new()
            };
            assert_erasure_matches_baseline(&eraser, &pts, &shields, "randomized sweep");
        }
    }
}
