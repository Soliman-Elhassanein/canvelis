use std::collections::HashSet;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use num_bigint::BigInt;
use crate::coords::{cell_scale, Camera, CanvasPos};
use crate::embed::{Embed, EmbedPlace};
use crate::erase::Eraser;
use crate::stroke::{BrushKind, Point, Stroke, StrokeStyle};

#[derive(Clone, Debug)]
pub struct TileStroke {
    pub style: StrokeStyle,
    /// Shared by every piece an erase leaves of one drawn stroke; unique otherwise.
    pub group: u32,
    pub points: Arc<[Point]>,
    pub offset: [f32; 2],
    pub drawn_zoom: f32,
    pub bounds: [f32; 4],
}

impl TileStroke {
    pub fn new(
        style: StrokeStyle,
        group: u32,
        points: Arc<[Point]>,
        offset: [f32; 2],
        drawn_zoom: f32,
    ) -> Self {
        let bounds = crate::shape::curve_bounds(&points, offset);
        Self { style, group, points, offset, drawn_zoom, bounds }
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
    extend_zoom_range(None, tile_level, strokes)
}

fn extend_zoom_range(mut range: Option<(f64, f64)>, tile_level: i64, strokes: &[TileStroke]) -> Option<(f64, f64)> {
    for stroke in strokes {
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
pub struct Change {
    tile: usize,
    index: usize,
    removed: Vec<TileStroke>,
    inserted: Vec<TileStroke>,
}

pub struct ScreenStroke {
    pub tile_index: (usize, usize),
    pub style: StrokeStyle,
    pub group: u32,
    pub points: Vec<Point>,
}

pub enum StrokeEdit {
    Keep,
    Delete,
    Replace(TileStroke),
}

impl Change {
    pub fn tile_index(&self) -> (usize, usize) { (self.tile, self.index) }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum EraseMode { Part, Stroke }

/// New on every change to a tile, so a cache built from older content is never reused.
/// Revisions are unique across every scene, so a cache kept past a load or a page swap still
/// sees each tile as changed.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct TileRevision(u64);

static TILE_REVISIONS: AtomicU64 = AtomicU64::new(0);

impl TileRevision {
    fn next() -> Self {
        Self(TILE_REVISIONS.fetch_add(1, Ordering::Relaxed) + 1)
    }

    /// The newest revision any tile has had.
    pub fn latest() -> Self {
        Self(TILE_REVISIONS.load(Ordering::Relaxed))
    }
}

/// One tile of strokes. Scenes and snapshots share it; an edit copies it first if it is shared.
#[derive(Clone, Debug)]
pub struct TileData {
    pub origin: CanvasPos,
    pub strokes: Vec<TileStroke>,
    pub bounds: [f32; 4],
    pub zoom_range: Option<(f64, f64)>,
    pub revision: TileRevision,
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

pub const MAX_MINIMAP_POINTS: usize = 4_096;
pub const MAX_MINIMAP_LEVEL_SPAN: i128 = 50;

/// A canvas or page of ink and pinned images. Cloning it shares every tile.
#[derive(Clone, Default)]
pub struct Scene {
    pub embeds: Vec<Embed>,
    #[cfg(test)]
    refreshed_strokes: usize,
    tiles: Vec<Arc<TileData>>,
    last_block: Option<(i64, [BigInt; 2])>,
    next_group: u32,
}

const STROKES_PER_TILE: usize = 512;

pub fn large_enough(bounds: [f32; 4], scale: f64) -> bool {
    ((bounds[2] as f64 - bounds[0] as f64).max(bounds[3] as f64 - bounds[1] as f64)) * scale >= 1.0
}

fn overlaps(bounds: [f32; 4], area: [f64; 4]) -> bool {
    f64::from(bounds[0]) <= area[2] && f64::from(bounds[2]) >= area[0]
        && f64::from(bounds[1]) <= area[3] && f64::from(bounds[3]) >= area[1]
}

impl Scene {
    pub fn add(&mut self, stroke: Stroke) -> Option<Change> {
        if stroke.points().is_empty() { return None; }
        let (anchor, style) = (stroke.anchor.clone(), stroke.style);
        let drawn_zoom = stroke.px_per_unit() as f32;
        let group = self.new_group();
        Some(self.insert(&anchor, style, group, drawn_zoom, stroke.into_points()))
    }

    pub fn new_group(&mut self) -> u32 {
        let group = self.next_group;
        self.next_group = self.next_group.wrapping_add(1);
        group
    }

    pub fn insert(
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
            self.tiles.push(Arc::new(TileData {
                origin, strokes: Vec::new(),
                bounds: [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY],
                zoom_range: None,
                revision: TileRevision::next(),
            }));
        }
        let id = self.tiles.len() - 1;
        let tile = &self.tiles[id];
        let offset = anchor.relative_to(&tile.origin, tile.origin.level, 1.0).map(|value| value as f32);
        let change = Change {
            tile: id, index: tile.strokes.len(), removed: Vec::new(),
            inserted: vec![TileStroke::new(style, group, points, offset, drawn_zoom)],
        };
        self.splice(&change, true);
        self.refresh_from(id, change.index);
        change
    }

    fn local(&self, camera: &Camera, [width, height]: [f64; 2], tile: usize, screen: [f64; 2]) -> (f64, [f64; 2]) {
        let tile = &self.tiles[tile];
        let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
        let pos = camera.screen_to_canvas(screen[0], screen[1], width, height);
        (scale, pos.relative_to(&tile.origin, tile.origin.level, 1.0))
    }

    pub fn edit(&mut self, camera: &Camera, viewport: [f64; 2], selection: &[(usize, usize)],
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

    pub fn select(&self, camera: &Camera, viewport: [f64; 2], polygon: &[[f64; 2]]) -> Vec<(usize, usize)> {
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

    pub fn pick_at(&self, camera: &Camera, viewport: [f64; 2], at: [f64; 2], radius_px: f64) -> Option<(usize, usize)> {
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

    pub fn screen_bounds(&self, camera: &Camera, [width, height]: [f64; 2], selection: &[(usize, usize)]) -> [f64; 4] {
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

    pub fn screen_strokes(&self, camera: &Camera, [width, height]: [f64; 2], selection: &[(usize, usize)],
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
    pub fn apply(&mut self, change: &Change, forward: bool) {
        self.splice(change, forward);
        self.refresh(change.tile);
    }

    pub fn apply_all(&mut self, changes: &[Change], forward: bool) {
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
        Arc::make_mut(&mut self.tiles[change.tile]).strokes.splice(change.index..change.index + from.len(), to.iter().cloned());
    }

    fn refresh(&mut self, id: usize) {
        let tile = Arc::make_mut(&mut self.tiles[id]);
        tile.bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        tile.zoom_range = None;
        self.refresh_from(id, 0);
    }

    fn refresh_from(&mut self, id: usize, start: usize) {
        #[cfg(test)]
        { self.refreshed_strokes += self.tiles[id].strokes.len() - start; }
        let tile = Arc::make_mut(&mut self.tiles[id]);
        let strokes = &tile.strokes[start..];
        for stroke in strokes {
            for axis in 0..2 {
                tile.bounds[axis] = tile.bounds[axis].min(stroke.bounds[axis]);
                tile.bounds[axis + 2] = tile.bounds[axis + 2].max(stroke.bounds[axis + 2]);
            }
        }
        tile.zoom_range = extend_zoom_range(tile.zoom_range, tile.origin.level, strokes);
        tile.revision = TileRevision::next();
    }

    /// Erases ink drawn at this view under the eraser swept between two screen points,
    /// applying each change and appending it to `changes`.
    pub fn erase(&mut self, camera: &Camera, [width, height]: [f64; 2], sweep: [[f64; 2]; 2],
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

    /// The tiles in draw order.
    pub fn tiles(&self) -> &[Arc<TileData>] {
        &self.tiles
    }

    /// A scene holding saved tiles, in their saved order. Bounds are rebuilt the same way they
    /// were built when the strokes were committed, and `last_block` comes from the last tile so
    /// the next stroke lands where it would without a restart.
    pub fn from_tiles(tiles: impl IntoIterator<Item = (CanvasPos, Vec<TileStroke>)>, embeds: Vec<Embed>) -> Self {
        let mut scene = Self { embeds, ..Self::default() };
        for (origin, strokes) in tiles {
            let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
            for stroke in &strokes {
                scene.next_group = scene.next_group.max(stroke.group.wrapping_add(1));
                for axis in 0..2 {
                    bounds[axis] = bounds[axis].min(stroke.bounds[axis]);
                    bounds[axis + 2] = bounds[axis + 2].max(stroke.bounds[axis + 2]);
                }
            }
            let level = origin.level;
            let zoom_range = tile_zoom_range(level, &strokes);
            let block = std::array::from_fn(|axis| origin.cell[axis].clone() >> 8usize);
            scene.last_block = Some((level, block));
            scene.tiles.push(Arc::new(TileData { origin, strokes, bounds, zoom_range, revision: TileRevision::next() }));
        }
        scene
    }

    /// A copy with tiles of its own, built the way reopening the saved scene builds it.
    pub fn reloaded(&self) -> Self {
        Self::from_tiles(self.tiles.iter().map(|tile| {
            let strokes = tile.strokes.iter()
                .map(|s| TileStroke::new(s.style, s.group, s.points.clone(), s.offset, s.drawn_zoom))
                .collect();
            (tile.origin.clone(), strokes)
        }), self.embeds.clone())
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
        self.tiles.iter().filter(|t| !t.strokes.is_empty())
            .map(|t| &t.origin).chain(self.pinned().map(|(_, origin, _)| origin))
    }

    pub fn has_ink(&self) -> bool {
        self.content_origins().next().is_some()
    }

    pub fn element_zoom_bounds_log10(&self) -> Option<(f64, f64)> {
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

    pub fn has_overflow_beyond_rect(&self, width_px: f64, height_px: f64) -> bool {
        let origin_zero = CanvasPos::default();
        for tile in &self.tiles {
            if tile.strokes.is_empty() {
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

    pub fn has_ink_beyond_normal_zoom(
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
                || w.max(h) * scale * crate::coords::NORMAL_MAX_MAG < 4.0
            {
                return true;
            }
        }
        for tile in &self.tiles {
            if tile.strokes.is_empty() {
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

    pub fn nearest_ink_frame(&self, view_level: i64) -> Option<(CanvasPos, i64)> {
        let origin = self.content_origins().min_by_key(|o| o.level.abs_diff(view_level))?;
        Some((origin.clone(), origin.level))
    }

    pub fn content_bounds(&self, ref_origin: &CanvasPos, ref_level: i64, ref_zoom: f64) -> Option<[f64; 4]> {
        let mut out = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
        let mut found = false;
        for (_, [l, t, r, b]) in self.embed_bounds(ref_origin, ref_level, ref_zoom) {
            out = [out[0].min(l), out[1].min(t), out[2].max(r), out[3].max(b)];
            found = true;
        }
        for tile in &self.tiles {
            if tile.strokes.is_empty() {
                continue;
            }
            let Some((scale, delta)) = Self::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom) else {
                continue;
            };
            for stroke in &tile.strokes {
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

    pub fn fit_bounds(&self, camera: &Camera) -> Option<(CanvasPos, i64, [f64; 4])> {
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

    pub fn minimap_strokes(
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
            .map(|tile| tile.strokes.iter().filter(|s| !s.points.is_empty()).count())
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
            if tile.strokes.is_empty() {
                continue;
            }
            let Some((scale, delta)) = Self::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom) else {
                continue;
            };
            for stroke in &tile.strokes {
                if stroke.points.is_empty() {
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

    pub fn start_fresh_tile(&mut self) {
        self.last_block = None;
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
    fn bulk_append_tracks_bounds_and_zoom_without_rescanning_the_prefix() {
        let mut scene = Scene::default();
        let mut changes = Vec::new();
        for i in 0..STROKES_PER_TILE + 1 {
            let anchor = CanvasPos::default().shifted([(i % 100) as f64, 0.0]);
            let stroke = line(anchor.clone(), 20.0, 2.0);
            changes.push(scene.insert(&anchor, stroke.style, i as u32, 1.0 + i as f32, stroke.into_points()));
        }
        assert_eq!(scene.refreshed_strokes, changes.len());
        let metadata = |scene: &Scene| scene.tiles.iter().map(|t| (t.bounds, t.zoom_range)).collect::<Vec<_>>();
        let expected = metadata(&scene);
        assert_eq!(expected.len(), 2);
        scene.apply_all(&changes, false);
        assert!(scene.tiles.iter().all(|t| t.strokes.is_empty() && t.zoom_range.is_none()));
        scene.apply_all(&changes, true);
        assert_eq!(metadata(&scene), expected);
    }

    #[test]
    fn saved_tiles_rebuild_bounds_and_continue_in_the_same_block() {
        let ink = |x: f64, y: f64| line(CanvasPos::default().shifted([x, y]), 1.0, 2.0);
        let mut scene = Scene::default();
        for index in 0..513 {
            scene.add(ink(100.0 + index as f64 * 0.1, 300.0));
        }
        assert_eq!(scene.tiles().len(), 2);
        let mut resumed = scene.reloaded();
        assert_eq!(resumed.tiles().len(), scene.tiles().len());
        assert_eq!(resumed.last_block, scene.last_block);
        for (original, restored) in scene.tiles().iter().zip(resumed.tiles()) {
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
        assert_eq!(resumed.tiles().len(), scene.tiles().len());
        assert_eq!(&*resumed.tiles()[1].strokes.last().unwrap().points,
            &*scene.tiles()[1].strokes.last().unwrap().points);
        assert_eq!(resumed.tiles()[1].strokes.len(), scene.tiles()[1].strokes.len());
    }
}
