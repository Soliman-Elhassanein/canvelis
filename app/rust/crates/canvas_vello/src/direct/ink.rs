use std::collections::HashMap;

use vello_cpu::color::AlphaColor;
use vello_cpu::kurbo::{Affine, BezPath, Rect, Shape};
use vello_cpu::peniko::{BlendMode, Compose, Mix};
use vello_gpu::{ResetOptions, Scene};

use super::{InkRun, Placement, Refusal, Tint, MAX_SIDE};

const MAX_TILE_FLOATS: usize = 400_000;
const MAX_TILES: usize = 4096;
const MAX_RUNS: usize = 1024;
const MAX_OFFSET: f64 = 1e7;

struct Fill {
    color: AlphaColor<vello_cpu::color::Srgb>,
    tint: Option<Tint>,
    path: BezPath,
    bounds: Rect,
}

fn draw_tint(scene: &mut Scene, fill: &Fill, at: Affine) {
    let mix = match fill.tint {
        Some(Tint::Darken) => Some(Mix::Darken),
        Some(Tint::Multiply) => Some(Mix::Multiply),
        _ => None,
    };
    if let Some(mix) = mix {
        scene.push_blend_layer(BlendMode::new(mix, Compose::SrcOver));
    }
    scene.set_transform(at);
    scene.set_paint(fill.color);
    scene.fill_path(&fill.path);
    if mix.is_some() {
        scene.pop_layer();
    }
}

#[derive(Default)]
pub struct Tiles {
    tiles: HashMap<u64, Vec<Fill>>,
    scene: Option<Scene>,
}

impl Tiles {
    pub fn set(&mut self, id: u64, points: &[f32], counts: &[u32], runs: &[InkRun]) -> Result<(), Refusal> {
        if points.len() > MAX_TILE_FLOATS || runs.is_empty() || runs.len() > MAX_RUNS
            || (!self.tiles.contains_key(&id) && self.tiles.len() >= MAX_TILES)
            || points.iter().any(|p| !p.is_finite())
        {
            return Err(Refusal::Invalid);
        }
        let mut starts = Vec::with_capacity(counts.len() + 1);
        let mut at = 0u64;
        for &n in counts {
            starts.push(at);
            at += u64::from(n) * 2;
        }
        if at != points.len() as u64 {
            return Err(Refusal::Invalid);
        }
        let mut paths = Vec::with_capacity(runs.len());
        for run in runs {
            let first = run.outline_start as usize;
            let end = first.checked_add(run.outline_count as usize).ok_or(Refusal::Invalid)?;
            if (run.argb >> 24 != 0xff && run.tint.is_none()) || run.outline_count == 0 || end > counts.len()
                || starts[first] != u64::from(run.point_start)
            {
                return Err(Refusal::Invalid);
            }
            let mut path = BezPath::new();
            for c in first..end {
                let n = counts[c] as usize;
                if n < 3 {
                    continue;
                }
                let from = starts[c] as usize;
                let xy = points[from..from + n * 2].as_chunks::<2>().0;
                path.move_to((f64::from(xy[0][0]), f64::from(xy[0][1])));
                for p in &xy[1..] {
                    path.line_to((f64::from(p[0]), f64::from(p[1])));
                }
                path.close_path();
            }
            let [a, r, g, b] = run.argb.to_be_bytes();
            paths.push(Fill { color: AlphaColor::from_rgba8(r, g, b, a), tint: run.tint, bounds: path.bounding_box(), path });
        }
        self.tiles.insert(id, paths);
        Ok(())
    }

    pub fn keep(&mut self, keep: &[u64]) {
        self.tiles.retain(|id, _| keep.contains(id));
    }

    pub fn fill_scene(&mut self, width: u32, height: u32, placements: &[Placement]) -> Result<Scene, Refusal> {
        if width == 0 || height == 0 || width > MAX_SIDE || height > MAX_SIDE || placements.len() > MAX_TILES {
            return Err(Refusal::Invalid);
        }
        let mut scene = match self.scene.take() {
            Some(mut cached) => {
                cached.reset_with(ResetOptions { size: Some((width as u16, height as u16)), shrink: false });
                cached
            }
            None => Scene::new(width as u16, height as u16),
        };
        let mut fills = Vec::new();
        for place in placements {
            let Some(paths) = self.tiles.get(&place.tile) else {
                scene.reset();
                self.scene = Some(scene);
                return Err(Refusal::Invalid);
            };
            if !(place.scale.is_finite() && place.scale > 0. && place.scale < 1e6)
                || !(place.dx.abs() < MAX_OFFSET && place.dy.abs() < MAX_OFFSET)
                || !place.angle.is_finite()
            {
                scene.reset();
                self.scene = Some(scene);
                return Err(Refusal::Invalid);
            }
            let (sin, cos) = if place.angle == 0. { (0., 1.) } else { place.angle.sin_cos() };
            let (a, b) = (place.scale * cos, place.scale * sin);
            let at = Affine::new([a, b, -b, a, place.dx, place.dy]);
            fills.extend(paths.iter().map(|fill| (fill, at, at.transform_rect_bbox(fill.bounds))));
        }
        for (n, &(fill, at, bounds)) in fills.iter().enumerate() {
            if fill.tint.is_some() {
                continue;
            }
            let mut tints = fills[n + 1..].iter()
                .filter(|(above, _, reach)| above.tint.is_some() && reach.overlaps(bounds))
                .peekable();
            scene.set_transform(at);
            scene.set_paint(fill.color);
            if tints.peek().is_none() {
                scene.fill_path(&fill.path);
                continue;
            }
            scene.push_clip_layer(&fill.path);
            let past_edge = 2. / at.determinant().sqrt();
            scene.fill_rect(&fill.bounds.inflate(past_edge, past_edge));
            for &(above, at, _) in tints {
                draw_tint(&mut scene, above, at);
            }
            scene.pop_layer();
        }
        Ok(scene)
    }

    pub fn recycle_scene(&mut self, mut scene: Scene) {
        scene.reset();
        self.scene = Some(scene);
    }

    #[cfg(test)]
    pub fn scene(&mut self, width: u32, height: u32, placements: &[Placement]) -> Result<Scene, Refusal> {
        self.fill_scene(width, height, placements)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SQUARE: &[f32] = &[0., 0., 4., 0., 4., 4., 0., 4.];

    fn run(argb: u32, outline_start: u32, point_start: u32) -> InkRun {
        InkRun { argb, tint: None, outline_start, outline_count: 1, point_start }
    }

    #[test]
    fn runs_must_cover_real_contours_in_opaque_ink() {
        let mut tiles = Tiles::default();
        let two = [SQUARE, SQUARE].concat();
        tiles.set(1, &two, &[4, 4], &[run(0xff000000, 0, 0), run(0xffff0000, 1, 8)]).unwrap();
        for bad in [
            run(0x80000000, 0, 0),
            run(0xff000000, 2, 16),
            run(0xff000000, 1, 0),
        ] {
            assert_eq!(tiles.set(2, &two, &[4, 4], &[bad]), Err(Refusal::Invalid), "{bad:?}");
        }
        assert_eq!(tiles.set(2, &two, &[4, 3], &[run(0xff000000, 0, 0)]), Err(Refusal::Invalid));
        assert_eq!(tiles.set(2, &[f32::NAN; 8], &[4], &[run(0xff000000, 0, 0)]), Err(Refusal::Invalid));
        assert_eq!(tiles.set(2, SQUARE, &[4], &[]), Err(Refusal::Invalid));
    }

    #[test]
    fn a_frame_needs_every_placed_tile_and_a_sane_size() {
        let mut tiles = Tiles::default();
        tiles.set(1, SQUARE, &[4], &[run(0xff000000, 0, 0)]).unwrap();
        let place = |tile| Placement { tile, scale: 2., angle: 0., dx: 1., dy: 1. };
        assert!(tiles.scene(16, 16, &[place(1)]).is_ok());
        assert_eq!(tiles.scene(16, 16, &[place(1), place(2)]).err(), Some(Refusal::Invalid));
        assert_eq!(tiles.scene(0, 16, &[]).err(), Some(Refusal::Invalid));
        assert_eq!(tiles.scene(MAX_SIDE + 1, 16, &[]).err(), Some(Refusal::Invalid));
        let mut far = place(1);
        far.dx = f64::INFINITY;
        assert_eq!(tiles.scene(16, 16, &[far]).err(), Some(Refusal::Invalid));
        let mut spun = place(1);
        spun.angle = f64::NAN;
        assert_eq!(tiles.scene(16, 16, &[spun]).err(), Some(Refusal::Invalid));
        tiles.keep(&[]);
        assert_eq!(tiles.scene(16, 16, &[place(1)]).err(), Some(Refusal::Invalid));
    }
}
