use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Weak};

use canvas_model::coords::{cell_scale, Camera};
use canvas_model::document::DocumentSnapshot;
use canvas_model::interaction::InteractionSnapshot;
use canvas_model::scene::{large_enough, TileData};
use canvas_model::shape::{Mesh, OutlinePrefix};
use canvas_model::stroke::BrushKind;
use canvas_render::ScenePlan;

use crate::api::{ReplayGroup, ReplayStroke};
use crate::frames::on_screen;

struct Group {
    page: u64,
    tile: Arc<TileData>,
    first: usize,
    bits: u64,
    bounds: [f32; 4],
    center: [f32; 2],
}

impl Group {
    fn indices(&self) -> impl Iterator<Item = usize> + '_ {
        (0..64).filter(|i| self.bits & (1 << i) != 0).map(|i| self.first + i)
    }
}

#[derive(Default)]
pub(crate) struct Replay {
    key: Option<u64>,
    document: Weak<DocumentSnapshot>,
    drag: Option<u64>,
    hidden: Arc<[(usize, usize)]>,
    selection_page: u64,
    groups: Vec<Group>,
    prefix: OutlinePrefix,
    viewport: [f64; 2],
    cameras: Vec<(u64, Camera)>,
    placements: Option<Vec<ReplayGroup>>,
}

impl Replay {
    pub fn update(&mut self, key: Option<u64>, document: &Arc<DocumentSnapshot>, interaction: &InteractionSnapshot)
        -> Option<HashMap<u64, Vec<(usize, usize)>>> {
        let drag = interaction.drag.as_ref().map(|d| d.id);
        if self.key == key && (key.is_none() || (self.document.ptr_eq(&Arc::downgrade(document))
            && self.drag == drag && self.selection_page == interaction.selection_page && self.hidden == interaction.hidden)) {
            return None;
        }
        self.key = key;
        self.document = Arc::downgrade(document);
        self.drag = drag;
        self.hidden = interaction.hidden.clone();
        self.selection_page = interaction.selection_page;
        self.groups.clear();
        self.placements = None;
        self.cameras.clear();
        self.prefix = OutlinePrefix::default();
        let mut hidden = HashMap::new();
        let Some(key) = key else { return Some(hidden) };
        let moving: HashSet<_> = interaction.hidden.iter().copied().collect();
        let scenes = std::iter::once((0, &document.scene)).chain(document.pages.iter().map(|p| (p.id, &p.scene)));
        for (page, scene) in scenes {
            let mut omitted = Vec::new();
            for id in scene.drawing_ids() {
                let tile = &scene.tiles()[id];
                for (chunk, strokes) in tile.strokes.chunks(64).enumerate() {
                    let first = chunk * 64;
                    let mut bits = 0;
                    let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
                    for (i, stroke) in strokes.iter().enumerate() {
                        if stroke.time.is_none_or(|t| t.key != key) { continue; }
                        omitted.push((id, first + i));
                        if interaction.selection_page == page && moving.contains(&(id, first + i)) { continue; }
                        bits |= 1 << i;
                        for axis in 0..2 {
                            bounds[axis] = bounds[axis].min(stroke.bounds[axis]);
                            bounds[axis + 2] = bounds[axis + 2].max(stroke.bounds[axis + 2]);
                        }
                    }
                    if bits != 0 {
                        let center = std::array::from_fn(|i| bounds[i].midpoint(bounds[i + 2]));
                        self.groups.push(Group { page, tile: tile.clone(), first, bits, bounds, center });
                    }
                }
            }
            if !omitted.is_empty() { hidden.insert(page, omitted); }
        }
        Some(hidden)
    }

    pub fn visible<C>(&mut self, scenes: &[ScenePlan<C>], [w, h]: [f64; 2]) -> Option<Vec<ReplayGroup>> {
        self.key?;
        if let Some(shown) = &self.placements {
            if self.viewport == [w, h] && self.cameras.len() == scenes.len()
                && self.cameras.iter().zip(scenes).all(|((page, cam), scene)| *page == scene.page && *cam == scene.camera)
            {
                return Some(shown.clone());
            }
        }
        self.viewport = [w, h];
        self.cameras.clear();
        self.cameras.extend(scenes.iter().map(|s| (s.page, s.camera.clone())));
        let shown = self.placements.get_or_insert_default();
        shown.clear();
        for (index, group) in self.groups.iter().enumerate() {
            let Some(scene) = scenes.iter().find(|s| s.page == group.page) else { continue };
            let cam = &scene.camera;
            let tile = &group.tile;
            let scale = cell_scale(tile.origin.level, cam.view_level, cam.zoom);
            if !scale.is_finite() || !large_enough(group.bounds, scale) { continue; }
            let origin = tile.origin.shifted_from_level(group.center.map(f64::from), tile.origin.level);
            let [x, y] = cam.canvas_to_screen(&origin, w, h);
            let bounds = std::array::from_fn(|i| group.bounds[i] - group.center[i % 2]);
            if !on_screen(bounds, [x, y], scale, w, h) { continue; }
            shown.push(ReplayGroup {
                index: index as u32, page: group.page, revision: tile.revision.number(),
                first: group.first as u32, members: group.bits, x, y, scale,
            });
        }
        Some(shown.clone())
    }

    pub fn paths(&mut self, index: u32, prefix: Option<(u32, u32)>) -> Vec<ReplayStroke> {
        let Some(group) = self.groups.get(index as usize) else { return vec![] };
        if prefix.is_none() { self.prefix = OutlinePrefix::default(); }
        let mut strokes = Vec::new();
        for (position, i) in group.indices().enumerate() {
            if prefix.is_some_and(|(at, _)| at as usize != position) { continue; }
            let s = &group.tile.strokes[i];
            let Some(time) = s.time else { continue };
            let offset = std::array::from_fn(|i| s.offset[i] - group.center[i]);
            let points = s.points();
            let count = prefix.map_or(points.len(), |(_, n)| points.len().min(n as usize));
            let mesh = if prefix.is_some() && count < points.len() && s.style.dash.is_none() {
                self.prefix.outline(points, count, offset)
            } else {
                if prefix.is_some() { self.prefix = OutlinePrefix::default(); }
                let mut mesh = Mesh::default();
                mesh.append_ink(&points[..count], offset, s.style.dash, true);
                mesh
            };
            strokes.push(ReplayStroke {
                start: time.start, end: time.end, color: s.style.color, highlight: s.style.kind == BrushKind::Highlight,
                count: points.len() as u32, points: mesh.outline_points, contours: mesh.outline_counts,
            });
        }
        strokes
    }
}

#[cfg(test)]
mod tests;
