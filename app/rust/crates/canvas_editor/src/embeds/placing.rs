use canvas_model::coords::{cell_scale, normalize_scale_to_camera, Camera, CanvasPos, NORMAL_MAX_MAG};
use canvas_model::document::Space;
use canvas_model::embed::{valid_size, Embed, EmbedContent, EmbedPlace, FloatingState};
use canvas_model::order::{self, OrderKey};

use crate::embeds::{page_width, pinned_part, pins_as_picture, swap_picture, window_around};
use crate::history::{EmbedChange, UndoAction};
use crate::session::{move_slot, page_rects_for, Session};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LayerStep { Up, Down, Top, Bottom }

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LayerRoom {
    pub above: bool,
    pub below: bool,
}

fn floating_rects_touch(a: [f64; 4], b: [f64; 4]) -> bool {
    a[0] < b[0] + b[2] && a[0] + a[2] > b[0] && a[1] < b[1] + b[3] && a[1] + a[3] > b[1]
}

fn moved_place(
    (origin, size, window): (&CanvasPos, [f64; 2], f64), cam: &Camera, [w, h]: [f64; 2], pivot: [f64; 2], k: f64, d: [f64; 2],
) -> Option<EmbedPlace> {
    let level = origin.level.max(cam.view_level);
    let units = cell_scale(origin.level, level, 1.0);
    let origin = origin.at_level(level);
    let scale = cell_scale(level, cam.view_level, cam.zoom);
    let p = cam.canvas_to_screen(&origin, w, h);
    let delta: [f64; 2] = std::array::from_fn(|i| ((k - 1.0) * (p[i] - pivot[i]) + d[i]) / scale);
    let size = size.map(|side| side * units * k);
    (delta.iter().chain(&size).all(|v| v.is_finite()) && size.iter().all(|v| *v > 0.0))
        .then(|| EmbedPlace::Pinned { origin: origin.shifted(delta), size, window })
}

impl Session {
    pub(crate) fn nearest_page(&self, point: [f64; 2]) -> Option<u64> {
        let Space::Pages { pages, .. } = &self.document.space else { return None; };
        let [w, h] = self.view.viewport;
        let [x, y] = self.view.camera.screen_to_canvas(point[0], point[1], w, h)
            .relative_to(&CanvasPos::default(), 0, 1.0);
        pages.iter().zip(page_rects_for(pages)).map(|(p, [l, t, r, b])| {
            (p.id, (x - x.clamp(l, r)).hypot(y - y.clamp(t, b)))
        }).min_by(|a, b| a.1.total_cmp(&b.1)).map(|(id, _)| id)
    }

    pub(crate) fn apply_embed_change(&mut self, change: &EmbedChange, forward: bool) {
        match change {
            EmbedChange::PdfLength { id, window_size, full_height, expand } => {
                let Some((scene, index)) = self.find_embed(*id) else { return; };
                let e = &mut self.embed_list_mut(scene)[index];
                let (EmbedContent::Pdf(pdf), EmbedPlace::Pinned { size, .. }) = (&mut e.content, &mut e.place) else { return; };
                let pdf = std::sync::Arc::make_mut(pdf);
                if forward == *expand {
                    pdf.window_size = Some(*window_size);
                    size[1] = *full_height;
                } else {
                    *size = pdf.window_at(size[0]).unwrap();
                    pdf.window_size = None;
                }
            }
            EmbedChange::Marked(change) => self.apply_mark_change(change, forward),
            EmbedChange::Renamed { id, before, after } => {
                let Some((scene, index)) = self.find_embed(*id) else { return; };
                self.embed_list_mut(scene)[index].name = if forward { after } else { before }.clone();
            }
            EmbedChange::Shown { id, before, after } => self.show_content(*id, if forward { after } else { before }),
            EmbedChange::Added(scene, index, e) | EmbedChange::Removed(scene, index, e) => {
                let list = self.embed_list_mut(*scene);
                if forward == matches!(change, EmbedChange::Added(..)) {
                    list.insert(*index, e.clone());
                } else {
                    list.remove(*index);
                }
            }
            EmbedChange::Placed { id, before, after, before_order, after_order, before_scene, after_scene, before_index, after_index } => {
                let (src, dst, index, place, order) = if forward {
                    (*before_scene, *after_scene, *after_index, after, after_order)
                } else {
                    (*after_scene, *before_scene, *before_index, before, before_order)
                };
                let list = self.embed_list_mut(src);
                let old = list.iter().position(|e| e.id == *id).unwrap();
                let mut e = list.remove(old);
                let kept = match e.place { EmbedPlace::Floating { state, .. } => state, _ => FloatingState::Open };
                e.place = place.clone();
                e.order = order.clone();
                if let EmbedPlace::Floating { state, .. } = &mut e.place { *state = kept; }
                self.embed_list_mut(dst).insert(index, e);
            }
            EmbedChange::Reordered { scene, from, to, before_order, after_order, .. } => {
                let (src, dst, order) = if forward { (*from, *to, after_order) } else { (*to, *from, before_order) };
                let list = self.embed_list_mut(*scene);
                if src != dst { move_slot(list, src, dst); }
                list[dst].order = order.clone();
            }
        }
    }

    pub(crate) fn move_embed(
        &mut self, id: u32, (from, index): (Option<u64>, usize), to: Option<u64>, place: EmbedPlace, picture: Option<u32>,
    ) {
        let mut embed = self.embed_list_mut(from).remove(index);
        let before = std::mem::replace(&mut embed.place, place.clone());
        let order = embed.order.clone();
        let mut changes: Vec<_> = swap_picture(&mut embed, picture).into_iter().collect();
        if let (EmbedContent::Pdf(pdf), EmbedPlace::Pinned { size, .. }) = (&mut embed.content, &before) {
            if let Some(window_size) = std::sync::Arc::make_mut(pdf).window_size.take() {
                changes.push(EmbedChange::PdfLength { id, window_size, full_height: size[1], expand: false });
            }
        }
        let after_index = match to {
            Some(pid) => self.scene_by_id_mut(pid).unwrap().place_embed(embed),
            None => {
                let list = &mut self.document.floating_embeds;
                let after_index = list.len();
                list.push(embed);
                after_index
            }
        };
        self.deselect_embed(id);
        changes.push(EmbedChange::Placed {
            id, before, after: place, before_order: order.clone(), after_order: order,
            before_scene: from, after_scene: to, before_index: index, after_index,
        });
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: changes });
    }

    pub fn float_embed(&mut self, id: u32) -> bool {
        if !self.embeds_idle() { return false; }
        let Some(found @ (Some(pid), _)) = self.find_embed(id) else { return false; };
        let Some(cam) = self.page_camera_for_id(pid) else { return false; };
        let vp = self.view.viewport;
        let Some(scene) = self.scene_by_id_mut(pid) else { return false; };
        let Some((rect, window)) = scene.embed_rects(&cam, vp).find(|(e, _)| e.id == id).map(|(e, mut r)| {
            let (EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. }) = e.place;
            if let EmbedContent::Pdf(pdf) = &e.content {
                if let Some([_, height]) = pdf.window_at(r[2]) { r[3] = height; }
            }
            let window = page_width(window, r[2]);
            (window_around(r, e.content.has_window().then_some(window)), window)
        }) else {
            return false;
        };
        if !valid_size([rect[2], rect[3]]) { return false; }
        let place = EmbedPlace::Floating { rect, window, state: FloatingState::Open };
        if !self.embed_list_mut(found.0)[found.1].content.fits(&place) { return false; }
        self.move_embed(id, found, None, place, None);
        true
    }

    pub fn pin_embed(&mut self, id: u32, shown: [f64; 4], width: Option<f64>) -> bool { self.pin(id, shown, width, None) }

    pub(crate) fn pin(&mut self, id: u32, [x, y, w, h]: [f64; 4], width: Option<f64>, picture: Option<u32>) -> bool {
        if !self.embeds_idle() || !x.is_finite() || !y.is_finite() || !valid_size([w, h]) {
            return false;
        }
        let Some(found @ (None, _)) = self.find_embed(id) else { return false; };
        let embed = &self.document.floating_embeds[found.1];
        if pins_as_picture(embed) != picture.is_some() { return false; }
        let EmbedPlace::Floating { window, .. } = embed.place else { return false; };
        let window = width.unwrap_or(window);
        let [x, y, w, h] = pinned_part([x, y, w, h], embed.content.has_window().then_some(window));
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
        let place = EmbedPlace::Pinned { origin, size: [w / cam.zoom, h / cam.zoom], window };
        if !self.document.floating_embeds[found.1].content.fits(&place) { return false; }
        self.move_embed(id, found, Some(pid), place, picture);
        true
    }

    pub(crate) fn move_pinned(
        &mut self, page_id: u64, ids: &[u32], cam: &Camera, pivot: [f64; 2], k: f64, d: [f64; 2],
    ) -> Vec<EmbedChange> {
        let viewport = self.view.viewport;
        let mut placed = Vec::new();
        let Some(scene) = self.scene_by_id_mut(page_id) else { return placed; };
        for (index, e) in scene.embeds.iter_mut().enumerate() {
            let EmbedPlace::Pinned { origin, size, window } = &e.place else { continue; };
            if !ids.contains(&e.id) {
                continue;
            }
            if let Some(after) = moved_place((origin, *size, *window), cam, viewport, pivot, k, d) {
                let before = std::mem::replace(&mut e.place, after.clone());
                let order = e.order.clone();
                placed.push(EmbedChange::Placed {
                    id: e.id, before, after, before_order: order.clone(), after_order: order,
                    before_scene: Some(page_id), after_scene: Some(page_id),
                    before_index: index, after_index: index,
                });
            }
        }
        placed
    }

    pub fn move_floating_embed(&mut self, id: u32, rect: [f64; 4], width: Option<f64>, commit: bool) -> bool {
        if !rect.iter().all(|v| v.is_finite()) { return false; }
        let Some(index) = self.document.floating_embeds.iter().position(|e| e.id == id) else { return false; };
        let embed = &self.document.floating_embeds[index];
        let EmbedPlace::Floating { window, state: state @ FloatingState::Open, .. } = embed.place else { return false; };
        let place = EmbedPlace::Floating { rect, window: page_width(width.unwrap_or(window), rect[2]), state };
        if !embed.content.fits(&place) { return false; }
        self.drag_place(id, (None, index), place, commit);
        true
    }

    pub fn resize_pinned_embed(&mut self, id: u32, [x, y, w, h]: [f64; 4], width: Option<f64>, commit: bool) -> bool {
        if !self.idle() || !x.is_finite() || !y.is_finite() { return false; }
        let Some(found @ (Some(page_id), index)) = self.find_embed(id) else { return false; };
        let Some(cam) = self.page_camera_for_id(page_id) else { return false; };
        let [vw, vh] = self.view.viewport;
        let origin = cam.screen_to_canvas(x, y, vw, vh).at_level(cam.view_level);
        let embed = &self.embed_list_mut(found.0)[index];
        let EmbedPlace::Pinned { window, .. } = embed.place else { return false; };
        let place = EmbedPlace::Pinned { origin, size: [w / cam.zoom, h / cam.zoom], window: width.unwrap_or(window) };
        if !embed.content.fits(&place) { return false; }
        self.drag_place(id, found, place, commit);
        true
    }

    fn drag_place(&mut self, id: u32, (scene, index): (Option<u64>, usize), after: EmbedPlace, commit: bool) {
        let shown = std::mem::replace(&mut self.embed_list_mut(scene)[index].place, after.clone());
        let before = self.interaction.embeds.take_drag(id).unwrap_or(shown);
        if !commit {
            self.interaction.embeds.drag = Some((id, before));
        } else if before != after {
            let order = self.embed_list_mut(scene)[index].order.clone();
            self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Placed {
                id, before, after, before_order: order.clone(), after_order: order,
                before_scene: scene, after_scene: scene, before_index: index, after_index: index,
            }] });
        }
        self.bump_nav();
    }

    pub fn set_floating_embed_state(&mut self, id: u32, state: FloatingState) -> bool {
        let Some(index) = self.document.floating_embeds.iter().position(|e| e.id == id) else { return false; };
        let EmbedPlace::Floating { state: current, rect, window } = self.document.floating_embeds[index].place else { return false; };
        if current == state { return false; }
        if state != FloatingState::Open && matches!(self.interaction.embeds.drag, Some((drag, _)) if drag == id) {
            self.move_floating_embed(id, rect, Some(window), true);
        }
        let EmbedPlace::Floating { state: current, .. } = &mut self.document.floating_embeds[index].place else { return false; };
        *current = state;
        self.bump_nav();
        self.publish();
        true
    }

    pub fn layer_room(&self, id: u32) -> LayerRoom {
        let Some((scene, index)) = self.find_embed(id) else { return LayerRoom::default(); };
        match scene {
            Some(pid) => match self.scene_by_id(pid) {
                Some(scene) => {
                    let (above, below) = scene.embed_layer_room(index);
                    LayerRoom { above, below }
                }
                None => LayerRoom::default(),
            },
            None => {
                let list = &self.document.floating_embeds;
                let EmbedPlace::Floating { rect, state: FloatingState::Open, .. } = list[index].place else {
                    return LayerRoom::default();
                };
                let touches = |other: &Embed| matches!(
                    other.place,
                    EmbedPlace::Floating { rect: r, state: FloatingState::Open, .. } if floating_rects_touch(rect, r)
                );
                LayerRoom {
                    above: list[index + 1..].iter().any(touches),
                    below: list[..index].iter().any(touches),
                }
            }
        }
    }

    pub fn reorder_embed(&mut self, id: u32, step: LayerStep) -> bool {
        if !self.embeds_idle() { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let (to, before_order, after_order) = match scene {
            Some(pid) => {
                let Some(scene_ref) = self.scene_by_id(pid) else { return false; };
                let before_order = scene_ref.embeds[index].order.clone();
                let (to, after_order) = match step {
                    LayerStep::Up => {
                        let to = index + 1;
                        let Some(next) = scene_ref.embeds.get(to) else { return false; };
                        (to, next.order.clone())
                    }
                    LayerStep::Down => {
                        let Some(to) = index.checked_sub(1) else { return false; };
                        (to, scene_ref.embeds[to].order.clone())
                    }
                    LayerStep::Top => {
                        if index + 1 == scene_ref.embeds.len() && !scene_ref.has_ink_at_or_above(&before_order) {
                            return false;
                        }
                        let last = &scene_ref.embeds.last().unwrap().order;
                        let after_order = if scene_ref.has_ink_at_or_above(last) {
                            let Some(next) = order::after(&scene_ref.highest_key()) else { return false; };
                            next
                        } else {
                            last.clone()
                        };
                        (scene_ref.embeds.len() - 1, after_order)
                    }
                    LayerStep::Bottom => {
                        let after_order = scene_ref.lowest_key().min(OrderKey::default());
                        if index == 0 && before_order == after_order { return false; }
                        (0, after_order)
                    }
                };
                (to, before_order, after_order)
            }
            None => {
                let list = &self.document.floating_embeds;
                let group: Vec<usize> = (0..list.len())
                    .filter(|&i| matches!(list[i].place, EmbedPlace::Floating { state: FloatingState::Open, .. }))
                    .collect();
                let Some(pos) = group.iter().position(|&i| i == index) else { return false; };
                let target = match step {
                    LayerStep::Up => pos + 1,
                    LayerStep::Down => pos.wrapping_sub(1),
                    LayerStep::Top => group.len() - 1,
                    LayerStep::Bottom => 0,
                };
                let Some(&to) = group.get(target).filter(|_| target != pos) else { return false; };
                let order = list[index].order.clone();
                (to, order.clone(), order)
            }
        };
        let list = self.embed_list_mut(scene);
        if index != to { move_slot(list, index, to); }
        list[to].order = after_order.clone();
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Reordered {
            id, scene, from: index, to, before_order, after_order,
        }] });
        true
    }

    pub fn go_to_embed(&mut self, id: u32, width: f64, height: f64, offset: [f64; 2]) -> bool {
        if !self.embeds_idle() || ![width, height, offset[0], offset[1]].iter().all(|v| v.is_finite())
            || width <= 0.0 || height <= 0.0
        {
            return false;
        }
        let infinite_zoom = self.document.infinite_zoom;
        let Some((Some(page_id), index)) = self.find_embed(id) else { return false; };
        let embed = &self.embed_list_mut(Some(page_id))[index];
        let EmbedPlace::Pinned { origin, size, .. } = &embed.place else {
            return false;
        };
        let size = embed.content.pdf_window(size[0]).unwrap_or(*size);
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
}
