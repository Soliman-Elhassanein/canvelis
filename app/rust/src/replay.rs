use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Weak};

use canvas_model::coords::{cell_scale, Camera, CanvasPos};
use canvas_model::document::DocumentSnapshot;
use canvas_model::embed::{EmbedContent, EmbedPlace};
use canvas_model::interaction::InteractionSnapshot;
use canvas_model::paper::PX_PER_MM;
use canvas_model::scene::{large_enough, Scene, TileData};
use canvas_model::shape::{Mesh, OutlinePrefix};
use canvas_model::stroke::BrushKind;
use canvas_render::ScenePlan;

use crate::api::{EmbedFrame, ReplayGroup, ReplayStroke};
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
        let mut bits = self.bits;
        std::iter::from_fn(move || {
            if bits == 0 { return None; }
            let i = bits.trailing_zeros() as usize;
            bits &= bits - 1;
            Some(self.first + i)
        })
    }
}

fn overlaps(a: [f64; 4], b: [f64; 4]) -> bool {
    (0..2).all(|j| a[j] <= b[j + 2] && a[j + 2] >= b[j])
}

#[derive(Default)]
struct InkIndex {
    cells: HashMap<[i64; 2], Vec<usize>>,
    wide: Vec<usize>,
    indexed: usize,
    candidates: Vec<usize>,
}

impl InkIndex {
    fn cells(origin: &CanvasPos, bounds: [f32; 4], reference: &CanvasPos) -> Option<impl Iterator<Item = [i64; 2]>> {
        let scale = cell_scale(origin.level, reference.level, 1.);
        let offset = origin.relative_to(reference, reference.level, 1.);
        let mut cells = [0; 4];
        for (i, value) in bounds.into_iter().enumerate() {
            let edge = f64::from(value) * scale;
            let at = offset[i % 2];
            if edge.abs().max(at.abs()) >= 1e12 || !edge.is_finite() || !at.is_finite() { return None; }
            let margin = if i < 2 { -1. } else { 1. };
            cells[i] = ((at + edge + margin + 128.) / 256.).floor() as i64;
        }
        let [l, t, r, b] = cells;
        if (r - l + 1).saturating_mul(b - t + 1) > 16 { return None; }
        Some((l..=r).flat_map(move |x| (t..=b).map(move |y| [x, y])))
    }

    fn near<'a>(&mut self, prior: &'a [Group], tile: &TileData) -> Vec<EarlierInk<'a>> {
        let Some(first) = prior.first() else { return vec![] };
        let reference = &first.tile.origin;
        for (id, group) in prior.iter().enumerate().skip(self.indexed) {
            if let Some(cells) = Self::cells(&group.tile.origin, group.bounds, reference) {
                for cell in cells { self.cells.entry(cell).or_default().push(id); }
            } else {
                self.wide.push(id);
            }
        }
        self.indexed = prior.len();
        self.candidates.clear();
        if let Some(cells) = Self::cells(&tile.origin, tile.bounds, reference) {
            self.candidates.extend_from_slice(&self.wide);
            for cell in cells {
                if let Some(ids) = self.cells.get(&cell) { self.candidates.extend_from_slice(ids); }
            }
            self.candidates.sort_unstable();
            self.candidates.dedup();
        } else {
            self.candidates.extend(0..prior.len());
        }
        self.candidates.iter().filter_map(|&i| EarlierInk::near(&prior[i], tile)).collect()
    }
}

struct EarlierInk<'a> {
    group: &'a Group,
    shift: [f64; 2],
    scale: f64,
    earlier_scale: f64,
    bounds: [f64; 4],
}

impl<'a> EarlierInk<'a> {
    fn near(group: &'a Group, tile: &TileData) -> Option<Self> {
        let origin = &group.tile.origin;
        let level = tile.origin.level.min(origin.level);
        let scale = cell_scale(tile.origin.level, level, 1.);
        let earlier_scale = cell_scale(origin.level, level, 1.);
        let shift = tile.origin.relative_to(origin, level, 1.);
        let bounds = group.bounds.map(|x| f64::from(x) * earlier_scale);
        let ink = Self { group, shift, scale, earlier_scale, bounds };
        overlaps(ink.bounds, ink.project(tile.bounds)).then_some(ink)
    }

    fn project(&self, bounds: [f32; 4]) -> [f64; 4] {
        std::array::from_fn(|j| self.shift[j % 2] + self.scale * f64::from(bounds[j]))
    }

    fn touches(&self, bounds: [f32; 4]) -> bool {
        let area = self.project(bounds);
        overlaps(self.bounds, area) && self.group.indices().any(|i| {
            overlaps(self.group.tile.strokes[i].bounds.map(|x| f64::from(x) * self.earlier_scale), area)
        })
    }
}

#[derive(Default)]
pub(crate) struct Replay {
    #[cfg(test)]
    candidates: usize,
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
        let scenes = std::iter::once((0, &document.scene, None)).chain(document.pages.iter().map(|p| {
            (p.id, &p.scene, Some([p.width_mm * PX_PER_MM, p.height_mm * PX_PER_MM]))
        }));
        let mut local = Vec::new();
        let mut pending = Vec::new();
        let mut replay_desk = false;
        for (page, scene, sheet) in scenes {
            if let Some([width, height]) = sheet {
                let linked = scene.tiles().iter().any(|tile| {
                    tile.strokes.iter().any(|stroke| stroke.time.is_some_and(|t| t.key == key))
                });
                replay_desk |= linked;
                if !replay_desk || (!linked && !scene.has_overflow_beyond_rect(width, height)) { continue; }
            }
            let mut omitted = Vec::new();
            let page_start = self.groups.len();
            let mut index = InkIndex::default();
            let mut cards = scene.embeds.iter().filter(|embed| match &embed.content {
                EmbedContent::Text(_) => true,
                EmbedContent::Image { asset_id } => !embed.damaged &&
                    document.assets.iter().any(|asset| asset.id == *asset_id && asset.see_through),
                _ => false,
            }).peekable();
            let mut raised = Vec::new();
            for id in scene.drawing_ids() {
                let tile = &scene.tiles()[id];
                let paper = sheet.map(|size| {
                    let offset = tile.origin.relative_to(&CanvasPos::default(), 0, 1.);
                    let scale = cell_scale(tile.origin.level, 0, 1.);
                    move |bounds: [f32; 4]| (0..2).any(|axis| {
                        offset[axis] + scale * f64::from(bounds[axis]) < 0. ||
                        offset[axis] + scale * f64::from(bounds[axis + 2]) > size[axis]
                    })
                });
                let prior = &self.groups[page_start..];
                while let Some(embed) = cards.next_if(|e| e.order <= tile.order) {
                    if !prior.is_empty() { raised.push(&embed.place); }
                }
                let mut earlier = None;
                local.clear();
                for (chunk, strokes) in tile.strokes.chunks(64).enumerate() {
                    let first = chunk * 64;
                    let mut bits = 0;
                    let mut bounds = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
                    for (i, stroke) in strokes.iter().enumerate() {
                        let linked = stroke.time.is_some_and(|t| t.key == key);
                        if !linked && !paper.as_ref().is_some_and(|outside| outside(stroke.bounds)) {
                            if prior.is_empty() && local.is_empty() { continue; }
                            let area = stroke.bounds.map(f64::from);
                            if !local.iter().rev().any(|&b| overlaps(b, area)) {
                                let nearby = earlier.get_or_insert_with(|| {
                                    let hits = index.near(prior, tile);
                                    #[cfg(test)]
                                    { self.candidates += index.candidates.len(); }
                                    hits
                                });
                                if !nearby.iter().any(|ink| ink.touches(stroke.bounds)) && !raised.iter().any(|place| {
                                    let EmbedPlace::Pinned { origin, size, .. } = place else { return false };
                                    let shift = origin.relative_to(&tile.origin, tile.origin.level, 1.);
                                    let scale = cell_scale(origin.level, tile.origin.level, 1.);
                                    overlaps(area, [shift[0], shift[1], shift[0] + scale * size[0], shift[1] + scale * size[1]])
                                }) { continue; }
                            }
                        }
                        omitted.push((id, first + i));
                        if interaction.selection_page == page && moving.contains(&(id, first + i)) { continue; }
                        local.push(stroke.bounds.map(f64::from));
                        bits |= 1 << i;
                        for axis in 0..2 {
                            bounds[axis] = bounds[axis].min(stroke.bounds[axis]);
                            bounds[axis + 2] = bounds[axis + 2].max(stroke.bounds[axis + 2]);
                        }
                    }
                    if bits != 0 {
                        let center = std::array::from_fn(|i| bounds[i].midpoint(bounds[i + 2]));
                        pending.push(Group { page, tile: tile.clone(), first, bits, bounds, center });
                    }
                }
                self.groups.append(&mut pending);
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
                cards_below: None, index: index as u32, page: group.page, revision: tile.revision.number(),
                first: group.first as u32, members: group.bits, x, y, scale,
            });
        }
        Some(shown.clone())
    }

    pub fn order_cards(&self, shown: &mut [ReplayGroup], page: u64, scene: &Scene, cards: &[EmbedFrame]) {
        if !cards.iter().any(|card| card.ink_from.is_some()) { return; }
        let mut below = 0;
        let mut embeds = scene.embeds.iter().peekable();
        for placed in shown.iter_mut().filter(|g| g.page == page) {
            let tile = &self.groups[placed.index as usize].tile;
            while let Some(embed) = embeds.next_if(|e| e.order <= tile.order) {
                if cards.get(below).is_some_and(|card| card.id == embed.id) { below += 1; }
            }
            placed.cards_below = (below < cards.len()).then_some(below as u32);
        }
    }

    pub fn paths(&mut self, index: u32, prefix: Option<(u32, u32)>) -> Vec<ReplayStroke> {
        let Some(group) = self.groups.get(index as usize) else { return vec![] };
        if prefix.is_none() { self.prefix = OutlinePrefix::default(); }
        let mut strokes = Vec::new();
        let mut position = 0;
        for i in group.indices() {
            let s = &group.tile.strokes[i];
            let fill = s.style.fill_color();
            let first = position;
            let outline = first + u32::from(fill.is_some());
            position = outline + 1;
            let time = s.time.filter(|t| Some(t.key) == self.key);
            if prefix.is_some_and(|(at, _)| time.is_none() || at < first || at > outline) { continue; }
            let offset = std::array::from_fn(|i| s.offset[i] - group.center[i]);
            let points = s.points();
            if let Some(color) = fill.filter(|_| prefix.is_none_or(|(at, _)| at == first)) {
                let mut mesh = Mesh::default();
                mesh.append_fill(points, offset, true);
                let end = time.map_or(0, |t| t.end);
                strokes.push(ReplayStroke {
                    start: end, end, color, highlight: false, count: u32::from(time.is_some()),
                    points: mesh.outline_points, contours: mesh.outline_counts, sample_offsets: None,
                });
            }
            if prefix.is_some_and(|(at, _)| at != outline) { continue; }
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
                start: time.map_or(0, |t| t.start), end: time.map_or(0, |t| t.end),
                color: s.style.color, highlight: s.style.kind == BrushKind::Highlight,
                sample_offsets: if time.is_some() && prefix.is_none() { s.sample_offsets.as_deref().map(<[u32]>::to_vec) } else { None },
                count: time.map_or(0, |_| points.len() as u32), points: mesh.outline_points, contours: mesh.outline_counts,
            });
        }
        strokes
    }
}

#[cfg(test)]
mod tests;
