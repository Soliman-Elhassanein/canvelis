use std::collections::HashSet;
use std::sync::Arc;
use num_bigint::BigInt;
use crate::coords::{cell_scale, Camera, CanvasPos};
use crate::document::{DocumentStroke, DocumentTile};
use crate::erase::Eraser;
use crate::exact::ExactView;
#[cfg(test)]
use crate::exact::{covered, drawn};
use crate::stroke::{BrushKind, Mesh, Point, Stroke, StrokeStyle};

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Transform {
    pub scale: f32,
    pub translate_x: f32,
    pub translate_y: f32,
}

impl Transform {
    pub(crate) fn new(scale: f64, offset: [f64; 2]) -> Option<Self> {
        if [scale, offset[0], offset[1]].iter().any(|value| !value.is_finite() || value.abs() > f32::MAX as f64) {
            return None;
        }
        Some(Self { scale: scale as f32, translate_x: offset[0] as f32, translate_y: offset[1] as f32 })
    }
}

#[derive(Clone, Debug)]
pub struct VisibleTile {
    pub id: u64,
    pub transform: Transform,
    pub changed_mesh: Option<Mesh>,
    /// How to paint `changed_mesh`, in draw order; sent with it.
    pub changed_styles: Option<Vec<StyleRun>>,
    /// Screen rectangle (left, top, right, bottom) holding all of the tile's ink.
    pub bounds: Vec<f32>,
}

/// A slice of a mesh's indices painted one way. Neighboring pen strokes of one color share a
/// run; every highlighter stroke gets its own, so it can be blended as one layer.
#[derive(Clone, Debug, PartialEq)]
pub struct StyleRun {
    pub color: u32,
    pub is_highlighter: bool,
    pub index_start: u32,
    pub index_count: u32,
    /// For a highlighter, the rectangle (left, top, right, bottom) around the run's vertices in
    /// mesh coordinates, to size its blend layer; empty for a pen.
    pub bounds: Vec<f32>,
}

/// Adds the indices appended to `mesh` since `index_start` (and the vertices since
/// `vertex_start`) to `runs` as one stroke painted with `style`. `same_stroke` marks a piece of
/// the stroke drawn just before (an erase split it), so a highlighter piece joins its run and
/// the stroke still blends as one layer.
pub(crate) fn add_run(runs: &mut Vec<StyleRun>, mesh: &Mesh, style: StrokeStyle, same_stroke: bool,
    index_start: usize, vertex_start: usize) {
    let index_count = mesh.indices.len() - index_start;
    if index_count == 0 { return; }
    let is_highlighter = style.kind == BrushKind::Highlight;
    let mut bounds = Vec::new();
    if is_highlighter {
        let mut b = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        for v in mesh.vertices[vertex_start * 2..].as_chunks::<2>().0 {
            b = [b[0].min(v[0]), b[1].min(v[1]), b[2].max(v[0]), b[3].max(v[1])];
        }
        bounds = b.to_vec();
    }
    if let Some(last) = runs.last_mut() {
        if last.color == style.color && last.is_highlighter == is_highlighter && (!is_highlighter || same_stroke) {
            last.index_count += index_count as u32;
            for axis in 0..bounds.len().min(2) {
                last.bounds[axis] = last.bounds[axis].min(bounds[axis]);
                last.bounds[axis + 2] = last.bounds[axis + 2].max(bounds[axis + 2]);
            }
            return;
        }
    }
    runs.push(StyleRun { color: style.color, is_highlighter, index_start: index_start as u32,
        index_count: index_count as u32, bounds });
}

#[derive(Clone, Debug)]
pub(crate) struct TileStroke {
    style: StrokeStyle,
    /// Shared by every piece an erase leaves of one drawn stroke; unique otherwise.
    group: u32,
    points: Arc<[Point]>,
    offset: [f32; 2],
    bounds: [f32; 4],
}

impl TileStroke {
    fn document(&self) -> DocumentStroke {
        DocumentStroke { style: self.style, group: self.group, offset: self.offset, points: self.points.clone() }
    }

    fn new(style: StrokeStyle, group: u32, points: Arc<[Point]>, offset: [f32; 2]) -> Self {
        let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        for p in points.iter() {
            bounds[0] = bounds[0].min(p.x - p.width / 2.0 + offset[0]);
            bounds[1] = bounds[1].min(p.y - p.width / 2.0 + offset[1]);
            bounds[2] = bounds[2].max(p.x + p.width / 2.0 + offset[0]);
            bounds[3] = bounds[3].max(p.y + p.width / 2.0 + offset[1]);
        }
        Self { style, group, points, offset, bounds }
    }
}

/// One reversible edit to a tile: `removed` strokes at `index` were replaced by `inserted`.
#[derive(Clone, Debug)]
pub(crate) struct Change {
    tile: usize,
    index: usize,
    removed: Vec<TileStroke>,
    inserted: Vec<TileStroke>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum EraseMode { Part, Stroke }

struct Tile {
    origin: CanvasPos,
    strokes: Vec<TileStroke>,
    bounds: [f32; 4],
    visible: Vec<usize>,
    mesh: Mesh,
    runs: Vec<StyleRun>,
    cached: bool,
}

#[derive(Default)]
pub struct Scene {
    tiles: Vec<Tile>,
    last_block: Option<(i64, [BigInt; 2])>,
    /// Tiles whose meshes are not built while another source draws them; they stay
    /// uncached, so the first frame after leaving this set sends their mesh.
    pub deferred: HashSet<u64>,
    next_group: u32,
}

const MAGNIFIED: f64 = 1024.0;
const STROKES_PER_TILE: usize = 512;

pub(crate) fn large_enough(bounds: [f32; 4], scale: f64) -> bool {
    ((bounds[2] as f64 - bounds[0] as f64).max(bounds[3] as f64 - bounds[1] as f64)) * scale >= 1.0
}

fn overlaps(bounds: [f32; 4], area: [f64; 4]) -> bool {
    f64::from(bounds[0]) <= area[2] && f64::from(bounds[2]) >= area[0]
        && f64::from(bounds[1]) <= area[3] && f64::from(bounds[3]) >= area[1]
}

pub(crate) fn on_screen(bounds: [f32; 4], offset: [f64; 2], scale: f64, width: f64, height: f64) -> bool {
    bounds[2] as f64 * scale + offset[0] >= 0.0
        && bounds[3] as f64 * scale + offset[1] >= 0.0
        && bounds[0] as f64 * scale + offset[0] <= width
        && bounds[1] as f64 * scale + offset[1] <= height
}

impl Scene {
    pub(crate) fn add(&mut self, stroke: Stroke) -> Option<Change> {
        if stroke.points().is_empty() { return None; }
        let key = (stroke.anchor.level, std::array::from_fn(|axis| &stroke.anchor.cell[axis] >> 8usize));
        if self.last_block.as_ref() != Some(&key)
            || self.tiles.last().is_some_and(|tile| tile.strokes.len() >= STROKES_PER_TILE) {
            self.last_block = Some(key);
            let mut origin = stroke.anchor.clone();
            origin.offset = [0.0; 2];
            self.tiles.push(Tile {
                origin, strokes: Vec::new(),
                bounds: [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY],
                visible: Vec::new(), mesh: Mesh::default(), runs: Vec::new(), cached: false,
            });
        }
        let id = self.tiles.len() - 1;
        let tile = &self.tiles[id];
        let offset = stroke.anchor.relative_to(&tile.origin, tile.origin.level, 1.0).map(|value| value as f32);
        let bounds = std::array::from_fn(|axis| stroke.bounds[axis] + offset[axis % 2]);
        let change = Change {
            tile: id, index: tile.strokes.len(), removed: Vec::new(),
            inserted: vec![TileStroke { style: stroke.style, group: self.next_group, points: stroke.into_points(),
                offset, bounds }],
        };
        self.next_group = self.next_group.wrapping_add(1);
        self.apply(&change, true);
        Some(change)
    }

    /// Applies a change, or reverts it when `forward` is false. Changes must be reverted in
    /// the reverse of the order they were applied.
    pub(crate) fn apply(&mut self, change: &Change, forward: bool) {
        let (from, to) = if forward { (&change.removed, &change.inserted) } else { (&change.inserted, &change.removed) };
        self.deferred.remove(&(change.tile as u64));
        let tile = &mut self.tiles[change.tile];
        tile.strokes.splice(change.index..change.index + from.len(), to.iter().cloned());
        tile.bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        for stroke in &tile.strokes {
            for axis in 0..2 {
                tile.bounds[axis] = tile.bounds[axis].min(stroke.bounds[axis]);
                tile.bounds[axis + 2] = tile.bounds[axis + 2].max(stroke.bounds[axis + 2]);
            }
        }
        tile.cached = false;
    }

    /// Erases ink drawn at this view under the eraser swept between two screen points,
    /// applying each change and appending it to `changes`.
    pub(crate) fn erase(&mut self, camera: &Camera, [width, height]: [f64; 2], sweep: [[f64; 2]; 2],
        radius_px: f64, mode: EraseMode, changes: &mut Vec<Change>) {
        let ends = sweep.map(|[x, y]| camera.screen_to_canvas(x, y, width, height));
        for id in 0..self.tiles.len() {
            let tile = &self.tiles[id];
            let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            let [a, b] = ends.each_ref().map(|end| end.relative_to(&tile.origin, tile.origin.level, 1.0));
            let eraser = Eraser { a, b, radius: radius_px / scale };
            if !(a.iter().chain(&b).all(|v| v.is_finite()) && eraser.radius.is_finite()) { continue; }
            if !overlaps(tile.bounds, eraser.bounds()) { continue; }
            let mut index = 0;
            while index < self.tiles[id].strokes.len() {
                let stroke = &self.tiles[id].strokes[index];
                let local = Eraser {
                    a: [a[0] - f64::from(stroke.offset[0]), a[1] - f64::from(stroke.offset[1])],
                    b: [b[0] - f64::from(stroke.offset[0]), b[1] - f64::from(stroke.offset[1])],
                    radius: eraser.radius,
                };
                let pieces = if !large_enough(stroke.bounds, scale) || !overlaps(stroke.bounds, eraser.bounds()) {
                    None
                } else if mode == EraseMode::Stroke {
                    local.hits(&stroke.points).then(Vec::new)
                } else {
                    local.cut(&stroke.points)
                };
                let Some(pieces) = pieces else { index += 1; continue; };
                let (style, group, offset) = (stroke.style, stroke.group, stroke.offset);
                let change = Change {
                    tile: id, index, removed: vec![stroke.clone()],
                    inserted: pieces.into_iter().map(|piece| TileStroke::new(style, group, piece.into(), offset)).collect(),
                };
                index += change.inserted.len();
                self.apply(&change, true);
                changes.push(change);
            }
        }
    }

    /// Every committed stroke in draw order, as tile, offset, points and style.
    #[cfg(test)]
    pub(crate) fn snapshot(&self) -> Vec<(usize, [f32; 2], Vec<Point>, StrokeStyle)> {
        self.tiles.iter().enumerate().flat_map(|(id, tile)| tile.strokes.iter()
            .map(move |stroke| (id, stroke.offset, stroke.points.to_vec(), stroke.style))).collect()
    }

    /// The committed tiles, ready to be saved; stroke points are shared, not copied.
    pub(crate) fn document(&self) -> Vec<DocumentTile> {
        self.tiles.iter().map(|tile| DocumentTile {
            origin: tile.origin.clone(),
            strokes: tile.strokes.iter().map(TileStroke::document).collect(),
        }).collect()
    }

    /// The committed tiles as they were before `pending` live erase changes were applied,
    /// so a save during a held gesture restores the pre-gesture ink. The reverts run only
    /// here, at save time; nothing is copied per frame and points stay shared.
    pub(crate) fn document_reverting(&self, pending: &[Change]) -> Vec<DocumentTile> {
        let mut tiles = self.document();
        for change in pending.iter().rev() {
            let strokes = &mut tiles[change.tile].strokes;
            strokes.splice(change.index..change.index + change.inserted.len(),
                change.removed.iter().map(TileStroke::document));
        }
        tiles
    }

    /// Replaces the scene with the saved tiles, in their saved order. Bounds are rebuilt the
    /// same way they were built when the strokes were committed, and `last_block` comes from
    /// the last tile so the next stroke lands where it would without a restart.
    pub(crate) fn load_document(&mut self, tiles: Vec<DocumentTile>) {
        *self = Self::default();
        for tile in tiles {
            let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
            let strokes: Vec<TileStroke> = tile.strokes.into_iter()
                .map(|stroke| TileStroke::new(stroke.style, stroke.group, stroke.points, stroke.offset))
                .inspect(|stroke| {
                    self.next_group = self.next_group.max(stroke.group.wrapping_add(1));
                    for axis in 0..2 {
                        bounds[axis] = bounds[axis].min(stroke.bounds[axis]);
                        bounds[axis + 2] = bounds[axis + 2].max(stroke.bounds[axis + 2]);
                    }
                })
                .collect();
            let origin = tile.origin;
            let level = origin.level;
            let block = std::array::from_fn(|axis| origin.cell[axis].clone() >> 8usize);
            self.last_block = Some((level, block));
            self.tiles.push(Tile {
                origin, strokes, bounds, visible: Vec::new(), mesh: Mesh::default(), runs: Vec::new(),
                cached: false,
            });
        }
    }

    pub fn load_scene(&mut self, seed: u64, count: u32) {
        *self = Self::default();
        let mut state = seed;
        let mut random = || {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (state >> 32) as u32 as f64 / u32::MAX as f64
        };
        let mut blocks: [Vec<[f64; 4]>; 16] = std::array::from_fn(|_| Vec::new());
        for _ in 0..count {
            let x = random() * 900.0 - 450.0;
            let y = random() * 700.0 - 350.0;
            let column = (x / 256.0).floor() as i32 + 2;
            let row = (y / 256.0).floor() as i32 + 2;
            blocks[(row * 4 + column) as usize].push([x, y, random() * 12.0 + 2.0, random() * 12.0 - 6.0]);
        }
        for [x, y, dx, dy] in blocks.into_iter().flatten() {
            let mut stroke = Stroke::new(CanvasPos::default().shifted([x, y]), 2.0, 1.0);
            stroke.push(0.0, 0.0, None, 0);
            stroke.push(dx as f32, dy as f32, None, 10_000);
            self.add(stroke);
        }
    }

    pub fn invalidate_tiles(&mut self) {
        for tile in &mut self.tiles { tile.cached = false; }
    }

    pub fn frame(&mut self, camera: &Camera, width: f64, height: f64, output: &mut Vec<VisibleTile>) {
        output.clear();
        for (id, tile) in self.tiles.iter_mut().enumerate() {
            let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            if scale > MAGNIFIED {
                tile.cached = false;
                let view = ExactView::new(camera, &tile.origin, width, height);
                if !view.overlaps(tile.bounds) { continue; }
                let mut mesh = Mesh::default();
                let mut runs = Vec::new();
                let mut stroke_mesh = Mesh::default();
                let mut last_group = None;
                for stroke in &tile.strokes {
                    if !view.overlaps(stroke.bounds) { continue; }
                    stroke_mesh.clear();
                    stroke_mesh.append_points(&stroke.points, stroke.offset);
                    let (index_start, vertex_start) = (mesh.indices.len(), mesh.vertices.len() / 2);
                    view.append_clipped(&stroke_mesh, &mut mesh);
                    add_run(&mut runs, &mesh, stroke.style, last_group == Some(stroke.group), index_start, vertex_start);
                    last_group = Some(stroke.group);
                }
                if mesh.indices.is_empty() { continue; }
                output.push(VisibleTile {
                    id: id as u64,
                    transform: Transform { scale: 1.0, translate_x: 0.0, translate_y: 0.0 },
                    changed_mesh: Some(mesh),
                    changed_styles: Some(runs),
                    bounds: vec![0.0, 0.0, width as f32, height as f32],
                });
                continue;
            }
            if !large_enough(tile.bounds, scale) {
                tile.cached = false;
                continue;
            }
            let offset = camera.canvas_to_screen(&tile.origin, width, height);
            if !on_screen(tile.bounds, offset, scale, width, height) {
                tile.cached = false;
                continue;
            }
            let Some(transform) = Transform::new(scale, offset) else {
                tile.cached = false;
                continue;
            };
            let visible: Vec<_> = tile.strokes.iter().enumerate().filter_map(|(i, stroke)| {
                (large_enough(stroke.bounds, scale) &&
                    on_screen(stroke.bounds, offset, scale, width, height)).then_some(i)
            }).collect();
            if visible.is_empty() {
                tile.cached = false;
                continue;
            }
            let bounds: Vec<f32> = (0..4).map(|i| (tile.bounds[i] as f64 * scale + offset[i % 2]) as f32).collect();
            let changed = !tile.cached || tile.visible != visible;
            if changed && self.deferred.contains(&(id as u64)) {
                tile.cached = false;
                output.push(VisibleTile { id: id as u64, transform, changed_mesh: None,
                    changed_styles: None, bounds });
                continue;
            }
            if changed {
                tile.mesh.clear();
                tile.runs.clear();
                let mut last_group = None;
                for &i in &visible {
                    let stroke = &tile.strokes[i];
                    let (index_start, vertex_start) = (tile.mesh.indices.len(), tile.mesh.vertices.len() / 2);
                    tile.mesh.append_points(&stroke.points, stroke.offset);
                    add_run(&mut tile.runs, &tile.mesh, stroke.style, last_group == Some(stroke.group),
                        index_start, vertex_start);
                    last_group = Some(stroke.group);
                }
                tile.visible = visible;
                tile.cached = true;
            }
            output.push(VisibleTile {
                id: id as u64,
                transform,
                changed_mesh: changed.then(|| tile.mesh.clone()),
                changed_styles: changed.then(|| tile.runs.clone()),
                bounds,
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(anchor: CanvasPos, length: f32, width: f32) -> Stroke {
        let mut stroke = Stroke::new(anchor, width, 1.0);
        stroke.push(0.0, 0.0, None, 0);
        stroke.push(length, 0.0, None, 10);
        stroke
    }

    #[test]
    fn unchanged_tile_reuses_buffers_and_pan_only_changes_transform() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 20.0, 2.0));
        let mut camera = Camera::default();
        let mut output = Vec::new();
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_some());
        let pointer = scene.tiles[0].mesh.vertices.as_ptr();
        camera.pan(10.0, 20.0);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_none());
        assert_eq!(scene.tiles[0].mesh.vertices.as_ptr(), pointer);
        assert_eq!(output[0].transform.translate_x, 510.0);
        scene.add(line(CanvasPos::default(), 40.0, 2.0));
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert_eq!(output[0].changed_mesh.as_ref().unwrap().indices.len(), 120);
    }

    #[test]
    fn returning_to_an_older_block_keeps_global_stroke_order() {
        let mut scene = Scene::default();
        let first = CanvasPos::default().shifted([250.0, 0.0]);
        let second = CanvasPos::default().shifted([260.0, 0.0]);
        scene.add(line(first.clone(), 40.0, 2.0));
        scene.add(line(second, 30.0, 4.0));
        let mut camera = Camera::default();
        let mut output = Vec::new();
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert_eq!(output.len(), 2);
        scene.add(line(first, 20.0, 6.0));
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert_eq!(output.iter().map(|tile| tile.id).collect::<Vec<_>>(), [0, 1, 2]);
        assert!(output[..2].iter().all(|tile| tile.changed_mesh.is_none()));
        let newest = output[2].changed_mesh.as_ref().unwrap();
        assert_eq!(newest.indices.len(), 60);
        assert_eq!(newest.vertices[1].abs(), 3.0);
        camera.pan(2000.0, 0.0);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output.is_empty());
        camera.pan(-2000.0, 0.0);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert_eq!(output.iter().map(|tile| tile.id).collect::<Vec<_>>(), [0, 1, 2]);
        assert!(output.iter().all(|tile| tile.changed_mesh.is_some()));
    }

    #[test]
    fn offscreen_and_subpixel_strokes_produce_no_meshes() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default().shifted([10_000.0, 0.0]), 20.0, 2.0));
        scene.add(line(CanvasPos::default(), 0.1, 0.1));
        let mut output = Vec::new();
        scene.frame(&Camera::default(), 1000.0, 800.0, &mut output);
        assert!(output.is_empty());
        assert!(scene.tiles.iter().all(|t| t.mesh.indices.is_empty()));
    }

    #[test]
    fn growing_hidden_deep_scene_does_zero_drawing_work() {
        let mut anchor = CanvasPos::default();
        anchor.refine(21);
        let mut scene = Scene::default();
        let mut output = Vec::new();
        for count in [1, 100, 10_000] {
            for _ in 0..count { scene.add(line(anchor.clone(), 20.0, 2.0)); }
            scene.frame(&Camera::default(), 1000.0, 800.0, &mut output);
            assert!(output.is_empty());
            assert!(scene.tiles.iter().all(|t| t.mesh.vertices.is_empty()));
        }
    }

    #[test]
    fn mixed_tile_rebuilds_when_small_stroke_disappears_and_when_revisited() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 20.0, 2.0));
        scene.add(line(CanvasPos::default(), 0.1, 0.1));
        let mut camera = Camera::default();
        camera.zoom_at(0.0, 0.0, 20.0, 0.0, 0.0);
        let mut output = Vec::new();
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert_eq!(output[0].changed_mesh.as_ref().unwrap().indices.len(), 120);
        camera.zoom_at(0.0, 0.0, 0.05, 0.0, 0.0);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert_eq!(output[0].changed_mesh.as_ref().unwrap().indices.len(), 60);
        camera.pan(10_000.0, 0.0);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output.is_empty());
        camera.pan(-10_000.0, 0.0);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_some());
    }

    #[test]
    fn fixed_seed_generates_ten_thousand_repeatable_strokes() {
        let mut a = Scene::default();
        let mut b = Scene::default();
        a.load_scene(42, 10_000);
        b.load_scene(42, 10_000);
        assert_eq!(a.tiles.iter().map(|t| t.strokes.len()).sum::<usize>(), 10_000);
        assert_eq!(a.tiles.len(), b.tiles.len());
        for (a, b) in a.tiles.iter().zip(&b.tiles) {
            assert_eq!(a.origin, b.origin);
            assert_eq!(a.bounds, b.bounds);
            for (a, b) in a.strokes.iter().zip(&b.strokes) {
                assert_eq!(a.points, b.points);
                assert_eq!(a.offset, b.offset);
            }
        }
    }

    #[test]
    fn ten_thousand_strokes_use_at_most_sixty_four_cached_tiles() {
        let mut scene = Scene::default();
        scene.load_scene(42, 10_000);
        let camera = Camera::default();
        let mut output = Vec::new();
        scene.frame(&camera, 1280.0, 720.0, &mut output);
        assert!(!output.is_empty() && output.len() <= 64, "{} visible tiles", output.len());
        assert_eq!(output.iter().map(|tile| tile.changed_mesh.as_ref().unwrap().indices.len()).sum::<usize>(), 600_000);
        let tile_count = output.len();
        scene.frame(&camera, 1280.0, 720.0, &mut output);
        assert_eq!(output.len(), tile_count);
        assert!(output.iter().all(|tile| tile.changed_mesh.is_none()));
    }

    #[test]
    fn distant_strokes_in_one_block_keep_their_screen_positions() {
        for block in [BigInt::from(0), BigInt::from(-256), BigInt::from(1) << 256usize] {
            let origin = CanvasPos { cell: [block.clone(), block], ..CanvasPos::default() };
            let camera = Camera { pos: origin.clone(), ..Camera::default() };
            let anchors = [[240.75, 250.125], [1.25, 2.5]].map(|delta| origin.shifted(delta));
            let mut scene = Scene::default();
            for anchor in &anchors { scene.add(line(anchor.clone(), 10.0, 2.0)); }
            let mut output = Vec::new();
            scene.frame(&camera, 1280.0, 720.0, &mut output);
            assert_eq!(output.len(), 1);
            let tile = &output[0];
            let mesh = tile.changed_mesh.as_ref().unwrap();
            assert_eq!(mesh.indices.len(), 120);
            for (vertices, anchor) in mesh.vertices.as_chunks::<52>().0.iter().zip(&anchors) {
                for (endpoint, delta) in [[0.0, 0.0], [10.0, 0.0]].into_iter().enumerate() {
                    let expected = camera.canvas_to_screen(&anchor.shifted(delta), 1280.0, 720.0);
                    let start = endpoint * 4;
                    let actual = [
                        (vertices[start] + vertices[start + 2]) / 2.0 * tile.transform.scale + tile.transform.translate_x,
                        (vertices[start + 1] + vertices[start + 3]) / 2.0 * tile.transform.scale + tile.transform.translate_y,
                    ];
                    let error = (actual[0] as f64 - expected[0]).hypot(actual[1] as f64 - expected[1]);
                    assert!(error <= 0.5, "{actual:?} != {expected:?}: {error} px");
                }
            }
        }
    }

    #[test]
    fn edge_of_an_old_stroke_stays_put_down_to_extreme_depth() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 20.0, 2.0));
        let edge = CanvasPos::default().shifted([10.0, -1.0]);
        let mut camera = Camera::default();
        let mut output = Vec::new();
        let mut cache = std::collections::HashMap::new();
        for step in 0..=60 {
            let [_, y] = camera.canvas_to_screen(&edge, 1000.0, 800.0);
            if step > 0 { camera.zoom_at(510.0, y, 1e5, 1000.0, 800.0); }
            let [_, y] = camera.canvas_to_screen(&edge, 1000.0, 800.0);
            assert!((y - 399.0).abs() < 50.0, "edge left the screen at 1e{}: {y}", step * 5);
            scene.frame(&camera, 1000.0, 800.0, &mut output);
            let triangles = drawn(&output, &mut cache);
            let x = if step == 0 { 505.0 } else { 100.0 };
            for x in [x, 510.0] {
                assert!(covered(&triangles, [x, y + 0.5]), "ink missing below the edge at 1e{}", step * 5);
                assert!(!covered(&triangles, [x, y - 0.5]), "ink above the edge at 1e{}", step * 5);
            }
            if step > 2 {
                assert!(triangles.iter().flatten().all(|p| p[0].abs() < 1100.0 && p[1].abs() < 1100.0));
            }
        }
    }

    #[test]
    fn deferred_tile_sends_no_mesh_until_released_or_edited() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 20.0, 2.0));
        let camera = Camera::default();
        let mut output = Vec::new();
        scene.deferred.insert(0);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_none());
        assert!(output[0].bounds[0] < output[0].bounds[2]);
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_none());
        scene.deferred.clear();
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_some());

        scene.deferred.insert(0);
        scene.add(line(CanvasPos::default().shifted([5.0, 5.0]), 20.0, 2.0));
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_some(), "an edited tile must not stay deferred");
    }

    #[test]
    fn saved_tiles_rebuild_bounds_and_continue_in_the_same_block() {
        let ink = |x: f64, y: f64| line(CanvasPos::default().shifted([x, y]), 1.0, 2.0);
        let mut scene = Scene::default();
        for index in 0..513 {
            scene.add(ink(100.0 + index as f64 * 0.1, 300.0));
        }
        assert_eq!(scene.tiles.len(), 2);
        let mut resumed = Scene::default();
        resumed.load_document(scene.document());
        assert_eq!(resumed.tiles.len(), scene.tiles.len());
        assert_eq!(resumed.last_block, scene.last_block);
        for (original, restored) in scene.tiles.iter().zip(&resumed.tiles) {
            assert_eq!(restored.origin, original.origin);
            assert_eq!(restored.bounds, original.bounds);
            assert_eq!(restored.strokes.len(), original.strokes.len());
            for (original, restored) in original.strokes.iter().zip(&restored.strokes) {
                assert_eq!(restored.offset, original.offset);
                assert_eq!(restored.bounds, original.bounds);
                assert_eq!(&*restored.points, &*original.points);
            }
        }
        scene.add(ink(110.0, 320.0));
        resumed.add(ink(110.0, 320.0));
        assert_eq!(resumed.tiles.len(), scene.tiles.len());
        assert_eq!(&*resumed.tiles[1].strokes.last().unwrap().points,
            &*scene.tiles[1].strokes.last().unwrap().points);
        assert_eq!(resumed.tiles[1].strokes.len(), scene.tiles[1].strokes.len());
    }

    const RED: StrokeStyle = StrokeStyle { kind: BrushKind::Pen, color: 0xFFD9_3025 };
    const BLUE: StrokeStyle = StrokeStyle { kind: BrushKind::Pen, color: 0xFF1E_64E8 };
    const MARKER: StrokeStyle = StrokeStyle { kind: BrushKind::Highlight, color: 0xFFF5_C518 };

    fn kinds(runs: &[StyleRun]) -> Vec<(u32, bool)> {
        runs.iter().map(|run| (run.color, run.is_highlighter)).collect()
    }

    #[test]
    fn style_runs_merge_neighboring_pens_of_one_color_and_isolate_highlighters() {
        let mut scene = Scene::default();
        for (style, y) in [(RED, 0.0), (RED, 10.0), (BLUE, 20.0), (MARKER, 30.0), (MARKER, 40.0), (RED, 50.0)] {
            scene.add(line(CanvasPos::default().shifted([0.0, y]), 20.0, 2.0).styled(style));
        }
        let mut output = Vec::new();
        scene.frame(&Camera::default(), 1000.0, 800.0, &mut output);
        let mesh = output[0].changed_mesh.as_ref().unwrap();
        let runs = output[0].changed_styles.as_ref().unwrap();
        assert_eq!(kinds(runs), [(RED.color, false), (BLUE.color, false), (MARKER.color, true),
            (MARKER.color, true), (RED.color, false)]);
        assert_eq!(runs.iter().map(|run| (run.index_start, run.index_count)).collect::<Vec<_>>(),
            [(0, 120), (120, 60), (180, 60), (240, 60), (300, 60)]);
        assert_eq!(mesh.indices.len(), 360);
        for (run, expected) in runs[2..4].iter().zip([[-1.0, 29.0, 21.0, 31.0], [-1.0, 39.0, 21.0, 41.0]]) {
            assert!(run.bounds.iter().zip(expected).all(|(a, b)| (a - b).abs() < 0.05), "{:?}", run.bounds);
        }
        scene.frame(&Camera::default(), 1000.0, 800.0, &mut output);
        assert!(output[0].changed_mesh.is_none() && output[0].changed_styles.is_none());
    }

    #[test]
    fn one_color_tile_is_one_run() {
        let mut scene = Scene::default();
        scene.load_scene(7, 2_000);
        let mut output = Vec::new();
        scene.frame(&Camera::default(), 1280.0, 720.0, &mut output);
        for tile in &output {
            let runs = tile.changed_styles.as_ref().unwrap();
            assert_eq!(runs.len(), 1);
            assert_eq!(runs[0].index_count as usize, tile.changed_mesh.as_ref().unwrap().indices.len());
        }
    }

    #[test]
    fn deep_zoom_tiles_carry_their_style_runs() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 20.0, 2.0).styled(BLUE));
        scene.add(line(CanvasPos::default().shifted([0.0, 0.2]), 20.0, 2.0).styled(MARKER));
        let mut camera = Camera::default();
        camera.zoom_at(500.0, 400.0, 4000.0, 1000.0, 800.0);
        assert!(cell_scale(0, camera.view_level, camera.zoom) > MAGNIFIED);
        let mut output = Vec::new();
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        let mesh = output[0].changed_mesh.as_ref().unwrap();
        let runs = output[0].changed_styles.as_ref().unwrap();
        assert_eq!(kinds(runs), [(BLUE.color, false), (MARKER.color, true)]);
        assert_eq!(runs[0].index_start, 0);
        assert_eq!(runs[1].index_start, runs[0].index_count);
        assert_eq!((runs[1].index_start + runs[1].index_count) as usize, mesh.indices.len());
        let b = &runs[1].bounds;
        assert!(b[0] >= -3.0 && b[1] >= -3.0 && b[2] <= 1003.0 && b[3] <= 803.0, "{b:?}");
    }

    #[test]
    fn erase_pieces_and_undo_keep_the_stroke_style() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 100.0, 4.0).styled(MARKER));
        let mut changes = Vec::new();
        scene.erase(&Camera::default(), [1000.0, 800.0], [[550.0, 300.0], [550.0, 500.0]], 8.0,
            EraseMode::Part, &mut changes);
        let pieces = scene.snapshot();
        assert_eq!(pieces.len(), 2);
        assert!(pieces.iter().all(|piece| piece.3 == MARKER));
        for change in changes.iter().rev() { scene.apply(change, false); }
        assert_eq!(scene.snapshot().iter().map(|s| s.3).collect::<Vec<_>>(), [MARKER]);
        for change in &changes { scene.apply(change, true); }
        assert_eq!(scene.snapshot(), pieces);
        let reopened = { let mut s = Scene::default(); s.load_document(scene.document()); s.snapshot() };
        assert_eq!(reopened, pieces);
    }

    #[test]
    fn pieces_of_one_highlight_share_a_run_and_separate_strokes_do_not() {
        let camera = Camera::default();
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 100.0, 4.0).styled(MARKER));
        scene.add(line(CanvasPos::default().shifted([0.0, 20.0]), 100.0, 4.0).styled(MARKER));
        let mut changes = Vec::new();
        scene.erase(&camera, [1000.0, 800.0], [[550.0, 380.0], [550.0, 405.0]], 2.0, EraseMode::Part, &mut changes);
        assert_eq!(scene.snapshot().len(), 3, "only the first stroke is cut");
        let mut output = Vec::new();
        scene.frame(&camera, 1000.0, 800.0, &mut output);
        let runs = output[0].changed_styles.as_ref().unwrap();
        assert_eq!(runs.len(), 2, "two pieces in one run, then the second stroke: {runs:?}");
        let mesh = output[0].changed_mesh.as_ref().unwrap();
        assert_eq!((runs[1].index_start + runs[1].index_count) as usize, mesh.indices.len());
        assert!(runs[0].bounds[0] < 0.0 && runs[0].bounds[2] > 100.0, "the run spans both pieces: {:?}", runs[0].bounds);

        let mut reopened = Scene::default();
        reopened.load_document(scene.document());
        reopened.add(line(CanvasPos::default().shifted([0.0, 2.0]), 100.0, 4.0).styled(MARKER));
        reopened.frame(&camera, 1000.0, 800.0, &mut output);
        assert_eq!(output[0].changed_styles.as_ref().unwrap().len(), 3, "saved groups stay apart from new strokes");
    }
}
