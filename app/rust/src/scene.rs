use std::collections::HashSet;
use std::sync::Arc;
use num_bigint::{BigInt, Sign};
use num_traits::ToPrimitive;
use crate::coords::{cell_scale, Camera, CanvasPos};
use crate::document::{
    DocumentStroke, DocumentTile, MAX_CUSTOM_SPACING_MM, MIN_CUSTOM_SPACING_MM,
};
use crate::embed::{Embed, EmbedPlace};
use crate::erase::Eraser;
use crate::exact::ExactView;
#[cfg(test)]
use crate::exact::{covered, drawn};
use crate::stroke::{BrushKind, Mesh, Point, Stroke, StrokeStyle};

#[derive(Clone, Debug, PartialEq)]
pub struct InfinitePatternFrame {
    pub coarse_spacing_px: f32,
    pub fine_spacing_px: f32,
    pub fine_alpha: f32,
    pub phase_x_px: f32,
    pub phase_y_px: f32,
}

pub(crate) fn compute_infinite_pattern(
    camera: &Camera,
    viewport: [f64; 2],
    spacing_mm: f32,
) -> InfinitePatternFrame {
    let clamped_mm = if spacing_mm.is_finite() {
        spacing_mm.clamp(MIN_CUSTOM_SPACING_MM, MAX_CUSTOM_SPACING_MM)
    } else {
        8.0
    };
    let mm_centi = (f64::from(clamped_mm) * 100.0).round() as u64;
    let base_px = (mm_centi as f64) * 96.0 / 2540.0;
    let zoom = if camera.zoom.is_finite() && camera.zoom >= 1.0 { camera.zoom } else { 1.0 };

    let mut s_fine = base_px * zoom;
    let mut k_rel: i32 = 0;
    while s_fine >= 72.0 {
        s_fine *= 0.25;
        k_rel -= 1;
    }
    while s_fine < 18.0 {
        s_fine *= 4.0;
        k_rel += 1;
    }
    let s_coarse = s_fine * 4.0;
    let t = ((s_fine - 18.0) / (58.0 - 18.0)).clamp(0.0, 1.0);
    let fine_alpha = (t * t * (3.0 - 2.0 * t)) as f32;

    let shift = 2 * (k_rel + 1);
    let (num, den) = if shift >= 0 {
        (BigInt::from(mm_centi * 96) << (shift as usize), BigInt::from(2540_u64))
    } else {
        (BigInt::from(mm_centi * 96), BigInt::from(2540_u64) << ((-shift) as usize))
    };
    let den_f64 = den.to_f64().unwrap_or(1.0);
    let top_left = camera
        .screen_to_canvas(0.0, 0.0, viewport[0], viewport[1])
        .at_level(camera.view_level);

    let phase: [f32; 2] = std::array::from_fn(|axis| {
        let scaled = &top_left.cell[axis] * &den;
        let mut rem_num = scaled % &num;
        if rem_num.sign() == Sign::Minus {
            rem_num += &num;
        }
        let rem_cells = rem_num.to_f64().unwrap_or(0.0) / den_f64 + f64::from(top_left.offset[axis]);
        let rem_px = (rem_cells * zoom).rem_euclid(s_coarse);
        (s_coarse - rem_px).rem_euclid(s_coarse) as f32
    });

    InfinitePatternFrame {
        coarse_spacing_px: s_coarse as f32,
        fine_spacing_px: s_fine as f32,
        fine_alpha,
        phase_x_px: phase[0],
        phase_y_px: phase[1],
    }
}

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
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
    /// For a highlighter, the rectangle (left, top, right, bottom) around the run's vertices in
    /// mesh coordinates, to size its blend layer; empty for a pen.
    pub bounds: Vec<f32>,
}

/// Adds the geometry appended to `mesh` since `mark` to `runs` as one stroke painted with `style`.
/// `same_stroke` marks a piece of the stroke drawn just before (an erase split it), so a
/// highlighter piece joins its run and the stroke still blends as one layer.
pub(crate) fn add_run(runs: &mut Vec<StyleRun>, mesh: &Mesh, style: StrokeStyle, same_stroke: bool,
    mark: crate::stroke::MeshMark) {
    let index_count = mesh.indices.len() - mark.index_start;
    if index_count == 0 { return; }
    let outline_count = mesh.outline_counts.len() - mark.outline_start;
    let is_highlighter = style.kind == BrushKind::Highlight;
    let mut bounds = Vec::new();
    if is_highlighter {
        let mut b = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        for v in mesh.vertices[mark.vertex_start * 2..].as_chunks::<2>().0 {
            b = [b[0].min(v[0]), b[1].min(v[1]), b[2].max(v[0]), b[3].max(v[1])];
        }
        bounds = b.to_vec();
    }
    if let Some(last) = runs.last_mut() {
        if last.color == style.color && last.is_highlighter == is_highlighter && (!is_highlighter || same_stroke) {
            last.index_count += index_count as u32;
            last.outline_count += outline_count as u32;
            for axis in 0..bounds.len().min(2) {
                last.bounds[axis] = last.bounds[axis].min(bounds[axis]);
                last.bounds[axis + 2] = last.bounds[axis + 2].max(bounds[axis + 2]);
            }
            return;
        }
    }
    runs.push(StyleRun {
        color: style.color,
        is_highlighter,
        index_start: mark.index_start as u32,
        index_count: index_count as u32,
        outline_start: mark.outline_start as u32,
        outline_count: outline_count as u32,
        outline_point_start: mark.outline_point_start as u32,
        bounds,
    });
}

#[derive(Clone, Debug)]
pub(crate) struct TileStroke {
    pub(crate) style: StrokeStyle,
    /// Shared by every piece an erase leaves of one drawn stroke; unique otherwise.
    pub(crate) group: u32,
    pub(crate) points: Arc<[Point]>,
    pub(crate) offset: [f32; 2],
    pub(crate) drawn_zoom: f32,
    bounds: [f32; 4],
    hidden: bool,
}

impl TileStroke {
    fn document(&self) -> DocumentStroke {
        DocumentStroke {
            style: self.style,
            group: self.group,
            offset: self.offset,
            drawn_zoom: self.drawn_zoom,
            points: self.points.clone(),
        }
    }

    pub(crate) fn new(
        style: StrokeStyle,
        group: u32,
        points: Arc<[Point]>,
        offset: [f32; 2],
        drawn_zoom: f32,
    ) -> Self {
        let bounds = crate::stroke::curve_bounds(&points, offset);
        Self { style, group, points, offset, drawn_zoom, bounds, hidden: false }
    }
}

fn stroke_zoom_log10(tile_level: i64, stroke: &TileStroke) -> Option<f64> {
    let base = (tile_level as f64) * 16.0 * std::f64::consts::LOG10_2;
    if stroke.drawn_zoom.is_finite() && stroke.drawn_zoom > 0.0 {
        let z = base + f64::from(stroke.drawn_zoom).log10();
        return z.is_finite().then_some(z);
    }
    let mut sum = 0.0_f64;
    let mut count = 0_usize;
    for p in stroke.points.iter() {
        let w = f64::from(p.width);
        if w.is_finite() && w > 0.0 {
            sum += w;
            count += 1;
        }
    }
    if count == 0 {
        return None;
    }
    let mean_width = sum / (count as f64);
    let ref_px = if stroke.style.kind == BrushKind::Highlight { 18.0 } else { 3.0 };
    let z = base + (ref_px / mean_width).log10();
    z.is_finite().then_some(z)
}

fn tile_zoom_range(tile_level: i64, strokes: &[TileStroke]) -> Option<(f64, f64)> {
    let mut range: Option<(f64, f64)> = None;
    for stroke in strokes {
        if stroke.hidden {
            continue;
        }
        let Some(z) = stroke_zoom_log10(tile_level, stroke) else { continue; };
        range = Some(match range {
            Some((lo, hi)) => (lo.min(z), hi.max(z)),
            None => (z, z),
        });
    }
    range
}

/// One reversible edit to a tile: `removed` strokes at `index` were replaced by `inserted`.
#[derive(Clone, Debug)]
pub(crate) struct Change {
    tile: usize,
    index: usize,
    removed: Vec<TileStroke>,
    inserted: Vec<TileStroke>,
}

pub(crate) struct ScreenStroke {
    pub(crate) tile_index: (usize, usize),
    pub(crate) style: StrokeStyle,
    pub(crate) group: u32,
    pub(crate) points: Vec<Point>,
}

pub(crate) enum StrokeEdit {
    Keep,
    Delete,
    Replace(TileStroke),
}

impl Change {
    pub(crate) fn tile_index(&self) -> (usize, usize) { (self.tile, self.index) }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum EraseMode { Part, Stroke }

struct Tile {
    origin: CanvasPos,
    strokes: Vec<TileStroke>,
    bounds: [f32; 4],
    zoom_range: Option<(f64, f64)>,
    visible: Vec<usize>,
    mesh: Mesh,
    runs: Vec<StyleRun>,
    cached: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MinimapStroke {
    /// Flat normalized `(x, y)` pairs in `[0, 1]` relative to the minimap extent.
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    /// Mean stroke width as a fraction of the minimap extent width.
    pub width_norm: f32,
    pub group: u32,
}

pub(crate) const MAX_MINIMAP_POINTS: usize = 4_096;
pub(crate) const MAX_MINIMAP_LEVEL_SPAN: i128 = 50;

#[derive(Default)]
pub struct Scene {
    pub embeds: Vec<Embed>,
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
        let (anchor, style) = (stroke.anchor.clone(), stroke.style);
        let drawn_zoom = stroke.px_per_unit() as f32;
        let group = self.new_group();
        Some(self.insert(&anchor, style, group, drawn_zoom, stroke.into_points()))
    }

    pub(crate) fn new_group(&mut self) -> u32 {
        let group = self.next_group;
        self.next_group = self.next_group.wrapping_add(1);
        group
    }

    pub(crate) fn insert(
        &mut self,
        anchor: &CanvasPos,
        style: StrokeStyle,
        group: u32,
        drawn_zoom: f32,
        points: Arc<[Point]>,
    ) -> Change {
        let key = (anchor.level, std::array::from_fn(|axis| &anchor.cell[axis] >> 8usize));
        if self.last_block.as_ref() != Some(&key)
            || self.tiles.last().is_some_and(|tile| tile.strokes.len() >= STROKES_PER_TILE) {
            self.last_block = Some(key);
            let mut origin = anchor.clone();
            origin.offset = [0.0; 2];
            self.tiles.push(Tile {
                origin, strokes: Vec::new(),
                bounds: [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY],
                zoom_range: None,
                visible: Vec::new(), mesh: Mesh::default(), runs: Vec::new(), cached: false,
            });
        }
        let id = self.tiles.len() - 1;
        let tile = &self.tiles[id];
        let offset = anchor.relative_to(&tile.origin, tile.origin.level, 1.0).map(|value| value as f32);
        let change = Change {
            tile: id, index: tile.strokes.len(), removed: Vec::new(),
            inserted: vec![TileStroke::new(style, group, points, offset, drawn_zoom)],
        };
        self.apply(&change, true);
        change
    }

    fn local(&self, camera: &Camera, [width, height]: [f64; 2], tile: usize, screen: [f64; 2]) -> (f64, [f64; 2]) {
        let tile = &self.tiles[tile];
        let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
        let pos = camera.screen_to_canvas(screen[0], screen[1], width, height);
        (scale, pos.relative_to(&tile.origin, tile.origin.level, 1.0))
    }

    pub(crate) fn edit(&mut self, camera: &Camera, viewport: [f64; 2], selection: &[(usize, usize)],
        pivot: [f64; 2], mut f: impl FnMut(&TileStroke, f64, [f64; 2]) -> StrokeEdit) -> Vec<Change> {
        let mut order = selection.to_vec();
        order.sort_unstable_by(|a, b| b.cmp(a));
        let mut changes = Vec::new();
        let mut cached: Option<(usize, f64, [f64; 2])> = None;
        for (tile, index) in order {
            if cached.is_none_or(|(id, ..)| id != tile) {
                let (scale, pu) = self.local(camera, viewport, tile, pivot);
                cached = Some((tile, scale, pu));
            }
            let (_, scale, pu) = cached.unwrap();
            let stroke = &self.tiles[tile].strokes[index];
            let inserted = match f(stroke, scale, pu) {
                StrokeEdit::Keep => continue,
                StrokeEdit::Delete => Vec::new(),
                StrokeEdit::Replace(next) => vec![next],
            };
            let change = Change { tile, index, removed: vec![stroke.clone()], inserted };
            self.splice(&change, true);
            changes.push(change);
        }
        let tiles: HashSet<usize> = changes.iter().map(|change| change.tile).collect();
        for tile in tiles { self.refresh(tile); }
        changes
    }

    pub(crate) fn set_hidden(&mut self, selection: &[(usize, usize)], hidden: bool) {
        let mut touched = HashSet::new();
        for &(tile, index) in selection {
            self.tiles[tile].strokes[index].hidden = hidden;
            touched.insert(tile);
        }
        for id in touched {
            let level = self.tiles[id].origin.level;
            self.tiles[id].zoom_range = tile_zoom_range(level, &self.tiles[id].strokes);
        }
    }

    pub(crate) fn select(&self, camera: &Camera, viewport: [f64; 2], polygon: &[[f64; 2]]) -> Vec<(usize, usize)> {
        let mut picked = Vec::new();
        if polygon.len() < 3 { return picked; }
        for (id, tile) in self.tiles.iter().enumerate() {
            let local: Vec<[f64; 2]> = polygon.iter().map(|&p| self.local(camera, viewport, id, p).1).collect();
            if !local.iter().flatten().all(|v| v.is_finite()) { continue; }
            let area = local.iter().fold([f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY],
                |b, p| [b[0].min(p[0]), b[1].min(p[1]), b[2].max(p[0]), b[3].max(p[1])]);
            if !overlaps(tile.bounds, area) { continue; }
            for (index, stroke) in tile.strokes.iter().enumerate() {
                if !overlaps(stroke.bounds, area) { continue; }
                let shifted: Vec<[f64; 2]> = local.iter()
                    .map(|p| [p[0] - f64::from(stroke.offset[0]), p[1] - f64::from(stroke.offset[1])]).collect();
                if crate::select::picked(&shifted, &stroke.points) { picked.push((id, index)); }
            }
        }
        picked
    }

    pub(crate) fn pick_at(&self, camera: &Camera, viewport: [f64; 2], at: [f64; 2], radius_px: f64) -> Option<(usize, usize)> {
        for id in (0..self.tiles.len()).rev() {
            let (scale, p) = self.local(camera, viewport, id, at);
            let eraser = Eraser { a: p, b: p, radius: radius_px / scale };
            if !(p.iter().all(|v| v.is_finite()) && eraser.radius.is_finite()) { continue; }
            if !overlaps(self.tiles[id].bounds, eraser.bounds()) { continue; }
            for (index, stroke) in self.tiles[id].strokes.iter().enumerate().rev() {
                if !large_enough(stroke.bounds, scale) || !overlaps(stroke.bounds, eraser.bounds()) { continue; }
                let local = [p[0] - f64::from(stroke.offset[0]), p[1] - f64::from(stroke.offset[1])];
                if (Eraser { a: local, b: local, radius: eraser.radius }).hits(&stroke.points) { return Some((id, index)); }
            }
        }
        None
    }

    pub(crate) fn screen_bounds(&self, camera: &Camera, [width, height]: [f64; 2], selection: &[(usize, usize)]) -> [f64; 4] {
        let mut b = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
        let mut cached: Option<(usize, f64, [f64; 2])> = None;
        for &(tile, index) in selection {
            if cached.is_none_or(|(id, ..)| id != tile) {
                let origin = &self.tiles[tile].origin;
                cached = Some((tile, cell_scale(origin.level, camera.view_level, camera.zoom),
                    camera.canvas_to_screen(origin, width, height)));
            }
            let (_, scale, o) = cached.unwrap();
            let s = self.tiles[tile].strokes[index].bounds;
            let r = [f64::from(s[0]) * scale + o[0], f64::from(s[1]) * scale + o[1],
                f64::from(s[2]) * scale + o[0], f64::from(s[3]) * scale + o[1]];
            if !r.iter().all(|v| v.is_finite()) { continue; }
            b = [b[0].min(r[0]), b[1].min(r[1]), b[2].max(r[2]), b[3].max(r[3])];
        }
        b
    }

    pub(crate) fn screen_strokes(&self, camera: &Camera, [width, height]: [f64; 2], selection: &[(usize, usize)],
        origin: [f64; 2]) -> Vec<ScreenStroke> {
        let mut order = selection.to_vec();
        order.sort_unstable();
        order.into_iter().filter_map(|(id, index)| {
            let tile = &self.tiles[id];
            let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            let o = camera.canvas_to_screen(&tile.origin, width, height);
            let stroke = &tile.strokes[index];
            let base = [o[0] - origin[0] + f64::from(stroke.offset[0]) * scale, o[1] - origin[1] + f64::from(stroke.offset[1]) * scale];
            // shortcut: strokes too small to see or far off screen are left out of the drag preview and copies; store clips in canvas units if deep-zoom copy needs them.
            if !large_enough(stroke.bounds, scale) || !base.iter().all(|v| v.is_finite() && v.abs() < 1e7) { return None; }
            Some(ScreenStroke {
                tile_index: (id, index),
                style: stroke.style,
                group: stroke.group,
                points: stroke.points.iter().map(|p| Point {
                    x: (f64::from(p.x) * scale + base[0]) as f32, y: (f64::from(p.y) * scale + base[1]) as f32,
                    width: (f64::from(p.width) * scale) as f32,
                }).collect(),
            })
        }).collect()
    }

    /// Applies a change, or reverts it when `forward` is false. Changes must be reverted in
    /// the reverse of the order they were applied.
    pub(crate) fn apply(&mut self, change: &Change, forward: bool) {
        self.splice(change, forward);
        self.refresh(change.tile);
    }

    pub(crate) fn apply_all(&mut self, changes: &[Change], forward: bool) {
        if forward {
            for change in changes { self.splice(change, true); }
        } else {
            for change in changes.iter().rev() { self.splice(change, false); }
        }
        let tiles: HashSet<usize> = changes.iter().map(|change| change.tile).collect();
        for tile in tiles { self.refresh(tile); }
    }

    fn splice(&mut self, change: &Change, forward: bool) {
        let (from, to) = if forward { (&change.removed, &change.inserted) } else { (&change.inserted, &change.removed) };
        self.tiles[change.tile].strokes.splice(change.index..change.index + from.len(), to.iter().cloned());
    }

    fn refresh(&mut self, id: usize) {
        self.deferred.remove(&(id as u64));
        let tile = &mut self.tiles[id];
        tile.bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        for stroke in &tile.strokes {
            for axis in 0..2 {
                tile.bounds[axis] = tile.bounds[axis].min(stroke.bounds[axis]);
                tile.bounds[axis + 2] = tile.bounds[axis + 2].max(stroke.bounds[axis + 2]);
            }
        }
        tile.zoom_range = tile_zoom_range(tile.origin.level, &tile.strokes);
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
                let (style, group, offset, drawn_zoom) =
                    (stroke.style, stroke.group, stroke.offset, stroke.drawn_zoom);
                let change = Change {
                    tile: id, index, removed: vec![stroke.clone()],
                    inserted: pieces
                        .into_iter()
                        .map(|piece| TileStroke::new(style, group, piece.into(), offset, drawn_zoom))
                        .collect(),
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
                .map(|stroke| TileStroke::new(stroke.style, stroke.group, stroke.points, stroke.offset, stroke.drawn_zoom))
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
            let zoom_range = tile_zoom_range(level, &strokes);
            let block = std::array::from_fn(|axis| origin.cell[axis].clone() >> 8usize);
            self.last_block = Some((level, block));
            self.tiles.push(Tile {
                origin, strokes, bounds, zoom_range, visible: Vec::new(), mesh: Mesh::default(), runs: Vec::new(),
                cached: false,
            });
        }
    }

    fn pinned(&self) -> impl Iterator<Item = (&Embed, &CanvasPos, [f64; 2])> {
        self.embeds.iter().filter_map(|embed| match &embed.place {
            EmbedPlace::Pinned { origin, size } => Some((embed, origin, *size)),
            EmbedPlace::Floating { .. } => None,
        })
    }

    /// Exact screen rectangle (left, top, width, height) of every pinned embed, in draw order.
    pub fn embed_rects<'a>(&'a self, camera: &Camera, [width, height]: [f64; 2]) -> impl Iterator<Item = (&'a Embed, [f64; 4])> + use<'a> {
        crate::embed::pinned_rects(&self.embeds, camera, [width, height])
    }

    pub fn visible_embeds(&self, camera: &Camera, viewport: [f64; 2]) -> Vec<(&Embed, [f64; 4])> {
        let [width, height] = viewport;
        self.embed_rects(camera, viewport).filter(|(_, [x, y, w, h])| {
            w.max(*h) >= 1.0 && *x < width && *y < height && x + w > 0.0 && y + h > 0.0
        }).collect()
    }

    /// The top-most pinned embed under a screen point that is drawn at least 1 px.
    pub fn embed_at(&self, camera: &Camera, viewport: [f64; 2], [px, py]: [f64; 2]) -> Option<u32> {
        let hits: Vec<_> = self.visible_embeds(camera, viewport).into_iter()
            .filter(|(_, [x, y, w, h])| px >= *x && px <= x + w && py >= *y && py <= y + h)
            .map(|(embed, _)| embed.id).collect();
        hits.last().copied()
    }

    fn content_origins(&self) -> impl Iterator<Item = &CanvasPos> {
        self.tiles.iter().filter(|t| t.strokes.iter().any(|s| !s.hidden))
            .map(|t| &t.origin).chain(self.pinned().map(|(_, origin, _)| origin))
    }

    pub(crate) fn has_ink(&self) -> bool {
        self.content_origins().next().is_some()
    }

    pub(crate) fn element_zoom_bounds_log10(&self) -> Option<(f64, f64)> {
        let mut range: Option<(f64, f64)> = None;
        let embed_range = self.pinned().map(|(_, origin, [w, h])| {
            let level = origin.level as f64 * crate::coords::LEVEL_SCALE.log10();
            let zoom = level + 48_f64.log10() - w.max(h).log10();
            (zoom, zoom)
        });
        for (lo, hi) in self.tiles.iter().filter_map(|tile| tile.zoom_range).chain(embed_range) {
            range = Some(match range {
                Some((cur_lo, cur_hi)) => (cur_lo.min(lo), cur_hi.max(hi)),
                None => (lo, hi),
            });
        }
        range
    }

    pub(crate) fn has_overflow_beyond_rect(&self, width_px: f64, height_px: f64) -> bool {
        let origin_zero = CanvasPos::default();
        for tile in &self.tiles {
            if !tile.strokes.iter().any(|s| !s.hidden) {
                continue;
            }
            let scale = cell_scale(tile.origin.level, 0, 1.0);
            let origin = tile.origin.relative_to(&origin_zero, 0, 1.0);
            if !scale.is_finite() || !origin[0].is_finite() || !origin[1].is_finite() {
                return true;
            }
            let tl = origin[0] + f64::from(tile.bounds[0]) * scale;
            let tt = origin[1] + f64::from(tile.bounds[1]) * scale;
            let tr = origin[0] + f64::from(tile.bounds[2]) * scale;
            let tb = origin[1] + f64::from(tile.bounds[3]) * scale;
            if tl >= 0.0 && tt >= 0.0 && tr <= width_px && tb <= height_px {
                continue;
            }
            for stroke in &tile.strokes {
                if stroke.hidden {
                    continue;
                }
                let l = origin[0] + f64::from(stroke.bounds[0]) * scale;
                let t = origin[1] + f64::from(stroke.bounds[1]) * scale;
                let r = origin[0] + f64::from(stroke.bounds[2]) * scale;
                let b = origin[1] + f64::from(stroke.bounds[3]) * scale;
                if !l.is_finite()
                    || !t.is_finite()
                    || !r.is_finite()
                    || !b.is_finite()
                    || l < 0.0
                    || t < 0.0
                    || r > width_px
                    || b > height_px
                {
                    return true;
                }
            }
        }
        false
    }

    pub(crate) fn has_ink_beyond_normal_zoom(
        &self,
        page_size_px: Option<[f64; 2]>,
        min_mag: f64,
    ) -> bool {
        let origin_zero = CanvasPos::default();
        let reach_box = match page_size_px {
            Some([w, h]) => [-10_000.0, -10_000.0, w + 10_000.0, h + 10_000.0],
            None => [-60_000.0, -60_000.0, 60_000.0, 60_000.0],
        };
        let max_world_width = 1000.0 * (0.10 / min_mag.clamp(0.02, 0.10));
        for (_, origin, [w, h]) in self.pinned() {
            if !(-1..=0).contains(&origin.level) {
                return true;
            }
            let scale = cell_scale(origin.level, 0, 1.0);
            let [x, y] = origin.relative_to(&origin_zero, 0, 1.0);
            if x < reach_box[0] || y < reach_box[1]
                || x + w * scale > reach_box[2] || y + h * scale > reach_box[3]
                || w.max(h) * scale * crate::document::NORMAL_MAX_MAG < 4.0
            {
                return true;
            }
        }
        for tile in &self.tiles {
            if !tile.strokes.iter().any(|s| !s.hidden) {
                continue;
            }
            if !(-1..=0).contains(&tile.origin.level) {
                return true;
            }
            let scale = cell_scale(tile.origin.level, 0, 1.0);
            let origin = tile.origin.relative_to(&origin_zero, 0, 1.0);
            if !scale.is_finite() || !origin[0].is_finite() || !origin[1].is_finite() {
                return true;
            }
            for stroke in &tile.strokes {
                if stroke.hidden {
                    continue;
                }
                let l = origin[0] + f64::from(stroke.bounds[0]) * scale;
                let t = origin[1] + f64::from(stroke.bounds[1]) * scale;
                let r = origin[0] + f64::from(stroke.bounds[2]) * scale;
                let b = origin[1] + f64::from(stroke.bounds[3]) * scale;
                if !l.is_finite()
                    || !t.is_finite()
                    || !r.is_finite()
                    || !b.is_finite()
                    || l < reach_box[0]
                    || t < reach_box[1]
                    || r > reach_box[2]
                    || b > reach_box[3]
                {
                    return true;
                }
                let max_width = stroke.points.iter().map(|p| f64::from(p.width)).fold(0.0_f64, f64::max) * scale;
                if !max_width.is_finite() || max_width < 0.05 || max_width > max_world_width {
                    return true;
                }
            }
        }
        false
    }

    fn project_origin(origin: &CanvasPos, ref_origin: &CanvasPos, ref_level: i64, ref_zoom: f64) -> Option<(f64, [f64; 2])> {
        if (origin.level as i128 - ref_level as i128).abs() > MAX_MINIMAP_LEVEL_SPAN {
            return None;
        }
        let scale = cell_scale(origin.level, ref_level, ref_zoom);
        let delta = origin.relative_to(ref_origin, ref_level, ref_zoom);
        if !scale.is_finite()
            || scale <= 0.0
            || scale > 1e250
            || !delta[0].is_finite()
            || !delta[1].is_finite()
            || delta[0].abs() > 1e250
            || delta[1].abs() > 1e250
        {
            return None;
        }
        Some((scale, delta))
    }

    fn embed_bounds<'a>(&'a self, reference: &'a CanvasPos, level: i64, zoom: f64)
        -> impl Iterator<Item = (u32, [f64; 4])> + 'a {
        self.pinned().filter_map(move |(embed, origin, [w, h])| {
            let (scale, [x, y]) = Self::project_origin(origin, reference, level, zoom)?;
            let bounds = [x, y, x + w * scale, y + h * scale];
            bounds.iter().all(|v| v.is_finite()).then_some((embed.id, bounds))
        })
    }

    pub(crate) fn nearest_ink_frame(&self, view_level: i64) -> Option<(CanvasPos, i64)> {
        let origin = self.content_origins().min_by_key(|o| o.level.abs_diff(view_level))?;
        Some((origin.clone(), origin.level))
    }

    pub(crate) fn content_bounds(&self, ref_origin: &CanvasPos, ref_level: i64, ref_zoom: f64) -> Option<[f64; 4]> {
        let mut out = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
        let mut found = false;
        for (_, [l, t, r, b]) in self.embed_bounds(ref_origin, ref_level, ref_zoom) {
            out = [out[0].min(l), out[1].min(t), out[2].max(r), out[3].max(b)];
            found = true;
        }
        for tile in &self.tiles {
            if !tile.strokes.iter().any(|s| !s.hidden) {
                continue;
            }
            let Some((scale, delta)) = Self::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom) else {
                continue;
            };
            for stroke in &tile.strokes {
                if stroke.hidden {
                    continue;
                }
                let l = delta[0] + f64::from(stroke.bounds[0]) * scale;
                let t = delta[1] + f64::from(stroke.bounds[1]) * scale;
                let r = delta[0] + f64::from(stroke.bounds[2]) * scale;
                let b = delta[1] + f64::from(stroke.bounds[3]) * scale;
                if l.is_finite() && t.is_finite() && r.is_finite() && b.is_finite() {
                    out[0] = out[0].min(l);
                    out[1] = out[1].min(t);
                    out[2] = out[2].max(r);
                    out[3] = out[3].max(b);
                    found = true;
                }
            }
        }
        found.then_some(out)
    }

    pub(crate) fn fit_bounds(&self, camera: &Camera) -> Option<(CanvasPos, i64, [f64; 4])> {
        let min = self.content_origins().min_by_key(|o| o.level)?;
        let max = self.content_origins().map(|o| o.level).max()?;
        let (ref_origin, target_level) = if i128::from(max) - i128::from(min.level) <= MAX_MINIMAP_LEVEL_SPAN {
            (min.clone(), min.level)
        } else {
            self.nearest_ink_frame(camera.view_level)?
        };
        self.content_bounds(&ref_origin, target_level, 1.0)
            .map(|bounds| (ref_origin, target_level, bounds))
    }

    pub(crate) fn minimap_strokes(
        &self,
        ref_origin: &CanvasPos,
        ref_level: i64,
        ref_zoom: f64,
        extent: [f64; 4],
        max_points: usize,
    ) -> Vec<MinimapStroke> {
        let [ex0, ey0, ex1, ey1] = extent;
        let (ew, eh) = (ex1 - ex0, ey1 - ey0);
        if max_points == 0 || !ew.is_finite() || !eh.is_finite() || ew <= 0.0 || eh <= 0.0 {
            return Vec::new();
        }
        let mut outlines = Vec::new();
        for (group, [l, t, r, b]) in self.embed_bounds(ref_origin, ref_level, ref_zoom) {
            if outlines.len() >= max_points / 5 { break; }
            if r < ex0 || b < ey0 || l > ex1 || t > ey1 { continue; }
            let [l, r] = [l, r].map(|x| ((x - ex0) / ew) as f32);
            let [t, b] = [t, b].map(|y| ((y - ey0) / eh) as f32);
            if ![l, t, r, b].iter().all(|v| v.is_finite()) { continue; }
            outlines.push(MinimapStroke {
                points: vec![l, t, r, t, r, b, l, b, l, t],
                color: 0xff808080,
                is_highlighter: false,
                width_norm: 0.005,
                group,
            });
        }
        let remaining = max_points - outlines.len() * 5;
        if remaining > 0 {
            let ink = self.minimap_ink(ref_origin, ref_level, ref_zoom, [ex0, ey0, ew, eh], remaining);
            if outlines.is_empty() { return ink; }
            outlines.extend(ink);
        }
        outlines
    }

    fn minimap_ink(
        &self,
        ref_origin: &CanvasPos,
        ref_level: i64,
        ref_zoom: f64,
        [ex0, ey0, ew, eh]: [f64; 4],
        max_points: usize,
    ) -> Vec<MinimapStroke> {
        let total_strokes: usize = self
            .tiles
            .iter()
            .filter(|tile| Self::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom).is_some())
            .map(|tile| tile.strokes.iter().filter(|s| !s.hidden && !s.points.is_empty()).count())
            .sum();
        if total_strokes == 0 {
            return Vec::new();
        }
        let stride = total_strokes.div_ceil((max_points / 4).max(1)).max(1);
        let mut seen = 0usize;
        let mut candidates = Vec::new();
        let mut total_points = 0usize;
        const DECIMATE_SQ: f32 = 0.004 * 0.004;

        for tile in &self.tiles {
            if !tile.strokes.iter().any(|s| !s.hidden) {
                continue;
            }
            let Some((scale, delta)) = Self::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom) else {
                continue;
            };
            for stroke in &tile.strokes {
                if stroke.hidden || stroke.points.is_empty() {
                    continue;
                }
                let index = seen;
                seen += 1;
                if !index.is_multiple_of(stride) {
                    continue;
                }
                let l = ((delta[0] + f64::from(stroke.bounds[0]) * scale - ex0) / ew) as f32;
                let t = ((delta[1] + f64::from(stroke.bounds[1]) * scale - ey0) / eh) as f32;
                let r = ((delta[0] + f64::from(stroke.bounds[2]) * scale - ex0) / ew) as f32;
                let b = ((delta[1] + f64::from(stroke.bounds[3]) * scale - ey0) / eh) as f32;
                if !l.is_finite() || !t.is_finite() || !r.is_finite() || !b.is_finite() {
                    continue;
                }
                if r < -0.05 || l > 1.05 || b < -0.05 || t > 1.05 {
                    continue;
                }

                let mut mapped = Vec::new();
                let last_idx = stroke.points.len() - 1;
                let mut prev: Option<[f32; 2]> = None;
                for (i, p) in stroke.points.iter().enumerate() {
                    let nx = (((f64::from(p.x) + f64::from(stroke.offset[0])) * scale + delta[0] - ex0) / ew) as f32;
                    let ny = (((f64::from(p.y) + f64::from(stroke.offset[1])) * scale + delta[1] - ey0) / eh) as f32;
                    if !nx.is_finite() || !ny.is_finite() {
                        continue;
                    }
                    let keep = i == 0 || i == last_idx || match prev {
                        None => true,
                        Some([px, py]) => (nx - px) * (nx - px) + (ny - py) * (ny - py) >= DECIMATE_SQ,
                    };
                    if keep {
                        if i == last_idx && prev == Some([nx, ny]) && mapped.len() >= 2 {
                            continue;
                        }
                        mapped.push(nx);
                        mapped.push(ny);
                        prev = Some([nx, ny]);
                    }
                }
                if mapped.is_empty() {
                    continue;
                }
                let mean_width = stroke.points.iter().map(|p| f64::from(p.width)).sum::<f64>()
                    / stroke.points.len() as f64;
                let width_norm = ((mean_width * scale / ew) as f32).clamp(0.0, 1.0);
                total_points += mapped.len() / 2;
                candidates.push(MinimapStroke {
                    points: mapped,
                    color: stroke.style.color,
                    is_highlighter: stroke.style.kind == BrushKind::Highlight,
                    width_norm,
                    group: stroke.group,
                });
            }
        }
        if total_points <= max_points {
            return candidates;
        }
        let mut result = Vec::with_capacity(candidates.len());
        let mut used = 0usize;
        for candidate in candidates {
            let remaining = max_points.saturating_sub(used);
            if remaining == 0 {
                break;
            }
            let count = candidate.points.len() / 2;
            let share = ((count * max_points) / total_points.max(1)).max(if count == 1 { 1 } else { 2 });
            let keep = share.min(remaining).min(count);
            if keep == 0 {
                continue;
            }
            let points = if keep == count {
                candidate.points
            } else if keep == 1 || count == 1 {
                vec![candidate.points[0], candidate.points[1]]
            } else {
                let mut flat = Vec::with_capacity(keep * 2);
                for i in 0..keep {
                    let src = i * (count - 1) / (keep - 1);
                    flat.push(candidate.points[src * 2]);
                    flat.push(candidate.points[src * 2 + 1]);
                }
                flat
            };
            used += points.len() / 2;
            result.push(MinimapStroke {
                points,
                color: candidate.color,
                is_highlighter: candidate.is_highlighter,
                width_norm: candidate.width_norm,
                group: candidate.group,
            });
        }
        result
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
                    if stroke.hidden || !view.overlaps(stroke.bounds) { continue; }
                    stroke_mesh.clear();
                    stroke_mesh.append_points(&stroke.points, stroke.offset);
                    let mark = mesh.mark();
                    view.append_clipped(&stroke_mesh, &mut mesh);
                    add_run(&mut runs, &mesh, stroke.style, last_group == Some(stroke.group), mark);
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
                (!stroke.hidden && large_enough(stroke.bounds, scale) &&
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
                    let mark = tile.mesh.mark();
                    tile.mesh.append_points(&stroke.points, stroke.offset);
                    add_run(&mut tile.runs, &tile.mesh, stroke.style, last_group == Some(stroke.group), mark);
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

    const VIEW: [f64; 2] = [1000.0, 800.0];

    fn three_lines() -> Scene {
        let mut scene = Scene::default();
        for y in [0.0, 50.0, 100.0] { scene.add(line(CanvasPos::default().shifted([0.0, y]), 100.0, 4.0)); }
        scene
    }

    #[test]
    fn insert_matches_add_and_edits_undo_to_the_same_snapshot() {
        let added = three_lines();
        let mut inserted = Scene::default();
        for y in [0.0, 50.0, 100.0] {
            let stroke = line(CanvasPos::default().shifted([0.0, y]), 100.0, 4.0);
            let (anchor, style) = (stroke.anchor.clone(), stroke.style);
            let group = inserted.new_group();
            inserted.insert(&anchor, style, group, stroke.px_per_unit() as f32, stroke.into_points());
        }
        assert_eq!(inserted.snapshot(), added.snapshot());

        let mut scene = three_lines();
        let before = scene.snapshot();
        let camera = Camera::default();
        let all = [(0, 0), (0, 1), (0, 2)];
        let recolor = scene.edit(&camera, VIEW, &all, [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(TileStroke { style: MARKER, ..s.clone() })
        });
        let moved = scene.edit(&camera, VIEW, &all[..1], [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(TileStroke::new(s.style, s.group, s.points.clone(), [s.offset[0] + 7.0, s.offset[1]], s.drawn_zoom))
        });
        let deleted = scene.edit(&camera, VIEW, &all[1..], [0.0; 2], |_, _, _| StrokeEdit::Delete);
        let kept = scene.edit(&camera, VIEW, &all[..1], [0.0; 2], |_, _, _| StrokeEdit::Keep);
        assert!(kept.is_empty());
        let after = scene.snapshot();
        assert_eq!(after.len(), 1);
        assert_eq!(after[0].1[0], before[0].1[0] + 7.0);
        assert_eq!(after[0].3, MARKER);
        for changes in [&deleted, &moved, &recolor] {
            for change in changes.iter().rev() { scene.apply(change, false); }
        }
        assert_eq!(scene.snapshot(), before);
    }

    #[test]
    fn hidden_strokes_draw_nothing_but_still_save() {
        let mut scene = three_lines();
        let camera = Camera::default();
        let mut output = Vec::new();
        scene.frame(&camera, VIEW[0], VIEW[1], &mut output);
        let full = output[0].changed_mesh.as_ref().unwrap().indices.len();
        scene.set_hidden(&[(0, 1)], true);
        scene.frame(&camera, VIEW[0], VIEW[1], &mut output);
        let fewer = output[0].changed_mesh.as_ref().expect("hiding rebuilds the tile").indices.len();
        assert_eq!(fewer * 3, full * 2);
        assert_eq!(scene.document()[0].strokes.len(), 3);
        scene.set_hidden(&[(0, 1)], false);
        scene.frame(&camera, VIEW[0], VIEW[1], &mut output);
        assert_eq!(output[0].changed_mesh.as_ref().unwrap().indices.len(), full);
    }

    #[test]
    fn select_pick_and_bounds_on_screen() {
        let scene = three_lines();
        let camera = Camera::default();
        let around_middle = [[480.0, 430.0], [620.0, 430.0], [620.0, 470.0], [480.0, 470.0]];
        assert_eq!(scene.select(&camera, VIEW, &around_middle), [(0, 1)]);
        let left_half = [[480.0, 380.0], [552.0, 380.0], [552.0, 520.0], [480.0, 520.0]];
        assert_eq!(scene.select(&camera, VIEW, &left_half).len(), 3, "both ends are 2 points; one inside is half");
        assert_eq!(scene.pick_at(&camera, VIEW, [550.0, 503.0], 8.0), Some((0, 2)));
        assert_eq!(scene.pick_at(&camera, VIEW, [550.0, 525.0], 8.0), None);
        let b = scene.screen_bounds(&camera, VIEW, &[(0, 0), (0, 2)]);
        assert_eq!(b, [498.0, 398.0, 602.0, 502.0]);
    }

    fn pinned_image(id: u32, origin: CanvasPos, size: [f64; 2]) -> Embed {
        Embed {
            id,
            name: crate::embed::image_name("", id),
            content: crate::embed::EmbedContent::Image { asset_id: id },
            place: EmbedPlace::Pinned { origin, size },
            damaged: false,
        }
    }

    #[test]
    fn image_alone_sets_exact_fit_and_zoom_range() {
        for level in [0, 4, 21] {
            let origin = CanvasPos {
                level,
                cell: [BigInt::from(1) << 350usize, (-10).into()],
                offset: [0.125, 0.75],
            };
            let mut scene = Scene::default();
            scene.embeds.push(pinned_image(1, origin.clone(), [48.0, 24.0]));
            assert!(scene.has_ink());
            assert_eq!(scene.nearest_ink_frame(0), Some((origin.clone(), level)));
            assert_eq!(scene.content_bounds(&origin, level, 2.0), Some([0.0, 0.0, 96.0, 48.0]));
            assert_eq!(scene.fit_bounds(&Camera::default()), Some((origin.clone(), level, [0.0, 0.0, 48.0, 24.0])));
            let (lo, hi) = scene.element_zoom_bounds_log10().unwrap();
            assert_eq!(lo, hi);
            assert!((lo - level as f64 * 16.0 * std::f64::consts::LOG10_2).abs() < 1e-10);
            let camera = Camera { pos: origin.shifted([-0.25, 0.5]), view_level: level, zoom: 2.0 };
            let visible = scene.visible_embeds(&camera, [100.0; 2]);
            assert_eq!(visible[0].1, [50.5, 49.0, 96.0, 48.0]);
        }
    }

    #[test]
    fn frame_culls_without_removing_images() {
        let mut scene = Scene::default();
        let origin = CanvasPos::default();
        scene.embeds.push(pinned_image(1, origin.clone(), [0.9, 0.5]));
        scene.embeds.push(pinned_image(2, origin.shifted([51.0, 0.0]), [10.0; 2]));
        scene.embeds.push(pinned_image(3, origin.shifted([-51.0, 0.0]), [2.0; 2]));
        scene.embeds.push(pinned_image(4, origin, [0.1, 1.0]));
        let ids: Vec<_> = scene.visible_embeds(&Camera::default(), [100.0; 2])
            .iter().map(|(embed, _)| embed.id).collect();
        assert_eq!(ids, [3, 4]);
        assert_eq!(scene.embeds.len(), 4);
    }

    #[test]
    fn normal_zoom_checks_image_level_size_and_far_edge() {
        let mut scene = Scene::default();
        scene.embeds.push(pinned_image(1, CanvasPos::default(), [0.25, 0.1]));
        assert!(!scene.has_ink_beyond_normal_zoom(None, 0.1));
        for (level, x, side) in [(0, 0.0, 0.24), (0, 59999.0, 2.0), (4, 0.0, 100.0)] {
            let origin = CanvasPos { level, ..CanvasPos::default() }.shifted([x, 0.0]);
            scene.embeds[0] = pinned_image(1, origin, [side; 2]);
            assert!(scene.has_ink_beyond_normal_zoom(None, 0.1));
        }
    }

    #[test]
    fn minimap_reserves_complete_image_outlines_before_sampling_ink() {
        let mut scene = Scene::default();
        let origin = CanvasPos::default();
        let extent = [0.0, 0.0, 100.0, 100.0];
        scene.embeds.push(pinned_image(1, origin.clone(), [50.0, 25.0]));
        scene.embeds.push(pinned_image(2, origin.shifted([101.0, 0.0]), [10.0; 2]));
        let outlines = scene.minimap_strokes(&origin, 0, 1.0, extent, 5);
        assert_eq!(outlines.len(), 1);
        assert_eq!(outlines[0].color, 0xff808080);
        assert_eq!(outlines[0].points, [0.0, 0.0, 0.5, 0.0, 0.5, 0.25, 0.0, 0.25, 0.0, 0.0]);
        scene.embeds.push(pinned_image(3, origin.shifted([90.0, 90.0]), [20.0; 2]));
        scene.add(line(origin.clone(), 30.0, 2.0).styled(RED));
        let mixed = scene.minimap_strokes(&origin, 0, 1.0, extent, 12);
        assert_eq!(mixed.len(), 3);
        assert_eq!(mixed[0], outlines[0]);
        assert_eq!(mixed[1].points.len(), 10);
        assert_eq!(mixed[2].color, RED.color);
        assert_eq!(scene.minimap_strokes(&origin, 0, 1.0, extent, 10), mixed[..2]);
    }

    #[test]
    fn minimap_bounds_colors_deep_zoom_safety_and_10k_cap() {
        let mut empty = Scene::default();
        assert!(!empty.has_ink());
        assert!(empty.content_bounds(&CanvasPos::default(), 0, 1.0).is_none());
        assert!(empty.fit_bounds(&Camera::default()).is_none());
        assert!(empty.minimap_strokes(&CanvasPos::default(), 0, 1.0, [0.0, 0.0, 100.0, 100.0], MAX_MINIMAP_POINTS).is_empty());

        let mut colored = Scene::default();
        let mut l_shape = Stroke::new(CanvasPos::default().shifted([10.0, 20.0]), 4.0, 1.0);
        l_shape.push(0.0, 0.0, None, 0);
        l_shape.push(40.0, 0.0, None, 10);
        l_shape.push(40.0, 40.0, None, 20);
        colored.add(l_shape.styled(RED));
        colored.add(line(CanvasPos::default().shifted([50.0, 60.0]), 20.0, 8.0).styled(MARKER));
        assert!(colored.has_ink());
        let (_, _, bounds) = colored.fit_bounds(&Camera::default()).unwrap();
        assert!(bounds[0] < bounds[2] && bounds[1] < bounds[3]);
        let strokes = colored.minimap_strokes(&CanvasPos::default(), 0, 1.0, [0.0, 0.0, 100.0, 100.0], MAX_MINIMAP_POINTS);
        assert_eq!(strokes.len(), 2);
        assert_eq!(strokes[0].color, RED.color);
        assert!(!strokes[0].is_highlighter);
        assert_eq!(strokes[0].points.len(), 6, "L-shape keeps start, corner, and end");
        assert!((strokes[0].width_norm - 0.04).abs() < 1e-4);
        assert_eq!(strokes[1].color, MARKER.color);
        assert!(strokes[1].is_highlighter);

        let zoomed_out_ref_zoom = crate::coords::LEVEL_SCALE / 1.5;
        let scaled = colored.minimap_strokes(
            &CanvasPos::default(),
            -1,
            zoomed_out_ref_zoom,
            [0.0, 0.0, 100.0 / 1.5, 100.0 / 1.5],
            MAX_MINIMAP_POINTS,
        );
        assert_eq!(scaled.len(), 2);
        assert!((scaled[0].points[2] - 0.5).abs() < 1e-4, "corner x keeps 0.5 at -1.5x zoom");

        let mut deep_origin = CanvasPos::default();
        deep_origin.refine(200);
        colored.add(line(deep_origin, 10.0, 2.0).styled(BLUE));
        assert!(colored.content_bounds(&CanvasPos::default(), 0, 1.0).unwrap().iter().all(|v| v.is_finite()));
        assert!(!colored.minimap_strokes(&CanvasPos::default(), 0, 1.0, [0.0, 0.0, 100.0, 100.0], MAX_MINIMAP_POINTS).is_empty());

        empty.load_scene(9, 10_000);
        let started = std::time::Instant::now();
        let dense = empty.minimap_strokes(&CanvasPos::default(), 0, 1.0, [-600.0, -500.0, 600.0, 500.0], MAX_MINIMAP_POINTS);
        let total_pts: usize = dense.iter().map(|s| s.points.len() / 2).sum();
        assert!(total_pts <= MAX_MINIMAP_POINTS);
        assert!(!dense.is_empty());
        assert!(started.elapsed() < std::time::Duration::from_millis(50));
    }

    #[test]
    fn adaptive_infinite_pattern_spans_all_depths_continuously() {
        for factor in [1e-100, 0.1, 1.0, 2.3, 65535.9, 65536.0, 1e100] {
            let mut camera = Camera::default();
            camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
            let frame = compute_infinite_pattern(&camera, [1000.0, 800.0], 8.0);
            assert!((72.0..288.0).contains(&frame.coarse_spacing_px), "{factor}: {frame:?}");
            assert!((18.0..72.0).contains(&frame.fine_spacing_px), "{factor}: {frame:?}");
            assert!((0.0..=1.0).contains(&frame.fine_alpha));
            assert!((0.0..frame.coarse_spacing_px).contains(&frame.phase_x_px));
            assert!((0.0..frame.coarse_spacing_px).contains(&frame.phase_y_px));
        }

        let mut before_cross = Camera::default();
        before_cross.zoom_at(500.0, 400.0, 65535.99, 1000.0, 800.0);
        let a = compute_infinite_pattern(&before_cross, [1000.0, 800.0], 8.0);
        before_cross.zoom_at(500.0, 400.0, 65536.01 / 65535.99, 1000.0, 800.0);
        let b = compute_infinite_pattern(&before_cross, [1000.0, 800.0], 8.0);
        assert!((a.coarse_spacing_px - b.coarse_spacing_px).abs() < 0.25, "{a:?} vs {b:?}");
        assert!((a.phase_x_px - b.phase_x_px).abs() < 0.25, "{a:?} vs {b:?}");
    }

    #[test]
    fn overflow_and_normal_zoom_bounds_check_scene_ink() {
        let w = 210.0 * crate::document::PX_PER_MM;
        let h = 297.0 * crate::document::PX_PER_MM;
        let mut scene = Scene::default();
        assert!(!scene.has_overflow_beyond_rect(w, h));
        scene.add(line(CanvasPos::default().shifted([20.0, 20.0]), 50.0, 2.0));
        assert!(!scene.has_overflow_beyond_rect(w, h));
        assert!(!scene.has_ink_beyond_normal_zoom(Some([w, h]), 0.10));

        scene.add(line(CanvasPos::default().shifted([w - 10.0, 50.0]), 60.0, 2.0));
        assert!(scene.has_overflow_beyond_rect(w, h));
        assert!(!scene.has_ink_beyond_normal_zoom(Some([w, h]), 0.10));

        scene.add(line(CanvasPos::default().shifted([40.0, 40.0]), 0.2, 0.02));
        assert!(scene.has_ink_beyond_normal_zoom(Some([w, h]), 0.10));

        let mut deep_scene = Scene::default();
        let mut deep_pos = CanvasPos::default();
        deep_pos.refine(2);
        deep_scene.add(line(deep_pos, 10.0, 2.0));
        assert!(deep_scene.has_ink_beyond_normal_zoom(None, 0.10));
    }
}
