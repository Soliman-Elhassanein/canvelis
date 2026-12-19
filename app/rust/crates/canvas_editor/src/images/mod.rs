//! Image commands: add, pin, float, move, reorder, copy and delete, and the intake checks.

pub mod intake;

use std::sync::Arc;

use canvas_model::asset::{validate_image_params, ImageMime};
use canvas_model::coords::{cell_scale, normalize_scale_to_camera, CanvasPos, NORMAL_MAX_MAG};
use canvas_model::document::Space;
use canvas_model::embed::{
    image_name, Embed, EmbedContent, EmbedPlace, FloatingState, MAX_EMBEDS, MAX_EMBED_BYTES, MAX_IMAGES_PER_ADD,
};
use canvas_model::paper::PX_PER_MM;

use crate::history::{EmbedChange, UndoAction};
use crate::selection::CLONE_SHIFT_PX;
use crate::session::{collect_referenced_asset_ids, embed_lists, move_slot, page_rects_for, Session};
use intake::{AddBudget, SkipReason};

pub enum AddAt {
    Center,
    Point(f64, f64),
}

/// Where and into which canvas an add goes, fixed when the add begins.
#[derive(Clone)]
pub struct AddTicket {
    canvas_generation: u64,
    pub target_page_id: Option<u64>,
    anchor: CanvasPos,
    view_level: i64,
    zoom: f64,
    viewport: [f64; 2],
    pub budget: AddBudget,
}


/// An image that passed intake, ready to add.
#[derive(Clone)]
pub struct IntakeItem {
    pub bytes: Arc<[u8]>,
    pub mime: ImageMime,
    pub width_px: u32,
    pub height_px: u32,
    pub name: String,
    pub sha256: [u8; 32],
}

impl From<intake::Image> for IntakeItem {
    fn from(image: intake::Image) -> Self {
        let intake::Image { bytes, mime, width_px, height_px, name, sha256 } = image;
        Self { bytes, mime, width_px, height_px, name, sha256 }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum AddStatus { Added, Stale, Busy, Failed }


pub struct AddOutcome {
    pub status: AddStatus,
    pub added: Vec<u32>,
    pub skipped: Vec<(SkipReason, u32)>,
}

impl AddOutcome {
    fn empty(status: AddStatus) -> Self {
        Self { status, added: vec![], skipped: vec![] }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LayerStep { Up, Down, Top, Bottom }

#[derive(Clone, Debug, PartialEq)]
pub struct EmbedListItem {
    pub id: u32,
    pub name: String,
    pub floating: bool,
    pub page_index: Option<u32>,
    pub state: Option<FloatingState>,
    pub asset_id: u32,
    pub damaged: bool,
    /// Counted from the top of its group: open floating embeds, or the pinned ones of one scene.
    pub layer_index: u32,
    pub layer_count: u32,
}

impl Session {
    pub fn add_budget(&self) -> AddBudget {
        let (_, images) = collect_referenced_asset_ids(&self.document.space, &self.document.floating_embeds);
        let count = embed_lists(&self.document.space, &self.document.floating_embeds).map(|(_, list)| list.len()).sum::<usize>();
        let mut bytes_left = MAX_EMBED_BYTES;
        let mut hashes = Vec::new();
        for a in self.document.assets.iter().filter(|a| images.contains(&a.id)) {
            bytes_left -= a.bytes.len();
            hashes.push(a.sha256.to_vec());
        }
        AddBudget { embeds_left: (MAX_EMBEDS - count) as u32, bytes_left: bytes_left as u32, hashes }
    }

    pub(crate) fn nearest_page(&self, point: [f64; 2]) -> Option<u64> {
        let Space::Pages { pages, .. } = &self.document.space else { return None; };
        let [w, h] = self.view.viewport;
        let [x, y] = self.view.camera.screen_to_canvas(point[0], point[1], w, h)
            .relative_to(&CanvasPos::default(), 0, 1.0);
        pages.iter().zip(page_rects_for(pages)).map(|(p, [l, t, r, b])| {
            (p.id, (x - x.clamp(l, r)).hypot(y - y.clamp(t, b)))
        }).min_by(|a, b| a.1.total_cmp(&b.1)).map(|(id, _)| id)
    }

    pub fn begin_add_images(&self, at: AddAt) -> AddTicket {
        let [w, h] = self.view.viewport;
        let point = match at {
            AddAt::Point(x, y) if x.is_finite() && y.is_finite() => [x, y],
            _ => [w / 2.0, h / 2.0],
        };
        let target_page_id = self.nearest_page(point);
        let camera = target_page_id.and_then(|id| self.page_camera_for_id(id)).unwrap_or_else(|| self.view.camera.clone());
        AddTicket {
            canvas_generation: self.canvas_generation,
            target_page_id,
            anchor: camera.screen_to_canvas(point[0], point[1], w, h).at_level(camera.view_level),
            view_level: camera.view_level,
            zoom: camera.zoom,
            viewport: self.view.viewport,
            budget: self.add_budget(),
        }
    }

    pub fn add_images(&mut self, ticket: &AddTicket, items: &[IntakeItem]) -> AddOutcome {
        if ticket.canvas_generation != self.canvas_generation { return AddOutcome::empty(AddStatus::Stale); }
        if !self.idle() { return AddOutcome::empty(AddStatus::Busy); }
        if !canvas_model::embed::valid_size(ticket.viewport) || items.len() > MAX_IMAGES_PER_ADD
            || items.iter().any(|i| validate_image_params(&i.bytes, i.width_px, i.height_px, i.mime).is_err())
        {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let mut area = ticket.viewport.map(|v| v * 0.6);
        let mut page_size = None;
        let pid = if let Some(id) = ticket.target_page_id {
            let Some((idx, _)) = self.page_rect_by_id(id).or_else(|| {
                self.page_rect_by_id(self.nearest_page(self.view.viewport.map(|v| v / 2.0))?)
            }) else { return AddOutcome::empty(AddStatus::Failed); };
            let Space::Pages { pages, .. } = &self.document.space else { return AddOutcome::empty(AddStatus::Failed); };
            let page = &pages[idx];
            let scale = cell_scale(0, ticket.view_level, ticket.zoom);
            let size = [page.width_mm, page.height_mm].map(|mm| mm * PX_PER_MM * scale);
            area = [area[0].min(size[0]), area[1].min(size[1])];
            page_size = Some(size);
            page.id
        } else { 0 };

        if !canvas_model::embed::valid_size(area) || !ticket.zoom.is_finite() || ticket.zoom <= 0.0 {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let mut budget = self.add_budget();
        let mut accepted = Vec::new();
        let mut outcome = AddOutcome::empty(AddStatus::Added);
        let (mut over_count, mut over_bytes) = (0, 0);
        let mut width = 0.0_f64;
        let mut height = 0.0_f64;
        for item in items {
            if budget.embeds_left == 0 {
                over_count += 1;
                continue;
            }
            if !budget.hashes.iter().any(|h| h.as_slice() == item.sha256) {
                if item.bytes.len() > budget.bytes_left as usize {
                    over_bytes += 1;
                    continue;
                }
                budget.hashes.push(item.sha256.to_vec());
                budget.bytes_left -= item.bytes.len() as u32;
            }
            budget.embeds_left -= 1;
            let w = f64::from(item.width_px);
            let h = f64::from(item.height_px);
            let scale = (48.0 / w.max(h)).max(1.0);
            width += w * scale;
            height = height.max(h * scale);
            accepted.push((item, w * scale, h * scale));
        }
        if over_count > 0 { outcome.skipped.push((SkipReason::EmbedLimit, over_count)); }
        if over_bytes > 0 { outcome.skipped.push((SkipReason::ByteLimit, over_bytes)); }
        if accepted.is_empty() { return outcome; }
        if self.next_embed_id + accepted.len() as u64 > u64::from(u32::MAX) + 1 {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let scale = (area[0] / width).min(area[1] / height).min(1.0);
        let half = [width * scale / 2.0, height * scale / 2.0];
        let mut center = ticket.anchor.clone();
        if let Some(size) = page_size {
            let pos = center.relative_to(&CanvasPos::default(), ticket.view_level, ticket.zoom);
            let delta = std::array::from_fn(|i| {
                (pos[i].max(half[i]).min(size[i] - half[i]) - pos[i]) / ticket.zoom
            });
            center = center.shifted(delta);
        }
        let mut x = -half[0];
        let mut changes = vec![];
        for (item, w, h) in accepted {
            let asset_id = self.register_asset_internal(item, false).expect("validated embed image");
            let id = self.next_embed_id as u32;
            self.next_embed_id += 1;
            let size = [w * scale / ticket.zoom, h * scale / ticket.zoom];
            let origin = center.shifted([x / ticket.zoom, -size[1] / 2.0]);
            x += w * scale;
            let embed = Embed {
                id, name: image_name(&item.name, id), content: EmbedContent::Image { asset_id },
                place: EmbedPlace::Pinned { origin, size }, damaged: false,
            };
            let list = &mut self.scene_by_id_mut(pid).unwrap().embeds;
            changes.push(EmbedChange::Added(Some(pid), list.len(), embed.clone()));
            list.push(embed);
            outcome.added.push(id);
        }
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: changes });
        outcome
    }

    pub fn embed_list_mut(&mut self, scene: Option<u64>) -> &mut Vec<Embed> {
        match scene {
            Some(pid) => &mut self.scene_by_id_mut(pid).unwrap().embeds,
            None => &mut self.document.floating_embeds,
        }
    }

    pub(crate) fn apply_embed_change(&mut self, change: &EmbedChange, forward: bool) {
        match change {
            EmbedChange::Added(scene, index, e) | EmbedChange::Removed(scene, index, e) => {
                let list = self.embed_list_mut(*scene);
                if forward == matches!(change, EmbedChange::Added(..)) {
                    list.insert(*index, e.clone());
                } else {
                    list.remove(*index);
                }
            }
            EmbedChange::Placed { id, before, after, before_scene, after_scene, before_index, after_index } => {
                let (src, dst, index, place) = if forward {
                    (*before_scene, *after_scene, *after_index, after)
                } else {
                    (*after_scene, *before_scene, *before_index, before)
                };
                let list = self.embed_list_mut(src);
                let old = list.iter().position(|e| e.id == *id).unwrap();
                let mut e = list.remove(old);
                // Open, minimized and closed are not undo steps: a floating embed keeps its state, and
                // one coming back from the canvas opens.
                let kept = match e.place { EmbedPlace::Floating { state, .. } => state, _ => FloatingState::Open };
                e.place = place.clone();
                if let EmbedPlace::Floating { state, .. } = &mut e.place { *state = kept; }
                self.embed_list_mut(dst).insert(index, e);
            }
            EmbedChange::Reordered { scene, from, to, .. } => {
                let list = self.embed_list_mut(*scene);
                if forward { move_slot(list, *from, *to); } else { move_slot(list, *to, *from); }
            }
        }
    }

    /// Idle, and no floating embed is being dragged: undo, redo and embed edits wait for both.
    pub(crate) fn embeds_idle(&self) -> bool { self.idle() && self.interaction.floating_drag.is_none() }

    pub fn find_embed(&self, id: u32) -> Option<(Option<u64>, usize)> {
        embed_lists(&self.document.space, &self.document.floating_embeds)
            .find_map(|(scene, list)| list.iter().position(|e| e.id == id).map(|i| (scene, i)))
    }

    pub(crate) fn move_embed(&mut self, id: u32, (from, index): (Option<u64>, usize), to: Option<u64>, place: EmbedPlace) {
        let mut embed = self.embed_list_mut(from).remove(index);
        let before = std::mem::replace(&mut embed.place, place.clone());
        let list = self.embed_list_mut(to);
        let after_index = list.len();
        list.push(embed);
        self.interaction.selected_embeds.retain(|selected| *selected != id);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Placed {
            id, before, after: place, before_scene: from, after_scene: to, before_index: index, after_index,
        }] });
    }

    pub fn float_embed(&mut self, id: u32) -> bool {
        if !self.embeds_idle() { return false; }
        let Some(found @ (Some(pid), _)) = self.find_embed(id) else { return false; };
        let Some(cam) = self.page_camera_for_id(pid) else { return false; };
        let vp = self.view.viewport;
        let Some(scene) = self.scene_by_id_mut(pid) else { return false; };
        let Some(rect) = scene.embed_rects(&cam, vp).find(|(e, _)| e.id == id).map(|(_, r)| r) else {
            return false;
        };
        if !canvas_model::embed::valid_size([rect[2], rect[3]]) { return false; }
        self.move_embed(id, found, None, EmbedPlace::Floating { rect, state: FloatingState::Open });
        true
    }

    /// Pins at the shown screen rectangle; on Pages, on the page under its center, or moved the
    /// shortest way onto the nearest page.
    pub fn pin_embed(&mut self, id: u32, [x, y, w, h]: [f64; 4]) -> bool {
        if !self.embeds_idle() || !x.is_finite() || !y.is_finite() || !canvas_model::embed::valid_size([w, h]) {
            return false;
        }
        let Some(found @ (None, _)) = self.find_embed(id) else { return false; };
        let center = [x + w / 2.0, y + h / 2.0];
        let [vw, vh] = self.view.viewport;
        let (pid, shift) = match &self.document.space {
            Space::Infinite { .. } => (0, [0.0; 2]),
            Space::Pages { .. } => match self.hit_page_at(center[0], center[1]) {
                Some((_, pid, _)) => (pid, [0.0; 2]),
                None => {
                    let Some(pid) = self.nearest_page(center) else { return false; };
                    let Some((_, [l, t, r, b])) = self.page_rect_by_id(pid) else { return false; };
                    let c = self.view.camera.screen_to_canvas(center[0], center[1], vw, vh)
                        .relative_to(&CanvasPos::default(), 0, 1.0);
                    (pid, [c[0].clamp(l, r) - c[0], c[1].clamp(t, b) - c[1]])
                }
            },
        };
        let Some(cam) = self.page_camera_for_id(pid) else { return false; };
        if !shift.iter().all(|v| v.is_finite()) { return false; }
        let origin = cam.screen_to_canvas(x, y, vw, vh).shifted_from_level(shift, 0).at_level(cam.view_level);
        let size = [w / cam.zoom, h / cam.zoom];
        if !canvas_model::embed::valid_size(size) { return false; }
        self.move_embed(id, found, Some(pid), EmbedPlace::Pinned { origin, size });
        true
    }

    /// A live drag changes the rectangle only; the commit records one undo step from where the
    /// drag began.
    pub fn move_floating_embed(&mut self, id: u32, rect: [f64; 4], commit: bool) -> bool {
        if !rect.iter().all(|v| v.is_finite()) || !canvas_model::embed::valid_size([rect[2], rect[3]]) { return false; }
        let Some(index) = self.document.floating_embeds.iter().position(|e| e.id == id) else { return false; };
        let place = &mut self.document.floating_embeds[index].place;
        if !matches!(place, EmbedPlace::Floating { state: FloatingState::Open, .. }) { return false; }
        let start = match self.interaction.floating_drag.take() {
            Some((drag, before)) if drag == id => before,
            _ => place.clone(),
        };
        let EmbedPlace::Floating { rect: current, .. } = place else { return false; };
        *current = rect;
        if !commit {
            self.interaction.floating_drag = Some((id, start));
        } else if start != *place {
            let after = place.clone();
            self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Placed {
                id, before: start, after, before_scene: None, after_scene: None, before_index: index, after_index: index,
            }] });
        }
        self.bump_nav();
        true
    }

    /// Open, minimized or closed; no undo step. A drag on an embed that leaves the screen ends where
    /// it is, as one move.
    pub fn set_floating_embed_state(&mut self, id: u32, state: FloatingState) -> bool {
        let Some(index) = self.document.floating_embeds.iter().position(|e| e.id == id) else { return false; };
        let EmbedPlace::Floating { state: current, rect } = self.document.floating_embeds[index].place else { return false; };
        if current == state { return false; }
        if state != FloatingState::Open && matches!(self.interaction.floating_drag, Some((drag, _)) if drag == id) {
            self.move_floating_embed(id, rect, true);
        }
        let EmbedPlace::Floating { state: current, .. } = &mut self.document.floating_embeds[index].place else { return false; };
        *current = state;
        self.bump_nav();
        self.publish();
        true
    }

    /// Moves a pinned embed among the embeds of its scene, or an open floating one among the open
    /// floating ones. Nothing else changes the order.
    pub fn reorder_embed(&mut self, id: u32, step: LayerStep) -> bool {
        if !self.embeds_idle() { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let list = self.embed_list_mut(scene);
        let group: Vec<usize> = (0..list.len()).filter(|&i| scene.is_some()
            || matches!(list[i].place, EmbedPlace::Floating { state: FloatingState::Open, .. })).collect();
        let Some(pos) = group.iter().position(|&i| i == index) else { return false; };
        let target = match step {
            LayerStep::Up => pos + 1,
            LayerStep::Down => pos.wrapping_sub(1),
            LayerStep::Top => group.len() - 1,
            LayerStep::Bottom => 0,
        };
        let Some(&to) = group.get(target).filter(|_| target != pos) else { return false; };
        move_slot(list, index, to);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Reordered {
            id, scene, from: index, to,
        }] });
        true
    }

    /// Floating first, then pinned by page; front to back in each group.
    pub fn list_embeds(&self) -> Vec<EmbedListItem> {
        let mut items = Vec::new();
        let groups = std::iter::once((None, None, self.document.floating_embeds.as_slice())).chain(
            embed_lists(&self.document.space, &[]).filter_map(|(scene, list)| scene.map(|_| list)).enumerate()
                .map(|(page, list)| (Some(page as u32), Some(()), list)));
        for (page, pinned, list) in groups {
            let open = |e: &Embed| pinned.is_some()
                || matches!(e.place, EmbedPlace::Floating { state: FloatingState::Open, .. });
            let count = list.iter().filter(|e| open(e)).count() as u32;
            let mut above = 0;
            for e in list.iter().rev() {
                let EmbedContent::Image { asset_id } = e.content;
                let state = match e.place {
                    EmbedPlace::Floating { state, .. } => Some(state),
                    EmbedPlace::Pinned { .. } => None,
                };
                let (layer_index, layer_count) = if open(e) { above += 1; (above - 1, count) } else { (0, 1) };
                items.push(EmbedListItem {
                    id: e.id, name: e.name.clone(), floating: state.is_some(),
                    page_index: page.filter(|_| matches!(self.document.space, Space::Pages { .. })),
                    state, asset_id, damaged: e.damaged, layer_index, layer_count,
                });
            }
        }
        items
    }

    pub fn go_to_embed(&mut self, id: u32, width: f64, height: f64, offset: [f64; 2]) -> bool {
        if !self.embeds_idle() || ![width, height, offset[0], offset[1]].iter().all(|v| v.is_finite())
            || width <= 0.0 || height <= 0.0
        {
            return false;
        }
        let infinite_zoom = self.document.infinite_zoom;
        let Some((Some(page_id), index)) = self.find_embed(id) else { return false; };
        let EmbedPlace::Pinned { origin, size } = &self.embed_list_mut(Some(page_id))[index].place else {
            return false;
        };
        let mut scale = (width / size[0]).min(height / size[1]) * 0.85;
        if !infinite_zoom {
            let maximum = cell_scale(origin.level, 0, NORMAL_MAX_MAG);
            if maximum > 0.0 {
                scale = scale.min(maximum);
            }
        }
        let mut camera = normalize_scale_to_camera(size.map(|side| side / 2.0), origin, origin.level, scale);
        if let Some((index, [left, top, _, _])) = self.page_rect_by_id(page_id) {
            camera.pos = camera.pos.shifted_from_level([left, top], 0);
            self.view.active_page_idx = index;
        }
        camera.pan(offset[0], offset[1]);
        self.push_view_history();
        self.view.needs_initial_fit = false;
        self.view.camera = camera;
        self.view.framed_embed_view = Some(self.view.camera.clone());
        self.select_embeds(&[id]);
        true
    }

    pub fn clone_embed(&mut self, id: u32) -> Option<u32> {
        if !self.embeds_idle() || !self.can_add_embed_copies(1) { return None; }
        let (None, index) = self.find_embed(id)? else { return None; };
        let mut copy = self.document.floating_embeds[index].clone();
        let EmbedPlace::Floating { rect, .. } = &mut copy.place else { return None; };
        rect[0] += CLONE_SHIFT_PX;
        rect[1] += CLONE_SHIFT_PX;
        copy.id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let index = self.document.floating_embeds.len();
        self.document.floating_embeds.push(copy.clone());
        let id = copy.id;
        self.record_edit(vec![], vec![EmbedChange::Added(None, index, copy)]);
        Some(id)
    }

    pub(crate) fn can_add_embed_copies(&self, count: usize) -> bool {
        let current = embed_lists(&self.document.space, &self.document.floating_embeds).map(|(_, list)| list.len()).sum::<usize>();
        current + count <= MAX_EMBEDS && self.next_embed_id + count as u64 <= u64::from(u32::MAX) + 1
    }

    pub fn delete_embed(&mut self, id: u32) -> bool {
        if !self.embeds_idle() { return false; }
        let found = embed_lists(&self.document.space, &self.document.floating_embeds)
            .find_map(|(scene, list)| list.iter().position(|e| e.id == id).map(|i| (scene, i)));
        let Some((scene, index)) = found else { return false; };
        self.interaction.selected_embeds.retain(|selected| *selected != id);
        let embed = self.embed_list_mut(scene).remove(index);
        self.record_action(UndoAction::Edit {
            strokes: vec![], embeds: vec![EmbedChange::Removed(scene, index, embed)],
        });
        true
    }
}
