use std::collections::{HashMap, HashSet};

use vello_cpu::color::AlphaColor;
use vello_cpu::kurbo::{Affine, BezPath, PathEl, Point, Rect, Shape};
use vello_cpu::peniko::{BlendMode, Compose, Mix};
use vello_gpu::{RenderError, RenderOptions, RenderTarget, Renderer, ResetOptions, Resources, Scene, TargetInit,
    TextureBindings};

use super::{InkRun, Placement, Refusal, TileInk, Tint, MAX_SIDE};

const MAX_TILE_FLOATS: usize = 400_000;
const MAX_TILES: usize = 32_768;
const MAX_RUNS: usize = 1024;
const MAX_OFFSET: f64 = 1e7;
const MAX_SCENE_EDGE_TILES: u64 = 1 << 19;
const EDGE_TILE: f64 = 4.;
const FAINT: f32 = 0.32;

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

fn edge_tiles(path: &BezPath, at: Affine, area: Rect) -> u64 {
    let around = area.inflate(EDGE_TILE, EDGE_TILE);
    let tile = |point: Point| {
        let point = at * point;
        let index = |v: f64, from: f64, to: f64| (v.clamp(from, to) / EDGE_TILE + 1.) as i64;
        (index(point.x, around.x0, around.x1), index(point.y, around.y0, around.y1))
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
    count.min(tiles_in(area))
}

fn tiles_in(area: Rect) -> u64 {
    ((area.width() / EDGE_TILE).ceil() * (area.height() / EDGE_TILE).ceil()) as u64
}

fn cut_tiles(bounds: Rect, pages: &[Rect]) -> u64 {
    pages.iter()
        .filter(|page| page.overlaps(bounds) && !page.contains_rect(bounds))
        .map(|page| {
            let cut = page.intersect(bounds);
            (2. * (cut.width() + cut.height()) / EDGE_TILE) as u64 + 4
        })
        .sum()
}

struct Shown<'a> {
    fill: &'a Fill,
    at: Affine,
    bounds: Rect,
    edges: u64,
}

fn pens_with_tints(shown: &[Shown]) -> Vec<(usize, Vec<usize>)> {
    let (tints, pens): (Vec<usize>, Vec<usize>) = (0..shown.len()).partition(|&n| shown[n].fill.tint.is_some());
    pens.into_iter()
        .map(|n| {
            let above = &tints[tints.partition_point(|&tint| tint < n)..];
            (n, above.iter().copied().filter(|&tint| shown[tint].bounds.overlaps(shown[n].bounds)).collect())
        })
        .collect()
}

fn edges_drawn(shown: &[Shown], (pen, tints): &(usize, Vec<usize>)) -> u64 {
    shown[*pen].edges + tints.iter().map(|&tint| shown[tint].edges).sum::<u64>()
}

struct Picture<'a> {
    screen: Rect,
    spare: &'a mut Vec<Scene>,
    scene: Scene,
    full: Vec<Scene>,
    held: u64,
}

impl Picture<'_> {
    fn split_for(&mut self, needed: u64) -> bool {
        let split = self.held > 0 && self.held + needed > MAX_SCENE_EDGE_TILES;
        if split {
            let next = blank_scene(self.spare, self.screen.width() as u32, self.screen.height() as u32);
            self.full.push(std::mem::replace(&mut self.scene, next));
            self.held = 0;
        }
        self.held += needed;
        split
    }

    fn clip_to(&mut self, page: Option<Rect>) {
        if let Some(page) = page {
            self.scene.reset_transform();
            self.scene.push_clip_rect(&page);
        }
    }

    fn draw_pens(&mut self, shown: &[Shown], pens: &[(usize, Vec<usize>)], page: Option<Rect>) {
        self.clip_to(page);
        for pen in pens {
            let (Shown { fill, at, bounds, .. }, tints) = (&shown[pen.0], &pen.1);
            if page.is_some_and(|page| !page.overlaps(*bounds)) {
                continue;
            }
            if self.split_for(edges_drawn(shown, pen)) {
                self.clip_to(page);
            }
            let scene = &mut self.scene;
            scene.set_transform(*at);
            scene.set_paint(fill.color);
            if tints.is_empty() {
                scene.fill_path(&fill.path);
                continue;
            }
            scene.push_clip_layer(&fill.path);
            let past_edge = 2. / at.determinant().sqrt();
            scene.fill_rect(&fill.bounds.inflate(past_edge, past_edge));
            for &above in tints {
                draw_tint(scene, shown[above].fill, shown[above].at);
            }
            scene.pop_layer();
        }
        if page.is_some() {
            self.scene.pop_clip();
        }
    }

    fn draw_faint(&mut self, shown: &[&Shown], pages: &[Rect], area: Rect) {
        let shown: Vec<&Shown> = shown.iter().copied().filter(|ink| ink.bounds.overlaps(area)).collect();
        if shown.is_empty() {
            return;
        }
        let edges = |ink: &&Shown| {
            if area == self.screen {
                ink.edges
            } else {
                edge_tiles(&ink.fill.path, ink.at, area) + cut_tiles(ink.bounds.intersect(area), pages)
            }
        };
        let needed: u64 = shown.iter().map(edges).sum();
        if needed > MAX_SCENE_EDGE_TILES && tiles_in(area) > 1 {
            for half in halves(area) {
                self.draw_faint(&shown, pages, half);
            }
            return;
        }
        self.split_for(needed);
        let mut outside = area.to_path(0.1);
        for page in pages {
            outside.extend(page.intersect(area).to_path(0.1).reverse_subpaths());
        }
        self.scene.reset_transform();
        self.scene.push_clip_path(&outside);
        self.scene.push_opacity_layer(FAINT);
        for ink in shown {
            draw_tint(&mut self.scene, ink.fill, ink.at);
        }
        self.scene.pop_layer();
        self.scene.pop_clip();
    }
}

fn halves(area: Rect) -> [Rect; 2] {
    let middle = |from: f64, to: f64| from + ((to - from) / 2. / EDGE_TILE).ceil() * EDGE_TILE;
    if area.height() >= area.width() {
        let y = middle(area.y0, area.y1);
        [Rect { y1: y, ..area }, Rect { y0: y, ..area }]
    } else {
        let x = middle(area.x0, area.x1);
        [Rect { x1: x, ..area }, Rect { x0: x, ..area }]
    }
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

    pub fn update(&mut self, changed: &[TileInk], keep: &[u64]) -> Result<(), Refusal> {
        let keep: HashSet<u64> = keep.iter().copied().collect();
        self.tiles.retain(|id, _| keep.contains(id));
        for tile in changed {
            self.set(tile.id, &tile.points, &tile.counts, &tile.runs)?;
        }
        Ok(())
    }

    pub fn fill_scenes(&mut self, width: u32, height: u32, pages: &[[f64; 4]], placements: &[Placement])
        -> Result<Vec<Scene>, Refusal> {
        if width == 0 || height == 0 || width > MAX_SIDE || height > MAX_SIDE || placements.len() > MAX_TILES {
            return Err(Refusal::Invalid);
        }
        let sane = |place: &Placement| {
            place.scale.is_finite() && place.scale > 0. && place.scale < 1e6
                && place.dx.abs() < MAX_OFFSET && place.dy.abs() < MAX_OFFSET && place.angle.is_finite()
                && place.page.is_none_or(|page| (page as usize) < pages.len())
        };
        if !pages.iter().all(|&[left, top, right, bottom]| left <= right && top <= bottom)
            || !placements.iter().all(|place| self.tiles.contains_key(&place.tile) && sane(place)) {
            return Err(Refusal::Invalid);
        }
        let screen = Rect::new(0., 0., f64::from(width), f64::from(height));
        let pages: Vec<Rect> =
            pages.iter().map(|&[x0, y0, x1, y1]| Rect { x0, y0, x1, y1 }.intersect(screen)).collect();
        let mut sheets: Vec<Vec<Shown>> = Vec::new();
        sheets.resize_with(pages.len() + 1, Vec::new);
        for place in placements {
            let (sin, cos) = if place.angle == 0. { (0., 1.) } else { place.angle.sin_cos() };
            let (a, b) = (place.scale * cos, place.scale * sin);
            let at = Affine::new([a, b, -b, a, place.dx, place.dy]);
            let sheet = place.page.map_or(pages.len(), |page| page as usize);
            for fill in &self.tiles[&place.tile] {
                let bounds = at.transform_rect_bbox(fill.bounds);
                if bounds.overlaps(screen) {
                    let rough = f64::from(fill.contours) + fill.edge_length * (a.abs() + b.abs()) / EDGE_TILE;
                    let edges = (rough.ceil() as u64).min(tiles_in(screen)) + cut_tiles(bounds, &pages);
                    sheets[sheet].push(Shown { fill, at, bounds, edges });
                }
            }
        }
        let crosses = |sheet: usize, ink: &Shown| {
            pages.get(sheet).is_some_and(|page| !page.contains_rect(ink.bounds.intersect(screen)))
        };
        let pens: Vec<_> = sheets.iter().map(|shown| pens_with_tints(shown)).collect();
        let whole: u64 = sheets.iter().zip(&pens).enumerate()
            .map(|(n, (shown, pens))| {
                pens.iter().map(|pen| edges_drawn(shown, pen)).sum::<u64>()
                    + shown.iter().filter(|ink| crosses(n, ink)).map(|ink| ink.edges).sum::<u64>()
            })
            .sum();
        if whole > MAX_SCENE_EDGE_TILES {
            for ink in sheets.iter_mut().flatten().filter(|ink| !screen.contains_rect(ink.bounds)) {
                ink.edges = edge_tiles(&ink.fill.path, ink.at, screen) + cut_tiles(ink.bounds, &pages);
            }
        }
        let scene = blank_scene(&mut self.spare, width, height);
        let mut picture = Picture { screen, spare: &mut self.spare, scene, full: Vec::new(), held: 0 };
        for (n, shown) in sheets.iter().enumerate() {
            let past: Vec<&Shown> = shown.iter().filter(|ink| crosses(n, ink)).collect();
            picture.draw_faint(&past, &pages, screen);
        }
        for (n, (shown, pens)) in sheets.iter().zip(&pens).enumerate() {
            let page = pages.get(n).copied();
            if page.is_none_or(|page| !page.is_zero_area()) {
                picture.draw_pens(shown, pens, page);
            }
        }
        let Picture { scene, mut full, .. } = picture;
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
    fn a_full_page_makes_way_for_another_full_page() {
        let mut tiles = Tiles::default();
        for first in [0, MAX_TILES as u64] {
            let ids: Vec<u64> = (first..first + MAX_TILES as u64).collect();
            let page: Vec<TileInk> = ids.iter()
                .map(|&id| TileInk { id, points: SQUARE.to_vec(), counts: vec![4], runs: vec![run(0xff000000, 0, 0)] })
                .collect();
            tiles.update(&page, &ids).unwrap();
            assert_eq!(tiles.tiles.len(), MAX_TILES);
        }
    }

    #[test]
    fn each_pen_stroke_is_drawn_under_the_highlighters_above_it_that_reach_it() {
        let square = |tint| Fill {
            color: AlphaColor::from_rgba8(0, 0, 0, 255), tint, path: BezPath::new(), bounds: Rect::ZERO, contours: 1, edge_length: 0.,
        };
        let (pen, glow) = (square(None), square(Some(Tint::Darken)));
        let shown: Vec<Shown> = (0..400u32)
            .map(|n| {
                let (x, y) = (f64::from(n * 37 % 100), f64::from(n * 61 % 100));
                let fill = if n * 7 % 5 < 2 { &glow } else { &pen };
                Shown { fill, at: Affine::IDENTITY, bounds: Rect::new(x, y, x + 20., y + 20.), edges: 1 }
            })
            .collect();
        let every_pair: Vec<(usize, Vec<usize>)> = (0..shown.len())
            .filter(|&n| shown[n].fill.tint.is_none())
            .map(|n| {
                let reaches = |&above: &usize| {
                    shown[above].fill.tint.is_some() && shown[above].bounds.overlaps(shown[n].bounds)
                };
                (n, (n + 1..shown.len()).filter(reaches).collect())
            })
            .collect();
        assert!(every_pair.iter().any(|(_, tints)| tints.len() > 1));
        assert_eq!(pens_with_tints(&shown), every_pair);
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn thousands_of_tiles_and_a_tile_of_thousands_of_outlines_reach_the_gpu() {
        let _gpu = crate::gpu::testing::shared();
        let target = match super::super::vulkan::Target::open(0) {
            Ok(target) => target,
            Err(why) if std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() => panic!("no direct GPU: {why}"),
            Err(why) => return eprintln!("skipped, no direct GPU: {why}"),
        };
        const OUTLINES: u32 = 5000;
        let place = |tile: u64| {
            let (dx, dy) = ((tile % 100 * 8) as f64, (tile / 100 * 8) as f64);
            Placement { tile, scale: 1., angle: 0., dx, dy, page: None }
        };
        let many: Vec<TileInk> = (0..5000)
            .map(|id| TileInk { id, points: SQUARE.to_vec(), counts: vec![4], runs: vec![run(0xff000000, 0, 0)] })
            .collect();
        let crowded = [TileInk {
            id: 0,
            points: (0..OUTLINES)
                .flat_map(|n| {
                    let (x, y) = ((n % 100 * 8) as f32, (n / 100 * 8) as f32);
                    [x, y, x + 4., y, x + 4., y + 4., x, y + 4.]
                })
                .collect(),
            counts: vec![4; OUTLINES as usize],
            runs: vec![InkRun { outline_count: OUTLINES, ..run(0xff000000, 0, 0) }],
        }];
        for (generation, tiles) in [(1, &many[..]), (2, &crowded[..])] {
            let keep: Vec<u64> = tiles.iter().map(|tile| tile.id).collect();
            let placements: Vec<Placement> = keep.iter().map(|&id| place(id)).collect();
            let frame = super::super::Frame {
                generation, width: 800, height: 400, changed: tiles, keep: &keep, pages: &[], placements: &placements,
            };
            assert_eq!(target.render(&frame).map(|done| done.generation), Ok(generation), "{} tiles", tiles.len());
        }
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
        let place = |tile, dy| Placement { tile, scale: 1., angle: 0., dx: 0., dy, page: None };
        assert_eq!(tiles.fill_scenes(4096, 1024, &[], &[place(1, 0.)]).unwrap().len(), 1);
        let split = tiles.fill_scenes(4096, 1024, &[], &[place(2, 0.)]).unwrap();
        assert_eq!(split.len(), 2);
        tiles.recycle_scenes(split);
        let off = tiles.fill_scenes(4096, 1024, &[], &[place(2, 5000.)]).unwrap().len();
        assert_eq!(off, 1, "ink off the screen is free");
        let glow: Vec<InkRun> = runs(20).into_iter().map(|run| InkRun { tint: Some(Tint::Darken), ..run }).collect();
        tiles.set(3, &slanted(20), &[3; 20], &glow).unwrap();
        let lit = tiles.fill_scenes(4096, 1024, &[], &[place(1, 0.), place(3, 0.)]).unwrap().len();
        assert_eq!(lit, 2, "a highlighter counts for every pen stroke it is drawn on");
    }

    #[test]
    fn faint_ink_too_large_for_one_scene_is_drawn_in_bands() {
        let _gpu = crate::gpu::testing::shared();
        let mut tiles = Tiles::default();
        let points: Vec<f32> = (0..300)
            .flat_map(|n| [0., n as f32, 4096., n as f32 + 300., 4096., n as f32 + 302.])
            .collect();
        let runs: Vec<InkRun> = (0..300).map(|n| run(0xff000000, n, n * 6)).collect();
        tiles.set(1, &points, &[3; 300], &runs).unwrap();
        let at = [Placement { tile: 1, scale: 1., angle: 0., dx: 0., dy: 0., page: Some(0) }];
        let away = tiles.fill_scenes(4096, 1024, &[[0., 2000., 4096., 3000.]], &at).unwrap().len();
        assert_eq!(away, 2, "only faint ink is in view");
    }

    #[test]
    fn a_frame_needs_every_placed_tile_and_a_sane_size() {
        let mut tiles = Tiles::default();
        tiles.set(1, SQUARE, &[4], &[run(0xff000000, 0, 0)]).unwrap();
        let place = |tile| Placement { tile, scale: 2., angle: 0., dx: 1., dy: 1., page: None };
        assert!(tiles.fill_scenes(16, 16, &[], &[place(1)]).is_ok());
        assert_eq!(tiles.fill_scenes(16, 16, &[], &[place(1), place(2)]).err(), Some(Refusal::Invalid));
        assert_eq!(tiles.fill_scenes(0, 16, &[], &[]).err(), Some(Refusal::Invalid));
        assert_eq!(tiles.fill_scenes(MAX_SIDE + 1, 16, &[], &[]).err(), Some(Refusal::Invalid));
        let mut far = place(1);
        far.dx = f64::INFINITY;
        assert_eq!(tiles.fill_scenes(16, 16, &[], &[far]).err(), Some(Refusal::Invalid));
        let mut spun = place(1);
        spun.angle = f64::NAN;
        assert_eq!(tiles.fill_scenes(16, 16, &[], &[spun]).err(), Some(Refusal::Invalid));
        let paged = |page| Placement { page: Some(page), ..place(1) };
        assert!(tiles.fill_scenes(16, 16, &[[-1e12, 2., 1e12, 9.]], &[paged(0)]).is_ok());
        assert_eq!(tiles.fill_scenes(16, 16, &[[0., 0., 9., 9.]], &[paged(1)]).err(), Some(Refusal::Invalid));
        for bad in [[f64::NAN, 0., 9., 9.], [9., 0., 0., 9.], [0., 9., 9., f64::NAN]] {
            assert_eq!(tiles.fill_scenes(16, 16, &[bad], &[]).err(), Some(Refusal::Invalid), "{bad:?}");
        }
        tiles.update(&[], &[]).unwrap();
        assert_eq!(tiles.fill_scenes(16, 16, &[], &[place(1)]).err(), Some(Refusal::Invalid));
    }
}
