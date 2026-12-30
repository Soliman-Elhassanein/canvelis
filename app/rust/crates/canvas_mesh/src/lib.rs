use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Weak};

use canvas_model::dash::Dash;
use canvas_model::exact::ExactView;
use canvas_model::scene::{TileData, TileRevision, TileStroke};
use canvas_model::shape::{Mesh, MeshMark};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};
use canvas_render::{PlacedStroke, Placement, TileJob, TileProducer, Transform};

const MAX_CACHED_STROKE_MESHES: usize = 16_384;
const MAX_SHARED_STROKE_MESH_BYTES: usize = 16 * 1024 * 1024;
const MAX_SINGLE_STROKE_MESH_BYTES: usize = 256 * 1024;
const MAX_CACHED_MESH_TILES: usize = 64;
const MAX_CACHED_TILE_MESH_BYTES: usize = 16 * 1024 * 1024;
const MAX_SINGLE_TILE_MESH_BYTES: usize = 2 * 1024 * 1024;
const MAX_WORKERS: usize = 8;
const MIN_POINTS_PER_WORKER: usize = 4096;
const MAX_SHARED_BATCH_POINTS: usize = MAX_WORKERS * MIN_POINTS_PER_WORKER;
const FLOATING_PARTS: usize = 32;

fn mesh_bytes(mesh: &Mesh) -> usize {
    mesh.vertices.capacity() * std::mem::size_of::<f32>()
        + mesh.indices.capacity() * std::mem::size_of::<u32>()
        + mesh.outline_points.capacity() * std::mem::size_of::<f32>()
        + mesh.outline_counts.capacity() * std::mem::size_of::<u32>()
}

fn tile_mesh_bytes(tile: &MeshTile) -> usize {
    mesh_bytes(&tile.mesh)
        + tile.runs.capacity() * std::mem::size_of::<StyleRun>()
        + tile
            .runs
            .iter()
            .map(|r| r.bounds.capacity() * std::mem::size_of::<f32>())
            .sum::<usize>()
}

#[derive(Clone, Debug, PartialEq)]
pub struct StyleRun {
    pub color: u32,
    pub is_highlighter: bool,
    pub index_start: u32,
    pub index_count: u32,
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
    pub bounds: Vec<f32>,
}

pub fn add_run(runs: &mut Vec<StyleRun>, mesh: &Mesh, style: StrokeStyle, same_stroke: bool, mark: MeshMark) {
    add_run_range(runs, mesh, style, same_stroke, mark, mesh.mark());
}

fn add_run_range(runs: &mut Vec<StyleRun>, mesh: &Mesh, style: StrokeStyle, same_stroke: bool, mark: MeshMark, end: MeshMark) {
    let index_count = end.index_start - mark.index_start;
    let outline_count = end.outline_start - mark.outline_start;
    if index_count == 0 && outline_count == 0 { return; }
    let is_highlighter = style.kind == BrushKind::Highlight;
    let mut bounds = Vec::new();
    if is_highlighter {
        let mut b = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        let corners = &mesh.vertices[mark.vertex_start * 2..end.vertex_start * 2];
        let edge = &mesh.outline_points[mark.outline_point_start..end.outline_point_start];
        for v in corners.as_chunks::<2>().0.iter().chain(edge.as_chunks::<2>().0) {
            b = [b[0].min(v[0]), b[1].min(v[1]), b[2].max(v[0]), b[3].max(v[1])];
        }
        bounds = b.to_vec();
    }
    join_run(runs, StyleRun {
        color: style.color,
        is_highlighter,
        index_start: mark.index_start as u32,
        index_count: index_count as u32,
        outline_start: mark.outline_start as u32,
        outline_count: outline_count as u32,
        outline_point_start: mark.outline_point_start as u32,
        bounds,
    }, same_stroke);
}

fn join_run(runs: &mut Vec<StyleRun>, run: StyleRun, same_stroke: bool) {
    if let Some(last) = runs.last_mut() {
        if last.color == run.color && last.is_highlighter == run.is_highlighter && (!run.is_highlighter || same_stroke) {
            last.index_count += run.index_count;
            last.outline_count += run.outline_count;
            for axis in 0..run.bounds.len().min(2) {
                last.bounds[axis] = last.bounds[axis].min(run.bounds[axis]);
                last.bounds[axis + 2] = last.bounds[axis + 2].max(run.bounds[axis + 2]);
            }
            return;
        }
    }
    runs.push(run);
}

#[derive(Clone, Debug, Default)]
pub struct MeshTile {
    pub mesh: Mesh,
    pub runs: Vec<StyleRun>,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct DashStamp {
    phase: u64,
    solid_from: Option<u32>,
    fitted: bool,
}

fn dash_stamp(dash: Option<Dash>) -> Option<DashStamp> {
    dash.map(|d| DashStamp {
        phase: d.phase.to_bits(),
        solid_from: d.solid_from,
        fitted: d.fitted,
    })
}

fn same_arc(weak: &Weak<[Point]>, len: usize, arc: &Arc<[Point]>) -> bool {
    len == arc.len() && weak.upgrade().is_some_and(|w| Arc::ptr_eq(&w, arc))
}

struct ExactPlacement {
    view: ExactView,
    strokes: Box<[usize]>,
}

#[derive(Clone)]
struct StrokeStamp {
    end: MeshMark,
    points: Weak<[Point]>,
    len: usize,
    shared_source: bool,
    linear: [u64; 4],
    translate: [u64; 2],
    width_scale: u64,
    offset: [u32; 2],
    color: u32,
    kind: BrushKind,
    dash: Option<DashStamp>,
    group: u32,
}

impl StrokeStamp {
    fn of(stroke: &TileStroke, end: MeshMark) -> Option<Self> {
        if stroke.style.fill_opacity != 0 { return None; }
        let shared = stroke.shared_points();
        let shared_source = shared.has_shared_source();
        let (root, aff) = shared.conformal_root()?;
        if (shared_source && root.len() < 2) || !aff.translate.iter().all(|v| v.is_finite()) {
            return None;
        }
        Some(Self {
            end,
            points: Arc::downgrade(root),
            len: root.len(),
            shared_source,
            linear: aff.linear.map(f64::to_bits),
            translate: aff.translate.map(f64::to_bits),
            width_scale: aff.width_scale.to_bits(),
            offset: stroke.offset.map(f32::to_bits),
            color: stroke.style.color,
            kind: stroke.style.kind,
            dash: dash_stamp(stroke.style.dash),
            group: stroke.group,
        })
    }

    fn matches_geometry(&self, stroke: &TileStroke) -> bool {
        if stroke.style.fill_opacity != 0 || self.kind != stroke.style.kind
            || self.group != stroke.group
            || self.offset != stroke.offset.map(f32::to_bits)
            || self.dash != dash_stamp(stroke.style.dash)
        {
            return false;
        }
        let shared = stroke.shared_points();
        let shared_source = shared.has_shared_source();
        if self.shared_source != shared_source {
            return false;
        }
        let Some((root, aff)) = shared.conformal_root() else {
            return false;
        };
        if (shared_source && root.len() < 2) || !aff.translate.iter().all(|v| v.is_finite()) {
            return false;
        }
        self.linear == aff.linear.map(f64::to_bits)
            && self.translate == aff.translate.map(f64::to_bits)
            && self.width_scale == aff.width_scale.to_bits()
            && same_arc(&self.points, self.len, root)
    }
}

type StrokeKey = (usize, usize, Option<DashStamp>);

type Prepared<'a> = HashMap<StrokeKey, Option<&'a Mesh>>;

struct CachedStrokeMesh {
    points: Weak<[Point]>,
    mesh: Mesh,
    bytes: usize,
    used: std::cell::Cell<bool>,
}

struct CachedTile {
    last_used: u64,
    geometry_revision: TileRevision,
    center: [u32; 2],
    exact: Option<Box<ExactPlacement>>,
    stroke_count: usize,
    full_tile: bool,
    first_root: Weak<[Point]>,
    first_len: usize,
    stamps: Option<Vec<StrokeStamp>>,
    tile: MeshTile,
    bytes: usize,
}

impl CachedTile {
    fn is_alive(&self) -> bool {
        match &self.stamps {
            Some(stamps) => stamps.iter().all(|s| s.points.strong_count() > 0),
            None => self.first_root.strong_count() > 0,
        }
    }
}

struct CachedAdded {
    id: u64,
    center: [u32; 2],
    stamps: Vec<StrokeStamp>,
    tile: MeshTile,
    bytes: usize,
}

fn cached_tile_bytes(tile: &MeshTile, stamps_capacity: usize) -> usize {
    tile_mesh_bytes(tile) + stamps_capacity * std::mem::size_of::<StrokeStamp>()
}

fn is_full_sequential(job: &TileJob<'_>) -> bool {
    job.strokes.len() == job.tile.strokes.len()
        && job.strokes.iter().enumerate().all(|(pos, &idx)| pos == idx)
}

fn stamps_match(stamps: &[StrokeStamp], tile: &TileData, strokes: &[usize]) -> bool {
    stamps.len() <= strokes.len() && stamps.iter().zip(strokes).all(|(stamp, &i)| {
        let stroke = &tile.strokes[i];
        stamp.color == stroke.style.color && stamp.matches_geometry(stroke)
    })
}

fn recolor(tile: &mut MeshTile, stamps: &mut [StrokeStamp], job: &TileJob<'_>) {
    tile.runs.clear();
    let mut mark = Mesh::default().mark();
    let mut last_group = None;
    for (stamp, &i) in stamps.iter_mut().zip(job.strokes) {
        let stroke = &job.tile.strokes[i];
        stamp.color = stroke.style.color;
        let same = last_group == Some(stroke.group);
        add_run_range(&mut tile.runs, &tile.mesh, stroke.style, same, mark, stamp.end);
        mark = stamp.end;
        last_group = Some(stroke.group);
    }
}

fn merge_tile(base: &mut MeshTile, suffix: &MeshTile, first_same_stroke: bool) {
    let mark = base.mesh.append(&suffix.mesh);
    let mut same_stroke = first_same_stroke;
    for run in &suffix.runs {
        join_run(&mut base.runs, StyleRun {
            color: run.color,
            is_highlighter: run.is_highlighter,
            index_start: run.index_start + mark.index_start as u32,
            index_count: run.index_count,
            outline_start: run.outline_start + mark.outline_start as u32,
            outline_count: run.outline_count,
            outline_point_start: run.outline_point_start + mark.outline_point_start as u32,
            bounds: run.bounds.clone(),
        }, same_stroke);
        same_stroke = false;
    }
}

enum TileHit {
    Exact,
    Recolor,
    Append,
}

fn base_key(root: &Arc<[Point]>, dash: Option<Dash>) -> StrokeKey {
    (Arc::as_ptr(root) as *const Point as usize, root.len(), dash_stamp(dash))
}

fn stroke_base(root: &[Point], dash: Option<Dash>, outlines_only: bool) -> Mesh {
    let mut base = Mesh::default();
    base.append_ink(root, [0.0; 2], dash, outlines_only);
    base
}

fn shares_stroke_meshes(job: &TileJob<'_>) -> bool {
    job.strokes.iter().any(|&i| job.tile.strokes[i].shared_points().has_shared_source())
}

fn in_parallel<T: Send>(count: usize, points: usize, build: impl Fn(usize) -> T + Sync) -> Vec<T> {
    if count == 0 {
        return Vec::new();
    }
    let workers = std::thread::available_parallelism().map_or(1, usize::from)
        .min(count)
        .min(MAX_WORKERS)
        .min(points / MIN_POINTS_PER_WORKER);
    let next = AtomicUsize::new(0);
    let work = || {
        std::iter::from_fn(|| Some(next.fetch_add(1, Ordering::Relaxed)).filter(|&at| at < count))
            .map(|at| (at, build(at)))
            .collect::<Vec<_>>()
    };
    let mut built = std::thread::scope(|scope| {
        let others: Vec<_> = (1..workers).map(|_| scope.spawn(work)).collect();
        let mut built = work();
        for other in others {
            built.extend(other.join().expect("a mesh was not built"));
        }
        built
    });
    built.sort_unstable_by_key(|&(at, _)| at);
    built.into_iter().map(|(_, mesh)| mesh).collect()
}

fn append_fill(tile: &mut MeshTile, style: StrokeStyle, points: &[Point], offset: [f32; 2], outlines_only: bool) {
    if let Some(color) = style.fill_color() {
        let mark = tile.mesh.mark();
        tile.mesh.append_fill(points, offset, outlines_only);
        add_run(&mut tile.runs, &tile.mesh, StrokeStyle { color, ..StrokeStyle::DEFAULT_PEN }, false, mark);
    }
}

fn floating_part(strokes: &[PlacedStroke<'_>], outlines_only: bool) -> MeshTile {
    let mut tile = MeshTile::default();
    let mut last_group = None;
    for stroke in strokes {
        append_fill(&mut tile, stroke.style, stroke.points, [0.; 2], outlines_only);
        let mark = tile.mesh.mark();
        tile.mesh.append_ink(stroke.points, [0.0; 2], stroke.style.dash, outlines_only);
        add_run(&mut tile.runs, &tile.mesh, stroke.style, last_group == Some(stroke.group), mark);
        last_group = Some(stroke.group);
    }
    tile
}

#[derive(Default)]
pub struct MeshProducer {
    outlines_only: bool,
    stroke: Mesh,
    points: Vec<Point>,
    shared_meshes: HashMap<StrokeKey, CachedStrokeMesh>,
    shared_order: VecDeque<StrokeKey>,
    shared_mesh_bytes: usize,
    tile_meshes: HashMap<u64, CachedTile>,
    tile_access: u64,
    last_added: Option<CachedAdded>,
    tile_mesh_bytes: usize,
    #[cfg(test)]
    exact_hits: usize,
    #[cfg(test)]
    append_hits: usize,
    #[cfg(test)]
    added_hits: usize,
    #[cfg(test)]
    rebuilds: usize,
    #[cfg(test)]
    prepared_bases: usize,
}

impl MeshProducer {
    pub fn outlines_only() -> Self {
        Self { outlines_only: true, ..Default::default() }
    }

    pub fn cached_mesh_bytes(&self) -> (usize, usize) {
        (self.shared_mesh_bytes, self.tile_mesh_bytes)
    }

    fn prune_shared_meshes(&mut self, incoming: usize) {
        while self.shared_meshes.len() >= MAX_CACHED_STROKE_MESHES
            || self.shared_mesh_bytes.saturating_add(incoming) > MAX_SHARED_STROKE_MESH_BYTES
        {
            let key = self.shared_order.pop_front().expect("cached stroke");
            let entry = self.shared_meshes.get_mut(&key).expect("queued stroke");
            if entry.used.get() && entry.points.strong_count() > 0 {
                entry.used.set(false);
                self.shared_order.push_back(key);
            } else {
                self.shared_mesh_bytes -= entry.bytes;
                self.shared_meshes.remove(&key);
            }
        }
    }

    fn clear_last_added(&mut self) {
        if let Some(added) = self.last_added.take() {
            self.tile_mesh_bytes = self.tile_mesh_bytes.saturating_sub(added.bytes);
        }
    }

    fn take_last_added(&mut self, job: &TileJob<'_>, center: [u32; 2]) -> Option<MeshTile> {
        let hit = self.last_added.as_ref().is_some_and(|added| {
            added.id == job.id
                && added.center == center
                && added.stamps.len() == job.strokes.len()
                && stamps_match(&added.stamps, job.tile, job.strokes)
        });
        if !hit {
            return None;
        }
        let added = self.last_added.take().expect("checked above");
        self.tile_mesh_bytes = self.tile_mesh_bytes.saturating_sub(added.bytes);
        Some(added.tile)
    }

    fn store_last_added(&mut self, id: u64, center: [u32; 2], stamps: Vec<StrokeStamp>, tile: MeshTile) {
        self.clear_last_added();
        let bytes = cached_tile_bytes(&tile, stamps.capacity());
        if bytes <= MAX_SINGLE_TILE_MESH_BYTES
            && self.tile_mesh_bytes.saturating_add(bytes) <= MAX_CACHED_TILE_MESH_BYTES
        {
            self.tile_mesh_bytes = self.tile_mesh_bytes.saturating_add(bytes);
            self.last_added = Some(CachedAdded { id, center, stamps, tile, bytes });
        }
    }

    fn remove_tile_entry(&mut self, id: u64) -> Option<CachedTile> {
        let removed = self.tile_meshes.remove(&id)?;
        self.tile_mesh_bytes = self.tile_mesh_bytes.saturating_sub(removed.bytes);
        Some(removed)
    }

    fn cached_tile(&mut self, id: u64) -> MeshTile {
        let entry = self.tile_meshes.get_mut(&id).expect("checked above");
        self.tile_access = self.tile_access.wrapping_add(1);
        entry.last_used = self.tile_access;
        entry.tile.clone()
    }

    fn insert_tile_entry(&mut self, id: u64, mut entry: CachedTile) {
        self.remove_tile_entry(id);
        self.prune_tile_meshes(entry.bytes);
        self.tile_mesh_bytes = self.tile_mesh_bytes.saturating_add(entry.bytes);
        self.tile_access = self.tile_access.wrapping_add(1);
        entry.last_used = self.tile_access;
        self.tile_meshes.insert(id, entry);
    }

    fn prune_tile_meshes(&mut self, incoming: usize) {
        if self.tile_meshes.len() < MAX_CACHED_MESH_TILES
            && self.tile_mesh_bytes.saturating_add(incoming) <= MAX_CACHED_TILE_MESH_BYTES
        {
            return;
        }
        self.clear_last_added();
        let mut kept_bytes = 0usize;
        self.tile_meshes.retain(|_, entry| {
            if entry.is_alive() {
                kept_bytes = kept_bytes.saturating_add(entry.bytes);
                true
            } else {
                false
            }
        });
        self.tile_mesh_bytes = kept_bytes;
        while self.tile_meshes.len() >= MAX_CACHED_MESH_TILES
            || self.tile_mesh_bytes.saturating_add(incoming) > MAX_CACHED_TILE_MESH_BYTES
        {
            let (&oldest, _) = self.tile_meshes.iter().min_by_key(|(_, entry)| entry.last_used).expect("cached tile");
            self.remove_tile_entry(oldest);
        }
    }

    fn build_centered_strokes(
        &mut self,
        source: &TileData,
        strokes: &[usize],
        center: [f32; 2],
        initial_group: Option<u32>,
        prepared: Option<&Prepared<'_>>,
    ) -> (MeshTile, bool, Option<Vec<StrokeStamp>>) {
        let mut stamps = Some(Vec::with_capacity(strokes.len()));
        let mut tile = MeshTile::default();
        let mut last_group = initial_group;
        let mut first_same_stroke = false;
        for &i in strokes {
            let stroke = &source.strokes[i];
            if stroke.style.fill_opacity != 0 {
                let offset = [0, 1].map(|axis| stroke.offset[axis] - center[axis]);
                append_fill(&mut tile, stroke.style, stroke.points_in(&mut self.points), offset, self.outlines_only);
            }
            let mark = tile.mesh.mark();
            self.append_stroke_centered(&mut tile.mesh, stroke, center, prepared);
            if let Some(records) = &mut stamps {
                if let Some(stamp) = StrokeStamp::of(stroke, tile.mesh.mark()) {
                    records.push(stamp);
                } else {
                    stamps = None;
                }
            }
            let before = tile.runs.len();
            let same = last_group == Some(stroke.group);
            add_run(&mut tile.runs, &tile.mesh, stroke.style, same, mark);
            if before == 0 && !tile.runs.is_empty() {
                first_same_stroke = same;
            }
            last_group = Some(stroke.group);
        }
        (tile, first_same_stroke, stamps)
    }

    fn reuse_or_extend(&mut self, job: &TileJob<'_>) -> Option<MeshTile> {
        let center = match job.placement {
            Placement::Centered { center } => center,
            Placement::Exact(view) => {
                let entry = self.tile_meshes.get(&job.id)?;
                let exact = entry.exact.as_ref()?;
                return (entry.geometry_revision == job.tile.geometry_revision
                    && &exact.view == view
                    && exact.strokes.as_ref() == job.strokes
                    && stamps_match(entry.stamps.as_ref()?, job.tile, job.strokes))
                    .then(|| self.cached_tile(job.id));
            }
        };
        if job.strokes.is_empty() {
            return None;
        }
        let center_bits = center.map(f32::to_bits);
        if let Some(added) = self.take_last_added(job, center_bits) {
            #[cfg(test)]
            {
                self.added_hits += 1;
            }
            return Some(added);
        }
        let hit = self.tile_meshes.get(&job.id).and_then(|entry| {
            if entry.exact.is_some() || entry.center != center_bits {
                return None;
            }
            if let Some(stamps) = &entry.stamps {
                if job.strokes.len() != stamps.len() {
                    return stamps_match(stamps, job.tile, job.strokes).then_some(TileHit::Append);
                }
                let mut hit = TileHit::Exact;
                for (stamp, &i) in stamps.iter().zip(job.strokes) {
                    let stroke = &job.tile.strokes[i];
                    if !stamp.matches_geometry(stroke) {
                        return None;
                    }
                    if stamp.color != stroke.style.color {
                        hit = TileHit::Recolor;
                    }
                }
                Some(hit)
            } else if entry.geometry_revision != TileRevision::default()
                && entry.geometry_revision == job.tile.geometry_revision
                && entry.full_tile
                && is_full_sequential(job)
                && same_arc(&entry.first_root, entry.first_len, job.tile.strokes[0].shared_points().root())
            {
                Some(TileHit::Exact)
            } else {
                None
            }
        })?;
        match hit {
            TileHit::Exact => {
                #[cfg(test)]
                {
                    self.exact_hits += 1;
                }
                Some(self.cached_tile(job.id))
            }
            TileHit::Recolor => {
                let mut entry = self.remove_tile_entry(job.id).expect("checked above");
                let stamps = entry.stamps.as_mut().expect("recolor requires stamps");
                recolor(&mut entry.tile, stamps, job);
                entry.geometry_revision = job.tile.geometry_revision;
                entry.bytes = cached_tile_bytes(&entry.tile, stamps.capacity());
                Some(self.retain_or_return(job.id, entry))
            }
            TileHit::Append => {
                let mut entry = self.remove_tile_entry(job.id).expect("checked above");
                let prefix_len = entry.stamps.as_ref().expect("append requires stamps").len();
                let initial_group = Some(job.tile.strokes[job.strokes[prefix_len - 1]].group);
                let suffix_strokes = &job.strokes[prefix_len..];
                let (suffix_tile, first_same_stroke, suffix_stamps) =
                    self.build_centered_strokes(job.tile, suffix_strokes, center, initial_group, None);
                let base = entry.tile.mesh.mark();
                merge_tile(&mut entry.tile, &suffix_tile, first_same_stroke);
                match (&mut entry.stamps, &suffix_stamps) {
                    (Some(stamps), Some(added_stamps)) => {
                        stamps.extend(added_stamps.iter().cloned().map(|mut stamp| {
                            stamp.end.index_start += base.index_start;
                            stamp.end.vertex_start += base.vertex_start;
                            stamp.end.outline_start += base.outline_start;
                            stamp.end.outline_point_start += base.outline_point_start;
                            stamp
                        }));
                    }
                    _ => entry.stamps = None,
                }
                entry.geometry_revision = job.tile.geometry_revision;
                entry.stroke_count = job.strokes.len();
                entry.full_tile = is_full_sequential(job);
                entry.bytes = cached_tile_bytes(&entry.tile, entry.stamps.as_ref().map_or(0, Vec::capacity));
                #[cfg(test)]
                {
                    self.append_hits += 1;
                }
                let out = self.retain_or_return(job.id, entry);
                if let Some(stamps) = suffix_stamps {
                    self.store_last_added(job.id, center_bits, stamps, suffix_tile);
                } else {
                    self.clear_last_added();
                }
                Some(out)
            }
        }
    }

    fn retain_or_return(&mut self, id: u64, entry: CachedTile) -> MeshTile {
        if entry.bytes > MAX_SINGLE_TILE_MESH_BYTES {
            return entry.tile;
        }
        let out = entry.tile.clone();
        self.insert_tile_entry(id, entry);
        out
    }

    fn build(&mut self, job: &TileJob<'_>, prepared: Option<&Prepared<'_>>) -> (MeshTile, Option<Vec<StrokeStamp>>) {
        if let Placement::Centered { center } = job.placement {
            let (tile, _, stamps) = self.build_centered_strokes(job.tile, job.strokes, center, None, prepared);
            return (tile, stamps);
        }
        let Placement::Exact(view) = job.placement else { unreachable!() };
        let outlines_only = self.outlines_only
            && job.strokes.iter().all(|&i| job.tile.strokes[i].style.kind != BrushKind::Highlight);
        self.build_clipped(job, view, outlines_only)
    }

    fn build_clipped(&mut self, job: &TileJob<'_>, view: &ExactView, outlines_only: bool)
        -> (MeshTile, Option<Vec<StrokeStamp>>)
    {
        let mut tile = MeshTile::default();
        let mut last_group = None;
        for &i in job.strokes {
            let stroke = &job.tile.strokes[i];
            let points = stroke.points_in(&mut self.points);
            if let Some(color) = stroke.style.fill_color() {
                let mark = tile.mesh.mark();
                self.stroke.clear();
                self.stroke.append_fill(points, stroke.offset, outlines_only);
                view.append_clipped(&self.stroke, &mut tile.mesh);
                add_run(&mut tile.runs, &tile.mesh, StrokeStyle { color, ..StrokeStyle::DEFAULT_PEN }, false, mark);
            }
            let mark = tile.mesh.mark();
            self.stroke.clear();
            self.stroke.append_ink(points, stroke.offset, stroke.style.dash, outlines_only);
            view.append_clipped(&self.stroke, &mut tile.mesh);
            if outlines_only && tile.mesh.outline_counts.len() == mark.outline_start {
                self.stroke.clear();
                self.stroke.append_ink(points, stroke.offset, stroke.style.dash, false);
                view.append_clipped(&self.stroke, &mut tile.mesh);
                if tile.mesh.indices.len() > mark.index_start {
                    return self.build_clipped(job, view, false);
                }
            }
            add_run(&mut tile.runs, &tile.mesh, stroke.style, last_group == Some(stroke.group), mark);
            last_group = Some(stroke.group);
        }
        (tile, None)
    }

    fn keep_tile(&mut self, job: &TileJob<'_>, tile: &MeshTile, stamps: Option<Vec<StrokeStamp>>) {
        if job.strokes.is_empty() {
            return;
        }
        let (center, exact, stamps) = match job.placement {
            Placement::Centered { center } => (center, None, stamps),
            Placement::Exact(view) => {
                let Some(records) = job.strokes.iter()
                    .map(|&i| StrokeStamp::of(&job.tile.strokes[i], tile.mesh.mark()))
                    .collect::<Option<Vec<_>>>() else { return; };
                let exact = ExactPlacement { view: view.clone(), strokes: job.strokes.into() };
                ([0.0; 2], Some(Box::new(exact)), Some(records))
            }
        };
        if exact.is_none() && self.tile_meshes.get(&job.id).is_some_and(|existing| {
            existing.exact.is_none()
                && existing.geometry_revision != TileRevision::default()
                && existing.geometry_revision == job.tile.geometry_revision
                && existing.stroke_count > job.strokes.len()
        }) {
            return;
        }
        if self.last_added.as_ref().is_some_and(|added| added.id == job.id) {
            self.clear_last_added();
        }
        let stamps_cap = stamps.as_ref().map_or(0, Vec::capacity);
        let stored = tile.clone();
        let bytes = cached_tile_bytes(&stored, stamps_cap)
            + exact.as_ref().map_or(0, |key| std::mem::size_of::<ExactPlacement>() + std::mem::size_of_val(&*key.strokes));
        if bytes > MAX_SINGLE_TILE_MESH_BYTES {
            self.remove_tile_entry(job.id);
            return;
        }
        let first_root = job.tile.strokes[job.strokes[0]].shared_points().root();
        let entry = CachedTile {
            last_used: 0,
            geometry_revision: job.tile.geometry_revision,
            center: center.map(f32::to_bits),
            exact,
            stroke_count: job.strokes.len(),
            full_tile: is_full_sequential(job),
            first_root: Arc::downgrade(first_root),
            first_len: first_root.len(),
            stamps,
            tile: stored,
            bytes,
        };
        self.insert_tile_entry(job.id, entry);
    }

    fn cached_base(&self, key: StrokeKey, root: &Arc<[Point]>) -> Option<&Mesh> {
        let entry = self.shared_meshes.get(&key)?;
        entry.used.set(true);
        same_arc(&entry.points, key.1, root).then_some(&entry.mesh)
    }

    fn keep_base(&mut self, key: StrokeKey, root: &Arc<[Point]>, base: Mesh) {
        let bytes = mesh_bytes(&base);
        if bytes <= MAX_SINGLE_STROKE_MESH_BYTES {
            self.prune_shared_meshes(bytes);
            self.shared_mesh_bytes = self.shared_mesh_bytes.saturating_add(bytes);
            self.shared_order.push_back(key);
            self.shared_meshes.insert(key, CachedStrokeMesh {
                points: Arc::downgrade(root), mesh: base, bytes, used: false.into(),
            });
        }
    }

    fn append_stroke_centered(
        &mut self, out: &mut Mesh, stroke: &TileStroke, center: [f32; 2], prepared: Option<&Prepared<'_>>,
    ) {
        if let Some((root, aff)) = stroke.shared_points().conformal_root() {
            if root.len() >= 2 && stroke.shared_points().has_shared_source() {
                let det = aff.conformal_det().expect("conformal_root checked");
                let key = base_key(root, stroke.style.dash);
                let translate = [
                    aff.translate[0] + f64::from(stroke.offset[0] - center[0]),
                    aff.translate[1] + f64::from(stroke.offset[1] - center[1]),
                ];
                let cached = prepared.and_then(|bases| bases.get(&key).copied().flatten()).or_else(|| self.cached_base(key, root));
                if let Some(base) = cached {
                    out.append_transformed(base, aff.linear, translate, det < 0.0);
                } else {
                    let base = stroke_base(root, stroke.style.dash, self.outlines_only);
                    out.append_transformed(&base, aff.linear, translate, det < 0.0);
                    self.keep_base(key, root, base);
                }
                return;
            }
        }
        out.append_ink(
            stroke.points_in(&mut self.points),
            [0, 1].map(|axis| stroke.offset[axis] - center[axis]),
            stroke.style.dash, self.outlines_only,
        );
    }

    fn build_batch(
        &mut self, jobs: &[TileJob<'_>], batch: &[usize], shared_jobs: &[usize], points: usize, tiles: &mut [Option<MeshTile>],
    ) {
        if batch.len() == 1 && !shared_jobs.is_empty() {
            return;
        }
        let mut prepared = HashMap::new();
        let mut missing = Vec::new();
        let mut missing_points = 0;
        for &at in shared_jobs {
            let job = &jobs[at];
            for &i in job.strokes {
                let stroke = &job.tile.strokes[i];
                let shared = stroke.shared_points();
                if !shared.has_shared_source() {
                    continue;
                }
                let Some((root, _)) = shared.conformal_root() else { continue };
                let key = base_key(root, stroke.style.dash);
                if root.len() >= 2 {
                    prepared.entry(key).or_insert_with(|| {
                        let cached = self.cached_base(key, root);
                        if cached.is_none() {
                            missing_points += root.len();
                            missing.push((key, root, stroke.style.dash));
                        }
                        cached
                    });
                }
            }
        }
        let outlines_only = self.outlines_only;
        let bases = in_parallel(missing.len(), missing_points, |n| {
            let (_, root, dash) = missing[n];
            stroke_base(root, dash, outlines_only)
        });
        for ((key, _, _), mesh) in missing.iter().zip(&bases) {
            prepared.insert(*key, Some(mesh));
        }
        let built = in_parallel(batch.len(), points, |n| {
            Self { outlines_only, ..Self::default() }.build(&jobs[batch[n]], Some(&prepared))
        });
        #[cfg(test)]
        {
            self.rebuilds += batch.len();
            self.prepared_bases += bases.len();
        }
        for ((key, root, _), base) in missing.into_iter().zip(bases) {
            self.keep_base(key, root, base);
        }
        for (&at, (tile, stamps)) in batch.iter().zip(built) {
            self.keep_tile(&jobs[at], &tile, stamps);
            tiles[at] = Some(tile);
        }
    }
}

impl TileProducer for MeshProducer {
    type Content = MeshTile;

    fn produce(&mut self, job: &TileJob<'_>) -> MeshTile {
        if let Some(cached) = self.reuse_or_extend(job) {
            return cached;
        }
        #[cfg(test)]
        {
            self.rebuilds += 1;
        }
        let (tile, stamps) = self.build(job, None);
        self.keep_tile(job, &tile, stamps);
        tile
    }

    fn produce_all(&mut self, jobs: &[TileJob<'_>]) -> Vec<MeshTile> {
        let mut tiles: Vec<Option<MeshTile>> = jobs.iter().map(|job| self.reuse_or_extend(job)).collect();
        let mut batch = Vec::new();
        let mut points = 0;
        let mut shared_jobs = Vec::new();
        let mut shared_points = 0;
        for (at, job) in jobs.iter().enumerate() {
            if tiles[at].is_some() {
                continue;
            }
            let count = job.strokes.iter().map(|&i| job.tile.strokes[i].point_count()).sum::<usize>();
            if matches!(job.placement, Placement::Centered { .. }) && shares_stroke_meshes(job) {
                if count > MAX_SHARED_BATCH_POINTS {
                    continue;
                }
                if shared_points + count > MAX_SHARED_BATCH_POINTS {
                    self.build_batch(jobs, &batch, &shared_jobs, points, &mut tiles);
                    batch.clear();
                    shared_jobs.clear();
                    points = 0;
                    shared_points = 0;
                }
                shared_jobs.push(at);
                shared_points += count;
            }
            batch.push(at);
            points += count;
        }
        if !batch.is_empty() {
            self.build_batch(jobs, &batch, &shared_jobs, points, &mut tiles);
        }
        jobs.iter().zip(tiles).map(|(job, tile)| tile.unwrap_or_else(|| self.produce(job))).collect()
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], _pivot: [f64; 2]) -> MeshTile {
        let parts: Vec<_> = strokes.chunks(strokes.len().div_ceil(FLOATING_PARTS).max(1)).collect();
        let points = strokes.iter().map(|stroke| stroke.points.len()).sum();
        let built = in_parallel(parts.len(), points, |n| floating_part(parts[n], self.outlines_only));
        let mut whole = MeshTile::default();
        let mut last_group = None;
        for (part, strokes) in built.into_iter().zip(parts) {
            let mark = whole.mesh.append(&part.mesh);
            let mut same_stroke = last_group == Some(strokes[0].group);
            for run in part.runs {
                join_run(&mut whole.runs, StyleRun {
                    index_start: run.index_start + mark.index_start as u32,
                    outline_start: run.outline_start + mark.outline_start as u32,
                    outline_point_start: run.outline_point_start + mark.outline_point_start as u32,
                    ..run
                }, same_stroke);
                same_stroke = false;
            }
            last_group = strokes.last().map(|stroke| stroke.group);
        }
        whole
    }

    fn is_blank(&self, content: &MeshTile) -> bool {
        content.mesh.indices.is_empty() && content.mesh.outline_counts.is_empty()
    }

    fn clear(&mut self) {
        self.stroke.clear();
        self.points.clear();
        self.shared_meshes.clear();
        self.shared_order = VecDeque::new();
        self.shared_mesh_bytes = 0;
        self.tile_meshes.clear();
        self.last_added = None;
        self.tile_mesh_bytes = 0;
    }
}

pub fn triangles(mesh: &Mesh, t: Transform) -> impl Iterator<Item = [[f64; 2]; 3]> + '_ {
    let screen = move |i: u32| {
        let i = i as usize * 2;
        [(mesh.vertices[i] * t.scale + t.translate_x) as f64, (mesh.vertices[i + 1] * t.scale + t.translate_y) as f64]
    };
    mesh.indices.as_chunks::<3>().0.iter().map(move |tri| [screen(tri[0]), screen(tri[1]), screen(tri[2])])
}

#[cfg(test)]
mod tests;
