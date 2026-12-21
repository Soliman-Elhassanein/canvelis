//! The production tile producer: triangle meshes with outline contours, one per tile, and the
//! style runs that say how to paint them.

use std::collections::HashMap;
use std::sync::{Arc, Weak};

use canvas_model::shape::{Mesh, MeshMark};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};
use canvas_render::{PlacedStroke, Placement, TileJob, TileProducer, Transform};

const MAX_CACHED_STROKE_MESHES: usize = 16_384;
const MAX_SHARED_STROKE_MESH_BYTES: usize = 16 * 1024 * 1024;
const MAX_SINGLE_STROKE_MESH_BYTES: usize = 256 * 1024;
const MAX_CACHED_MESH_TILES: usize = 64;
const MAX_CACHED_TILE_MESH_BYTES: usize = 16 * 1024 * 1024;
const MAX_SINGLE_TILE_MESH_BYTES: usize = 2 * 1024 * 1024;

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
pub fn add_run(runs: &mut Vec<StyleRun>, mesh: &Mesh, style: StrokeStyle, same_stroke: bool, mark: MeshMark) {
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

/// A tile's mesh and how to paint it.
#[derive(Clone, Debug, Default)]
pub struct MeshTile {
    pub mesh: Mesh,
    pub runs: Vec<StyleRun>,
}

type TileMeshKey = (u64, canvas_model::scene::TileRevision, usize, u32, u32);
type CachedStrokeMesh = (Weak<[Point]>, Mesh, usize);
type CachedTileMesh = (Weak<[Point]>, MeshTile, usize);

#[derive(Default)]
pub struct MeshProducer {
    stroke: Mesh,
    points: Vec<Point>,
    shared_meshes: HashMap<(usize, usize), CachedStrokeMesh>,
    shared_mesh_bytes: usize,
    tile_meshes: HashMap<TileMeshKey, CachedTileMesh>,
    tile_mesh_bytes: usize,
}

impl MeshProducer {
    pub fn cached_mesh_bytes(&self) -> (usize, usize) {
        (self.shared_mesh_bytes, self.tile_mesh_bytes)
    }

    fn prune_shared_meshes(&mut self, incoming: usize) {
        if self.shared_meshes.len() < MAX_CACHED_STROKE_MESHES
            && self.shared_mesh_bytes.saturating_add(incoming) <= MAX_SHARED_STROKE_MESH_BYTES
        {
            return;
        }
        let mut kept_bytes = 0usize;
        self.shared_meshes.retain(|_, (w, _, bytes)| {
            if w.strong_count() > 0 {
                kept_bytes = kept_bytes.saturating_add(*bytes);
                true
            } else {
                false
            }
        });
        self.shared_mesh_bytes = kept_bytes;
        if self.shared_meshes.len() >= MAX_CACHED_STROKE_MESHES
            || self.shared_mesh_bytes.saturating_add(incoming) > MAX_SHARED_STROKE_MESH_BYTES
        {
            self.shared_meshes.clear();
            self.shared_mesh_bytes = 0;
        }
    }

    fn prune_tile_meshes(&mut self, incoming: usize) {
        if self.tile_meshes.len() < MAX_CACHED_MESH_TILES
            && self.tile_mesh_bytes.saturating_add(incoming) <= MAX_CACHED_TILE_MESH_BYTES
        {
            return;
        }
        let mut kept_bytes = 0usize;
        self.tile_meshes.retain(|_, (w, _, bytes)| {
            if w.strong_count() > 0 {
                kept_bytes = kept_bytes.saturating_add(*bytes);
                true
            } else {
                false
            }
        });
        self.tile_mesh_bytes = kept_bytes;
        if self.tile_meshes.len() >= MAX_CACHED_MESH_TILES
            || self.tile_mesh_bytes.saturating_add(incoming) > MAX_CACHED_TILE_MESH_BYTES
        {
            self.tile_meshes.clear();
            self.tile_mesh_bytes = 0;
        }
    }

    fn append_stroke_centered(&mut self, out: &mut Mesh, stroke: &canvas_model::scene::TileStroke, center: [f32; 2]) {
        if let Some((root, aff)) = stroke.shared_points().conformal_root() {
            if root.len() >= 2 && stroke.shared_points().has_shared_source() {
                let det = aff.conformal_det().expect("conformal_root checked");
                let key = (Arc::as_ptr(root) as *const Point as usize, root.len());
                let translate = [
                    aff.translate[0] + f64::from(stroke.offset[0] - center[0]),
                    aff.translate[1] + f64::from(stroke.offset[1] - center[1]),
                ];
                let hit = self
                    .shared_meshes
                    .get(&key)
                    .is_some_and(|(weak, _, _)| weak.upgrade().is_some_and(|w| Arc::ptr_eq(&w, root)));
                if hit {
                    let (_, cached, _) = self.shared_meshes.get(&key).expect("checked above");
                    out.append_transformed(cached, aff.linear, translate, det < 0.0);
                    return;
                }
                let mut base = Mesh::default();
                base.append_points(root, [0.0, 0.0]);
                out.append_transformed(&base, aff.linear, translate, det < 0.0);
                let bytes = mesh_bytes(&base);
                if bytes <= MAX_SINGLE_STROKE_MESH_BYTES {
                    if let Some((_, _, old_bytes)) = self.shared_meshes.remove(&key) {
                        self.shared_mesh_bytes = self.shared_mesh_bytes.saturating_sub(old_bytes);
                    }
                    self.prune_shared_meshes(bytes);
                    self.shared_mesh_bytes = self.shared_mesh_bytes.saturating_add(bytes);
                    self.shared_meshes.insert(key, (Arc::downgrade(root), base, bytes));
                }
                return;
            }
        }
        out.append_points(
            stroke.points_in(&mut self.points),
            [0, 1].map(|axis| stroke.offset[axis] - center[axis]),
        );
    }
}

impl TileProducer for MeshProducer {
    type Content = MeshTile;

    fn produce(&mut self, job: &TileJob<'_>) -> MeshTile {
        let tile_cache_key = match job.placement {
            Placement::Centered { center }
                if job.strokes.len() == job.tile.strokes.len() && !job.tile.strokes.is_empty() =>
            {
                Some((
                    (
                        job.id,
                        job.tile.geometry_revision,
                        job.tile.strokes.len(),
                        center[0].to_bits(),
                        center[1].to_bits(),
                    ),
                    job.tile.strokes[0].shared_points().root(),
                ))
            }
            _ => None,
        };
        if let Some((key, first_root)) = tile_cache_key {
            if let Some((weak, cached, _)) = self.tile_meshes.get(&key) {
                if weak.upgrade().is_some_and(|w| Arc::ptr_eq(&w, first_root)) {
                    return cached.clone();
                }
            }
        }
        let mut tile = MeshTile::default();
        let mut last_group = None;
        for &i in job.strokes {
            let stroke = &job.tile.strokes[i];
            let mark = tile.mesh.mark();
            match job.placement {
                Placement::Centered { center } => {
                    self.append_stroke_centered(&mut tile.mesh, stroke, center);
                }
                Placement::Exact(view) => {
                    self.stroke.clear();
                    self.stroke.append_points(stroke.points_in(&mut self.points), stroke.offset);
                    view.append_clipped(&self.stroke, &mut tile.mesh);
                }
            }
            add_run(&mut tile.runs, &tile.mesh, stroke.style, last_group == Some(stroke.group), mark);
            last_group = Some(stroke.group);
        }
        if let Some((key, first_root)) = tile_cache_key {
            let bytes = tile_mesh_bytes(&tile);
            if bytes <= MAX_SINGLE_TILE_MESH_BYTES {
                if let Some((_, _, old_bytes)) = self.tile_meshes.remove(&key) {
                    self.tile_mesh_bytes = self.tile_mesh_bytes.saturating_sub(old_bytes);
                }
                self.prune_tile_meshes(bytes);
                self.tile_mesh_bytes = self.tile_mesh_bytes.saturating_add(bytes);
                self.tile_meshes.insert(key, (Arc::downgrade(first_root), tile.clone(), bytes));
            }
        }
        tile
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], _pivot: [f64; 2]) -> MeshTile {
        let mut tile = MeshTile::default();
        let mut last_group = None;
        for stroke in strokes {
            let mark = tile.mesh.mark();
            tile.mesh.append_points(stroke.points, [0.0; 2]);
            add_run(&mut tile.runs, &tile.mesh, stroke.style, last_group == Some(stroke.group), mark);
            last_group = Some(stroke.group);
        }
        tile
    }

    fn is_blank(&self, content: &MeshTile) -> bool {
        content.mesh.indices.is_empty()
    }

    fn clear(&mut self) {
        self.stroke.clear();
        self.points.clear();
        self.shared_meshes.clear();
        self.shared_mesh_bytes = 0;
        self.tile_meshes.clear();
        self.tile_mesh_bytes = 0;
    }
}

/// The triangles of `mesh` on screen under `transform`.
pub fn triangles(mesh: &Mesh, t: Transform) -> impl Iterator<Item = [[f64; 2]; 3]> + '_ {
    let screen = move |i: u32| {
        let i = i as usize * 2;
        [(mesh.vertices[i] * t.scale + t.translate_x) as f64, (mesh.vertices[i + 1] * t.scale + t.translate_y) as f64]
    };
    mesh.indices.as_chunks::<3>().0.iter().map(move |tri| [screen(tri[0]), screen(tri[1]), screen(tri[2])])
}

#[cfg(test)]
mod tests;
