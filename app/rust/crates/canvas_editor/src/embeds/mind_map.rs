mod ink;

use std::sync::Arc;

use canvas_model::asset::sha256;
use canvas_model::coords::{CanvasPos, LEVEL_SCALE};
use canvas_model::document::Space;
use canvas_model::embed::{valid_size, EmbedContent, EmbedKind, EmbedPlace, MAX_IMAGES_PER_ADD};
use canvas_model::mind_map::{MapContent, MapEdit, MindMap, MAX_MAP_ITEMS};
use canvas_model::scene::{embeds_touch, tile_touches_embed};

use super::images::IntakeItem;
use super::web::valid_picture;
use crate::history::EmbedChange;
use crate::session::Session;

#[derive(Clone)]
pub struct MindMapPlace {
    page: u64,
    place: EmbedPlace,
    pub rect: [f64; 4],
}

const CLEAR_STEP: f64 = 24.;
const SEARCH_STEPS: i32 = 96;
const ROOT_INSET: f64 = 16.;
const MAX_PANEL_STARTS: usize = 32;

fn overlap([ax, ay, aw, ah]: [f64; 4], [bx, by, bw, bh]: [f64; 4]) -> bool {
    ax < bx + bw && bx < ax + aw && ay < by + bh && by < ay + ah
}

fn starts(wanted: f64, [low, last]: [f64; 2]) -> Vec<f64> {
    if last < low { return vec![]; }
    let first = wanted.clamp(low, last);
    let step = CLEAR_STEP.max((last - low) / f64::from(SEARCH_STEPS));
    let mut found = vec![first, low, last];
    found.extend((1..=SEARCH_STEPS).map(|i| first - f64::from(i) * step).take_while(|&at| at > low));
    found.extend((1..=SEARCH_STEPS).map(|i| first + f64::from(i) * step).take_while(|&at| at < last));
    found
}

fn panel_starts(panels: &[[f64; 4]], axis: usize, size: f64, [low, last]: [f64; 2]) -> Vec<f64> {
    let mut edges = Vec::new();
    for panel in panels {
        for at in [panel[axis] - size, panel[axis] + panel[axis + 2]] {
            if (low..=last).contains(&at) && !edges.contains(&at) {
                edges.push(at);
                if edges.len() == MAX_PANEL_STARTS { return edges; }
            }
        }
    }
    edges
}

impl Session {
    pub fn mind_map(&self, id: u32) -> Option<&Arc<MindMap>> {
        let (Some(pid), index) = self.find_embed(id)? else { return None; };
        let EmbedContent::MindMap(map) = &self.scene_by_id(pid)?.embeds[index].content else { return None; };
        Some(map)
    }

    pub fn add_mind_map(&mut self, name: &str, map: MindMap) -> Option<u32> {
        self.add_mind_map_at(name, map, None)
    }

    pub fn add_mind_map_at(&mut self, name: &str, map: MindMap, at: Option<[f64; 2]>) -> Option<u32> {
        let place = self.mind_map_place(&map, at)?;
        self.add_mind_map_in(name, map, place)
    }

    pub fn add_mind_map_in(&mut self, name: &str, map: MindMap, MindMapPlace { page, place, .. }: MindMapPlace) -> Option<u32> {
        if !map.asset_ids().is_empty() { return None; }
        self.insert_placed(page, "Mind map", name, EmbedContent::MindMap(Arc::new(map)), place)
    }

    pub fn mind_map_fits(&self, map: &MindMap, found: &MindMapPlace) -> bool {
        self.can_add_embeds([EmbedKind::MindMap]) && EmbedContent::MindMap(Arc::new(map.clone())).fits(&found.place)
    }

    pub fn mind_map_page(&self, found: &MindMapPlace) -> Option<usize> {
        Some(self.page_rect_by_id(found.page)?.0)
    }

    pub fn mind_map_covers(&self, MindMapPlace { page, place, .. }: &MindMapPlace) -> bool {
        self.scene_by_id(*page).is_some_and(|scene| {
            scene.embeds.iter().any(|embed| embeds_touch(place, &embed.place))
                || scene.tiles().iter().any(|tile| tile_touches_embed(tile, place))
        })
    }

    pub fn clear_mind_map_place(
        &self, map: &MindMap, [x, y, width, height]: [f64; 4], panels: &[[f64; 4]],
    ) -> Option<MindMapPlace> {
        let centred = self.mind_map_place(map, None)?;
        let ([left, top], [right, bottom]) = self.visible_page(centred.page)?;
        let across = [left.max(x), right.min(x + width)];
        let down = [top.max(y), bottom.min(y + height)];
        let [x, y, width, height] = centred.rect;
        let search = |horizontal, vertical, edges: bool| {
            let mut columns = starts(x, horizontal);
            let mut rows = starts(y, vertical);
            if columns.is_empty() || rows.is_empty() { return None; }
            let mut spots = Vec::new();
            if edges {
                let extra_rows = panel_starts(panels, 1, height, vertical);
                for &left in &columns {
                    spots.extend(extra_rows.iter().map(|&top| [left, top]));
                }
                columns = panel_starts(panels, 0, width, horizontal);
                rows.extend(extra_rows);
            }
            for left in columns {
                spots.extend(rows.iter().map(|&top| [left, top]));
            }
            spots.sort_by(|a, b| (a[0] - x).hypot(a[1] - y).total_cmp(&(b[0] - x).hypot(b[1] - y)));
            spots.into_iter().map(|[left, top]| [left, top, width, height])
                .filter(|&rect| !panels.iter().any(|&panel| overlap(rect, panel)))
                .filter_map(|rect| Some(MindMapPlace { page: centred.page, place: self.place_on_page(centred.page, rect)?, rect }))
                .find(|found| !self.mind_map_covers(found))
        };
        let full = ([across[0], across[1] - width], [down[0], down[1] - height]);
        if let Some(place) = search(full.0, full.1, false) {
            return Some(place);
        }
        let [rw, rh] = map.topic(map.root)?.size;
        let [l, t, r, b] = self.paper_edges(centred.page)?;
        let dx = (left + right) / 2. - x;
        let dy = (top + bottom) / 2. - y;
        let overflow = [[rw / 2., rh / 2.], [ROOT_INSET; 2]].map(|[mx, my]| {
            let horizontal = [(across[0] + mx - dx).max(l), (across[1] - mx - dx).min(r - width)];
            let vertical = [(down[0] + my - dy).max(t), (down[1] - my - dy).min(b - height)];
            (horizontal, vertical)
        });
        for (horizontal, vertical) in overflow {
            if let Some(place) = search(horizontal, vertical, false) {
                return Some(place);
            }
        }
        if !panels.is_empty() {
            for (horizontal, vertical) in [full, overflow[0], overflow[1]] {
                if let Some(place) = search(horizontal, vertical, true) {
                    return Some(place);
                }
            }
        }
        None
    }

    fn paper_edges(&self, page: u64) -> Option<[f64; 4]> {
        let Some((_, [l, t, r, b])) = self.page_rect_by_id(page) else {
            return matches!(self.document.space, Space::Infinite { .. })
                .then_some([f64::NEG_INFINITY, f64::NEG_INFINITY, f64::INFINITY, f64::INFINITY]);
        };
        let [w, h] = self.view.viewport;
        let project = |point| self.view.camera.canvas_to_screen(&CanvasPos::default().shifted(point), w, h);
        let ([l, t], [r, b]) = (project([l, t]), project([r, b]));
        Some([l, t, r, b])
    }

    fn visible_page(&self, page: u64) -> Option<([f64; 2], [f64; 2])> {
        let [w, h] = self.view.viewport;
        let [l, t, r, b] = self.paper_edges(page)?;
        let (l, t, r, b) = (l.max(0.0), t.max(0.0), r.min(w), b.min(h));
        (l < r && t < b).then_some(([l, t], [r, b]))
    }

    pub fn mind_map_place(&self, map: &MindMap, at: Option<[f64; 2]>) -> Option<MindMapPlace> {
        let [w, h] = self.view.viewport;
        if !valid_size([w, h]) || at.iter().flatten().any(|v| !v.is_finite()) { return None; }
        let [left, top, width, height] = map.geometry().ok()?.bounds;
        let [rw, rh] = map.topic(map.root)?.size;
        let center = at.unwrap_or([w / 2.0, h / 2.0]);
        let (page, [x, y]) = match self.document.space {
            Space::Infinite { .. } => (0, center),
            Space::Pages { .. } => {
                let pid = self.nearest_page(center)?;
                let ([l, t], [r, b]) = self.visible_page(pid)?;
                (pid, at.map_or([(l + r) / 2.0, (t + b) / 2.0], |[x, y]| [x.clamp(l, r), y.clamp(t, b)]))
            }
        };
        let rect = [x - rw / 2.0 + left, y - rh / 2.0 + top, width, height];
        Some(MindMapPlace { page, place: self.place_on_page(page, rect)?, rect })
    }

    pub fn edit_mind_map(
        &mut self, id: u32, expected: &Arc<MindMap>, edits: Vec<MapEdit>, images: &[IntakeItem],
    ) -> Option<u32> {
        if !self.embeds_idle() || edits.is_empty() || edits.len() > MAX_MAP_ITEMS || images.len() > MAX_IMAGES_PER_ADD
            || !Arc::ptr_eq(self.mind_map(id)?, expected)
        {
            return None;
        }
        self.with_staged_images(|session| session.apply_map_edits(id, expected, edits, images))
    }

    fn apply_map_edits(
        &mut self, id: u32, original: &MindMap, edits: Vec<MapEdit>, images: &[IntakeItem],
    ) -> Option<u32> {
        let mut map = original.clone();
        let known = original.asset_ids();
        let mut photos = images.iter();
        let mut imported = Vec::new();
        let mut focus = map.root;
        for mut edit in edits {
            if let MapEdit::Add { content, .. } | MapEdit::Replace { content, .. } = &mut edit {
                if let MapContent::Photo { asset_id, .. } = content {
                    if *asset_id == 0 {
                        let photo = photos.next()?;
                        if !valid_picture(photo) || sha256(&photo.bytes) != photo.sha256 { return None; }
                        *asset_id = self.register_asset_internal(photo, false).ok()?;
                        imported.push(*asset_id);
                    } else if !known.contains(asset_id) {
                        return None;
                    }
                }
            }
            focus = map.apply(edit).ok()?;
        }
        if photos.next().is_some() || map == *original { return None; }
        let ids = map.asset_ids();
        if imported.iter().any(|id| !ids.contains(id)) || ids.iter().any(|id| self.image_asset_info(*id).is_none())
            || (!imported.is_empty() && self.checked_images(Some(id), &ids).is_none())
        {
            return None;
        }
        let (scene, index) = self.find_embed(id)?;
        let embed = &mut self.embed_list_mut(scene)[index];
        let EmbedPlace::Pinned { origin, size, window } = &embed.place else { return None; };
        let old @ [left, top, ..] = original.geometry().ok()?.bounds;
        let [x, y, width, height] = map.geometry().ok()?.bounds;
        let mut scale = size[0] / window;
        let mut origin = origin.clone();
        if x != left || y != top {
            while scale < 1.0 && origin.level < 4000 {
                origin.refine(origin.level + 1);
                scale *= LEVEL_SCALE;
            }
        }
        let shift = [(x - left) * scale, (y - top) * scale];
        if !shift.iter().all(|v| v.is_finite()) { return None; }
        let place = if old == [x, y, width, height] {
            embed.place.clone()
        } else {
            EmbedPlace::Pinned { origin: origin.shifted(shift), size: [width * scale, height * scale], window: width }
        };
        let after = EmbedContent::MindMap(Arc::new(map));
        if !after.fits(&place) { return None; }
        let before = std::mem::replace(&mut embed.content, after.clone());
        let mut changes = vec![EmbedChange::Shown { id, before, after }];
        if place != embed.place {
            changes.push(EmbedChange::Placed {
                id, before: std::mem::replace(&mut embed.place, place.clone()), after: place,
                before_order: embed.order.clone(), after_order: embed.order.clone(),
                before_scene: scene, after_scene: scene, before_index: index, after_index: index,
            });
        }
        self.record_edit(vec![], changes);
        Some(focus)
    }
}
