use std::collections::HashMap;

use vello_cpu::color::AlphaColor;
use vello_cpu::kurbo::{Affine, BezPath, PathEl, Point, Rect, Shape};
use vello_cpu::peniko::{BlendMode, Compose, Mix};
use vello_gpu::{RenderError, RenderOptions, RenderTarget, Renderer, ResetOptions, Resources, Scene, TargetInit,
    TextureBindings};

use super::{InkRun, Placement, Refusal, Tint, MAX_SIDE};

const MAX_TILE_FLOATS: usize = 400_000;
const MAX_TILES: usize = 4096;
const MAX_RUNS: usize = 1024;
const MAX_OFFSET: f64 = 1e7;
const MAX_SCENE_EDGE_TILES: u64 = 1 << 19;
const EDGE_TILE: f64 = 4.;

struct Fill {
    color: AlphaColor<vello_cpu::color::Srgb>,
    tint: Option<Tint>,
    path: BezPath,
    bounds: Rect,
    contours: u32,
    edge_length: f64,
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

fn edge_tiles(path: &BezPath, at: Affine, (width, height): (u32, u32)) -> u64 {
    let (across, down) = (f64::from(width), f64::from(height));
    let tile = |point: Point| {
        let point = at * point;
        let index = |v: f64, end: f64| (v.clamp(-EDGE_TILE, end + EDGE_TILE) / EDGE_TILE + 1.) as i64;
        (index(point.x, across), index(point.y, down))
    };
    let steps = |from: (i64, i64), to: (i64, i64)| from.0.abs_diff(to.0) + from.1.abs_diff(to.1);
    let (mut count, mut start, mut last) = (0, (0, 0), (0, 0));
    for element in path.elements() {
        match *element {
            PathEl::MoveTo(point) => {
                start = tile(point);
                last = start;
                count += 1;
            }
            PathEl::LineTo(point) => {
                let next = tile(point);
                count += steps(last, next);
                last = next;
            }
            PathEl::ClosePath => count += steps(last, start),
            PathEl::QuadTo(..) | PathEl::CurveTo(..) => unreachable!("ink outlines are straight lines"),
        }
    }
    count.min(screen_tiles((width, height)))
}

fn screen_tiles((width, height): (u32, u32)) -> u64 {
    u64::from(width.div_ceil(EDGE_TILE as u32)) * u64::from(height.div_ceil(EDGE_TILE as u32))
}

fn edges_drawn(fills: &[(&Fill, Affine, Rect, u64)], (pen, tints): &(usize, Vec<usize>)) -> u64 {
    fills[*pen].3 + tints.iter().map(|&tint| fills[tint].3).sum::<u64>()
}

fn blank_scene(spare: &mut Vec<Scene>, width: u32, height: u32) -> Scene {
    let size = (width as u16, height as u16);
    match spare.pop() {
        Some(mut scene) => {
            scene.reset_with(ResetOptions { size: Some(size), shrink: false });
            scene
        }
        None => Scene::new(size.0, size.1),
    }
}

pub fn draw_scenes(
    renderer: &mut Renderer,
    resources: &mut Resources,
    encoder: &mut wgpu::CommandEncoder,
    target: RenderTarget,
    scenes: &[Scene],
) -> Result<(), RenderError> {
    let mut options = RenderOptions::default();
    for scene in scenes {
        renderer.render(scene, resources, encoder, target, &TextureBindings::new(), options)?;
        options.target_init = TargetInit::SrcOver;
    }
    Ok(())
}

#[derive(Default)]
pub struct Tiles {
    tiles: HashMap<u64, Vec<Fill>>,
    spare: Vec<Scene>,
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
            let mut edge_length = 0.;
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
                let ends = xy.iter().zip(xy[1..].iter().chain(&xy[..1]));
                edge_length += ends.map(|(p, q)| f64::from((p[0] - q[0]).abs() + (p[1] - q[1]).abs())).sum::<f64>();
            }
            let [a, r, g, b] = run.argb.to_be_bytes();
            paths.push(Fill { color: AlphaColor::from_rgba8(r, g, b, a), tint: run.tint, bounds: path.bounding_box(), path,
                contours: run.outline_count, edge_length });
        }
        self.tiles.insert(id, paths);
        Ok(())
    }

    pub fn keep(&mut self, keep: &[u64]) {
        self.tiles.retain(|id, _| keep.contains(id));
    }

    pub fn fill_scenes(&mut self, width: u32, height: u32, placements: &[Placement]) -> Result<Vec<Scene>, Refusal> {
        if width == 0 || height == 0 || width > MAX_SIDE || height > MAX_SIDE || placements.len() > MAX_TILES {
            return Err(Refusal::Invalid);
        }
        let sane = |place: &Placement| {
            place.scale.is_finite() && place.scale > 0. && place.scale < 1e6
                && place.dx.abs() < MAX_OFFSET && place.dy.abs() < MAX_OFFSET && place.angle.is_finite()
        };
        if !placements.iter().all(|place| self.tiles.contains_key(&place.tile) && sane(place)) {
            return Err(Refusal::Invalid);
        }
        let mut scene = blank_scene(&mut self.spare, width, height);
        let mut full = Vec::new();
        let screen = Rect::new(0., 0., f64::from(width), f64::from(height));
        let mut fills = Vec::new();
        for place in placements {
            let (sin, cos) = if place.angle == 0. { (0., 1.) } else { place.angle.sin_cos() };
            let (a, b) = (place.scale * cos, place.scale * sin);
            let at = Affine::new([a, b, -b, a, place.dx, place.dy]);
            for fill in &self.tiles[&place.tile] {
                let bounds = at.transform_rect_bbox(fill.bounds);
                if bounds.overlaps(screen) {
                    let rough = f64::from(fill.contours) + fill.edge_length * (a.abs() + b.abs()) / EDGE_TILE;
                    fills.push((fill, at, bounds, (rough.ceil() as u64).min(screen_tiles((width, height)))));
                }
            }
        }
        let pens: Vec<(usize, Vec<usize>)> = (0..fills.len())
            .filter(|&n| fills[n].0.tint.is_none())
            .map(|n| {
                let reaches = |&above: &usize| fills[above].0.tint.is_some() && fills[above].2.overlaps(fills[n].2);
                (n, (n + 1..fills.len()).filter(reaches).collect())
            })
            .collect();
        let mut needs: Vec<u64> = pens.iter().map(|pen| edges_drawn(&fills, pen)).collect();
        if needs.iter().sum::<u64>() > MAX_SCENE_EDGE_TILES {
            for (fill, at, _, edges) in fills.iter_mut().filter(|(_, _, bounds, _)| !screen.contains_rect(*bounds)) {
                *edges = edge_tiles(&fill.path, *at, (width, height));
            }
            needs = pens.iter().map(|pen| edges_drawn(&fills, pen)).collect();
        }
        let mut held = 0;
        for ((n, tints), needed) in pens.into_iter().zip(needs) {
            let (fill, at, ..) = fills[n];
            if held > 0 && held + needed > MAX_SCENE_EDGE_TILES {
                full.push(std::mem::replace(&mut scene, blank_scene(&mut self.spare, width, height)));
                held = 0;
            }
            held += needed;
            scene.set_transform(at);
            scene.set_paint(fill.color);
            if tints.is_empty() {
                scene.fill_path(&fill.path);
                continue;
            }
            scene.push_clip_layer(&fill.path);
            let past_edge = 2. / at.determinant().sqrt();
            scene.fill_rect(&fill.bounds.inflate(past_edge, past_edge));
            for above in tints {
                let (above, at, ..) = fills[above];
                draw_tint(&mut scene, above, at);
            }
            scene.pop_layer();
        }
        full.push(scene);
        Ok(full)
    }

    pub fn recycle_scenes(&mut self, scenes: Vec<Scene>) {
        self.spare = scenes;
        for scene in &mut self.spare {
            scene.reset();
        }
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
    fn only_a_frame_with_too_many_stroke_edges_is_split() {
        let _gpu = crate::gpu::testing::shared();
        let mut tiles = Tiles::default();
        let slanted = |count: u32| -> Vec<f32> {
            (0..count).flat_map(|n| [0., n as f32, 4096., n as f32 + 300., 4096., n as f32 + 302.]).collect()
        };
        let runs = |count: u32| -> Vec<InkRun> { (0..count).map(|n| run(0xff000000, n, n * 6)).collect() };
        for (id, count) in [(1, 20), (2, 300)] {
            tiles.set(id, &slanted(count), &vec![3; count as usize], &runs(count)).unwrap();
        }
        let place = |tile, dy| Placement { tile, scale: 1., angle: 0., dx: 0., dy };
        assert_eq!(tiles.fill_scenes(4096, 1024, &[place(1, 0.)]).unwrap().len(), 1);
        let split = tiles.fill_scenes(4096, 1024, &[place(2, 0.)]).unwrap();
        assert_eq!(split.len(), 2);
        tiles.recycle_scenes(split);
        assert_eq!(tiles.fill_scenes(4096, 1024, &[place(2, 5000.)]).unwrap().len(), 1, "ink off the screen is free");
        let glow: Vec<InkRun> = runs(20).into_iter().map(|run| InkRun { tint: Some(Tint::Darken), ..run }).collect();
        tiles.set(3, &slanted(20), &[3; 20], &glow).unwrap();
        let lit = tiles.fill_scenes(4096, 1024, &[place(1, 0.), place(3, 0.)]).unwrap().len();
        assert_eq!(lit, 2, "a highlighter counts for every pen stroke it is drawn on");
    }

    #[test]
    fn a_frame_needs_every_placed_tile_and_a_sane_size() {
        let mut tiles = Tiles::default();
        tiles.set(1, SQUARE, &[4], &[run(0xff000000, 0, 0)]).unwrap();
        let place = |tile| Placement { tile, scale: 2., angle: 0., dx: 1., dy: 1. };
        assert!(tiles.fill_scenes(16, 16, &[place(1)]).is_ok());
        assert_eq!(tiles.fill_scenes(16, 16, &[place(1), place(2)]).err(), Some(Refusal::Invalid));
        assert_eq!(tiles.fill_scenes(0, 16, &[]).err(), Some(Refusal::Invalid));
        assert_eq!(tiles.fill_scenes(MAX_SIDE + 1, 16, &[]).err(), Some(Refusal::Invalid));
        let mut far = place(1);
        far.dx = f64::INFINITY;
        assert_eq!(tiles.fill_scenes(16, 16, &[far]).err(), Some(Refusal::Invalid));
        let mut spun = place(1);
        spun.angle = f64::NAN;
        assert_eq!(tiles.fill_scenes(16, 16, &[spun]).err(), Some(Refusal::Invalid));
        tiles.keep(&[]);
        assert_eq!(tiles.fill_scenes(16, 16, &[place(1)]).err(), Some(Refusal::Invalid));
    }
}
