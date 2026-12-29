use super::{edge_pair, append_spans, extend_normals, extend_unique, Mesh, MeshMark, OutlineStrip};
use crate::dash::Dash;
use crate::stroke::Point;

const ORIGIN: [f32; 2] = [0.0; 2];

#[derive(Clone, Copy, Debug, Default)]
struct Settled {
    points: usize,
    unique: usize,
    last_unique: Option<Point>,
    spans: usize,
    curve: usize,
    joined: usize,
    previous: u32,
    strip_start: usize,
    strip_from: usize,
    strip_len: usize,
    mesh: MeshMark,
}

#[derive(Debug, Default)]
pub struct GrowingMesh {
    points: Vec<Point>,
    unique: Vec<Point>,
    curve: Vec<Point>,
    normals: Vec<[f32; 2]>,
    strip: OutlineStrip,
    mesh: Mesh,
    settled: Settled,
    #[cfg(test)]
    spans_built: usize,
}

fn bits(p: Point) -> [u32; 3] {
    [p.x, p.y, p.width].map(f32::to_bits)
}

impl GrowingMesh {
    pub fn follow(&mut self, points: &[Point], unchanging: usize, tip: Option<Point>, dash: Option<Dash>) -> &Mesh {
        let next = || points.iter().copied().chain(tip);
        let kept = if dash.is_some() { 0 } else {
            self.points.iter().zip(next()).take_while(|&(&old, new)| bits(old) == bits(new)).count()
        };
        if kept < self.settled.points {
            self.settled = Settled::default();
        }
        self.rewind();
        self.points.truncate(kept);
        self.points.extend(next().skip(kept));
        if dash.is_some() {
            self.mesh.append_ink(&self.points, ORIGIN, dash, false);
            self.points.clear();
        } else {
            self.settle(kept.min(unchanging).max(self.settled.points));
            self.finish();
        }
        &self.mesh
    }

    fn rewind(&mut self) {
        let settled = self.settled;
        self.unique.truncate(settled.unique);
        if let (Some(last), Some(point)) = (self.unique.last_mut(), settled.last_unique) {
            *last = point;
        }
        self.curve.truncate(settled.curve);
        self.normals.truncate(settled.curve.saturating_sub(1));
        self.strip.start = settled.strip_start;
        self.strip.from = settled.strip_from;
        self.strip.left.truncate(settled.strip_len);
        self.strip.right.truncate(settled.strip_len);
        self.mesh.rewind(settled.mesh);
    }

    fn settle(&mut self, end: usize) {
        extend_unique(&mut self.unique, self.points[self.settled.points..end].iter().copied());
        let spans = self.unique.len().saturating_sub(3).max(self.settled.spans);
        self.curve_to(spans);
        self.settled.spans = spans;
        self.join();
        self.settled = Settled {
            points: end,
            unique: self.unique.len(),
            last_unique: self.unique.last().copied(),
            curve: self.curve.len(),
            strip_start: self.strip.start,
            strip_from: self.strip.from,
            strip_len: self.strip.left.len(),
            mesh: self.mesh.mark(),
            ..self.settled
        };
    }

    fn curve_to(&mut self, spans: usize) {
        #[cfg(test)]
        { self.spans_built += spans - self.settled.spans; }
        append_spans(&self.unique, self.settled.spans..spans, &mut self.curve);
    }

    fn join(&mut self) {
        extend_normals(&self.curve, &mut self.normals);
        let Some(&normal) = self.normals.first() else { return; };
        if self.settled.joined == 0 {
            let first = self.curve[0];
            self.settled.previous = self.mesh.start_triangles(first, normal, ORIGIN);
            self.strip.restart(0, edge_pair(first, normal.map(|n| n * first.width / 2.0), ORIGIN));
            self.settled.joined = 1;
        }
        let range = self.settled.joined..self.curve.len() - 1;
        self.settled.joined = range.end;
        self.settled.previous = self.mesh.join_triangles(&self.curve, &self.normals, ORIGIN, range.clone(), self.settled.previous);
        self.mesh.join_outline(&self.curve, &self.normals, ORIGIN, range, &mut self.strip);
    }

    fn finish(&mut self) {
        extend_unique(&mut self.unique, self.points[self.settled.points..].iter().copied());
        if self.unique.len() < 3 {
            self.curve.clone_from(&self.unique);
        } else {
            self.curve_to(self.unique.len() - 1);
        }
        if self.curve.len() < 2 {
            self.mesh.append_triangles(&self.curve, &[], ORIGIN);
            self.mesh.append_curve_outline(&self.curve, &[], ORIGIN);
            return;
        }
        let settled = self.settled;
        self.join();
        let last = self.curve.len() - 1;
        self.mesh.join_triangles(&self.curve, &self.normals, ORIGIN, last..last + 1, self.settled.previous);
        self.mesh.cap_triangles(&self.curve, &self.normals, ORIGIN);
        self.mesh.finish_outline(&self.curve, &self.normals, ORIGIN, &mut self.strip);
        self.settled = settled;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stroke::{PenKind, Stroke};

    #[test]
    fn a_long_stroke_builds_only_its_changing_end_each_frame() {
        for kind in [PenKind::Pressure, PenKind::Ballpoint, PenKind::Fountain] {
            for smoothing in [0, 4, 8] {
                for prediction in [None, Some(16_667)] {
                    let mut live = GrowingMesh::default();
                    let mut stroke = Stroke::new(Default::default(), 3.0, 1.0).smoothed(smoothing).with_pen(kind);
                    let mut t = 0.0_f32;
                    for i in 0..600_u64 {
                        if i % 19 < 16 { t += 0.02; }
                        stroke.push((200.0 + t) * t.cos(), (200.0 + t) * t.sin(), Some(0.5 + 0.5 * t.sin()), i * 8_333);
                        let before = live.spans_built;
                        stroke.live_mesh(&mut live, prediction);
                        let built = live.spans_built - before;
                        assert!(built <= 40, "{kind:?}, smoothing {smoothing}, prediction {prediction:?}: sample {i} built {built} spans");
                    }
                }
            }
        }
    }
}
