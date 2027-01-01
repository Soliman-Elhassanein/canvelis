use std::collections::{HashMap, HashSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use num_bigint::BigInt;
use crate::coords::{cell_scale, Camera, CanvasPos};
use crate::embed::{Embed, EmbedKind, EmbedPlace};
use crate::erase::{Eraser, FillRegion, Shields};
use crate::order::OrderKey;
use crate::stroke::{BrushKind, Point, Stroke, StrokeStyle};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct InkTime {
    pub key: u64,
    pub start: u64,
    pub end: u64,
}

impl InkTime {
    pub fn clip(time: &mut Option<Self>, key: u64, samples: u64) {
        if let Some(t) = time.as_mut().filter(|t| t.key == key) {
            t.start = t.start.min(samples);
            t.end = t.end.min(samples);
        }
    }
}

#[derive(Clone, Debug)]
pub struct TileStroke {
    pub sample_offsets: Option<Arc<[u32]>>,
    pub time: Option<InkTime>,
    pub style: StrokeStyle,
    pub group: u32,
    points: SharedPoints,
    pub offset: [f32; 2],
    pub drawn_zoom: f32,
    pub bounds: [f32; 4],
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AffineMap {
    pub linear: [f64; 4],
    pub translate: [f64; 2],
    pub width_scale: f64,
}

impl AffineMap {
    pub const fn identity() -> Self {
        Self { linear: [1.0, 0.0, 0.0, 1.0], translate: [0.0, 0.0], width_scale: 1.0 }
    }

    pub fn is_identity(&self) -> bool {
        self.linear == [1.0, 0.0, 0.0, 1.0] && self.translate == [0.0, 0.0] && self.width_scale == 1.0
    }

    pub fn apply(&self, p: &Point) -> Point {
        let [m00, m01, m10, m11] = self.linear;
        let px = f64::from(p.x);
        let py = f64::from(p.y);
        let mut x = m00 * px + m01 * py;
        let mut y = m10 * px + m11 * py;
        if self.translate[0] != 0.0 {
            x += self.translate[0];
        }
        if self.translate[1] != 0.0 {
            y += self.translate[1];
        }
        Point {
            x: x as f32,
            y: y as f32,
            width: (f64::from(p.width) * self.width_scale) as f32,
        }
    }

    pub fn compose(&self, prev: &Self) -> Self {
        let [a00, a01, a10, a11] = self.linear;
        let [b00, b01, b10, b11] = prev.linear;
        Self {
            linear: [
                a00 * b00 + a01 * b10,
                a00 * b01 + a01 * b11,
                a10 * b00 + a11 * b10,
                a10 * b01 + a11 * b11,
            ],
            translate: [
                a00 * prev.translate[0] + a01 * prev.translate[1] + self.translate[0],
                a10 * prev.translate[0] + a11 * prev.translate[1] + self.translate[1],
            ],
            width_scale: self.width_scale * prev.width_scale,
        }
    }

    pub fn conformal_det(&self) -> Option<f64> {
        let [m00, m01, m10, m11] = self.linear;
        let col0 = m00 * m00 + m10 * m10;
        let col1 = m01 * m01 + m11 * m11;
        let dot = m00 * m01 + m10 * m11;
        let det = m00 * m11 - m01 * m10;
        let scale_sq = col0.max(col1);
        if !scale_sq.is_finite() || scale_sq <= 0.0 || !det.is_finite() || det == 0.0 {
            return None;
        }
        let tol = 1e-6 * scale_sq;
        if (col0 - col1).abs() > tol || dot.abs() > tol {
            return None;
        }
        let expected_w = det.abs().sqrt();
        if (self.width_scale - expected_w).abs() > 1e-6 * expected_w.max(1.0) {
            return None;
        }
        Some(det)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum PointMap {
    Paste { scale: f64, base: [f64; 2], zoom: f32 },
    Affine(Box<AffineMap>),
}

impl PointMap {
    pub fn apply(&self, p: &Point) -> Point {
        match self {
            Self::Paste { scale, base, zoom } => {
                let screen = Point {
                    x: (f64::from(p.x) * *scale + base[0]) as f32,
                    y: (f64::from(p.y) * *scale + base[1]) as f32,
                    width: (f64::from(p.width) * *scale) as f32,
                };
                Point { x: screen.x / *zoom, y: screen.y / *zoom, width: screen.width / *zoom }
            }
            Self::Affine(map) => map.apply(p),
        }
    }

    pub fn to_affine(&self) -> AffineMap {
        match self {
            Self::Paste { scale, base, zoom } => {
                let inv_zoom = 1.0 / f64::from(*zoom);
                let s = *scale * inv_zoom;
                AffineMap {
                    linear: [s, 0.0, 0.0, s],
                    translate: [base[0] * inv_zoom, base[1] * inv_zoom],
                    width_scale: s.abs(),
                }
            }
            Self::Affine(map) => **map,
        }
    }
}

const MAX_MAPS: usize = 4;

#[derive(Clone, Debug)]
pub struct SharedPoints(Shared, u64);

static NEXT_POINTS: AtomicU64 = AtomicU64::new(1);

impl From<Shared> for SharedPoints {
    fn from(points: Shared) -> Self { Self(points, NEXT_POINTS.fetch_add(1, Ordering::Relaxed)) }
}

#[derive(Clone, Debug)]
enum Shared {
    Own(Arc<[Point]>),
    Mapped(Arc<MappedPoints>),
}

#[derive(Debug)]
struct MappedPoints {
    source: SharedPoints,
    map: PointMap,
    maps: usize,
    own: OnceLock<Arc<[Point]>>,
}

impl From<Arc<[Point]>> for SharedPoints {
    fn from(points: Arc<[Point]>) -> Self { Self::from(Shared::Own(points)) }
}

impl SharedPoints {
    pub fn mapped(&self, map: PointMap) -> Self {
        match map {
            PointMap::Affine(next) => {
                if next.is_identity() {
                    return self.clone();
                }
                if self.is_empty() {
                    return Self::from(Arc::<[Point]>::from([]));
                }
                if let Shared::Mapped(prev) = &self.0 {
                    if let PointMap::Affine(prev_aff) = &prev.map {
                        let combined = next.compose(prev_aff);
                        if combined.is_identity() {
                            return prev.source.clone();
                        }
                        return Self::from(Shared::Mapped(Arc::new(MappedPoints {
                            source: prev.source.clone(),
                            map: PointMap::Affine(Box::new(combined)),
                            maps: prev.maps,
                            own: OnceLock::new(),
                        })));
                    }
                }
                let source = if self.maps() >= MAX_MAPS { Self::from(self.points().clone()) } else { self.clone() };
                let maps = source.maps() + 1;
                Self::from(Shared::Mapped(Arc::new(MappedPoints {
                    source,
                    map: PointMap::Affine(next),
                    maps,
                    own: OnceLock::new(),
                })))
            }
            PointMap::Paste { .. } => {
                if self.is_empty() {
                    return Self::from(Arc::<[Point]>::from([]));
                }
                let source = if self.maps() >= MAX_MAPS { Self::from(self.points().clone()) } else { self.clone() };
                let maps = source.maps() + 1;
                Self::from(Shared::Mapped(Arc::new(MappedPoints { source, map, maps, own: OnceLock::new() })))
            }
        }
    }

    pub fn conformal_root(&self) -> Option<(&Arc<[Point]>, AffineMap)> {
        let mut combined = AffineMap::identity();
        let mut at = self;
        loop {
            match &at.0 {
                Shared::Own(points) => {
                    return combined.conformal_det().map(|_| (points, combined));
                }
                Shared::Mapped(mapped) => match mapped.own.get() {
                    Some(points) => {
                        return combined.conformal_det().map(|_| (points, combined));
                    }
                    None => {
                        combined = combined.compose(&mapped.map.to_affine());
                        at = &mapped.source;
                    }
                },
            }
        }
    }

    pub fn is_lazy_shared(&self) -> bool {
        matches!(&self.0, Shared::Mapped(mapped) if mapped.own.get().is_none())
    }

    pub fn has_shared_source(&self) -> bool {
        matches!(&self.0, Shared::Mapped(_))
    }

    fn maps(&self) -> usize {
        match &self.0 {
            Shared::Mapped(mapped) if mapped.own.get().is_none() => mapped.maps,
            _ => 0,
        }
    }

    fn unwound(&self) -> (&[Point], [Option<&PointMap>; MAX_MAPS]) {
        let mut maps = [None; MAX_MAPS];
        let mut at = self;
        loop {
            match &at.0 {
                Shared::Own(points) => return (points, maps),
                Shared::Mapped(mapped) => match mapped.own.get() {
                    Some(points) => return (points, maps),
                    None => {
                        maps.rotate_right(1);
                        maps[0] = Some(&mapped.map);
                        at = &mapped.source;
                    }
                },
            }
        }
    }

    pub fn len(&self) -> usize { self.unwound().0.len() }

    pub fn is_empty(&self) -> bool { self.len() == 0 }

    pub fn iter(&self) -> impl Iterator<Item = Point> + '_ {
        let (points, maps) = self.unwound();
        points.iter().map(move |p| maps.iter().flatten().fold(*p, |p, map| map.apply(&p)))
    }

    pub fn points(&self) -> &Arc<[Point]> {
        match &self.0 {
            Shared::Own(points) => points,
            Shared::Mapped(mapped) => mapped.own.get_or_init(|| self.iter().collect()),
        }
    }

    pub fn points_in<'a>(&'a self, scratch: &'a mut Vec<Point>) -> &'a [Point] {
        match &self.0 {
            Shared::Mapped(mapped) if mapped.own.get().is_none() => {
                scratch.clear();
                scratch.extend(self.iter());
                scratch
            }
            _ => self.points(),
        }
    }

    pub fn root(&self) -> &Arc<[Point]> {
        match &self.0 {
            Shared::Own(points) => points,
            Shared::Mapped(mapped) => mapped.source.root(),
        }
    }
}

impl TileStroke {
    pub fn with_sample_offsets(mut self, offsets: Option<Arc<[u32]>>) -> Self {
        self.sample_offsets = offsets.filter(|v| self.time.is_some() && v.len() == self.point_count());
        self
    }

    fn cut_timing(mut self, source: &Self, segment: usize, fraction: f64) -> Self {
        let (Some(time), Some(offsets)) = (&mut self.time, &source.sample_offsets) else { return self; };
        let first = segment + usize::from(fraction > 0.);
        let next = segment + 1 + usize::from(fraction == 1.);
        let start = offsets[first];
        time.start = time.start.saturating_add(u64::from(start)).min(time.end);
        let rest = offsets.iter().skip(next).take(self.point_count() - 1);
        let samples = std::iter::once(0).chain(rest.map(|&at| at.saturating_sub(start))).collect();
        self.with_sample_offsets(Some(samples))
    }

    pub fn timed(mut self, time: Option<InkTime>) -> Self {
        self.time = time;
        self
    }

    pub fn new(
        style: StrokeStyle,
        group: u32,
        points: Arc<[Point]>,
        offset: [f32; 2],
        drawn_zoom: f32,
    ) -> Self {
        let bounds = crate::shape::curve_bounds(&points, offset);
        Self { sample_offsets: None, time: None, style, group, points: points.into(), offset, drawn_zoom, bounds }
    }

    pub fn shared(
        style: StrokeStyle,
        group: u32,
        points: SharedPoints,
        offset: [f32; 2],
        drawn_zoom: f32,
        scratch: &mut Vec<Point>,
    ) -> Self {
        let bounds = crate::shape::curve_bounds(points.points_in(scratch), offset);
        Self { sample_offsets: None, time: None, style, group, points, offset, drawn_zoom, bounds }
    }

    pub fn points(&self) -> &Arc<[Point]> { self.points.points() }

    pub fn points_in<'a>(&'a self, scratch: &'a mut Vec<Point>) -> &'a [Point] { self.points.points_in(scratch) }

    pub fn iter_points(&self) -> impl Iterator<Item = Point> + '_ { self.points.iter() }

    pub fn point_count(&self) -> usize { self.points.len() }

    pub fn shared_points(&self) -> &SharedPoints { &self.points }

    pub fn restyled(&self, style: StrokeStyle) -> Self {
        Self { style, ..self.clone() }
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
    for p in stroke.iter_points() {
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

#[derive(Clone, Debug)]
pub enum Change {
    Splice {
        tile: usize,
        index: usize,
        removed: Vec<TileStroke>,
        inserted: Vec<TileStroke>,
    },
    ReorderTile {
        tile: usize,
        before: OrderKey,
        after: OrderKey,
    },
    MoveTile {
        tile: usize,
        origins: Box<(CanvasPos, CanvasPos)>,
    },
}

pub struct ScreenStroke {
    pub tile_index: (usize, usize),
    pub style: StrokeStyle,
    pub group: u32,
    pub points: Vec<Point>,
}

#[derive(Clone, Debug)]
pub struct ScreenInstance {
    pub sample_offsets: Option<Arc<[u32]>>,
    pub time: Option<InkTime>,
    pub tile_index: (usize, usize),
    pub style: StrokeStyle,
    pub group: u32,
    pub points: SharedPoints,
    pub scale: f64,
    pub base: [f64; 2],
}

impl ScreenInstance {
    pub fn screen_points(&self) -> Vec<Point> {
        let (scale, base) = (self.scale, self.base);
        self.points.iter().map(|p| Point {
            x: (f64::from(p.x) * scale + base[0]) as f32, y: (f64::from(p.y) * scale + base[1]) as f32,
            width: (f64::from(p.width) * scale) as f32,
        }).collect()
    }

    pub fn pasted_at(&self, zoom: f32) -> SharedPoints {
        self.points.mapped(PointMap::Paste { scale: self.scale, base: self.base, zoom })
    }
}

pub enum StrokeEdit {
    Keep,
    Delete,
    Replace(TileStroke),
}

impl Change {
    pub fn tile_index(&self) -> (usize, usize) {
        match *self {
            Self::Splice { tile, index, .. } => (tile, index),
            Self::MoveTile { tile, .. } | Self::ReorderTile { tile, .. } => (tile, 0),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum EraseMode { Part, Stroke }

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct TileRevision(u64);

static TILE_REVISIONS: AtomicU64 = AtomicU64::new(0);

impl TileRevision {
    fn next() -> Self {
        Self(TILE_REVISIONS.fetch_add(1, Ordering::Relaxed) + 1)
    }

    pub fn latest() -> Self {
        Self(TILE_REVISIONS.load(Ordering::Relaxed))
    }

    pub fn number(self) -> u64 {
        self.0
    }
}

#[derive(Clone, Debug)]
pub struct TileData {
    pub origin: CanvasPos,
    pub order: OrderKey,
    pub strokes: Vec<TileStroke>,
    pub non_empty_strokes: usize,
    pub bounds: [f32; 4],
    pub zoom_range: Option<(f64, f64)>,
    pub revision: TileRevision,
    pub geometry_revision: TileRevision,
    pub relocated: bool,
    pub clone_source: Option<(usize, TileRevision)>,
}

impl TileData {
    pub fn fingerprint(&self, strokes: usize) -> Option<u64> {
        let mut hash = DefaultHasher::new();
        (self.origin.level, &self.origin.cell, self.origin.offset.map(f32::to_bits), &self.order).hash(&mut hash);
        for TileStroke { style, group, points, offset, bounds, .. } in self.strokes.get(..strokes)? {
            (style.color, style.kind == BrushKind::Highlight, group).hash(&mut hash);
            style.fill_opacity.hash(&mut hash);
            style.dash.map(|dash| (dash.phase.to_bits(), dash.solid_from, dash.fitted)).hash(&mut hash);
            (points.1, points.len(), offset.map(f32::to_bits), bounds.map(f32::to_bits)).hash(&mut hash);
        }
        Some(hash.finish())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct MinimapStroke {
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    pub width_norm: f32,
    pub is_fill: bool,
    pub group: u32,
}

pub const MAX_MINIMAP_POINTS: usize = 4_096;
pub const MAX_MINIMAP_LEVEL_SPAN: i128 = 50;

#[derive(Clone, Default)]
pub struct Scene {
    pub embeds: Vec<Embed>,
    #[cfg(test)]
    refreshed_strokes: usize,
    tiles: Vec<Arc<TileData>>,
    drawing: Arc<[usize]>,
    last_block: Option<(i64, [BigInt; 2])>,
    placing: Option<(CanvasPos, usize, [f64; 2])>,
    next_group: u32,
}

struct FillCover {
    tile: usize,
    position: usize,
    index: usize,
    stroke: TileStroke,
    dashes: OnceLock<Vec<Eraser>>,
}

#[derive(Default)]
pub struct EraseLayers {
    covers: Option<Vec<FillCover>>,
    #[cfg(test)]
    projections: usize,
}

impl FillCover {
    fn coincides(&self, scene: &Scene, tile: &TileData, stroke: &TileStroke) -> bool {
        self.stroke.bounds == stroke.bounds && self.stroke.offset == stroke.offset
            && scene.tiles[self.tile].origin == tile.origin && self.stroke.point_count() == stroke.point_count()
            && self.stroke.iter_points().eq(stroke.iter_points())
    }

    fn covers_stroke(&self, scene: &Scene, tile: &TileData, stroke: &TileStroke) -> bool {
        (self.stroke.style.dash.is_none() || self.stroke.style.dash == stroke.style.dash)
            && self.coincides(scene, tile, stroke)
    }

    fn collect(scene: &Scene, camera: &Camera, merge_solids: bool) -> Vec<Self> {
        let mut covers: Vec<Self> = Vec::new();
        for (position, tile) in scene.drawing_ids().enumerate() {
            let data = &scene.tiles[tile];
            let scale = cell_scale(data.origin.level, camera.view_level, camera.zoom);
            for (index, stroke) in data.strokes.iter().enumerate() {
                if stroke.style.fill_opacity > 0 && large_enough(stroke.bounds, scale) {
                    let cover = Self { tile, position, index, stroke: stroke.clone(), dashes: OnceLock::new() };
                    if let Some(last) = covers.last_mut().filter(|last| {
                        stroke.style.fill_opacity == 100 && (merge_solids || stroke.style.dash.is_some())
                            && last.stroke.style.dash == stroke.style.dash
                            && last.coincides(scene, data, stroke)
                    }) {
                        *last = cover;
                    } else {
                        covers.push(cover);
                    }
                }
            }
        }
        covers
    }

    fn painted_segments(&self) -> &[Eraser] {
        self.dashes.get_or_init(|| {
            let mut segments = Vec::new();
            if let Some(dash) = self.stroke.style.dash {
                let xy = |p: Point| [f64::from(p.x), f64::from(p.y)];
                dash.runs(self.stroke.points(), |run| {
                    let width = run.len().clamp(1, 2);
                    for pair in run.windows(width) {
                        segments.push(Eraser {
                            a: xy(pair[0]), b: xy(pair[width - 1]), radius: f64::from(pair[0].width) * 0.5,
                        });
                    }
                });
            }
            segments
        })
    }

    fn project(&self, scene: &Scene, tile: &TileData, stroke: &TileStroke) -> Option<FillRegion> {
        let origin = &scene.tiles[self.tile].origin;
        let scale = cell_scale(origin.level, tile.origin.level, 1.);
        let shift = origin.relative_to(&tile.origin, tile.origin.level, 1.);
        let area = std::array::from_fn(|i| shift[i % 2] + f64::from(self.stroke.bounds[i]) * scale);
        if !overlaps(stroke.bounds, area) { return None; }
        let offset: [f64; 2] = std::array::from_fn(|i| shift[i] - f64::from(stroke.offset[i]) + scale * f64::from(self.stroke.offset[i]));
        let outline = if self.stroke.style.dash.is_none() {
            self.stroke.iter_points().next().map_or(0., |p| scale * f64::from(p.width) * 0.5)
        } else { 0. };
        let mut dashes = Vec::new();
        if self.stroke.style.dash.is_some() {
            let bounds = std::array::from_fn(|i| f64::from(stroke.bounds[i]) - f64::from(stroke.offset[i % 2]));
            let place = |p: [f64; 2]| std::array::from_fn(|i| offset[i] + scale * p[i]);
            for segment in self.painted_segments() {
                let dash = Eraser { a: place(segment.a), b: place(segment.b), radius: scale * segment.radius };
                if rects_overlap(bounds, dash.bounds()) { dashes.push(dash); }
            }
        }
        Some(FillRegion { outline, dashes, vertices: self.stroke.iter_points().map(|p| [
            offset[0] + scale * f64::from(p.x), offset[1] + scale * f64::from(p.y),
        ]).collect() })
    }
}

pub type InkRun = (OrderKey, Vec<(usize, usize)>);

const STROKES_PER_TILE: usize = 512;

pub fn large_enough(bounds: [f32; 4], scale: f64) -> bool {
    ((bounds[2] as f64 - bounds[0] as f64).max(bounds[3] as f64 - bounds[1] as f64)) * scale >= 1.0
}

fn overlaps(bounds: [f32; 4], area: [f64; 4]) -> bool {
    f64::from(bounds[0]) <= area[2] && f64::from(bounds[2]) >= area[0]
        && f64::from(bounds[1]) <= area[3] && f64::from(bounds[3]) >= area[1]
}

fn inside_rect(bounds: [f32; 4], rect: [f64; 4]) -> bool {
    f64::from(bounds[0]) >= rect[0] && f64::from(bounds[1]) >= rect[1]
        && f64::from(bounds[2]) <= rect[2] && f64::from(bounds[3]) <= rect[3]
}

type MapShields = HashMap<u32, Vec<[f64; 4]>>;

fn map_shields<'a>(cache: &'a mut MapShields, embed: &Embed, [w, h]: [f64; 2]) -> Option<&'a [[f64; 4]]> {
    let map = embed.content.mind_map()?;
    Some(cache.entry(embed.id).or_insert_with(|| {
        map.geometry().map(|g| g.projected([0., 0., w, h]).collect()).unwrap_or_default()
    }))
}

fn contains([x, y, w, h]: [f64; 4], [px, py]: [f64; 2]) -> bool {
    px >= x && px <= x + w && py >= y && py <= y + h
}

fn shift_shields(shields: &[[f64; 4]], bounds: [f32; 4], offset: [f32; 2], out: &mut Vec<[f64; 4]>) {
    out.clear();
    for &r in shields {
        if overlaps(bounds, r) {
            let (ox, oy) = (f64::from(offset[0]), f64::from(offset[1]));
            out.push([r[0] - ox, r[1] - oy, r[2] - ox, r[3] - oy]);
        }
    }
}

fn rects_overlap(a: [f64; 4], b: [f64; 4]) -> bool {
    if !a.iter().chain(&b).all(|v| v.is_finite()) {
        return true;
    }
    a[0] <= b[2] && a[2] >= b[0] && a[1] <= b[3] && a[3] >= b[1]
}

pub fn embeds_touch(a: &EmbedPlace, b: &EmbedPlace) -> bool {
    let (EmbedPlace::Pinned { origin: ao, size: a_size, .. }, EmbedPlace::Pinned { origin: bo, size: b_size, .. }) = (a, b) else {
        return false;
    };
    let ((co, cs), (fo, fs)) = if ao.level <= bo.level {
        ((ao, *a_size), (bo, *b_size))
    } else {
        ((bo, *b_size), (ao, *a_size))
    };
    let scale = cell_scale(fo.level, co.level, 1.0);
    let d = fo.relative_to(co, co.level, 1.0);
    let extent = fs.map(|side| side * scale);
    let rect = [d[0], d[1], d[0] + extent[0], d[1] + extent[1]];
    if !rect.iter().chain(&cs).all(|v| v.is_finite()) {
        return true;
    }
    (0..2).all(|axis| {
        if extent[axis] == 0.0 {
            rect[axis] >= 0.0 && rect[axis] < cs[axis]
        } else {
            rect[axis] < cs[axis] && rect[axis + 2] > 0.0
        }
    })
}

pub fn tile_touches_embed(tile: &TileData, place: &EmbedPlace) -> bool {
    if tile.non_empty_strokes == 0 {
        return false;
    }
    let EmbedPlace::Pinned { origin: eo, size, .. } = place else {
        return false;
    };
    if tile.origin.level <= eo.level {
        let scale = cell_scale(eo.level, tile.origin.level, 1.0);
        let d = eo.relative_to(&tile.origin, tile.origin.level, 1.0);
        let rect = [d[0], d[1], d[0] + size[0] * scale, d[1] + size[1] * scale];
        if !rect.iter().all(|v| v.is_finite()) {
            return true;
        }
        if !rects_overlap(tile.bounds.map(f64::from), rect) {
            return false;
        }
        tile.strokes.iter().any(|s| s.point_count() != 0 && rects_overlap(s.bounds.map(f64::from), rect))
    } else {
        let scale = cell_scale(tile.origin.level, eo.level, 1.0);
        let d = tile.origin.relative_to(eo, eo.level, 1.0);
        let rect = [0.0, 0.0, size[0], size[1]];
        let to_embed = |b: [f32; 4]| [
            d[0] + f64::from(b[0]) * scale,
            d[1] + f64::from(b[1]) * scale,
            d[0] + f64::from(b[2]) * scale,
            d[1] + f64::from(b[3]) * scale,
        ];
        if !rects_overlap(to_embed(tile.bounds), rect) {
            return false;
        }
        tile.strokes.iter().any(|s| s.point_count() != 0 && rects_overlap(to_embed(s.bounds), rect))
    }
}

fn collect_backward(
    changes: &mut Vec<Change>,
    tile: usize,
    strokes: &[TileStroke],
    edits: impl Iterator<Item = (usize, Option<TileStroke>)>,
) {
    let mut edits = edits.peekable();
    while let Some((end, next)) = edits.next() {
        let mut index = end;
        let mut inserted: Vec<_> = next.into_iter().collect();
        while let Some((previous, next)) = edits.next_if(|(i, _)| *i + 1 == index) {
            index = previous;
            if let Some(stroke) = next {
                let len = inserted.len();
                if len == inserted.capacity() && len >= 4 {
                    let remaining = edits.size_hint().1.unwrap_or(index).min(index) + 1;
                    if remaining <= 3 * len {
                        inserted.reserve_exact(remaining);
                    }
                }
                inserted.push(stroke);
            }
        }
        inserted.reverse();
        inserted.shrink_to_fit();
        let removed = strokes[index..=end].to_vec();
        changes.push(Change::Splice { tile, index, removed, inserted });
    }
}

fn should_compact_deletions(batch: &[Change], len: usize) -> bool {
    let mut remaining = len;
    let mut shifts = 0usize;
    let mut tail = 0;
    for change in batch {
        let Change::Splice { index, removed, inserted, .. } = change else { return false };
        if !inserted.is_empty() { return false; }
        remaining -= removed.len();
        tail = remaining - index;
        shifts = shifts.saturating_add(tail);
    }
    shifts > len + tail
}

impl Scene {
    pub fn clip_times(&mut self, key: u64, samples: u64) -> bool {
        let mut changed = false;
        for tile in &mut self.tiles {
            if tile.strokes.iter().any(|s| s.time.is_some_and(|t| t.key == key && t.end > samples)) {
                changed = true;
                for stroke in &mut Arc::make_mut(tile).strokes {
                    InkTime::clip(&mut stroke.time, key, samples);
                }
            }
        }
        changed
    }

    pub fn add(&mut self, stroke: Stroke) -> Option<Change> {
        self.add_timed(stroke, None, Vec::new())
    }

    pub fn add_timed(&mut self, stroke: Stroke, time: Option<InkTime>, offsets: Vec<u32>) -> Option<Change> {
        if stroke.points().is_empty() { return None; }
        let (anchor, style) = (stroke.anchor.clone(), stroke.style);
        let drawn_zoom = stroke.px_per_unit() as f32;
        let group = self.new_group();
        let samples = (!offsets.is_empty()).then(|| offsets.into());
        Some(self.insert_with(&anchor, |offset| {
            TileStroke::new(style, group, stroke.into_points(), offset, drawn_zoom).timed(time).with_sample_offsets(samples)
        }))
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
        self.insert_with(anchor, |offset| TileStroke::new(style, group, points, offset, drawn_zoom))
    }

    pub fn insert_shared(
        &mut self,
        anchor: &CanvasPos,
        style: StrokeStyle,
        group: u32,
        drawn_zoom: f32,
        points: SharedPoints,
        scratch: &mut Vec<Point>,
    ) -> Change {
        self.insert_with(anchor, |offset| TileStroke::shared(style, group, points, offset, drawn_zoom, scratch))
    }

    pub fn insert_with(&mut self, anchor: &CanvasPos, stroke: impl FnOnce([f32; 2]) -> TileStroke) -> Change {
        let last = self.tiles.len().wrapping_sub(1);
        let highest_is_last = self.tiles.last().is_some_and(|tile| Some(&tile.order) == self.highest_key_ref());
        let same = self.last_block.is_some()
            && highest_is_last
            && self.tiles.last().is_some_and(|tile| tile.strokes.len() < STROKES_PER_TILE)
            && self.placing.as_ref().is_some_and(|(at, tile, _)| *tile == last && at == anchor);
        if !same {
            let key = (anchor.level, std::array::from_fn(|axis| &anchor.cell[axis] >> 8usize));
            if self.last_block.as_ref() != Some(&key)
                || !highest_is_last
                || self.tiles.last().is_none_or(|tile| tile.strokes.len() >= STROKES_PER_TILE) {
                let order = self.highest_key();
                self.last_block = Some(key);
                let mut origin = anchor.clone();
                origin.offset = [0.0; 2];
                let rev = TileRevision::next();
                self.tiles.push(Arc::new(TileData {
                    origin, order, strokes: Vec::new(), non_empty_strokes: 0,
                    bounds: [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY],
                    zoom_range: None,
                    revision: rev,
                    geometry_revision: rev,
                    relocated: false, clone_source: None,
                }));
            }
            let id = self.tiles.len() - 1;
            let relative = anchor.relative_to(&self.tiles[id].origin, self.tiles[id].origin.level, 1.0);
            self.placing = Some((anchor.clone(), id, relative));
        }
        let (_, id, relative) = *self.placing.as_ref().expect("placed above");
        let index = self.tiles[id].strokes.len();
        let change = Change::Splice {
            tile: id, index, removed: Vec::new(),
            inserted: vec![stroke(relative.map(|value| value as f32))],
        };
        self.splice(&change, true);
        self.refresh_from(id, index);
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
        for run in order.chunk_by(|a, b| a.0 == b.0 && a.1 > b.1) {
            let tile = run[0].0;
            if cached.is_none_or(|(id, ..)| id != tile) {
                let (scale, pu) = self.local(camera, viewport, tile, pivot);
                cached = Some((tile, scale, pu));
            }
            let (_, scale, pu) = cached.unwrap();
            let first = changes.len();
            let strokes = &self.tiles[tile].strokes;
            let edits = run.iter().filter_map(|&(_, index)| {
                let stroke = &strokes[index];
                let next = match f(stroke, scale, pu) {
                    StrokeEdit::Keep => return None,
                    StrokeEdit::Delete => None,
                    StrokeEdit::Replace(next) => Some(next.timed(stroke.time).with_sample_offsets(stroke.sample_offsets.clone())),
                };
                Some((index, next))
            });
            collect_backward(&mut changes, tile, strokes, edits);
            let batch = &changes[first..];
            if should_compact_deletions(batch, strokes.len()) {
                let mut deleted = batch.iter().rev().flat_map(|change| {
                    let Change::Splice { index, removed, .. } = change else { unreachable!() };
                    *index..*index + removed.len()
                }).peekable();
                let mut position = 0;
                Arc::make_mut(&mut self.tiles[tile]).strokes.retain(|_| {
                    let keep = deleted.next_if_eq(&position).is_none();
                    position += 1;
                    keep
                });
            } else {
                self.splice_collected(batch);
            }
        }
        for batch in changes.chunk_by(|a, b| a.tile_index().0 == b.tile_index().0) {
            let tile = batch[0].tile_index().0;
            let refresh = batch.iter().any(|change| {
                let Change::Splice { removed, inserted, .. } = change else { unreachable!() };
                removed.len() != inserted.len() || removed.iter().zip(inserted).any(|(stroke, next)| {
                    stroke.style.kind != next.style.kind
                        || stroke.style.fill_opacity != next.style.fill_opacity
                        || stroke.points.1 != next.points.1
                        || stroke.bounds.map(f32::to_bits) != next.bounds.map(f32::to_bits)
                        || stroke.drawn_zoom.to_bits() != next.drawn_zoom.to_bits()
                })
            });
            if refresh {
                self.refresh(tile);
            } else {
                Self::invalidate_content(Arc::make_mut(&mut self.tiles[tile]));
            }
        }
        changes
    }

    pub fn transform_affine(
        &mut self,
        camera: &Camera,
        viewport: [f64; 2],
        selection: &[(usize, usize)],
        pivot: [f64; 2],
        AffineMap { linear, translate: translate_px, width_scale }: AffineMap,
    ) -> Vec<Change> {
        let [m00, m01, m10, m11] = linear;
        let det = m00 * m11 - m01 * m10;
        if !linear.iter().all(|v| v.is_finite())
            || !translate_px.iter().all(|v| v.is_finite())
            || !width_scale.is_finite()
            || !det.is_finite()
            || det == 0.0
        {
            return Vec::new();
        }
        let pure_translate = linear == [1.0, 0.0, 0.0, 1.0];
        let width_scale = if (width_scale - 1.0).abs() <= 1e-12 { 1.0 } else { width_scale };
        let mut by_tile = std::collections::BTreeMap::<usize, (Vec<usize>, bool)>::new();
        for &(tile, index) in selection {
            by_tile.entry(tile).or_default().0.push(index);
        }
        let mut distinct_count = 0usize;
        for (&tile, (indices, adjacent)) in &mut by_tile {
            indices.sort_unstable();
            if tile < self.tiles.len() {
                let len = self.tiles[tile].strokes.len();
                if indices.last().is_some_and(|&i| i >= len) {
                    indices.truncate(indices.partition_point(|&i| i < len));
                }
            }
            indices.dedup_by(|current, previous| {
                *adjacent |= *current - *previous == 1;
                current == previous
            });
            distinct_count += indices.len();
        }
        let mut changes = Vec::new();
        let mut touched_geometry = Vec::new();
        let mut scratch = Vec::new();
        for (tile, (indices, adjacent)) in by_tile {
            let (scale, pu) = self.local(camera, viewport, tile, pivot);
            let d = [translate_px[0] / scale, translate_px[1] / scale];
            if !d.iter().all(|v| v.is_finite()) {
                continue;
            }
            if pure_translate
                && !indices.is_empty()
                && indices.len() == self.tiles[tile].strokes.len()
                && distinct_count >= 64
            {
                let before = self.tiles[tile].origin.clone();
                let after = before.shifted(d);
                let change = Change::MoveTile { tile, origins: Box::new((before, after)) };
                self.splice(&change, true);
                changes.push(change);
                continue;
            }
            let tile_first = changes.len();
            let mut transform = |s: &TileStroke| {
                let ox = f64::from(s.offset[0]) - pu[0];
                let oy = f64::from(s.offset[1]) - pu[1];
                let o = [m00 * ox + m01 * oy, m10 * ox + m11 * oy];
                let new_offset = [
                    (pu[0] + o[0] + d[0]) as f32,
                    (pu[1] + o[1] + d[1]) as f32,
                ];
                if !new_offset.iter().all(|v| v.is_finite()) {
                    return None;
                }
                let next = if pure_translate {
                    let dx = new_offset[0] - s.offset[0];
                    let dy = new_offset[1] - s.offset[1];
                    let bounds = [
                        s.bounds[0] + dx,
                        s.bounds[1] + dy,
                        s.bounds[2] + dx,
                        s.bounds[3] + dy,
                    ];
                    TileStroke {
                        sample_offsets: s.sample_offsets.clone(),
                        time: s.time,
                        style: s.style,
                        group: s.group,
                        points: s.shared_points().clone(),
                        offset: new_offset,
                        drawn_zoom: s.drawn_zoom,
                        bounds,
                    }
                } else {
                    let aff = AffineMap {
                        linear,
                        translate: [0.0, 0.0],
                        width_scale,
                    };
                    let drawn_zoom = if s.drawn_zoom > 0.0 && width_scale.is_finite() && width_scale > 0.0 {
                        let scaled = (f64::from(s.drawn_zoom) / width_scale) as f32;
                        if scaled.is_finite() && scaled > 0.0 { scaled } else { s.drawn_zoom }
                    } else {
                        s.drawn_zoom
                    };
                    let shared = s.shared_points().has_shared_source();
                    let candidate = if shared {
                        let mapped = s.shared_points().mapped(PointMap::Affine(Box::new(aff)));
                        TileStroke::shared(
                            s.style,
                            s.group,
                            mapped,
                            new_offset,
                            drawn_zoom,
                            &mut scratch,
                        )
                    } else {
                        let pts: Arc<[Point]> = s.iter_points().map(|p| aff.apply(&p)).collect();
                        if pts.iter().any(|p| !p.x.is_finite() || !p.y.is_finite() || !p.width.is_finite()) {
                            return None;
                        }
                        TileStroke::new(s.style, s.group, pts, new_offset, drawn_zoom)
                    };
                    if !candidate.bounds.iter().all(|v| v.is_finite()) && s.point_count() > 0 {
                        return None;
                    }
                    candidate.timed(s.time).with_sample_offsets(s.sample_offsets.clone())
                };
                Some(next)
            };
            if adjacent {
                let strokes = &self.tiles[tile].strokes;
                let edits = indices.iter().rev().filter_map(|&index| {
                    transform(&strokes[index]).map(|next| (index, Some(next)))
                });
                collect_backward(&mut changes, tile, strokes, edits);
                self.splice_collected(&changes[tile_first..]);
            } else {
                let mut indices = indices.into_iter().rev();
                let first = indices.find_map(|index| transform(&self.tiles[tile].strokes[index]).map(|next| (index, next)));
                let Some((index, next)) = first else { continue };
                let strokes = &mut Arc::make_mut(&mut self.tiles[tile]).strokes;
                let mut replace = |index, slot: &mut TileStroke, next: TileStroke| {
                    let old = std::mem::replace(slot, next.clone());
                    changes.push(Change::Splice { tile, index, removed: vec![old], inserted: vec![next] });
                };
                replace(index, &mut strokes[index], next);
                for index in indices {
                    if let Some(next) = transform(&strokes[index]) {
                        replace(index, &mut strokes[index], next);
                    }
                }
            }
            if changes.len() > tile_first {
                touched_geometry.push(tile);
            }
        }
        for tile in touched_geometry {
            self.refresh(tile);
        }
        changes
    }

    fn tile_shields(&self, maps: &mut MapShields, tile: &TileData, camera: Option<&Camera>, visible: &impl Fn(u32) -> bool, out: &mut Vec<[f64; 4]>) {
        out.clear();
        if self.embeds.last().is_none_or(|e| e.order <= tile.order) { return; }
        let start = self.embeds.partition_point(|e| e.order <= tile.order);
        for embed in &self.embeds[start..] {
            if embed.content.kind() == EmbedKind::Text || !visible(embed.id) { continue; }
            let EmbedPlace::Pinned { origin, size, .. } = &embed.place else { continue; };
            if let Some(camera) = camera {
                if size[0].max(size[1]) * cell_scale(origin.level, camera.view_level, camera.zoom) < 1.0 { continue; }
            }
            let tl = origin.relative_to(&tile.origin, tile.origin.level, 1.0);
            let br = origin.shifted_from_level(*size, origin.level).relative_to(&tile.origin, tile.origin.level, 1.0);
            let rect = [tl[0], tl[1], br[0], br[1]];
            if rect.iter().any(|v| v.is_nan()) || !(rect[0] < rect[2] && rect[1] < rect[3]) || !overlaps(tile.bounds, rect) {
                continue;
            }
            if let Some(topics) = map_shields(maps, embed, *size) {
                for &[x, y, w, h] in topics {
                    let corner = |at| origin.shifted_from_level(at, origin.level).relative_to(&tile.origin, tile.origin.level, 1.0);
                    let [l, t] = corner([x, y]);
                    let [r, b] = corner([x + w, y + h]);
                    if l < r && t < b && overlaps(tile.bounds, [l, t, r, b]) { out.push([l, t, r, b]); }
                }
            } else {
                out.push(rect);
            }
        }
    }

    fn shield_at(&self, maps: &mut MapShields, camera: &Camera, viewport: [f64; 2], at: [f64; 2], tile_order: &OrderKey, visible: &impl Fn(u32) -> bool) -> bool {
        if self.embeds.last().is_none_or(|e| &e.order <= tile_order) { return false; }
        let start = self.embeds.partition_point(|e| &e.order <= tile_order);
        let at_pos = camera.screen_to_canvas(at[0], at[1], viewport[0], viewport[1]);
        for embed in &self.embeds[start..] {
            if embed.content.kind() == EmbedKind::Text || !visible(embed.id) { continue; }
            let EmbedPlace::Pinned { origin, size, .. } = &embed.place else { continue; };
            if size[0].max(size[1]) * cell_scale(origin.level, camera.view_level, camera.zoom) < 1.0 { continue; }
            let tl = at_pos.relative_to(origin, camera.view_level, camera.zoom);
            let br = at_pos.relative_to(&origin.shifted_from_level(*size, origin.level), camera.view_level, camera.zoom);
            if tl[0] >= 0.0 && br[0] <= 0.0 && tl[1] >= 0.0 && br[1] <= 0.0 {
                if let Some(topics) = map_shields(maps, embed, *size) {
                    let point = at_pos.relative_to(origin, origin.level, 1.0);
                    if !topics.iter().any(|&topic| contains(topic, point)) { continue; }
                }
                return true;
            }
        }
        false
    }

    pub fn select(&self, camera: &Camera, viewport: [f64; 2], polygon: &[[f64; 2]]) -> Vec<(usize, usize)> {
        self.select_with_visibility(camera, viewport, polygon, |_| true)
    }

    pub fn select_with_visibility(&self, camera: &Camera, viewport: [f64; 2], polygon: &[[f64; 2]],
        visible: impl Fn(u32) -> bool) -> Vec<(usize, usize)> {
        let mut picked = Vec::new();
        if polygon.len() < 3 { return picked; }
        let mut scratch = Vec::new();
        let mut maps = MapShields::new();
        let mut shields = Vec::new();
        let covers = FillCover::collect(self, camera, true);
        for (position, id) in self.drawing_ids().enumerate() {
            let tile = &self.tiles[id];
            let local: Vec<[f64; 2]> = polygon.iter().map(|&p| self.local(camera, viewport, id, p).1).collect();
            if !local.iter().flatten().all(|v| v.is_finite()) { continue; }
            let area = local.iter().fold([f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY],
                |b, p| [b[0].min(p[0]), b[1].min(p[1]), b[2].max(p[0]), b[3].max(p[1])]);
            if !overlaps(tile.bounds, area) { continue; }
            self.tile_shields(&mut maps, tile, None, &visible, &mut shields);
            if shields.iter().any(|&r| inside_rect(tile.bounds, r)) { continue; }
            for (index, stroke) in tile.strokes.iter().enumerate() {
                if !overlaps(stroke.bounds, area) || shields.iter().any(|&r| inside_rect(stroke.bounds, r)) { continue; }
                let shifted: Vec<[f64; 2]> = local.iter()
                    .map(|p| [p[0] - f64::from(stroke.offset[0]), p[1] - f64::from(stroke.offset[1])]).collect();
                let points = stroke.points_in(&mut scratch);
                if !crate::select::picked(&shifted, points) { continue; }
                let mut regions = Vec::new();
                let covered = covers.iter().rev().take_while(|c| (c.position, c.index) > (position, index))
                    .filter(|c| c.stroke.style.fill_opacity == 100)
                    .any(|cover| {
                        if cover.covers_stroke(self, tile, stroke) { return true; }
                        let Some(region) = cover.project(self, tile, stroke) else { return false; };
                        let corner = |i: usize| f64::from(stroke.bounds[i]) - f64::from(stroke.offset[i % 2]);
                        let inside = [[0, 1], [0, 3], [2, 1], [2, 3]].into_iter().all(|[x, y]| {
                            crate::select::inside(&region.vertices, [corner(x), corner(y)])
                        });
                        if !inside { regions.push(region); }
                        inside
                    });
                let hidden = covered || (FillRegion::hide_line(points, &regions)
                    && (stroke.style.fill_opacity == 0 || FillRegion::hide_area(points, &regions)));
                if !hidden { picked.push((id, index)); }
            }
        }
        picked
    }

    pub fn pick_at(&self, camera: &Camera, viewport: [f64; 2], at: [f64; 2], radius_px: f64) -> Option<(usize, usize)> {
        self.pick_at_with_visibility(camera, viewport, at, radius_px, |_| true)
    }

    pub fn pick_at_with_visibility(&self, camera: &Camera, viewport: [f64; 2], at: [f64; 2], radius_px: f64,
        visible: impl Fn(u32) -> bool) -> Option<(usize, usize)> {
        let mut scratch = Vec::new();
        let mut maps = MapShields::new();
        let mut shields = Vec::new();
        let mut local_shields = Vec::new();
        for id in self.drawing_ids().rev() {
            let (scale, p) = self.local(camera, viewport, id, at);
            let eraser = Eraser { a: p, b: p, radius: radius_px / scale };
            if !(p.iter().all(|v| v.is_finite()) && eraser.radius.is_finite()) { continue; }
            if !overlaps(self.tiles[id].bounds, eraser.bounds()) { continue; }
            if self.shield_at(&mut maps, camera, viewport, at, &self.tiles[id].order, &visible) { continue; }
            self.tile_shields(&mut maps, &self.tiles[id], Some(camera), &visible, &mut shields);
            for (index, stroke) in self.tiles[id].strokes.iter().enumerate().rev() {
                if !large_enough(stroke.bounds, scale) || !overlaps(stroke.bounds, eraser.bounds()) { continue; }
                if !shields.is_empty() {
                    shift_shields(&shields, stroke.bounds, stroke.offset, &mut local_shields);
                } else {
                    local_shields.clear();
                }
                let local = [p[0] - f64::from(stroke.offset[0]), p[1] - f64::from(stroke.offset[1])];
                let points = stroke.points_in(&mut scratch);
                let interior = stroke.style.fill_opacity > 0 && crate::select::inside(
                    &points.iter().map(|p| [f64::from(p.x), f64::from(p.y)]).collect::<Vec<_>>(), local,
                );
                if interior { return Some((id, index)); }
                let probe = Eraser { a: local, b: local, radius: eraser.radius };
                let hit = if let Some(dash) = stroke.style.dash {
                    let mut hit = false;
                    dash.runs(points, |run| hit = hit || probe.hits(run, &local_shields));
                    hit
                } else {
                    probe.hits(points, &local_shields)
                };
                if hit { return Some((id, index)); }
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

    pub fn screen_lines(&self, camera: &Camera, [width, height]: [f64; 2], selection: &[(usize, usize)],
        origin: [f64; 2]) -> Vec<Vec<Point>> {
        let mut scratch = Vec::new();
        selection.iter().map(|&(tile, index)| {
            let tile = &self.tiles[tile];
            let stroke = &tile.strokes[index];
            let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            let o = camera.canvas_to_screen(&tile.origin, width, height);
            let [x, y] = stroke.offset;
            let place = |p: Point| Point {
                x: (f64::from(p.x) * scale + o[0] - origin[0]) as f32,
                y: (f64::from(p.y) * scale + o[1] - origin[1]) as f32,
                width: (f64::from(p.width) * scale) as f32,
            };
            if large_enough(stroke.bounds, scale) {
                stroke.points_in(&mut scratch).iter().map(|p| place(Point { x: p.x + x, y: p.y + y, ..*p })).collect()
            } else {
                vec![place(Point { x: stroke.bounds[0], y: stroke.bounds[1], width: 0.0 })]
            }
        }).filter(|line: &Vec<Point>| line.iter().all(|p| p.x.is_finite() && p.y.is_finite() && p.width.is_finite())).collect()
    }

    pub fn screen_strokes(&self, camera: &Camera, viewport: [f64; 2], selection: &[(usize, usize)],
        origin: [f64; 2]) -> Vec<ScreenStroke> {
        self.screen_instances(camera, viewport, selection, origin).into_iter().map(|stroke| ScreenStroke {
            points: stroke.screen_points(), tile_index: stroke.tile_index, style: stroke.style, group: stroke.group,
        }).collect()
    }

    pub fn screen_instances(&self, camera: &Camera, [width, height]: [f64; 2], selection: &[(usize, usize)],
        origin: [f64; 2]) -> Vec<ScreenInstance> {
        let mut order = selection.to_vec();
        if self.drawing.is_empty() {
            order.sort_unstable();
        } else {
            order.sort_unstable_by_key(|&(id, i)| (&self.tiles[id].order, id, i));
        }
        let mut placed: Option<(usize, f64, [f64; 2])> = None;
        order.into_iter().filter_map(|(id, index)| {
            let tile = &self.tiles[id];
            if placed.is_none_or(|(at, ..)| at != id) {
                placed = Some((id, cell_scale(tile.origin.level, camera.view_level, camera.zoom),
                    camera.canvas_to_screen(&tile.origin, width, height)));
            }
            let (_, scale, o) = placed.unwrap();
            let stroke = &tile.strokes[index];
            let base = [o[0] - origin[0] + f64::from(stroke.offset[0]) * scale, o[1] - origin[1] + f64::from(stroke.offset[1]) * scale];
            if !large_enough(stroke.bounds, scale) || !base.iter().all(|v| v.is_finite() && v.abs() < 1e7) { return None; }
            Some(ScreenInstance {
                sample_offsets: stroke.sample_offsets.clone(),
                time: stroke.time,
                tile_index: (id, index),
                style: stroke.style,
                group: stroke.group,
                points: stroke.shared_points().clone(),
                scale,
                base,
            })
        }).collect()
    }

    pub fn apply(&mut self, change: &Change, forward: bool) {
        self.splice(change, forward);
        match *change {
            Change::Splice { tile, .. } => self.refresh(tile),
            Change::ReorderTile { .. } => self.index_order(),
            Change::MoveTile { .. } => {}
        }
    }

    pub fn apply_all(&mut self, changes: &[Change], forward: bool) {
        self.apply_all_refs(changes, forward);
    }

    pub fn apply_all_refs<'a, I>(&mut self, changes: I, forward: bool)
    where
        I: IntoIterator<Item = &'a Change>,
        I::IntoIter: DoubleEndedIterator,
    {
        let mut tiles = HashSet::new();
        let mut reordered = false;
        let mut apply = |change: &Change| {
            self.splice(change, forward);
            match *change {
                Change::Splice { tile, .. } => { tiles.insert(tile); }
                Change::ReorderTile { .. } => reordered = true,
                Change::MoveTile { .. } => {}
            }
        };
        let iter = changes.into_iter();
        if forward {
            iter.for_each(&mut apply);
        } else {
            iter.rev().for_each(apply);
        }
        if reordered { self.index_order(); }
        for tile in tiles { self.refresh(tile); }
    }

    fn splice_collected(&mut self, changes: &[Change]) {
        for change in changes {
            self.splice(change, true);
        }
    }

    fn splice(&mut self, change: &Change, forward: bool) {
        match change {
            Change::Splice { tile, index, removed, inserted } => {
                let (from, to) = if forward { (removed, inserted) } else { (inserted, removed) };
                let strokes = &mut Arc::make_mut(&mut self.tiles[*tile]).strokes;
                let range = *index..*index + from.len();
                if from.len() == to.len() {
                    strokes[range].clone_from_slice(to);
                } else {
                    strokes.splice(range, to.iter().cloned());
                }
            }
            Change::ReorderTile { tile, before, after } => {
                let target = Arc::make_mut(&mut self.tiles[*tile]);
                target.order = if forward { after } else { before }.clone();
                target.revision = TileRevision::next();
            }
            Change::MoveTile { tile, origins } => {
                let (before, after) = origins.as_ref();
                let target = Arc::make_mut(&mut self.tiles[*tile]);
                target.origin = if forward { after.clone() } else { before.clone() };
                target.revision = TileRevision::next();
                self.placing = None;
            }
        }
    }

    fn refresh(&mut self, id: usize) {
        let tile = Arc::make_mut(&mut self.tiles[id]);
        tile.bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        tile.non_empty_strokes = 0;
        tile.zoom_range = None;
        self.refresh_from(id, 0);
    }

    fn refresh_from(&mut self, id: usize, start: usize) {
        #[cfg(test)]
        { self.refreshed_strokes += self.tiles[id].strokes.len() - start; }
        let tile = Arc::make_mut(&mut self.tiles[id]);
        let strokes = &tile.strokes[start..];
        for stroke in strokes {
            if stroke.point_count() != 0 {
                tile.non_empty_strokes += 1;
            }
            for axis in 0..2 {
                tile.bounds[axis] = tile.bounds[axis].min(stroke.bounds[axis]);
                tile.bounds[axis + 2] = tile.bounds[axis + 2].max(stroke.bounds[axis + 2]);
            }
        }
        tile.zoom_range = extend_zoom_range(tile.zoom_range, tile.origin.level, strokes);
        Self::invalidate_content(tile);
    }

    fn invalidate_content(tile: &mut TileData) {
        let rev = TileRevision::next();
        tile.revision = rev;
        tile.geometry_revision = rev;
        tile.clone_source = None;
    }

    pub fn selection_has_hidden(
        &self,
        camera: &Camera,
        [width, height]: [f64; 2],
        selection: &[(usize, usize)],
        origin: [f64; 2],
    ) -> bool {
        let mut placed: Option<(usize, f64, [f64; 2])> = None;
        for &(id, index) in selection {
            let Some(tile) = self.tiles.get(id) else { continue; };
            let Some(stroke) = tile.strokes.get(index) else { continue; };
            if placed.is_none_or(|(at, ..)| at != id) {
                placed = Some((
                    id,
                    cell_scale(tile.origin.level, camera.view_level, camera.zoom),
                    camera.canvas_to_screen(&tile.origin, width, height),
                ));
            }
            let (_, scale, o) = placed.unwrap();
            let base = [
                o[0] - origin[0] + f64::from(stroke.offset[0]) * scale,
                o[1] - origin[1] + f64::from(stroke.offset[1]) * scale,
            ];
            if !large_enough(stroke.bounds, scale) || !base.iter().all(|v| v.is_finite() && v.abs() < 1e7) {
                return true;
            }
        }
        false
    }

    pub fn clone_selected_strokes(
        &mut self,
        selection: &[(usize, usize)],
        camera: &Camera,
        shift_px: [f64; 2],
    ) -> (Vec<Change>, Vec<(usize, usize)>) {
        let mut by_tile: std::collections::BTreeMap<usize, Vec<usize>> = std::collections::BTreeMap::new();
        for &(tile, index) in selection {
            by_tile.entry(tile).or_default().push(index);
        }
        let mut distinct_count = 0usize;
        for (&tile, indices) in &mut by_tile {
            indices.sort_unstable();
            indices.dedup();
            if tile < self.tiles.len() {
                let len = self.tiles[tile].strokes.len();
                indices.retain(|&i| i < len);
            } else {
                indices.clear();
            }
            distinct_count += indices.len();
        }
        if distinct_count == 0 {
            return (Vec::new(), Vec::new());
        }
        let order = self.highest_key();
        let mut groups = std::collections::HashMap::new();
        let mut changes = Vec::new();
        let mut new_sel = Vec::with_capacity(distinct_count);

        let mut open_block: Option<(i64, [BigInt; 2])> = None;
        let mut open_origin: Option<CanvasPos> = None;
        let mut open_strokes: Vec<TileStroke> = Vec::new();

        let flush_partial = |scene: &mut Scene,
                             open_block: &mut Option<(i64, [BigInt; 2])>,
                             open_origin: &mut Option<CanvasPos>,
                             open_strokes: &mut Vec<TileStroke>,
                             changes: &mut Vec<Change>,
                             new_sel: &mut Vec<(usize, usize)>| {
            let Some(origin) = open_origin.take() else {
                *open_block = None;
                return;
            };
            *open_block = None;
            if open_strokes.is_empty() {
                return;
            }
            let strokes = std::mem::take(open_strokes);
            let count = strokes.len();
            let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
            let mut non_empty = 0usize;
            for s in &strokes {
                if s.point_count() != 0 {
                    non_empty += 1;
                }
                for axis in 0..2 {
                    bounds[axis] = bounds[axis].min(s.bounds[axis]);
                    bounds[axis + 2] = bounds[axis + 2].max(s.bounds[axis + 2]);
                }
            }
            let zoom_range = tile_zoom_range(origin.level, &strokes);
            let new_idx = scene.tiles.len();
            let rev = TileRevision::next();
            scene.tiles.push(Arc::new(TileData {
                origin,
                order: order.clone(),
                strokes: strokes.clone(),
                non_empty_strokes: non_empty,
                bounds,
                zoom_range,
                revision: rev,
                geometry_revision: rev,
                relocated: false, clone_source: None,
            }));
            changes.push(Change::Splice { tile: new_idx, index: 0, removed: Vec::new(), inserted: strokes });
            new_sel.extend((0..count).map(|i| (new_idx, i)));
        };

        let mut sources: Vec<_> = by_tile.into_iter().filter(|(_, indices)| !indices.is_empty()).collect();
        sources.sort_unstable_by_key(|(id, _)| (&self.tiles[*id].order, *id));
        for (src_idx, indices) in sources {
            let src_level = self.tiles[src_idx].origin.level;
            let scale = cell_scale(src_level, camera.view_level, camera.zoom);
            let d = [shift_px[0] / scale, shift_px[1] / scale];
            if !d.iter().all(|v| v.is_finite()) {
                continue;
            }
            let src_len = self.tiles[src_idx].strokes.len();
            let shifted_origin = self.tiles[src_idx].origin.shifted(d);
            if indices.len() == src_len {
                flush_partial(self, &mut open_block, &mut open_origin, &mut open_strokes, &mut changes, &mut new_sel);
                let src_non_empty = self.tiles[src_idx].non_empty_strokes;
                let src_bounds = self.tiles[src_idx].bounds;
                let src_zoom_range = self.tiles[src_idx].zoom_range;
                let src_geom_rev = self.tiles[src_idx].geometry_revision;
                let src_strokes = self.tiles[src_idx].strokes.clone();
                let mut cloned = Vec::with_capacity(src_len);
                for mut stroke in src_strokes {
                    stroke.group = *groups.entry(stroke.group).or_insert_with(|| self.new_group());
                    cloned.push(stroke);
                }
                let new_idx = self.tiles.len();
                let rev = TileRevision::next();
                self.tiles.push(Arc::new(TileData {
                    origin: shifted_origin,
                    order: order.clone(),
                    strokes: cloned.clone(),
                    non_empty_strokes: src_non_empty,
                    bounds: src_bounds,
                    zoom_range: src_zoom_range,
                    revision: rev,
                    geometry_revision: rev,
                    relocated: false, clone_source: (distinct_count >= 64).then_some((src_idx, src_geom_rev)),
                }));
                changes.push(Change::Splice { tile: new_idx, index: 0, removed: Vec::new(), inserted: cloned });
                new_sel.extend((0..src_len).map(|i| (new_idx, i)));
                continue;
            }

            let block = (shifted_origin.level, std::array::from_fn(|axis| &shifted_origin.cell[axis] >> 8usize));
            for idx in indices {
                let need_new = open_block.as_ref() != Some(&block) || open_strokes.len() >= STROKES_PER_TILE;
                if need_new {
                    flush_partial(self, &mut open_block, &mut open_origin, &mut open_strokes, &mut changes, &mut new_sel);
                    open_block = Some(block.clone());
                    open_origin = Some(shifted_origin.clone());
                }
                let dest_origin = open_origin.as_ref().expect("set above");
                let rel = shifted_origin.relative_to(dest_origin, dest_origin.level, 1.0);
                let mut stroke = self.tiles[src_idx].strokes[idx].clone();
                stroke.group = *groups.entry(stroke.group).or_insert_with(|| self.new_group());
                if rel[0].is_finite() && rel[1].is_finite() && (rel[0] != 0.0 || rel[1] != 0.0) {
                    let rx = rel[0] as f32;
                    let ry = rel[1] as f32;
                    stroke.offset[0] += rx;
                    stroke.offset[1] += ry;
                    stroke.bounds = [
                        stroke.bounds[0] + rx,
                        stroke.bounds[1] + ry,
                        stroke.bounds[2] + rx,
                        stroke.bounds[3] + ry,
                    ];
                }
                open_strokes.push(stroke);
            }
        }
        flush_partial(self, &mut open_block, &mut open_origin, &mut open_strokes, &mut changes, &mut new_sel);
        self.last_block = None;
        self.placing = None;
        (changes, new_sel)
    }

    fn sweep_blockers(&self, camera: &Camera, ends: &[CanvasPos; 2], radius_px: f64,
        (position, index): (usize, usize)) -> Vec<(f64, f64)> {
        let mut cuts = Vec::new();
        let mut scratch = Vec::new();
        for pos in position..self.tiles.len() {
            let tile = &self.tiles[self.drawing_id(pos)];
            let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            let [a, b] = ends.each_ref().map(|end| end.relative_to(&tile.origin, tile.origin.level, 1.));
            let radius = radius_px / scale;
            let bounds = (Eraser { a, b, radius }).bounds();
            if !overlaps(tile.bounds, bounds) { continue; }
            let start = if pos == position { index + 1 } else { 0 };
            for stroke in &tile.strokes[start..] {
                if !overlaps(stroke.bounds, bounds) || !large_enough(stroke.bounds, scale) { continue; }
                let [a, b] = [a, b].map(|p| std::array::from_fn(|i| p[i] - f64::from(stroke.offset[i])));
                let sweep = Eraser { a, b, radius };
                let points = stroke.points_in(&mut scratch);
                if let Some(dash) = stroke.style.dash {
                    dash.runs(points, |run| sweep.blocked_spans(run, &mut cuts));
                } else {
                    sweep.blocked_spans(points, &mut cuts);
                }
            }
        }
        cuts
    }

    pub fn erase(&mut self, camera: &Camera, viewport: [f64; 2], sweep: [[f64; 2]; 2],
        radius_px: f64, mode: EraseMode, changes: &mut Vec<Change>) {
        self.erase_with_visibility(camera, viewport, sweep, (radius_px, mode, &mut EraseLayers::default()), |_| true, changes);
    }

    pub fn erase_with_visibility(&mut self, camera: &Camera, [width, height]: [f64; 2], sweep: [[f64; 2]; 2],
        (radius_px, mode, layers): (f64, EraseMode, &mut EraseLayers), visible: impl Fn(u32) -> bool, changes: &mut Vec<Change>) {
        let covers = layers.covers.get_or_insert_with(|| FillCover::collect(self, camera, false));
        let mut fills = Vec::new();
        let ends = sweep.map(|[x, y]| camera.screen_to_canvas(x, y, width, height));
        let barrier = covers.iter().rev().find_map(|cover| {
            let tile = &self.tiles[cover.tile];
            let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            let [a, b] = ends.each_ref().map(|end| end.relative_to(&tile.origin, tile.origin.level, 1.));
            let radius = radius_px / scale;
            if !overlaps(cover.stroke.bounds, (Eraser { a, b, radius }).bounds()) { return None; }
            let [a, b] = [a, b].map(|p| std::array::from_fn(|i| p[i] - f64::from(cover.stroke.offset[i])));
            let region = FillRegion {
                outline: 0.,
                dashes: Vec::new(),
                vertices: cover.stroke.iter_points().map(|p| [f64::from(p.x), f64::from(p.y)]).collect(),
            };
            #[cfg(test)]
            { layers.projections += 1; }
            (region.clip(a, b, [-radius; 2]) == Some((0., 1.))).then_some((cover.position, cover.index))
        });
        let mut scratch = Vec::new();
        let mut maps = MapShields::new();
        let mut shields = Vec::new();
        let mut local_shields = Vec::new();
        for pos in barrier.map_or(0, |(position, _)| position)..self.tiles.len() {
            let id = self.drawing_id(pos);
            let tile = &self.tiles[id];
            let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            let [a, b] = ends.each_ref().map(|end| end.relative_to(&tile.origin, tile.origin.level, 1.0));
            let eraser = Eraser { a, b, radius: radius_px / scale };
            if !(a.iter().chain(&b).all(|v| v.is_finite()) && eraser.radius.is_finite()) { continue; }
            if !overlaps(tile.bounds, eraser.bounds()) { continue; }
            self.tile_shields(&mut maps, tile, Some(camera), &visible, &mut shields);
            let before = changes.len();
            let mut index = barrier.filter(|&(position, _)| position == pos).map_or(0, |(_, index)| index);
            'strokes: while index < self.tiles[id].strokes.len() {
                let stroke = &self.tiles[id].strokes[index];
                let local = Eraser {
                    a: [a[0] - f64::from(stroke.offset[0]), a[1] - f64::from(stroke.offset[1])],
                    b: [b[0] - f64::from(stroke.offset[0]), b[1] - f64::from(stroke.offset[1])],
                    radius: eraser.radius,
                };
                let pieces = if !large_enough(stroke.bounds, scale) || !overlaps(stroke.bounds, eraser.bounds()) {
                    None
                } else {
                    if !shields.is_empty() {
                        shift_shields(&shields, stroke.bounds, stroke.offset, &mut local_shields);
                    } else {
                        local_shields.clear();
                    }
                    let points = stroke.points_in(&mut scratch);
                    let interior = if mode == EraseMode::Stroke && stroke.style.fill_opacity > 0 {
                        let region = FillRegion {
                            outline: 0.,
                            dashes: Vec::new(),
                            vertices: points.iter().map(|p| [f64::from(p.x), f64::from(p.y)]).collect(),
                        };
                        region.clip(local.a, local.b, [0.; 2])
                    } else { None };
                    fills.clear();
                    for cover in covers.iter().rev().take_while(|c| (c.position, c.index) > (pos, index)) {
                        if cover.covers_stroke(self, &self.tiles[id], stroke) {
                            index += 1;
                            continue 'strokes;
                        }
                        if let Some(region) = cover.project(self, &self.tiles[id], stroke) {
                            #[cfg(test)]
                            { layers.projections += 1; }
                            let hidden = interior.is_some_and(|(start, end)| {
                                region.spans(local.a, local.b, [0.; 2])
                                    .any(|(lo, hi)| lo <= start && hi >= end)
                            });
                            fills.push(region);
                            if hidden { break; }
                            if fills.len() == 1 && interior.is_none() && stroke.style.dash.is_none()
                                && !local.hits_visible(points, Shields { rects: &local_shields, fills: &fills }) {
                                index += 1;
                                continue 'strokes;
                            }
                        }
                    }
                    let shields = Shields { rects: &local_shields, fills: &fills };
                    let keep = |dash, piece: Vec<Point>| TileStroke::new(
                        StrokeStyle { dash, fill_opacity: 0, ..stroke.style }, stroke.group, piece.into(), stroke.offset, stroke.drawn_zoom,
                    ).timed(stroke.time);
                    if let Some(span) = interior {
                        local.exposed_fill(span, shields, |t| {
                            let at = std::array::from_fn(|i| sweep[0][i] + t * (sweep[1][i] - sweep[0][i]));
                            self.pick_at_with_visibility(camera, [width, height], at, radius_px, &visible) == Some((id, index))
                        }, || self.sweep_blockers(camera, &ends, radius_px, (pos, index))).then(Vec::new)
                    } else if let Some(dash) = stroke.style.dash {
                        dash.erase(points, local, shields, mode == EraseMode::Stroke, keep)
                    } else if mode == EraseMode::Stroke {
                        local.hits_visible(points, shields).then(Vec::new)
                    } else {
                        local.cut_visible(points, shields, |piece, segment, fraction| {
                            keep(None, piece).cut_timing(stroke, segment, fraction)
                        })
                    }
                };
                let Some(pieces) = pieces else { index += 1; continue; };
                for cover in covers.iter_mut().filter(|c| c.tile == id && c.index > index) {
                    cover.index = cover.index - 1 + pieces.len();
                }
                let change = Change::Splice {
                    tile: id, index, removed: vec![stroke.clone()],
                    inserted: pieces,
                };
                index += match &change {
                    Change::Splice { inserted, .. } => inserted.len(),
                    Change::MoveTile { .. } | Change::ReorderTile { .. } => 0,
                };
                self.splice(&change, true);
                changes.push(change);
            }
            if changes.len() != before {
                self.refresh(id);
            }
        }
    }

    fn index_order(&mut self) {
        if self.tiles.is_sorted_by_key(|tile| &tile.order) {
            self.drawing = Arc::default();
        } else {
            let mut ids: Vec<_> = (0..self.tiles.len()).collect();
            ids.sort_by_key(|&id| &self.tiles[id].order);
            self.drawing = ids.into();
        }
    }

    pub fn drawing_id(&self, pos: usize) -> usize {
        self.drawing.get(pos).copied().unwrap_or(pos)
    }

    pub fn drawing_ids(&self) -> impl DoubleEndedIterator<Item = usize> + '_ {
        self.drawing.iter().copied().chain(self.drawing.len()..self.tiles.len())
    }

    pub fn drawing_tiles(&self) -> impl Iterator<Item = &TileData> {
        self.drawing_ids().map(|id| self.tiles[id].as_ref())
    }

    pub fn settle_order(&mut self) -> Option<Vec<Change>> {
        use crate::order::{after, between};
        let mut changes = Vec::new();
        let mut start = 0;
        while start < self.tiles.len() {
            let key = &self.tiles[self.drawing_id(start)].order;
            let mut end = start + 1;
            while end < self.tiles.len() && self.tiles[self.drawing_id(end)].order == *key { end += 1; }
            if end > start + 1 {
                let next = (end < self.tiles.len()).then(|| &self.tiles[self.drawing_id(end)].order);
                let above = self.embeds.partition_point(|e| e.order <= *key);
                let upper = next.into_iter().chain(self.embeds.get(above).map(|e| &e.order)).min();
                let mut last = key.clone();
                for pos in start + 1..end {
                    last = match upper { Some(high) => between(&last, high)?, None => after(&last)? };
                    changes.push(Change::ReorderTile {
                        tile: self.drawing_id(pos), before: key.clone(), after: last.clone(),
                    });
                }
            }
            start = end;
        }
        self.apply_all(&changes, true);
        Some(changes)
    }

    pub fn move_ink(&mut self, runs: &[InkRun]) -> Vec<Change> {
        let mut removed: Vec<_> = runs.iter().flat_map(|(_, strokes)| strokes.iter().copied()).collect();
        removed.sort_unstable();
        let mut changes = Vec::new();
        for run in removed.chunk_by(|a, b| a.0 == b.0 && a.1 + 1 == b.1).rev() {
            let (tile, index) = run[0];
            let removed = self.tiles[tile].strokes[index..index + run.len()].to_vec();
            changes.push(Change::Splice { tile, index, removed, inserted: vec![] });
        }
        for (order, strokes) in runs {
            let origin = self.tiles[strokes[0].0].origin.clone();
            let inserted = strokes.iter().map(|&(id, i)| self.tiles[id].strokes[i].clone()).collect();
            changes.push(Change::Splice { tile: self.tiles.len(), index: 0, removed: vec![], inserted });
            self.tiles.push(Arc::new(TileData {
                origin, order: order.clone(), strokes: vec![], non_empty_strokes: 0, bounds: [0.0; 4],
                zoom_range: None, revision: TileRevision::default(), geometry_revision: TileRevision::default(), relocated: true, clone_source: None,
            }));
        }
        self.start_fresh_tile();
        self.index_order();
        self.apply_all(&changes, true);
        changes
    }

    pub fn tiles(&self) -> &[Arc<TileData>] {
        &self.tiles
    }

    fn highest_key_ref(&self) -> Option<&OrderKey> {
        self.highest_ink_key().max(self.embeds.last().map(|e| &e.order))
    }

    pub fn highest_key(&self) -> OrderKey {
        self.highest_key_ref().cloned().unwrap_or_default()
    }

    pub fn highest_ink_key(&self) -> Option<&OrderKey> { self.drawing_ids().next_back().map(|id| &self.tiles[id].order) }

    pub fn lowest_ink_key(&self) -> Option<&OrderKey> {
        self.drawing_tiles().find(|tile| tile.non_empty_strokes != 0).map(|tile| &tile.order)
    }

    pub fn lowest_key(&self) -> OrderKey {
        self.tiles.iter().map(|t| &t.order)
            .chain(self.embeds.iter().map(|e| &e.order))
            .min()
            .cloned()
            .unwrap_or_default()
    }

    pub fn has_ink_at_or_above(&self, key: &OrderKey) -> bool {
        self.tiles.iter().any(|t| !t.strokes.is_empty() && &t.order >= key)
    }

    pub fn has_ink_below(&self, key: &OrderKey) -> bool {
        self.tiles.iter().any(|t| !t.strokes.is_empty() && &t.order < key)
    }

    pub fn embed_layer_room(&self, index: usize) -> (bool, bool) {
        let embed = &self.embeds[index];
        let below = self.embeds[..index].iter().any(|other| embeds_touch(&embed.place, &other.place))
            || self.tiles.iter().any(|tile| tile.order < embed.order && tile_touches_embed(tile, &embed.place));
        let above = self.embeds[index + 1..].iter().any(|other| embeds_touch(&embed.place, &other.place))
            || self.tiles.iter().any(|tile| tile.order >= embed.order && tile_touches_embed(tile, &embed.place));
        (above, below)
    }

    pub fn place_embed(&mut self, embed: Embed) -> usize {
        let index = self.embeds.partition_point(|e| e.order <= embed.order);
        self.embeds.insert(index, embed);
        index
    }

    pub fn order_on_top(&self) -> Option<OrderKey> {
        let highest = self.highest_key();
        if self.highest_ink_key() == Some(&highest) {
            crate::order::after(&highest)
        } else {
            Some(highest)
        }
    }

    pub fn order_for_new_embed(&self, place: &EmbedPlace) -> OrderKey {
        let mut order = OrderKey::default();
        for embed in &self.embeds {
            if embed.order > order && embeds_touch(place, &embed.place) {
                order = embed.order.clone();
            }
        }
        order
    }

    pub fn from_tiles(tiles: impl IntoIterator<Item = (CanvasPos, OrderKey, Vec<TileStroke>)>, embeds: Vec<Embed>) -> Self {
        let mut scene = Self::default();
        for embed in embeds {
            scene.place_embed(embed);
        }
        for (origin, order, strokes) in tiles {
            let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
            for stroke in &strokes {
                scene.next_group = scene.next_group.max(stroke.group.wrapping_add(1));
                for axis in 0..2 {
                    bounds[axis] = bounds[axis].min(stroke.bounds[axis]);
                    bounds[axis + 2] = bounds[axis + 2].max(stroke.bounds[axis + 2]);
                }
            }
            let non_empty_strokes = strokes.iter().filter(|s| s.point_count() != 0).count();
            let level = origin.level;
            let zoom_range = tile_zoom_range(level, &strokes);
            let block = std::array::from_fn(|axis| origin.cell[axis].clone() >> 8usize);
            scene.last_block = Some((level, block));
            let rev = TileRevision::next();
            scene.tiles.push(Arc::new(TileData {
                origin, order, strokes, non_empty_strokes, bounds, zoom_range,
                revision: rev, geometry_revision: rev, relocated: false, clone_source: None,
            }));
        }
        scene.index_order();
        scene
    }

    pub fn reloaded(&self) -> Self {
        Self::from_tiles(self.tiles.iter().map(|tile| {
            let strokes = tile.strokes.iter()
                .map(|s| TileStroke::new(s.style, s.group, s.points().clone(), s.offset, s.drawn_zoom).timed(s.time).with_sample_offsets(s.sample_offsets.clone()))
                .collect();
            (tile.origin.clone(), tile.order.clone(), strokes)
        }), self.embeds.clone())
    }

    fn pinned(&self) -> impl Iterator<Item = (&Embed, &CanvasPos, [f64; 2])> {
        self.embeds.iter().filter_map(|embed| match &embed.place {
            EmbedPlace::Pinned { origin, size, .. } => Some((embed, origin, *size)),
            EmbedPlace::Floating { .. } => None,
        })
    }

    pub fn embed_rects<'a>(&'a self, camera: &Camera, [width, height]: [f64; 2]) -> impl Iterator<Item = (&'a Embed, [f64; 4])> + use<'a> {
        crate::embed::pinned_rects(&self.embeds, camera, [width, height])
    }

    pub fn visible_embeds(&self, camera: &Camera, viewport: [f64; 2]) -> Vec<(&Embed, [f64; 4])> {
        let [width, height] = viewport;
        self.embed_rects(camera, viewport).filter(|(_, [x, y, w, h])| {
            w.max(*h) >= 1.0 && *x < width && *y < height && x + w > 0.0 && y + h > 0.0
        }).collect()
    }

    pub fn embed_at(&self, camera: &Camera, viewport: [f64; 2], at: [f64; 2]) -> Option<u32> {
        self.embed_at_with_visibility(camera, viewport, at, |_| true)
    }

    pub fn embed_at_with_visibility(&self, camera: &Camera, viewport: [f64; 2], [px, py]: [f64; 2],
        visible: impl Fn(u32) -> bool) -> Option<u32> {
        self.visible_embeds(camera, viewport).into_iter().rev()
            .find(|(e, rect)| contains(*rect, [px, py]) && visible(e.id) && e.content.mind_map().is_none_or(|map| {
                map.geometry().is_ok_and(|g| g.projected(*rect).any(|r| contains(r, [px, py])))
            }))
            .map(|(embed, _)| embed.id)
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
                let max_width = stroke.iter_points().map(|p| f64::from(p.width)).fold(0.0_f64, f64::max) * scale;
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

    fn embed_bounds<'a>(&'a self, reference: &'a CanvasPos, level: i64, zoom: f64, frame_windows: bool)
        -> impl Iterator<Item = (&'a Embed, [f64; 4])> + 'a {
        self.pinned().filter_map(move |(embed, origin, size)| {
            let [w, h] = if frame_windows { embed.content.pdf_window(size[0]).unwrap_or(size) } else { size };
            let (scale, [x, y]) = Self::project_origin(origin, reference, level, zoom)?;
            let bounds = [x, y, x + w * scale, y + h * scale];
            bounds.iter().all(|v| v.is_finite()).then_some((embed, bounds))
        })
    }

    pub fn nearest_ink_frame(&self, view_level: i64) -> Option<(CanvasPos, i64)> {
        let origin = self.content_origins().min_by_key(|o| o.level.abs_diff(view_level))?;
        Some((origin.clone(), origin.level))
    }

    pub fn content_bounds(&self, ref_origin: &CanvasPos, ref_level: i64, ref_zoom: f64) -> Option<[f64; 4]> {
        self.bounds(ref_origin, ref_level, ref_zoom, false)
    }

    fn bounds(&self, ref_origin: &CanvasPos, ref_level: i64, ref_zoom: f64, frame_windows: bool) -> Option<[f64; 4]> {
        let mut out = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
        let mut found = false;
        for (_, [l, t, r, b]) in self.embed_bounds(ref_origin, ref_level, ref_zoom, frame_windows) {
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
            let l = delta[0] + f64::from(tile.bounds[0]) * scale;
            let t = delta[1] + f64::from(tile.bounds[1]) * scale;
            let r = delta[0] + f64::from(tile.bounds[2]) * scale;
            let b = delta[1] + f64::from(tile.bounds[3]) * scale;
            if l.is_finite() && t.is_finite() && r.is_finite() && b.is_finite() {
                out[0] = out[0].min(l);
                out[1] = out[1].min(t);
                out[2] = out[2].max(r);
                out[3] = out[3].max(b);
                found = true;
            } else {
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
        self.bounds(&ref_origin, target_level, 1.0, true)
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
        let mut positions = Vec::new();
        let mut remaining = max_points;
        for (embed, [l, t, r, b]) in self.embed_bounds(ref_origin, ref_level, ref_zoom, false) {
            if r < ex0 || b < ey0 || l > ex1 || t > ey1 { continue; }
            let [l, r] = [l, r].map(|x| ((x - ex0) / ew) as f32);
            let [t, b] = [t, b].map(|y| ((y - ey0) / eh) as f32);
            if ![l, t, r, b].iter().all(|v| v.is_finite()) { continue; }
            if embed.content.text().is_none() {
                let Some(left) = remaining.checked_sub(5) else { continue; };
                remaining = left;
            }
            positions.push((&embed.order, usize::MAX));
            outlines.push(MinimapStroke {
                points: vec![l, t, r, t, r, b, l, b, l, t],
                color: 0xff808080,
                is_highlighter: false,
                width_norm: 0.005,
                is_fill: false,
                group: embed.id,
            });
        }
        if remaining > 0 {
            let candidates = self.minimap_candidates(ref_origin, ref_level, ref_zoom, [ex0, ey0, ew, eh], remaining, &mut positions);
            let ink = Self::decimate_minimap(candidates, remaining);
            if outlines.is_empty() { return ink; }
            let mut result = Vec::with_capacity(outlines.len() + ink.len());
            let mut waiting = positions.into_iter().zip(outlines).peekable();
            for (i, stroke) in ink.into_iter().enumerate() {
                while let Some((_, outline)) = waiting.next_if(|((_, at), _)| *at <= i) { result.push(outline); }
                result.push(stroke);
            }
            result.extend(waiting.map(|(_, outline)| outline));
            return result;
        }
        outlines
    }

    fn minimap_candidates(
        &self,
        ref_origin: &CanvasPos,
        ref_level: i64,
        ref_zoom: f64,
        [ex0, ey0, ew, eh]: [f64; 4],
        max_points: usize,
        positions: &mut [(&OrderKey, usize)],
    ) -> Vec<MinimapStroke> {
        let total_strokes: usize = self
            .tiles
            .iter()
            .filter(|tile| tile.non_empty_strokes > 0
                && Self::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom).is_some())
            .map(|tile| tile.non_empty_strokes)
            .sum();
        if total_strokes == 0 {
            return Vec::new();
        }
        let stride = total_strokes.div_ceil((max_points / 4).max(1)).max(1);
        let mut seen = 0usize;
        let mut candidates = Vec::new();
        const DECIMATE_SQ: f32 = 0.004 * 0.004;

        let mut dash_points = max_points;
        let mut push_stroke = |candidates: &mut Vec<MinimapStroke>, stroke: &TileStroke, scale: f64, delta: [f64; 2]| {
            let l = ((delta[0] + f64::from(stroke.bounds[0]) * scale - ex0) / ew) as f32;
            let t = ((delta[1] + f64::from(stroke.bounds[1]) * scale - ey0) / eh) as f32;
            let r = ((delta[0] + f64::from(stroke.bounds[2]) * scale - ex0) / ew) as f32;
            let b = ((delta[1] + f64::from(stroke.bounds[3]) * scale - ey0) / eh) as f32;
            if !l.is_finite() || !t.is_finite() || !r.is_finite() || !b.is_finite() {
                return;
            }
            if r < -0.05 || l > 1.05 || b < -0.05 || t > 1.05 {
                return;
            }

            let mean_width = stroke.iter_points().map(|p| f64::from(p.width)).sum::<f64>()
                / stroke.point_count() as f64;
            let width_norm = ((mean_width * scale / ew) as f32).clamp(0.0, 1.0);
            let mut add = |points: &mut dyn Iterator<Item = Point>, count: usize, fill: Option<u32>| {
                let mut mapped = Vec::new();
                let last_idx = count - 1;
                let mut prev: Option<[f32; 2]> = None;
                for (i, p) in points.enumerate() {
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
                    return;
                }
                candidates.push(MinimapStroke {
                    points: mapped,
                    color: fill.unwrap_or(stroke.style.color),
                    is_fill: fill.is_some(),
                    is_highlighter: fill.is_none() && stroke.style.kind == BrushKind::Highlight,
                    width_norm,
                    group: stroke.group,
                });
            };
            if let Some(color) = stroke.style.fill_color() {
                add(&mut stroke.iter_points(), stroke.point_count(), Some(color));
            }
            if let Some(dash) = stroke.style.dash {
                dash.preview_runs(stroke.points(), &mut dash_points, |run| add(&mut run.iter().copied(), run.len(), None));
            } else {
                add(&mut stroke.iter_points(), stroke.point_count(), None);
            }
        };

        let mut waiting = positions.iter_mut().peekable();
        for tile in self.drawing_tiles() {
            while let Some((_, at)) = waiting.next_if(|(key, _)| **key <= tile.order) { *at = candidates.len(); }
            if tile.non_empty_strokes == 0 {
                continue;
            }
            let Some((scale, delta)) = Self::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom) else {
                continue;
            };
            if tile.non_empty_strokes == tile.strokes.len() {
                let mut idx = (stride - (seen % stride)) % stride;
                while idx < tile.strokes.len() {
                    push_stroke(&mut candidates, &tile.strokes[idx], scale, delta);
                    idx += stride;
                }
                seen += tile.strokes.len();
            } else {
                for stroke in &tile.strokes {
                    if stroke.point_count() == 0 {
                        continue;
                    }
                    let index = seen;
                    seen += 1;
                    if index.is_multiple_of(stride) {
                        push_stroke(&mut candidates, stroke, scale, delta);
                    }
                }
            }
        }
        candidates
    }

    fn decimate_minimap(candidates: Vec<MinimapStroke>, max_points: usize) -> Vec<MinimapStroke> {
        let total_points = candidates.iter().map(|c| c.points.len() / 2).sum::<usize>();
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
                is_fill: candidate.is_fill,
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

    fn eager(points: &[Point], map: PointMap) -> Vec<Point> {
        points.iter().map(|p| map.apply(p)).collect()
    }

    fn bits(points: impl IntoIterator<Item = Point>) -> Vec<[u32; 3]> {
        points.into_iter().map(|p| [p.x.to_bits(), p.y.to_bits(), p.width.to_bits()]).collect()
    }

    #[test]
    fn shared_points_read_exactly_as_copied_points_through_every_map() {
        let maps = [
            PointMap::Paste { scale: 1.0, base: [24.0, 24.0], zoom: 1.0 },
            PointMap::Paste { scale: 2.5, base: [-1.0e6 + 0.3, 7.0e5 - 0.7], zoom: 2.5 },
            PointMap::Paste { scale: 0.013, base: [3.1, -9.7], zoom: 0.37 },
            PointMap::Paste { scale: 1.0e3, base: [1.0e7 - 0.1, 0.1], zoom: 1.0e3 },
            PointMap::Paste { scale: 0.5, base: [0.25, 0.75], zoom: 2.0 },
            PointMap::Paste { scale: 3.7, base: [-123.456, 654.321], zoom: 1.7 },
        ];
        for count in [1, 2, 40] {
            let points: Arc<[Point]> = (0..count)
                .map(|i| Point { x: 0.1 + i as f32 * 1.37, y: -3.3 + (i % 3) as f32 * 0.71, width: 1.5 + i as f32 * 0.01 })
                .collect();
            let mut shared = SharedPoints::from(points.clone());
            let mut copied = points.to_vec();
            for (depth, map) in maps.iter().enumerate() {
                shared = shared.mapped(map.clone());
                copied = eager(&copied, map.clone());
                let mut scratch = Vec::new();
                assert_eq!(bits(shared.iter()), bits(copied.iter().copied()), "{count} points, map {depth}");
                assert_eq!(bits(shared.points_in(&mut scratch).iter().copied()), bits(copied.iter().copied()));
                assert_eq!(shared.len(), copied.len());
                assert!(shared.maps() <= MAX_MAPS);
                if count == 40 && depth < MAX_MAPS {
                    assert!(Arc::ptr_eq(shared.root(), &points), "map {depth} shares the drawn points");
                }
            }
            let kept = shared.points().clone();
            assert_eq!(bits(kept.iter().copied()), bits(copied.iter().copied()));
            assert!(Arc::ptr_eq(shared.points(), &kept), "the kept array is made once");
            let offset = [1.0e6, -2.5e5];
            let stroke = TileStroke::shared(StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF00_0000 }, 0, shared.mapped(maps[1].clone()), offset, 2.0, &mut Vec::new());
            let copied_stroke = TileStroke::new(StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF00_0000 }, 0, eager(&copied, maps[1].clone()).into(), offset, 2.0);
            assert_eq!(stroke.bounds.map(f32::to_bits), copied_stroke.bounds.map(f32::to_bits));
            assert_eq!(bits(stroke.iter_points()), bits(copied_stroke.iter_points()));
        }
    }

    fn line(anchor: CanvasPos, length: f32, width: f32) -> Stroke {
        let mut stroke = Stroke::new(anchor, width, 1.0);
        stroke.push(0.0, 0.0, None, 0);
        stroke.push(length, 0.0, None, 10);
        stroke
    }

    #[test]
    fn a_shifted_dash_exposes_the_lower_run_on_the_same_path() {
        use crate::dash::Dash;
        use crate::figure::ShapeKind;
        let points = ShapeKind::Rectangle.between([-100., -100.], [100., 100.], false).points(10., 1.);
        let style = StrokeStyle { fill_opacity: 100, dash: Some(Dash::default()), ..StrokeStyle::DEFAULT_PEN };
        let lower = TileStroke::new(style, 0, points.into(), [0.; 2], 1.);
        let upper = lower.restyled(StrokeStyle { dash: Some(Dash { phase: 3., ..Dash::default() }), ..style });
        let mut scene = Scene::from_tiles([(CanvasPos::default(), k(&[0x80]), vec![lower, upper])], vec![]);
        let camera = Camera::default();
        let viewport = [1000., 800.];
        assert_eq!(FillCover::collect(&scene, &camera, true).len(), 2);
        assert_eq!(scene.pick_at(&camera, viewport, [415., 299.], 8.), Some((0, 0)));
        assert_eq!(scene.pick_at(&camera, viewport, [445., 299.], 8.), Some((0, 1)));
        let mut changes = Vec::new();
        scene.erase(&camera, viewport, [[415., 299.]; 2], 8., EraseMode::Stroke, &mut changes);
        assert_eq!(changes.len(), 1);
        assert_eq!(changes[0].tile_index(), (0, 0));
    }

    #[test]
    fn coincident_opaque_shapes_share_one_cover_without_merging_their_ink() {
        use crate::figure::ShapeKind;
        for (kind, dashed) in [(ShapeKind::Ellipse, false), (ShapeKind::Rectangle, true)] {
            let points = kind.between([-100., -100.], [100., 100.], false).points(10., 1.);
            let style = StrokeStyle { fill_opacity: 100, dash: dashed.then(Default::default), ..StrokeStyle::DEFAULT_PEN };
            let panel = TileStroke::new(style, 0, points.into(), [0.; 2], 1.);
            let mut scene = Scene::from_tiles([(CanvasPos::default(), k(&[0x80]), vec![panel; 512])], vec![]);
            let camera = Camera::default();
            let viewport = [1000., 800.];
            assert_eq!(FillCover::collect(&scene, &camera, true).len(), 1);
            assert_eq!(scene.select(&camera, viewport, &[[300., 200.], [700., 200.], [700., 600.], [300., 600.]]), [(0, 511)]);
            if dashed {
                let mut layers = EraseLayers::default();
                let mut changes = Vec::new();
                scene.erase_with_visibility(&camera, viewport, [[415., 299.]; 2],
                    (8., EraseMode::Stroke, &mut layers), |_| true, &mut changes);
                assert_eq!(changes.len(), 1);
                assert!(layers.projections <= 2);
            }
        }
    }

    #[test]
    fn erasing_a_dense_stack_does_not_project_every_pair_of_fills() {
        let points = [[-100., -100.], [100., -100.], [100., 100.], [-100., 100.], [-100., -100.]]
            .into_iter().map(|[x, y]| Point { x, y, width: 3. }).collect::<Vec<_>>();
        let style = StrokeStyle { fill_opacity: 100, ..StrokeStyle::DEFAULT_PEN };
        let panel = TileStroke::new(style, 0, points.into(), [0.; 2], 1.);
        for (sweep, limit) in [
            ([[500., 400.]; 2], 1),
            ([[350., 400.], [650., 400.]], 1024),
            ([[399., 400.]; 2], 1024),
            ([[401., 400.]; 2], 1024),
            ([[420., 400.]; 2], 1),
        ] {
            let mut scene = Scene::from_tiles([(CanvasPos::default(), k(&[0x80]), vec![panel.clone(); 512])], vec![]);
            let mut layers = EraseLayers::default();
            let mut changes = Vec::new();
            scene.erase_with_visibility(&Camera::default(), [1000., 800.], sweep,
                (8., EraseMode::Stroke, &mut layers), |_| true, &mut changes);
            assert_eq!(changes.len(), 1);
            assert!(layers.projections <= limit, "{} projections", layers.projections);
        }
    }

    #[test]
    fn erase_refreshes_each_changed_tile_once_in_drawing_order() {
        let o = CanvasPos::default();
        let segment = |group, half: f32, y, zoom| {
            let stroke = line(o.clone(), half * 2.0, 2.0);
            TileStroke::new(stroke.style, group, stroke.into_points(), [-half, y], zoom)
        };
        let mut scene = Scene::from_tiles(
            [
                (o.clone(), k(&[0x83]), vec![segment(1, 3.0, 0.0, 1.0)]),
                (o.clone(), k(&[0x80]), vec![segment(2, 3.0, 0.0, 1.0)]),
                (o.clone(), k(&[0x82]), vec![
                    segment(3, 50.0, 0.0, 1.0),
                    segment(4, 3.0, 20.0, 8.0),
                    segment(5, 50.0, 5.0, 2.0),
                ]),
            ],
            vec![test_embed(1, o.shifted([-10.0; 2]), [20.0; 2], k(&[0x81]))],
        );
        let state = |scene: &Scene| scene.tiles.iter().map(|tile| {
            let ink = tile.strokes.iter().map(|s| (s.group, s.offset, bits(s.iter_points()))).collect::<Vec<_>>();
            (tile.bounds, tile.zoom_range, tile.non_empty_strokes, ink)
        }).collect::<Vec<_>>();
        let before = state(&scene);
        let cam = Camera::default();
        let vp = [800.0, 600.0];
        let mut changes = Vec::new();
        scene.erase(&cam, vp, [[400.0, 290.0], [400.0, 330.0]], 8.0, EraseMode::Part, &mut changes);
        let cuts = changes.iter().map(|change| {
            let Change::Splice { tile, index, removed, inserted } = change else { panic!() };
            (*tile, *index, removed[0].group, inserted.len())
        }).collect::<Vec<_>>();
        assert_eq!(cuts, [(2, 0, 3, 2), (2, 2, 4, 0), (2, 2, 5, 2), (0, 0, 1, 0)]);
        assert_eq!(scene.refreshed_strokes, 4);
        let after = state(&scene);
        assert_eq!(after, state(&scene.reloaded()));
        assert_eq!(after[1], before[1]);
        let area = [[300.0, 250.0], [500.0, 250.0], [500.0, 350.0], [300.0, 350.0]];
        assert_eq!(scene.select(&cam, vp, &area), [(2, 0), (2, 1), (2, 2), (2, 3)]);

        scene.erase(&cam, vp, [[400.0, 320.0]; 2], 2.0, EraseMode::Stroke, &mut changes);
        assert_eq!(changes.len(), 4);
        assert_eq!(scene.refreshed_strokes, 4);
        scene.erase(&cam, vp, [[370.0, 300.0]; 2], 1.0, EraseMode::Stroke, &mut changes);
        assert_eq!(changes.len(), 5);
        assert_eq!(scene.refreshed_strokes, 7);
        scene.apply(&changes[4], false);
        assert_eq!(state(&scene), after);
        scene.apply_all(&changes[..4], false);
        assert_eq!(state(&scene), before);
        scene.apply_all(&changes[..4], true);
        assert_eq!(state(&scene), after);
    }

    #[test]
    fn recolor_batches_contiguous_runs_and_invalidates_without_rescanning() {
        let mut scene = Scene::default();
        let anchor = CanvasPos::default();
        for group in 0..8 {
            let stroke = line(anchor.clone(), 20.0 + group as f32, 2.0);
            scene.insert(&anchor, stroke.style, group, 1.0, stroke.into_points());
        }
        let before = scene.tiles[0].clone();
        let scanned = scene.refreshed_strokes;
        let selection = [(0, 7), (0, 2), (0, 5), (0, 1), (0, 3), (0, 6)];
        let changes = scene.edit(&Camera::default(), [800.0, 600.0], &selection, [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(s.restyled(StrokeStyle { color: 0xFFD93025, ..s.style }))
        });
        assert_eq!(changes.len(), 2);
        assert_eq!(scene.refreshed_strokes, scanned);
        let after = scene.tiles[0].clone();
        assert_ne!(after.geometry_revision, before.geometry_revision);
        assert_ne!(after.revision, before.revision);
        assert_eq!(after.bounds, before.bounds);
        assert_eq!(after.zoom_range, before.zoom_range);
        for (i, s) in after.strokes.iter().enumerate() {
            assert_eq!(s.group, i as u32);
            assert_eq!(s.style.color == 0xFFD93025, selection.contains(&(0, i)));
        }
        scene.apply_all(&changes, false);
        assert_eq!(scene.tiles[0].fingerprint(8), before.fingerprint(8));
        scene.apply_all(&changes, true);
        assert_eq!(scene.tiles[0].fingerprint(8), after.fingerprint(8));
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
                assert_eq!(&**restored.points(), &**original.points());
            }
        }
        scene.add(ink(110.0, 320.0));
        resumed.add(ink(110.0, 320.0));
        assert_eq!(resumed.tiles().len(), scene.tiles().len());
        assert_eq!(&**resumed.tiles()[1].strokes.last().unwrap().points(),
            &**scene.tiles()[1].strokes.last().unwrap().points());
        assert_eq!(resumed.tiles()[1].strokes.len(), scene.tiles()[1].strokes.len());
    }

    #[test]
    fn minimap_bounds_dash_runs_and_shows_the_rest_as_solid_lines() {
        let mut scene = Scene::default();
        let style = StrokeStyle { dash: Some(Default::default()), ..StrokeStyle::DEFAULT_PEN };
        for group in 0..8 {
            let points = [0., if group == 0 { 60. } else { 196_608. }].map(|x| Point { x, y: 0., width: 1. });
            scene.insert(&Default::default(), style, group, 1., points.into());
        }
        let candidates = scene.minimap_candidates(&Default::default(), 0, 1., [0., 0., 200_000., 100.], 32, &mut []);
        assert_eq!(candidates.len(), 10 + 7);
    }

    #[test]
    fn minimap_stride_jump_matches_every_nth_stroke_across_tiles() {
        let mut scene = Scene::default();
        scene.load_scene(42, 2_500);
        assert!(scene.tiles().len() > 2);
        let origin = CanvasPos::default();
        let extent = scene.content_bounds(&origin, 0, 1.0).unwrap();
        let sampled = scene.minimap_strokes(&origin, 0, 1.0, extent, 100);
        let total: usize = scene.tiles().iter().map(|t| t.strokes.len()).sum();
        let stride = total.div_ceil(100 / 4).max(1);
        let expected_groups: Vec<u32> = scene
            .tiles()
            .iter()
            .flat_map(|t| t.strokes.iter())
            .enumerate()
            .filter(|(i, _)| i % stride == 0)
            .map(|(_, s)| s.group)
            .collect();
        let actual_groups: Vec<u32> = sampled.iter().map(|s| s.group).collect();
        assert_eq!(actual_groups, expected_groups);
        let reloaded = scene.reloaded();
        assert_eq!(reloaded.minimap_strokes(&origin, 0, 1.0, extent, 100), sampled);
    }

    #[test]
    fn non_empty_strokes_interleaved_empty_append_undo_redo_reload_and_content_bounds() {
        let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF11_2233 };
        let non_empty = |group: u32, x: f32, y: f32| {
            TileStroke::new(
                style,
                group,
                vec![
                    Point { x, y, width: 2.0 },
                    Point { x: x + 12.0, y: y + 5.0, width: 2.0 },
                ]
                .into(),
                [0.0, 0.0],
                1.0,
            )
        };
        let empty = |group: u32| TileStroke::new(style, group, Vec::<Point>::new().into(), [0.0, 0.0], 1.0);

        let t0 = (CanvasPos::default(), OrderKey::default(), (0..10).map(|i| non_empty(i, i as f32 * 10.0, 0.0)).collect());
        let t1 = (
            CanvasPos::default().shifted([200.0, 0.0]),
            OrderKey::default(),
            vec![
                empty(100),
                non_empty(101, 0.0, 10.0),
                empty(102),
                empty(103),
                non_empty(104, 15.0, 10.0),
                non_empty(105, 30.0, 10.0),
                empty(106),
            ],
        );
        let t2 = (CanvasPos::default().shifted([400.0, 0.0]), OrderKey::default(), vec![empty(200), empty(201)]);
        let t3 = (CanvasPos::default().shifted([600.0, 0.0]), OrderKey::default(), (300..312).map(|i| non_empty(i, (i - 300) as f32 * 8.0, 20.0)).collect());
        let mut scene = Scene::from_tiles([t0, t1, t2, t3], Vec::new());

        let naive_content_bounds = |scene: &Scene, ref_origin: &CanvasPos, ref_level: i64, ref_zoom: f64| -> Option<[f64; 4]> {
            let mut out = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
            let mut found = false;
            for (_, [l, t, r, b]) in scene.embed_bounds(ref_origin, ref_level, ref_zoom, false) {
                out = [out[0].min(l), out[1].min(t), out[2].max(r), out[3].max(b)];
                found = true;
            }
            for tile in scene.tiles() {
                let Some((scale, delta)) = Scene::project_origin(&tile.origin, ref_origin, ref_level, ref_zoom) else {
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
        };

        let check_scene = |scene: &Scene, label: &str| {
            for (ti, tile) in scene.tiles().iter().enumerate() {
                let actual = tile.strokes.iter().filter(|s| s.point_count() != 0).count();
                assert_eq!(tile.non_empty_strokes, actual, "{label}: tile {ti} non_empty_strokes");
            }
            let origin = CanvasPos::default();
            let got_bounds = scene.content_bounds(&origin, 0, 1.0);
            let old_bounds = naive_content_bounds(scene, &origin, 0, 1.0);
            assert_eq!(got_bounds, old_bounds, "{label}: content_bounds matches old per-stroke behavior");
            let extent = got_bounds.unwrap();
            for max_points in [12usize, 20, 28, 64] {
                let total_non_empty: usize = scene.tiles().iter()
                    .flat_map(|t| t.strokes.iter())
                    .filter(|s| s.point_count() != 0)
                    .count();
                let stride = total_non_empty.div_ceil((max_points / 4).max(1)).max(1);
                let expected_groups: Vec<u32> = scene.tiles().iter()
                    .flat_map(|t| t.strokes.iter())
                    .filter(|s| s.point_count() != 0)
                    .enumerate()
                    .filter(|(idx, _)| idx % stride == 0)
                    .map(|(_, s)| s.group)
                    .collect();
                let sampled = scene.minimap_strokes(&origin, 0, 1.0, extent, max_points);
                let actual_groups: Vec<u32> = sampled.iter().map(|s| s.group).collect();
                assert_eq!(actual_groups, expected_groups, "{label}: max_points={max_points} stride={stride}");
            }
        };

        check_scene(&scene, "initial");

        let anchor = CanvasPos::default().shifted([620.0, 20.0]);
        let c_empty = scene.insert(&anchor, style, 400, 1.0, Vec::<Point>::new().into());
        let c_ink = scene.insert(&anchor, style, 401, 1.0, vec![
            Point { x: 0.0, y: 0.0, width: 2.0 },
            Point { x: 18.0, y: 9.0, width: 2.0 },
        ].into());
        check_scene(&scene, "after_append");

        scene.apply_all(&[c_empty.clone(), c_ink.clone()], false);
        check_scene(&scene, "after_undo");

        scene.apply_all(&[c_empty, c_ink], true);
        check_scene(&scene, "after_redo");

        let reloaded = scene.reloaded();
        check_scene(&reloaded, "after_reload");
    }

    #[test]
    fn move_tile_deduplicates_selection_and_handles_trailing_partial_and_undo() {
        let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF11_2233 };
        let make_stroke = |group: u32, x: f32| {
            TileStroke::new(
                style,
                group,
                vec![
                    Point { x, y: 0.0, width: 2.0 },
                    Point { x: x + 6.0, y: 4.0, width: 2.0 },
                ]
                .into(),
                [0.0, 0.0],
                1.0,
            )
        };
        let t0_strokes: Vec<_> = (0..64).map(|i| make_stroke(i, i as f32)).collect();
        let t1_strokes: Vec<_> = (0..3).map(|i| make_stroke(100 + i, i as f32)).collect();
        let t2_strokes: Vec<_> = (0..4).map(|i| make_stroke(200 + i, i as f32)).collect();
        let mut scene = Scene::from_tiles(
            [
                (CanvasPos::default(), OrderKey::default(), t0_strokes),
                (CanvasPos::default().shifted([100.0, 0.0]), OrderKey::default(), t1_strokes),
                (CanvasPos::default().shifted([200.0, 0.0]), OrderKey::default(), t2_strokes),
            ],
            Vec::new(),
        );
        let camera = Camera::default();
        let viewport = [800.0, 600.0];
        let pivot = [400.0, 300.0];

        let dup_sel: Vec<(usize, usize)> = vec![(1, 0); 100];
        let dup_changes = scene.transform_affine(&camera, viewport, &dup_sel, pivot, AffineMap { translate: [10.0, 5.0], ..AffineMap::identity() });
        assert!(dup_changes.iter().all(|c| matches!(c, Change::Splice { .. })));
        scene.apply_all(&dup_changes, false);

        let small_sel: Vec<(usize, usize)> = (0..3).map(|i| (1, i)).collect();
        let small_changes = scene.transform_affine(&camera, viewport, &small_sel, pivot, AffineMap { translate: [10.0, 5.0], ..AffineMap::identity() });
        assert!(small_changes.iter().all(|c| matches!(c, Change::Splice { .. })));
        scene.apply_all(&small_changes, false);

        let mut large_sel: Vec<(usize, usize)> = (0..64).map(|i| (0, i)).collect();
        large_sel.extend((0..3).map(|i| (1, i)));
        large_sel.extend((0..2).map(|i| (2, i)));
        let orig_t0 = scene.tiles()[0].origin.clone();
        let orig_t1 = scene.tiles()[1].origin.clone();
        let orig_t2_stroke0 = scene.tiles()[2].strokes[0].offset;

        let changes = scene.transform_affine(&camera, viewport, &large_sel, pivot, AffineMap { translate: [20.0, -12.0], ..AffineMap::identity() });
        assert!(changes.iter().any(|c| matches!(c, Change::MoveTile { tile: 0, .. })));
        assert!(changes.iter().any(|c| matches!(c, Change::MoveTile { tile: 1, .. })));
        assert!(changes.iter().any(|c| matches!(c, Change::Splice { tile: 2, .. })));
        assert!(!changes.iter().any(|c| matches!(c, Change::MoveTile { tile: 2, .. })));
        assert_ne!(scene.tiles()[0].origin, orig_t0);
        assert_ne!(scene.tiles()[1].origin, orig_t1);
        assert_ne!(scene.tiles()[2].strokes[0].offset, orig_t2_stroke0);

        scene.apply_all(&changes, false);
        assert_eq!(scene.tiles()[0].origin, orig_t0);
        assert_eq!(scene.tiles()[1].origin, orig_t1);
        assert_eq!(scene.tiles()[2].strokes[0].offset, orig_t2_stroke0);

        scene.apply_all(&changes, true);
        assert_ne!(scene.tiles()[0].origin, orig_t0);
        assert_ne!(scene.tiles()[1].origin, orig_t1);
        assert_ne!(scene.tiles()[2].strokes[0].offset, orig_t2_stroke0);
    }

    fn edit_fixture() -> Scene {
        let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF11_2233 };
        let tile = |first: u32, count: u32| (0..count).map(|i| {
            let points = [0.0, 6.0].map(|x| Point { x, y: x / 2.0, width: 2.0 });
            let key = u64::from(first + i);
            TileStroke::new(style, first + i, points.into(), [i as f32 * 10.0, 0.0], (i + 1) as f32)
                .timed(Some(InkTime { key, start: key, end: key + 5 }))
        }).collect::<Vec<_>>();
        Scene::from_tiles(
            [
                (CanvasPos::default(), OrderKey::default(), tile(1, 6)),
                (CanvasPos::default().shifted([100.0, 0.0]), OrderKey::default(), tile(101, 3)),
                (CanvasPos::default().shifted([200.0, 0.0]), OrderKey::default(), tile(201, 2)),
            ],
            Vec::new(),
        )
    }

    fn edit_choice(stroke: &TileStroke, visit: usize, choices: usize) -> StrokeEdit {
        match choices / 3usize.pow(visit as u32) % 3 {
            0 => StrokeEdit::Keep,
            1 => StrokeEdit::Delete,
            _ => {
                let points = stroke.iter_points().map(|p| Point { x: p.x + 1.0, ..p }).collect();
                let offset = [stroke.offset[0], stroke.offset[1] + visit as f32 + 1.0];
                StrokeEdit::Replace(TileStroke::new(stroke.style, stroke.group + 1000, points, offset, stroke.drawn_zoom))
            }
        }
    }

    fn edit_state(scene: &Scene) -> Vec<impl PartialEq + std::fmt::Debug + use<>> {
        scene.tiles.iter().map(|tile| {
            let ink = tile.strokes.iter().map(|s| (
                s.group, s.time, s.style, s.offset.map(f32::to_bits), s.drawn_zoom.to_bits(),
                s.bounds.map(f32::to_bits), bits(s.iter_points()),
            )).collect::<Vec<_>>();
            (tile.origin.clone(), tile.order.clone(), tile.bounds.map(f32::to_bits), tile.zoom_range, tile.non_empty_strokes, ink)
        }).collect()
    }

    #[test]
    fn deletion_compaction_depends_on_repeated_tail_moves() {
        let stroke = edit_fixture().tiles[0].strokes[0].clone();
        let compact = |indices: &[usize]| {
            let batch = indices.iter().rev().map(|&index| Change::Splice {
                tile: 0, index, removed: vec![stroke.clone()], inserted: Vec::new(),
            }).collect::<Vec<_>>();
            should_compact_deletions(&batch, 512)
        };
        assert!(!compact(&[509, 511]));
        assert!(!compact(&[0, 2]));
        assert!(!compact(&[507, 509, 511]));
        assert!(compact(&[0, 2, 4]));
    }

    #[test]
    fn edit_matches_one_splice_per_stroke_for_every_mix_undo_and_redo() {
        let selections: [&[(usize, usize)]; 6] = [
            &[(0, 0), (0, 1), (0, 2), (0, 3), (0, 4), (0, 5)],
            &[(0, 4), (1, 0), (0, 0), (1, 2), (0, 2), (1, 1)],
            &[(0, 5), (0, 3), (0, 2), (0, 0), (2, 0), (2, 1)],
            &[(0, 2), (0, 1), (0, 2), (0, 3), (0, 1), (0, 0)],
            &[(0, 2), (0, 2), (0, 2), (0, 1), (1, 0), (1, 0)],
            &[],
        ];
        let camera = Camera { zoom: 1.5, ..Camera::default() };
        let (viewport, pivot) = ([800.0, 600.0], [410.0, 290.0]);
        for selection in selections {
            for choices in 0..3usize.pow(selection.len() as u32) {
                let mut scene = edit_fixture();
                let original = scene.clone();
                let before = edit_state(&scene);

                let mut single = scene.clone();
                let mut order = selection.to_vec();
                order.sort_unstable_by(|a, b| b.cmp(a));
                let mut expected_visits = Vec::new();
                let mut touched = HashSet::new();
                for (visit, (tile, index)) in order.into_iter().enumerate() {
                    let (scale, at) = single.local(&camera, viewport, tile, pivot);
                    let stroke = single.tiles[tile].strokes[index].clone();
                    expected_visits.push((stroke.group, stroke.offset, scale, at));
                    let inserted = match edit_choice(&stroke, visit, choices) {
                        StrokeEdit::Keep => continue,
                        StrokeEdit::Delete => vec![],
                        StrokeEdit::Replace(next) => vec![next.timed(stroke.time)],
                    };
                    touched.insert(tile);
                    single.apply(&Change::Splice { tile, index, removed: vec![stroke], inserted }, true);
                }

                let mut visits = Vec::new();
                let changes = scene.edit(&camera, viewport, selection, pivot, |stroke, scale, at| {
                    visits.push((stroke.group, stroke.offset, scale, at));
                    edit_choice(stroke, visits.len() - 1, choices)
                });
                let case = format!("{selection:?} with choices {choices}");
                let after = edit_state(&scene);
                assert_eq!(visits, expected_visits, "{case}");
                assert_eq!(after, edit_state(&single), "{case}");
                assert_eq!(after, edit_state(&scene.reloaded()), "{case}");
                assert_eq!(scene.refreshed_strokes - original.refreshed_strokes,
                    touched.iter().map(|&tile| scene.tiles[tile].strokes.len()).sum::<usize>(), "{case}");
                for (tile, (old, new)) in original.tiles.iter().zip(&scene.tiles).enumerate() {
                    assert_eq!(!Arc::ptr_eq(old, new), touched.contains(&tile), "{case}");
                }

                for _ in 0..2 {
                    scene.apply_all(&changes, false);
                    assert_eq!(edit_state(&scene), before, "{case}");
                    scene.apply_all(&changes, true);
                    assert_eq!(edit_state(&scene), after, "{case}");
                }
                for change in changes.iter().rev() { scene.apply(change, false); }
                assert_eq!(edit_state(&scene), before, "{case}");
                for change in &changes { scene.apply(change, true); }
                assert_eq!(edit_state(&scene), after, "{case}");
            }
        }
    }

    #[test]
    fn edit_groups_neighbours_and_splits_at_gaps_kept_strokes_repeats_and_tiles() {
        let spans = |selection: &[(usize, usize)], edit: fn(&TileStroke) -> StrokeEdit| {
            edit_fixture().edit(&Camera::default(), [800.0, 600.0], selection, [0.0; 2], |stroke, _, _| edit(stroke))
                .into_iter().map(|change| {
                    let Change::Splice { tile, index, removed, inserted } = change else { panic!() };
                    let groups = |ink: Vec<TileStroke>| ink.iter().map(|s| s.group).collect::<Vec<_>>();
                    (tile, index, groups(removed), groups(inserted))
                }).collect::<Vec<_>>()
        };
        let replace = |stroke: &TileStroke| {
            let mut next = stroke.clone();
            next.group += 1000;
            StrokeEdit::Replace(next)
        };
        let mixed = |stroke: &TileStroke| match stroke.group {
            2 => StrokeEdit::Delete,
            4 => StrokeEdit::Keep,
            _ => StrokeEdit::Replace(TileStroke { group: stroke.group + 1000, ..stroke.clone() }),
        };
        assert_eq!(spans(&[(0, 1), (0, 3), (0, 2)], replace), [(0, 1, vec![2, 3, 4], vec![1002, 1003, 1004])]);
        assert_eq!(spans(&[(0, 0), (0, 1), (0, 2), (0, 3), (0, 4), (0, 5)], mixed), [
            (0, 4, vec![5, 6], vec![1005, 1006]),
            (0, 0, vec![1, 2, 3], vec![1001, 1003]),
        ]);
        assert_eq!(spans(&[(0, 0), (0, 2), (0, 4)], |_| StrokeEdit::Delete), [
            (0, 4, vec![5], vec![]), (0, 2, vec![3], vec![]), (0, 0, vec![1], vec![]),
        ]);
        assert_eq!(spans(&[(1, 0), (0, 1), (0, 0), (1, 1)], |_| StrokeEdit::Delete), [
            (1, 0, vec![101, 102], vec![]), (0, 0, vec![1, 2], vec![]),
        ]);
        assert_eq!(spans(&[(0, 1), (0, 2), (0, 1), (0, 0)], replace), [
            (0, 1, vec![2, 3], vec![1002, 1003]),
            (0, 0, vec![1, 1002], vec![1001, 2002]),
        ]);
        assert!(spans(&[(0, 1), (0, 2)], |_| StrokeEdit::Keep).is_empty());
    }

    const MOVE: AffineMap = AffineMap { translate: [31.7, -12.3], ..AffineMap::identity() };
    const TURN: AffineMap = AffineMap { linear: [0.8, -0.6, 0.6, 0.8], ..AffineMap::identity() };
    const RESIZE: AffineMap = AffineMap { linear: [2.0, 0.0, 0.0, 2.0], translate: [3.3, 7.1], width_scale: 2.0 };
    const FLIP: AffineMap = AffineMap { linear: [1.7, 0.0, 0.0, -0.4], ..AffineMap::identity() };
    const FAR_MOVE: AffineMap = AffineMap { translate: [6.0e31, 0.0], ..AffineMap::identity() };

    fn transform_fixture() -> Scene {
        let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF11_2233 };
        let points = |to: f32| SharedPoints::from(Arc::<[Point]>::from([0.1, to].map(|x| Point { x, y: x / 3.0, width: 2.3 })));
        let grown = |to: f32| points(to).mapped(PointMap::Affine(Box::new(
            AffineMap { linear: [1.5, 0.0, 0.0, 1.5], ..AffineMap::identity() },
        )));
        let stroke = |group: u32, points, x| {
            let key = u64::from(group);
            TileStroke::shared(style, group, points, [x, 1.1], group as f32, &mut Vec::new())
                .timed(Some(InkTime { key, start: key, end: key + 5 }))
        };
        Scene::from_tiles(
            [
                (CanvasPos::default(), OrderKey::default(), vec![
                    stroke(1, points(6.0), 0.3),
                    stroke(2, points(7.0), 10.7),
                    stroke(3, points(8.0).mapped(PointMap::Paste { scale: 2.5, base: [3.1, -9.7], zoom: 0.7 }), 20.9),
                    stroke(4, grown(9.0), 30.1),
                    stroke(5, points(f32::MAX * 0.9), 40.0),
                    stroke(6, Arc::<[Point]>::from([]).into(), 50.0),
                    stroke(7, grown(f32::MAX * 0.6), 60.0),
                    stroke(8, points(10.0), 70.3),
                    stroke(9, points(11.0), f32::MAX),
                    stroke(10, points(12.0), 90.7),
                ]),
                (CanvasPos::default().shifted([100.0, 0.0]), OrderKey::default(),
                    (0..4).map(|i| stroke(101 + i, points(5.0 + i as f32), i as f32 * 9.3)).collect()),
            ],
            Vec::new(),
        )
    }

    fn sources(scene: &Scene) -> Vec<(*const Point, bool, bool)> {
        scene.tiles.iter().flat_map(|tile| &tile.strokes).filter(|s| s.points.has_shared_source())
            .map(|s| (s.points.root().as_ptr(), s.points.is_lazy_shared(), s.points.is_empty())).collect()
    }

    fn spans(changes: &[Change]) -> Vec<(usize, usize, usize)> {
        changes.iter().map(|change| {
            let Change::Splice { tile, index, removed, inserted } = change else { panic!() };
            assert_eq!(removed.len(), inserted.len());
            (*tile, *index, removed.len())
        }).collect()
    }

    #[test]
    fn transforms_match_moving_strokes_one_by_one_through_undo_and_redo() {
        let selections: [&[(usize, usize)]; 5] = [
            &[(0, 0), (0, 1), (0, 2), (0, 3), (0, 4), (0, 5), (0, 6), (0, 7), (0, 8), (0, 9)],
            &[(0, 8), (1, 3), (0, 0), (1, 1), (0, 4), (0, 2), (0, 6)],
            &[(1, 2), (0, 3), (1, 1), (0, 2), (0, 3), (0, 1), (1, 1), (0, 99)],
            &[(0, 9), (0, 7), (0, 3), (0, 2), (1, 0), (1, 1), (1, 2), (1, 3)],
            &[(0, 4), (0, 6), (0, 8)],
        ];
        let camera = Camera { zoom: 1.5, ..Camera::default() };
        let (viewport, pivot) = ([800.0, 600.0], [410.0, 290.0]);
        let mut skipped = 0;
        for selection in selections {
            let mut scene = transform_fixture();
            let mut steps = Vec::new();
            for map in [MOVE, TURN, RESIZE, FLIP, FAR_MOVE, MOVE] {
                let case = format!("{selection:?} with {map:?}");
                let before = edit_state(&scene);
                let original = scene.clone();
                let mut single = scene.clone();
                let distinct: std::collections::BTreeSet<_> = selection.iter().copied()
                    .filter(|&(tile, index)| index < scene.tiles[tile].strokes.len()).collect();
                let mut moved = HashSet::new();
                for &place in distinct.iter().rev() {
                    let one = single.transform_affine(&camera, viewport, &[place], pivot, map);
                    if one.is_empty() { skipped += 1; } else { moved.insert(place); }
                }

                let changes = scene.transform_affine(&camera, viewport, selection, pivot, map);
                let after = edit_state(&scene);
                assert_eq!(after, edit_state(&single), "{case}");
                assert_eq!(sources(&scene), sources(&single), "{case}");
                assert_eq!(spans(&changes).iter().map(|span| span.2).sum::<usize>(), moved.len(), "{case}");
                for (tile, (old, new)) in original.tiles.iter().zip(&scene.tiles).enumerate() {
                    let touched = moved.iter().any(|place| place.0 == tile);
                    assert_eq!(!Arc::ptr_eq(old, new), touched, "{case}");
                    for (index, (old, new)) in old.strokes.iter().zip(&new.strokes).enumerate() {
                        if map.linear == AffineMap::identity().linear || !moved.contains(&(tile, index)) {
                            assert_eq!(old.points.1, new.points.1, "{case}");
                        }
                    }
                }
                let refreshed = scene.tiles.iter().enumerate()
                    .filter(|(tile, _)| moved.iter().any(|place| place.0 == *tile))
                    .map(|(_, tile)| tile.strokes.len()).sum::<usize>();
                assert_eq!(scene.refreshed_strokes - original.refreshed_strokes, refreshed, "{case}");
                steps.push((before, changes, after));
            }
            for _ in 0..2 {
                for (before, changes, after) in steps.iter().rev() {
                    assert_eq!(&edit_state(&scene), after);
                    scene.apply_all(changes, false);
                    assert_eq!(&edit_state(&scene), before);
                }
                for (before, changes, after) in &steps {
                    assert_eq!(&edit_state(&scene), before);
                    scene.apply_all(changes, true);
                    assert_eq!(&edit_state(&scene), after);
                }
            }
        }
        assert!(skipped > 0);
    }

    #[test]
    fn transforms_group_neighbours_and_split_at_gaps_skipped_strokes_and_tiles() {
        let transform = |selection: &[(usize, usize)], map| spans(&transform_fixture()
            .transform_affine(&Camera::default(), [800.0, 600.0], selection, [400.0, 300.0], map));
        for map in [MOVE, TURN, RESIZE, FLIP] {
            assert_eq!(transform(&[(0, 2), (0, 0), (0, 1), (0, 3), (0, 1)], map), [(0, 0, 4)]);
            assert_eq!(transform(&[(0, 0), (0, 2), (0, 7)], map), [(0, 7, 1), (0, 2, 1), (0, 0, 1)]);
            assert_eq!(transform(&[(1, 0), (0, 2), (1, 1), (0, 1), (1, 3)], map), [(0, 1, 2), (1, 3, 1), (1, 0, 2)]);
        }
        let all: Vec<_> = (0..10).map(|index| (0, index)).collect();
        assert_eq!(transform(&all, RESIZE), [(0, 9, 1), (0, 7, 1), (0, 5, 1), (0, 0, 4)]);
        assert_eq!(transform(&all, FAR_MOVE), [(0, 9, 1), (0, 0, 8)]);
        for map in [
            AffineMap { linear: [0.0; 4], ..MOVE },
            AffineMap { translate: [f64::NAN, 0.0], ..MOVE },
            AffineMap { width_scale: f64::INFINITY, ..MOVE },
        ] {
            assert!(transform(&all, map).is_empty());
        }

        let ink = transform_fixture().tiles[1].strokes[0].clone();
        let tile = |count| (CanvasPos::default(), OrderKey::default(), vec![ink.clone(); count]);
        let mut scene = Scene::from_tiles([tile(64), tile(100)], Vec::new());
        let before = edit_state(&scene);
        let selection: Vec<_> = (0..64).map(|i| (0, i)).chain((10..40).map(|i| (1, i))).chain([(1, 50), (1, 52)]).collect();
        let changes = scene.transform_affine(&Camera::default(), [800.0, 600.0], &selection, [0.0; 2], MOVE);
        assert!(matches!(changes[0], Change::MoveTile { tile: 0, .. }));
        assert_eq!(spans(&changes[1..]), [(1, 52, 1), (1, 50, 1), (1, 10, 30)]);
        let after = edit_state(&scene);
        scene.apply_all(&changes, false);
        assert_eq!(edit_state(&scene), before);
        scene.apply_all(&changes, true);
        assert_eq!(edit_state(&scene), after);
    }

    fn test_embed(id: u32, origin: CanvasPos, size: [f64; 2], order: OrderKey) -> Embed {
        Embed {
            id,
            name: format!("Item {id}"),
            content: crate::embed::EmbedContent::Image { asset_id: id },
            place: EmbedPlace::Pinned { origin, size, window: 340.0 },
            order,
            damaged: false,
        }
    }

    fn k(bytes: &[u8]) -> OrderKey {
        OrderKey::from_bytes(bytes).unwrap()
    }

    #[test]
    fn place_embed_keeps_embeds_sorted_by_key_and_preserves_ties() {
        let mut scene = Scene::default();
        let o = CanvasPos::default();
        assert_eq!(scene.place_embed(test_embed(1, o.clone(), [10.0; 2], k(&[0x90]))), 0);
        assert_eq!(scene.place_embed(test_embed(2, o.clone(), [10.0; 2], k(&[0x70]))), 0);
        assert_eq!(scene.place_embed(test_embed(3, o.clone(), [10.0; 2], k(&[0x80]))), 1);
        assert_eq!(scene.place_embed(test_embed(4, o.clone(), [10.0; 2], k(&[0x80]))), 2);
        let ids: Vec<u32> = scene.embeds.iter().map(|e| e.id).collect();
        assert_eq!(ids, [2, 3, 4, 1]);

        let rebuilt = Scene::from_tiles(
            [],
            vec![
                test_embed(10, o.clone(), [10.0; 2], k(&[0x90])),
                test_embed(11, o.clone(), [10.0; 2], k(&[0x70])),
                test_embed(12, o, [10.0; 2], k(&[0x70])),
            ],
        );
        assert_eq!(rebuilt.embeds.iter().map(|e| e.id).collect::<Vec<_>>(), [11, 12, 10]);
        assert_eq!(rebuilt.highest_key(), k(&[0x90]));
        assert_eq!(rebuilt.lowest_key(), k(&[0x70]));
    }

    #[test]
    fn new_ink_takes_highest_key_and_starts_a_new_tile_also_after_reload() {
        let mut scene = Scene::default();
        let o = CanvasPos::default();
        scene.add(line(o.clone(), 10.0, 2.0));
        assert_eq!(scene.tiles().len(), 1);
        assert_eq!(scene.tiles()[0].order, OrderKey::default());

        let raised = k(&[0x81]);
        scene.place_embed(test_embed(1, o.clone(), [20.0; 2], raised.clone()));
        assert!(scene.has_ink_below(&raised));
        assert!(!scene.has_ink_at_or_above(&raised));

        scene.add(line(o.clone(), 10.0, 2.0));
        assert_eq!(scene.tiles().len(), 2);
        assert_eq!(scene.tiles()[1].order, raised);
        assert!(scene.has_ink_at_or_above(&raised));

        let mut reopened = scene.reloaded();
        assert_eq!(reopened.tiles().len(), 2);
        assert_eq!(reopened.tiles()[0].order, OrderKey::default());
        assert_eq!(reopened.tiles()[1].order, raised);

        let higher = k(&[0x82]);
        reopened.place_embed(test_embed(2, o.clone(), [20.0; 2], higher.clone()));
        reopened.add(line(o, 10.0, 2.0));
        assert_eq!(reopened.tiles().len(), 3);
        assert_eq!(reopened.tiles()[2].order, higher);
    }

    #[test]
    fn order_for_new_embed_uses_highest_touched_raised_embed_including_deep_zoom() {
        let mut scene = Scene::default();
        let o = CanvasPos::default();
        scene.place_embed(test_embed(1, o.clone(), [100.0, 100.0], k(&[0x82])));
        scene.place_embed(test_embed(2, o.shifted([10.0, 10.0]), [20.0, 20.0], k(&[0x85])));
        scene.place_embed(test_embed(3, o.shifted([300.0, 0.0]), [20.0, 20.0], k(&[0x90])));

        let miss = EmbedPlace::Pinned { origin: o.shifted([150.0, 0.0]), size: [20.0, 20.0], window: 340.0 };
        assert_eq!(scene.order_for_new_embed(&miss), OrderKey::default());

        let touch_low = EmbedPlace::Pinned { origin: o.shifted([50.0, 50.0]), size: [20.0, 20.0], window: 340.0 };
        assert_eq!(scene.order_for_new_embed(&touch_low), k(&[0x82]));

        let touch_both = EmbedPlace::Pinned { origin: o.shifted([15.0, 15.0]), size: [50.0, 50.0], window: 340.0 };
        assert_eq!(scene.order_for_new_embed(&touch_both), k(&[0x85]));

        let edge_only = EmbedPlace::Pinned { origin: o.shifted([100.0, 0.0]), size: [20.0, 20.0], window: 340.0 };
        assert_eq!(scene.order_for_new_embed(&edge_only), OrderKey::default());

        let deep_origin = o.shifted([15.0, 15.0]).at_level(100);
        let deep_touch = EmbedPlace::Pinned { origin: deep_origin, size: [1.0, 1.0], window: 340.0 };
        assert_eq!(scene.order_for_new_embed(&deep_touch), k(&[0x85]));

        let zero_size_far = EmbedPlace::Pinned {
            origin: CanvasPos { level: 200, ..CanvasPos::default() },
            size: [0.0, 0.0],
            window: 340.0,
        };
        assert_eq!(scene.order_for_new_embed(&zero_size_far), k(&[0x82]));

        let huge_origin = CanvasPos { level: -200, ..CanvasPos::default() };
        let huge_touch = EmbedPlace::Pinned { origin: huge_origin, size: [1.0, 1.0], window: 340.0 };
        assert_eq!(scene.order_for_new_embed(&huge_touch), k(&[0x90]));
    }

    #[test]
    fn clone_selected_strokes_takes_highest_key() {
        let mut scene = Scene::default();
        let o = CanvasPos::default();
        scene.add(line(o.clone(), 10.0, 2.0));
        let raised = k(&[0x84]);
        scene.place_embed(test_embed(1, o.shifted([200.0, 0.0]), [20.0; 2], raised.clone()));
        let (changes, new_sel) = scene.clone_selected_strokes(&[(0, 0)], &Camera::default(), [10.0, 10.0]);
        assert!(!changes.is_empty());
        assert_eq!(new_sel.len(), 1);
        assert_eq!(scene.tiles()[new_sel[0].0].order, raised);
    }

    #[test]
    fn highest_key_tracks_top_ink_and_last_embed_across_tiles_and_reload() {
        let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF00_0000 };
        let stroke = |group| TileStroke::new(style, group, vec![Point { x: 0.0, y: 0.0, width: 2.0 }, Point { x: 5.0, y: 0.0, width: 2.0 }].into(), [0.0; 2], 1.0);
        let o = CanvasPos::default();
        let mut scene = Scene::from_tiles([(o.clone(), k(&[0x83]), vec![stroke(1)]), (o.clone(), k(&[0x80]), vec![stroke(2)])], Vec::new());
        assert_eq!(scene.highest_key(), k(&[0x83]));
        assert_eq!(scene.highest_ink_key(), Some(&k(&[0x83])));

        scene.place_embed(test_embed(1, o.clone(), [20.0; 2], k(&[0x85])));
        assert_eq!(scene.highest_key(), k(&[0x85]));

        scene.add(line(o.clone(), 10.0, 2.0));
        assert_eq!(scene.highest_ink_key(), Some(&k(&[0x85])));
        assert_eq!(scene.tiles().last().unwrap().order, k(&[0x85]));

        let mut reopened = scene.reloaded();
        assert_eq!(reopened.highest_key(), k(&[0x85]));
        assert_eq!(reopened.highest_ink_key(), Some(&k(&[0x85])));

        reopened.place_embed(test_embed(2, o, [20.0; 2], k(&[0x87])));
        let (_, new_sel) = reopened.clone_selected_strokes(&[(0, 0)], &Camera::default(), [10.0, 10.0]);
        assert_eq!(reopened.highest_ink_key(), Some(&k(&[0x87])));
        assert_eq!(reopened.tiles()[new_sel[0].0].order, k(&[0x87]));
    }

    #[test]
    fn shields_protect_hidden_ink_in_erase_pick_and_select_with_deep_zoom_and_out_of_order_tiles() {
        let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF00_0000 };
        let seg = |x0: f32, y: f32, x1: f32, group: u32| TileStroke::new(
            style,
            group,
            vec![Point { x: x0, y, width: 4.0 }, Point { x: x1, y, width: 4.0 }].into(),
            [0.0; 2],
            1.0,
        );
        let o = CanvasPos::default();
        let mut text_embed = test_embed(2, o.shifted([-50.0, 80.0]), [100.0, 40.0], k(&[0x82]));
        text_embed.content = crate::embed::EmbedContent::Text(Arc::new(crate::embed::TextEmbed::new("hi".into(), 0xFF00_0000, 16.0, 0.0)));
        let embeds = vec![
            test_embed(1, o.shifted([-40.0, -30.0]), [80.0, 60.0], k(&[0x81])),
            text_embed,
        ];
        let tiles = vec![
            (o.clone(), k(&[0x80]), vec![seg(-20.0, 0.0, 20.0, 1), seg(-60.0, 15.0, 60.0, 2), seg(-20.0, 100.0, 20.0, 3)]),
            (o.clone(), k(&[0x81]), vec![seg(-20.0, 0.0, 20.0, 4)]),
            (o.clone(), k(&[0x7F]), vec![seg(-20.0, 0.0, 20.0, 5)]),
        ];
        let scene = Scene::from_tiles(tiles, embeds);
        let cam = Camera::default();
        let vp = [800.0, 600.0];

        assert_eq!(scene.pick_at(&cam, vp, [400.0, 300.0], 8.0), Some((1, 0)));
        assert_eq!(scene.pick_at(&cam, vp, [400.0, 400.0], 8.0), Some((0, 2)));
        assert_eq!(scene.pick_at(&cam, vp, [363.0, 315.0], 8.0), None);
        assert_eq!(scene.pick_at(&cam, vp, [352.0, 315.0], 8.0), Some((0, 1)));

        let mut hidden_only = Scene::from_tiles(
            [(o.clone(), k(&[0x80]), vec![seg(-20.0, 0.0, 20.0, 1)])],
            vec![test_embed(1, o.shifted([-40.0, -30.0]), [80.0, 60.0], k(&[0x81]))],
        );
        assert_eq!(hidden_only.pick_at(&cam, vp, [400.0, 300.0], 8.0), None);
        let mut ch = Vec::new();
        hidden_only.erase(&cam, vp, [[390.0, 300.0], [410.0, 300.0]], 8.0, EraseMode::Stroke, &mut ch);
        assert!(ch.is_empty());
        hidden_only.erase(&cam, vp, [[390.0, 300.0], [410.0, 300.0]], 8.0, EraseMode::Part, &mut ch);
        assert!(ch.is_empty());

        let mut text_only = Scene::from_tiles(
            [(o.clone(), k(&[0x80]), vec![seg(-20.0, 0.0, 20.0, 1)])],
            vec![{
                let mut e = test_embed(1, o.shifted([-40.0, -30.0]), [80.0, 60.0], k(&[0x81]));
                e.content = crate::embed::EmbedContent::Text(Arc::new(crate::embed::TextEmbed::new("hi".into(), 0xFF00_0000, 16.0, 0.0)));
                e
            }],
        );
        assert_eq!(text_only.pick_at(&cam, vp, [400.0, 300.0], 8.0), Some((0, 0)));
        text_only.erase(&cam, vp, [[390.0, 300.0], [410.0, 300.0]], 8.0, EraseMode::Part, &mut ch);
        assert!(!ch.is_empty());

        let box_all = [[200.0, 150.0], [600.0, 150.0], [600.0, 480.0], [200.0, 480.0]];
        let picked = scene.select(&cam, vp, &box_all);
        assert_eq!(picked, vec![(0, 1), (0, 2), (1, 0)]);

        let two_adjacent = Scene::from_tiles(
            [(o.clone(), k(&[0x80]), vec![seg(-40.0, 0.0, 40.0, 1)])],
            vec![
                test_embed(1, o.shifted([-50.0, -20.0]), [50.0, 40.0], k(&[0x81])),
                test_embed(2, o.shifted([0.0, -20.0]), [50.0, 40.0], k(&[0x81])),
            ],
        );
        assert_eq!(two_adjacent.select(&cam, vp, &box_all), vec![(0, 0)]);

        let deep_o = CanvasPos { level: 10, ..CanvasPos::default() };
        let deep_cam = Camera { pos: deep_o.clone(), view_level: 10, zoom: 1.0 };
        let mut deep_scene = Scene::from_tiles(
            [(deep_o.clone(), k(&[0x80]), vec![seg(-20.0, 0.0, 20.0, 1)])],
            vec![test_embed(1, deep_o.shifted([-40.0, -30.0]), [80.0, 60.0], k(&[0x81]))],
        );
        assert_eq!(deep_scene.pick_at(&deep_cam, vp, [400.0, 300.0], 8.0), None);
        assert!(deep_scene.select(&deep_cam, vp, &box_all).is_empty());
        ch.clear();
        deep_scene.erase(&deep_cam, vp, [[390.0, 300.0], [410.0, 300.0]], 8.0, EraseMode::Part, &mut ch);
        assert!(ch.is_empty());

        let mut huge_card_scene = Scene::from_tiles(
            [(deep_o.clone(), k(&[0x80]), vec![seg(-20.0, 0.0, 20.0, 1)])],
            vec![test_embed(1, o.shifted([-100.0, -100.0]), [200.0, 200.0], k(&[0x81]))],
        );
        assert_eq!(huge_card_scene.pick_at(&deep_cam, vp, [400.0, 300.0], 8.0), None);
        assert!(huge_card_scene.select(&deep_cam, vp, &box_all).is_empty());
        ch.clear();
        huge_card_scene.erase(&deep_cam, vp, [[390.0, 300.0], [410.0, 300.0]], 8.0, EraseMode::Stroke, &mut ch);
        assert!(ch.is_empty());

        let mut tiny_card_cam = Camera { pos: o.clone(), view_level: 0, zoom: 1.0 };
        tiny_card_cam.zoom_at(400.0, 300.0, 1_000_000.0, vp[0], vp[1]);
        let level1_o = CanvasPos { level: 1, ..CanvasPos::default() };
        let mut mixed_zoom = Scene::from_tiles(
            [(o.clone(), k(&[0x80]), vec![TileStroke::new(style, 1, vec![Point { x: -0.0001, y: 0.0, width: 0.00001 }, Point { x: 0.0001, y: 0.0, width: 0.00001 }].into(), [0.0; 2], 1.0)])],
            vec![test_embed(1, level1_o.shifted([-10.0, -10.0]), [20.0, 20.0], k(&[0x81]))],
        );
        assert_eq!(mixed_zoom.pick_at(&tiny_card_cam, vp, [400.0, 300.0], 8.0), None);
        assert!(mixed_zoom.select(&tiny_card_cam, vp, &box_all).is_empty());
        ch.clear();
        mixed_zoom.erase(&tiny_card_cam, vp, [[390.0, 300.0], [410.0, 300.0]], 8.0, EraseMode::Part, &mut ch);
        assert!(ch.is_empty());

        let tiny_zoomed_out = Scene::from_tiles(
            [(o.clone(), k(&[0x80]), vec![TileStroke::new(style, 1, vec![Point { x: -0.2, y: 0.0, width: 0.05 }, Point { x: 0.2, y: 0.0, width: 0.05 }].into(), [0.0; 2], 1.0)])],
            vec![test_embed(1, o.shifted([-0.4, -0.3]), [0.8, 0.6], k(&[0x81]))],
        );
        assert!(tiny_zoomed_out.select(&cam, vp, &box_all).is_empty());

        let unraised = Scene::from_tiles(
            [(o.clone(), OrderKey::default(), vec![seg(-20.0, 0.0, 20.0, 1)])],
            vec![test_embed(1, o.shifted([-40.0, -30.0]), [80.0, 60.0], OrderKey::default())],
        );
        assert_eq!(unraised.pick_at(&cam, vp, [400.0, 300.0], 8.0), Some((0, 0)));
        assert_eq!(unraised.select(&cam, vp, &box_all), vec![(0, 0)]);
    }

    #[test]
    fn settling_and_splitting_preserve_strokes_and_embed_positions() {
        let mut scene = Scene::default();
        for i in 0..4 {
            if i == 2 { scene.start_fresh_tile(); }
            scene.add(line(CanvasPos::default(), 20.0 + i as f32, 3.0));
        }
        scene.place_embed(test_embed(1, CanvasPos::default(), [50.0; 2], OrderKey::default()));
        scene.place_embed(test_embed(2, CanvasPos::default(), [50.0; 2], k(&[0x81])));
        let drawing = |scene: &Scene| scene.drawing_tiles().flat_map(|t| {
            let below = scene.embeds.partition_point(|e| e.order <= t.order);
            t.strokes.iter().map(move |s| (below, s.points().clone(), s.offset, s.style))
        }).collect::<Vec<_>>();
        let before = drawing(&scene);
        let minimap = |scene: &Scene| scene.minimap_strokes(&CanvasPos::default(), 0, 1.0, [-10.0, -10.0, 100.0, 100.0], 100);
        let map = minimap(&scene);
        assert_eq!(map.last().unwrap().group, 2);
        let fingerprint = scene.tiles()[1].fingerprint(2);
        let settled = scene.settle_order().unwrap();
        assert_ne!(fingerprint, scene.tiles()[1].fingerprint(2));
        assert_eq!(drawing(&scene), before);
        let key = crate::order::between(&scene.tiles()[0].order, &scene.tiles()[1].order).unwrap();
        let edits = scene.move_ink(&[(key, vec![(0, 1)])]);
        assert_eq!(drawing(&scene), before);
        assert_eq!(minimap(&scene), map);
        scene.apply_all(&edits, false);
        assert_eq!(drawing(&scene), before);
        let revision = scene.tiles()[1].revision;
        scene.apply_all(&settled, false);
        assert_ne!(scene.tiles()[1].revision, revision);
        assert_eq!(scene.tiles()[1].fingerprint(2), fingerprint);
        assert_eq!(scene.drawing_ids().collect::<Vec<_>>(), [0, 1, 2]);
        let revision = scene.tiles()[1].revision;
        scene.apply_all(&settled, true);
        assert_ne!(scene.tiles()[1].revision, revision);
        assert_eq!(scene.drawing_ids().collect::<Vec<_>>(), [0, 2, 1]);
    }

    #[test]
    fn apply_all_refs_borrows_iterators_refreshes_each_tile_once_and_keeps_snapshots() {
        let style = StrokeStyle::DEFAULT_PEN;
        let stroke = |group, y: f32| {
            TileStroke::new(
                style,
                group,
                vec![Point { x: 0.0, y, width: 2.0 }, Point { x: 10.0, y, width: 2.0 }].into(),
                [0.0; 2],
                1.0,
            )
        };
        let o0 = CanvasPos::default();
        let o1 = o0.shifted([10.0, 20.0]);
        let o2 = o1.shifted([5.0, -8.0]);
        let k0 = OrderKey::default();
        let k1 = k(&[0x70]);
        let k2 = k(&[0x60]);
        let mut scene = Scene::from_tiles(
            [
                (o0.clone(), k0.clone(), vec![stroke(1, 0.0), stroke(2, 10.0)]),
                (o0.clone(), k0.clone(), vec![stroke(3, 20.0), stroke(4, 30.0)]),
                (o0.clone(), k0.clone(), vec![stroke(5, 40.0)]),
            ],
            Vec::new(),
        );
        let state = |scene: &Scene| {
            let tiles = scene
                .tiles()
                .iter()
                .map(|t| {
                    let strokes = t.strokes.iter().map(|s| (s.group, s.offset.map(f32::to_bits))).collect::<Vec<_>>();
                    (t.origin.clone(), t.order.clone(), t.bounds.map(f32::to_bits), t.non_empty_strokes, strokes)
                })
                .collect::<Vec<_>>();
            (scene.drawing_ids().collect::<Vec<_>>(), tiles)
        };
        let before_snap = scene.clone();
        let before_state = state(&before_snap);
        let orig0 = scene.tiles()[0].strokes[0].clone();
        let tagged = [
            (1u8, Change::ReorderTile { tile: 1, before: k0.clone(), after: k1.clone() }),
            (2u8, Change::MoveTile { tile: 2, origins: Box::new((o0.clone(), o2.clone())) }),
            (1u8, Change::Splice { tile: 0, index: 0, removed: vec![], inserted: vec![stroke(10, 5.0)] }),
            (1u8, Change::MoveTile { tile: 2, origins: Box::new((o0.clone(), o1.clone())) }),
            (1u8, Change::ReorderTile { tile: 1, before: k1, after: k2.clone() }),
            (1u8, Change::Splice { tile: 0, index: 1, removed: vec![orig0], inserted: vec![stroke(11, 8.0)] }),
            (1u8, Change::MoveTile { tile: 2, origins: Box::new((o1, o2.clone())) }),
        ];

        scene.refreshed_strokes = 0;
        scene.apply_all_refs(tagged.iter().filter(|(p, _)| *p == 1).map(|(_, c)| c), true);
        assert_eq!(scene.refreshed_strokes, scene.tiles()[0].strokes.len());
        assert_eq!(scene.tiles()[1].order, k2);
        assert_eq!(scene.tiles()[2].origin, o2);
        assert_eq!(scene.drawing_ids().collect::<Vec<_>>(), [1, 0, 2]);
        assert_eq!(scene.tiles()[0].strokes.iter().map(|s| s.group).collect::<Vec<_>>(), [10, 11, 2]);
        assert_eq!(state(&before_snap), before_state);
        let after_snap = scene.clone();
        let after_state = state(&after_snap);

        scene.refreshed_strokes = 0;
        scene.apply_all_refs(tagged.iter().filter(|(p, _)| *p == 1).map(|(_, c)| c), false);
        assert_eq!(scene.refreshed_strokes, scene.tiles()[0].strokes.len());
        assert_eq!(state(&scene), before_state);
        assert_eq!(state(&after_snap), after_state);

        let multi = vec![
            Change::Splice { tile: 0, index: 0, removed: vec![], inserted: vec![stroke(20, 1.0)] },
            Change::Splice { tile: 1, index: 0, removed: vec![], inserted: vec![stroke(21, 2.0)] },
            Change::Splice { tile: 0, index: 0, removed: vec![], inserted: vec![stroke(22, 3.0)] },
            Change::Splice { tile: 1, index: 0, removed: vec![], inserted: vec![stroke(23, 4.0)] },
        ];
        let before_multi = scene.clone();
        scene.refreshed_strokes = 0;
        scene.apply_all(&multi, true);
        assert!(Arc::ptr_eq(&scene.tiles()[2], &before_multi.tiles()[2]));
        assert_eq!(scene.refreshed_strokes, scene.tiles()[0].strokes.len() + scene.tiles()[1].strokes.len());
        let multi_state = state(&scene);
        scene.refreshed_strokes = 0;
        scene.apply_all(&multi, false);
        assert_eq!(scene.refreshed_strokes, scene.tiles()[0].strokes.len() + scene.tiles()[1].strokes.len());
        assert_eq!(state(&scene), before_state);
        scene.apply_all(&multi, true);
        assert_eq!(state(&scene), multi_state);
    }
}
