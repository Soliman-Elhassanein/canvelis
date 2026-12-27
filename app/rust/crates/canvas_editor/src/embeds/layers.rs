use std::collections::HashSet;

use canvas_model::coords::{cell_scale, CanvasPos};
use canvas_model::embed::EmbedPlace;
use canvas_model::order::{self, OrderKey};
use canvas_model::scene::{embeds_touch, Scene};

use super::{LayerRoom, LayerStep};
use crate::history::EmbedChange;
use crate::session::Session;

type Stroke = (usize, usize);

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Layer {
    Ink(Stroke),
    Embed(usize),
}

impl Layer {
    fn key(self, scene: &Scene) -> &OrderKey {
        match self {
            Self::Ink((id, _)) => &scene.tiles()[id].order,
            Self::Embed(i) => &scene.embeds[i].order,
        }
    }

    fn bounds(self, scene: &Scene) -> (&CanvasPos, [f64; 4]) {
        match self {
            Self::Ink((id, i)) => {
                let tile = &scene.tiles()[id];
                (&tile.origin, tile.strokes[i].bounds.map(f64::from))
            }
            Self::Embed(i) => {
                let EmbedPlace::Pinned { origin, size, .. } = &scene.embeds[i].place else { unreachable!() };
                (origin, [0.0, 0.0, size[0], size[1]])
            }
        }
    }

    fn same_tile(a: &Self, b: &Self) -> bool {
        matches!((a, b), (Self::Ink((i, _)), Self::Ink((j, _))) if i == j)
    }

    fn tile_bounds(self, scene: &Scene) -> (&CanvasPos, Rect) {
        match self {
            Self::Ink((id, _)) => {
                let tile = &scene.tiles()[id];
                (&tile.origin, tile.bounds.map(f64::from))
            }
            Self::Embed(_) => self.bounds(scene),
        }
    }
}

type Rect = [f64; 4];
const EVERYWHERE: Rect = [-f64::INFINITY, -f64::INFINITY, f64::INFINITY, f64::INFINITY];

fn overlap(a: Rect, b: Rect) -> bool {
    a[0] <= b[2] && a[2] >= b[0] && a[1] <= b[3] && a[3] >= b[1]
}

#[derive(Clone, Copy)]
struct Projection {
    scale: f64,
    offset: [f64; 2],
}

impl Projection {
    fn apply(self, bounds: Rect) -> Rect {
        let rect = std::array::from_fn(|i| self.offset[i % 2] + bounds[i] * self.scale);
        if rect.iter().all(|x| x.is_finite()) { rect } else { EVERYWHERE }
    }
}

struct Candidates {
    start: usize,
    bounds: Vec<Rect>,
    view: Projection,
}

impl Candidates {
    fn project(scene: &Scene, target: Layer, chosen: &[Layer], start: usize) -> Option<Self> {
        let identity = Projection { scale: 1.0, offset: [0.0; 2] };
        if let (Layer::Embed(a), Layer::Embed(b)) = (target, chosen[0]) {
            return embeds_touch(&scene.embeds[a].place, &scene.embeds[b].place)
                .then(|| Self { start, bounds: vec![EVERYWHERE], view: identity });
        }
        let (a, outer) = target.tile_bounds(scene);
        let (b, inner) = chosen[0].tile_bounds(scene);
        let (mut view, mut source) = (identity, identity);
        if !std::ptr::eq(a, b) {
            let (from, to, projection) = if a.level > b.level { (a, b, &mut view) } else { (b, a, &mut source) };
            projection.scale = cell_scale(from.level, to.level, 1.0);
            projection.offset = from.relative_to(to, to.level, 1.0);
        }
        if !overlap(view.apply(outer), source.apply(inner)) { return None; }
        let bounds = chosen.iter().map(|item| source.apply(item.bounds(scene).1)).collect();
        Some(Self { start, bounds, view })
    }

    fn touches(&self, rect: Rect, before: usize, up: bool) -> bool {
        let cut = before.saturating_sub(self.start).min(self.bounds.len());
        let eligible = if up { &self.bounds[..cut] } else { &self.bounds[cut..] };
        let projected = self.view.apply(rect);
        eligible.iter().any(|&b| overlap(projected, b))
    }
}

fn neighbor(scene: &Scene, rest: &[Layer], chosen: &[Layer], before: &[usize], up: bool) -> Option<usize> {
    let mut tiles = rest.chunk_by(Layer::same_tile);
    let mut edge = if up { 0 } else { rest.len() };
    while let Some(tile) = if up { tiles.next() } else { tiles.next_back() } {
        let start = if up { edge } else { edge - tile.len() };
        let end = start + tile.len();
        edge = if up { end } else { start };
        let range = if up { 0..before[end - 1] } else { before[start]..chosen.len() };
        let mut cursor = range.start;
        let candidates: Vec<_> = chosen[range].chunk_by(Layer::same_tile).filter_map(|group| {
            let at = cursor;
            cursor += group.len();
            Candidates::project(scene, tile[0], group, at)
        }).collect();
        if candidates.is_empty() { continue; }
        let hit = |i: &usize| {
            let rect = rest[*i].bounds(scene).1;
            candidates.iter().any(|group| group.touches(rect, before[*i], up))
        };
        let mut indices = start..end;
        let found = if up { indices.find(hit) } else { indices.rfind(hit) };
        if found.is_some() { return found; }
    }
    None
}

struct Layers {
    chosen: Vec<Layer>,
    rest: Vec<Layer>,
    up: Option<usize>,
    down: Option<usize>,
}

impl Layers {
    fn new(scene: &Scene, strokes: &[Stroke], ids: &[u32]) -> Self {
        let mut selected: HashSet<_> = strokes.iter().copied().map(Layer::Ink)
            .chain(scene.embeds.iter().enumerate().filter(|(_, e)| ids.contains(&e.id)).map(|(i, _)| Layer::Embed(i))).collect();
        let mut chosen = Vec::new();
        let mut rest = Vec::new();
        let mut before = Vec::new();
        let mut visit = |layer: Layer| {
            if selected.remove(&layer) {
                chosen.push(layer);
            } else {
                before.push(chosen.len());
                rest.push(layer);
            }
        };
        let mut embeds = scene.embeds.iter().enumerate().peekable();
        for id in scene.drawing_ids() {
            let tile = &scene.tiles()[id];
            while let Some((i, _)) = embeds.next_if(|(_, e)| e.order <= tile.order) { visit(Layer::Embed(i)); }
            for i in 0..tile.strokes.len() { visit(Layer::Ink((id, i))); }
        }
        for (i, _) in embeds { visit(Layer::Embed(i)); }
        let up = neighbor(scene, &rest, &chosen, &before, true);
        let down = neighbor(scene, &rest, &chosen, &before, false);
        Self { chosen, rest, up, down }
    }

    fn gap(&self, step: LayerStep) -> Option<usize> {
        let runs = self.chosen.iter().any(|l| matches!(l, Layer::Embed(_)));
        let ink = |i| matches!(self.rest.get(i), Some(Layer::Ink(_)));
        match step {
            LayerStep::Top => self.up.map(|_| self.rest.len()),
            LayerStep::Bottom => self.down.map(|_| 0),
            LayerStep::Up => {
                let mut i = self.up?;
                if runs && ink(i) { while ink(i + 1) { i += 1; } }
                Some(i + 1)
            }
            LayerStep::Down => {
                let mut i = self.down?;
                if runs && ink(i) { while i > 0 && ink(i - 1) { i -= 1; } }
                Some(i)
            }
        }
    }
}

fn fresh(low: Option<&OrderKey>, high: Option<&OrderKey>) -> Option<OrderKey> {
    match (low, high) {
        (Some(a), Some(b)) => order::between(a, b),
        (Some(a), None) => order::after(a),
        (None, Some(b)) => order::before(b),
        (None, None) => Some(OrderKey::default()),
    }
}

impl Session {
    pub fn selection_layer_room(&self) -> LayerRoom {
        let selection = self.layer_selection();
        let Some(scene) = self.scene_by_id(selection.page_id()) else { return LayerRoom::default(); };
        if self.selection_count() == 0 { return LayerRoom::default(); }
        let layers = Layers::new(scene, selection.strokes(), selection.embeds());
        LayerRoom { above: layers.up.is_some(), below: layers.down.is_some() }
    }

    pub fn reorder_selection(&mut self, step: LayerStep) -> bool {
        let selection = self.layer_selection();
        let strokes = selection.strokes().clone();
        let ids = selection.embeds().to_vec();
        self.step_layers(selection.page_id(), &strokes, &ids, step)
    }

    pub(super) fn step_layers(&mut self, pid: u64, strokes: &[Stroke], ids: &[u32], step: LayerStep) -> bool {
        if !self.embeds_idle() || (strokes.is_empty() && ids.is_empty()) { return false; }
        let Some(scene) = self.scene_by_id(pid) else { return false; };
        let layers = Layers::new(scene, strokes, ids);
        let Some(at) = layers.gap(step) else { return false; };
        let mut scene = scene.clone();
        let ink = !strokes.is_empty();
        let mut edits = if ink {
            let Some(settled) = scene.settle_order() else { return false; };
            settled
        } else { vec![] };
        let (left, right) = layers.rest.split_at(at);
        let mut low = left.last().map(|l| l.key(&scene).clone());
        let mut high = right.first().map(|l| l.key(&scene).clone());
        let mut changes = Vec::new();
        let mut tail = Vec::new();
        if let (Some(Layer::Ink((a, _))), Some(Layer::Ink((b, _)))) = (left.last(), right.first()) {
            if a == b {
                for &layer in right {
                    let Layer::Ink(pair) = layer else { break; };
                    if pair.0 != *a { break; }
                    tail.push(pair);
                }
                high = right.get(tail.len()).map(|l| l.key(&scene).clone());
            }
        }
        if ink && low.is_some() && low == high {
            let start = left.partition_point(|l| Some(l.key(&scene)) < low.as_ref());
            let prev = left[..start].last().map(|l| l.key(&scene));
            let Some(key) = fresh(prev, high.as_ref()) else { return false; };
            for &layer in &left[start..] {
                let Layer::Embed(i) = layer else { return false; };
                let e = &mut scene.embeds[i];
                changes.push(EmbedChange::Reordered {
                    id: e.id, scene: Some(pid), from: i, to: i, before_order: e.order.clone(), after_order: key.clone(),
                });
                e.order = key.clone();
            }
            low = Some(key);
        }
        let mut runs = Vec::new();
        let mut moved = Vec::new();
        let mut embeds = Vec::new();
        let mut chosen = layers.chosen.iter().copied().peekable();
        while let Some(layer) = chosen.next() {
            let key = match (ink, step, left.last(), right.first()) {
                (false, LayerStep::Bottom, ..) => scene.lowest_key().min(OrderKey::default()),
                (false, LayerStep::Down, _, Some(Layer::Embed(i))) => scene.embeds[*i].order.clone(),
                (false, _, Some(Layer::Embed(i)), _) => scene.embeds[*i].order.clone(),
                (false, _, _, Some(next)) => next.key(&scene).clone(),
                _ => {
                    let Some(key) = fresh(low.as_ref(), high.as_ref()) else { return false; };
                    key
                }
            };
            low = Some(key.clone());
            match layer {
                Layer::Embed(i) => embeds.push((scene.embeds[i].id, key)),
                Layer::Ink(pair) => {
                    let mut run = vec![pair];
                    while let Some(Layer::Ink(next)) = chosen.next_if(|l| matches!(l, Layer::Ink((id, _)) if *id == pair.0)) {
                        run.push(next);
                    }
                    let tile = scene.tiles().len() + runs.len();
                    moved.extend((0..run.len()).map(|i| (tile, i)));
                    runs.push((key, run));
                }
            }
        }
        if !tail.is_empty() {
            let Some(key) = fresh(low.as_ref(), high.as_ref()) else { return false; };
            runs.push((key, tail));
        }
        let next = right.iter().find_map(|l| match l { Layer::Embed(i) => Some(scene.embeds[*i].id), _ => None });
        for (id, after_order) in embeds {
            let from = scene.embeds.iter().position(|e| e.id == id).unwrap();
            let mut embed = scene.embeds.remove(from);
            let before_order = std::mem::replace(&mut embed.order, after_order.clone());
            let to = scene.embeds.iter().position(|e| Some(e.id) == next).unwrap_or(scene.embeds.len());
            scene.embeds.insert(to, embed);
            changes.push(EmbedChange::Reordered { id, scene: Some(pid), from, to, before_order, after_order });
        }
        if ink {
            self.moved_ink(moved);
            edits.extend(scene.move_ink(&runs));
        }
        *self.scene_by_id_mut(pid).unwrap() = scene;
        self.record_edit(edits.into_iter().map(|c| (pid, c)).collect(), changes);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use canvas_model::scene::TileStroke;
    use canvas_model::stroke::{Point, StrokeStyle};

    #[test]
    fn nearest_hits_follow_the_chosen_strokes_across_tile_levels() {
        let stroke = |x| TileStroke::new(StrokeStyle::DEFAULT_PEN, 0, vec![
            Point { x, y: 0.0, width: 1.0 }, Point { x: x + 1.0, y: 0.0, width: 1.0 },
        ].into(), [0.0; 2], 1.0);
        let origin = CanvasPos::default();
        for level in [1, 80] {
            let deep = origin.shifted([20.0, 0.0]).at_level(level);
            let scene = Scene::from_tiles([
                (origin.clone(), OrderKey::default(), vec![stroke(20.0), stroke(10.0)]),
                (deep, OrderKey::default(), vec![stroke(0.0), stroke(5.0), stroke(0.0)]),
                (origin.clone(), OrderKey::default(), vec![stroke(10.0), stroke(20.0)]),
            ], vec![]);
            let middle = Layers::new(&scene, &[(1, 0), (1, 2)], &[]);
            assert_eq!((middle.down, middle.up), (Some(0), Some(4)));
            let outer = Layers::new(&scene, &[(0, 0), (2, 1)], &[]);
            assert_eq!((outer.down, outer.up), (Some(3), Some(1)));
            let split = Layers::new(&scene, &[(1, 0)], &[]);
            assert_eq!((split.down, split.up), (Some(0), Some(3)));
        }
    }
}
