//! The production tile producer: triangle meshes with outline contours, one per tile, and the
//! style runs that say how to paint them.

use canvas_model::shape::{Mesh, MeshMark};
use canvas_model::stroke::{BrushKind, StrokeStyle};
use canvas_render::{PlacedStroke, Placement, TileJob, TileProducer, Transform};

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

/// Builds `MeshTile`s. The scratch mesh holds one stroke before it is clipped to an exact view.
#[derive(Default)]
pub struct MeshProducer {
    stroke: Mesh,
}

impl TileProducer for MeshProducer {
    type Content = MeshTile;

    fn produce(&mut self, job: &TileJob<'_>) -> MeshTile {
        let mut tile = MeshTile::default();
        let mut last_group = None;
        for &i in job.strokes {
            let stroke = &job.tile.strokes[i];
            let mark = tile.mesh.mark();
            match job.placement {
                Placement::Centered { center } => {
                    tile.mesh.append_points(&stroke.points, [0, 1].map(|axis| stroke.offset[axis] - center[axis]));
                }
                Placement::Exact(view) => {
                    self.stroke.clear();
                    self.stroke.append_points(&stroke.points, stroke.offset);
                    view.append_clipped(&self.stroke, &mut tile.mesh);
                }
            }
            add_run(&mut tile.runs, &tile.mesh, stroke.style, last_group == Some(stroke.group), mark);
            last_group = Some(stroke.group);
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
