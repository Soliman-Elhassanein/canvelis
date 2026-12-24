use std::collections::HashMap;
use std::sync::Arc;

use canvas_model::coords::Camera;
use canvas_model::document::Space;
use canvas_model::interaction::DragState;
use canvas_model::paper::page_camera_for;
use canvas_model::scene::{Change, Scene, StrokeEdit, TileStroke};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};

use crate::embeds::{embed_lists, Clip, CLONE_SHIFT_PX};
use crate::history::{EmbedChange, UndoAction};
use crate::session::{page_rects_for, Session};

pub const SELECTION_MIN_PX: f64 = 96.0;
const HANDLE_REACH_PX: f64 = 48.0 / 2.0;
const WINDOW_CORNERS_MIN_PX: f64 = 96.0;
pub const ROTATE_HANDLE_PX: f64 = 40.0;
const TAP_PX: f64 = 8.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectMode {
    Lasso,
    Rectangle,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Drag { Move, Resize, Rotate }

pub enum Selecting {
    Lasso { id: u64, points: Vec<[f64; 2]>, target_page_id: Option<u64> },
    Drag { id: u64, serial: u64, kind: Drag, pivot: [f64; 2], start: [f64; 2], now: [f64; 2], size: f64 },
}

impl Selecting {
    pub fn id(&self) -> u64 { match self { Self::Lasso { id, .. } | Self::Drag { id, .. } => *id } }
}

struct Rested {
    drag: DragState,
    strokes: Arc<[(usize, usize)]>,
}

#[derive(Default)]
pub struct SelectState {
    gesture: Option<Selecting>,
    strokes: Arc<[(usize, usize)]>,
    embeds: Vec<u32>,
    page_id: u64,
    drags: u64,
    rested: Option<Rested>,
}

impl SelectState {
    pub fn gesture(&self) -> Option<&Selecting> { self.gesture.as_ref() }
    pub fn strokes(&self) -> &Arc<[(usize, usize)]> { &self.strokes }
    pub fn embeds(&self) -> &[u32] { &self.embeds }
    pub fn page_id(&self) -> u64 { self.page_id }

    pub(crate) fn owns(&self, id: u64) -> bool { self.gesture.as_ref().is_some_and(|gesture| gesture.id() == id) }

    pub(crate) fn rested(&self, drag: Option<&DragState>) -> Option<DragState> {
        let rested = &self.rested.as_ref()?.drag;
        Some(drag.map_or_else(|| rested.clone(), |drag| rested.carried_by(drag)))
    }

    pub(crate) fn forget_rest(&mut self) { self.rested = None; }

    fn rest(&mut self, drag: DragState) { self.rested = Some(Rested { drag, strokes: Arc::clone(&self.strokes) }); }

    pub(crate) fn reset(&mut self) { *self = Self { drags: self.drags, ..Self::default() }; }
}

pub fn corners(a: [f64; 2], b: [f64; 2]) -> [[f64; 2]; 4] { [a, [b[0], a[1]], b, [a[0], b[1]]] }

impl Session {
    pub fn set_select_mode(&mut self, mode: SelectMode) { self.tools.select_mode = mode; }

    pub fn active_selection_context(&self) -> Option<(&Scene, Camera)> {
        match &self.document.space {
            Space::Infinite { scene, .. } => Some((scene, self.view.camera.clone())),
            Space::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                pages
                    .iter()
                    .zip(rects)
                    .find(|(p, _)| p.id == self.interaction.select.page_id)
                    .map(|(p, rect)| (&p.scene, page_camera_for(&self.view.camera, rect)))
            }
        }
    }

    pub(crate) fn deselect_embed(&mut self, id: u32) { self.interaction.select.embeds.retain(|selected| *selected != id); }

    pub(crate) fn select_to(&mut self, at: [f64; 2]) {
        match &mut self.interaction.select.gesture {
            Some(Selecting::Lasso { points, .. }) => {
                if self.tools.select_mode == SelectMode::Rectangle {
                    points.truncate(1);
                }
                points.push(at);
            }
            Some(Selecting::Drag { now, .. }) => *now = at,
            None => {}
        }
    }

    pub(crate) fn cancel_select(&mut self) {
        if let Some(gesture) = self.interaction.select.gesture.take() {
            if let Selecting::Drag { serial, pivot, .. } = gesture {
                self.interaction.select.rest(DragState::at_home(serial, pivot));
            }
            self.bump_nav();
        }
    }

    pub(crate) fn select_preview(&self) -> (Vec<[f64; 2]>, Option<DragState>) {
        match &self.interaction.select.gesture {
            Some(Selecting::Lasso { points, .. }) => {
                let rectangle = self.tools.select_mode == SelectMode::Rectangle && points.len() > 1;
                (if rectangle { corners(points[0], points[points.len() - 1]).to_vec() } else { points.clone() }, None)
            }
            Some(Selecting::Drag { serial, kind, pivot, start, now, size, .. }) => {
                let (scale, angle, moved) = Self::drag_amount(*kind, *pivot, *start, *now, *size);
                (Vec::new(), Some(DragState { id: *serial, pivot: *pivot, scale, angle, moved }))
            }
            None => (Vec::new(), None),
        }
    }

    pub fn selection_count(&self) -> u32 { (self.interaction.select.strokes.len() + self.interaction.select.embeds.len()) as u32 }

    pub fn can_paste(&self) -> bool { !self.clipboard.is_empty() }

    pub fn clear_selection(&mut self) {
        self.history.restyled = false;
        self.interaction.select.gesture = None;
        if !self.interaction.select.embeds.is_empty() {
            self.interaction.select.embeds.clear();
            self.bump_nav();
        }
        if !self.interaction.select.strokes.is_empty() {
            self.interaction.select.strokes = Arc::default();
            self.interaction.select.page_id = 0;
            self.bump_nav();
        }
    }

    pub fn select_embeds(&mut self, ids: &[u32]) {
        if !self.idle() {
            return;
        }
        self.clear_selection();
        let Some((Some(pid), list)) = embed_lists(&self.document.space, &[])
            .find(|(_, list)| list.iter().any(|e| ids.contains(&e.id)))
        else { return; };
        self.interaction.select.embeds = list.iter().filter(|e| ids.contains(&e.id)).map(|e| e.id).collect();
        self.interaction.select.page_id = pid;
        self.bump_nav();
    }

    pub fn selected_embed_rects(&self) -> Vec<(u32, [f64; 4])> {
        if self.interaction.select.embeds.is_empty() {
            return vec![];
        }
        let Some((scene, cam)) = self.active_selection_context() else { return vec![]; };
        scene.embed_rects(&cam, self.view.viewport)
            .filter(|(e, _)| self.interaction.select.embeds.contains(&e.id))
            .map(|(e, r)| (e.id, r)).collect()
    }

    pub(crate) fn selects_window(&self) -> bool {
        let select = &self.interaction.select;
        let ([id], true) = (select.embeds.as_slice(), select.strokes.is_empty()) else { return false; };
        let Some((scene, cam)) = self.active_selection_context() else { return false; };
        scene.embed_rects(&cam, self.view.viewport).any(|(e, [_, _, w, h])| {
            e.id == *id && e.content.has_window() && w.min(h) >= WINDOW_CORNERS_MIN_PX
        })
    }

    pub fn selection_box(&self) -> Option<([f64; 4], [f64; 2])> {
        if self.interaction.select.strokes.is_empty() && self.interaction.select.embeds.is_empty() {
            return None;
        }
        let (scene, cam) = self.active_selection_context()?;
        let mut b = if self.interaction.select.strokes.is_empty() {
            [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY]
        } else {
            scene.screen_bounds(&cam, self.view.viewport, &self.interaction.select.strokes)
        };
        let rects = self.selected_embed_rects();
        for (_, [x, y, w, h]) in &rects {
            b = [b[0].min(*x), b[1].min(*y), b[2].max(x + w), b[3].max(y + h)];
        }
        if !b.iter().all(|v| v.is_finite()) {
            return None;
        }
        let size = [b[2] - b[0], b[3] - b[1]];
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        let least = if rects.is_empty() { SELECTION_MIN_PX } else { 0.0 };
        let half = size.map(|s| s.max(least) / 2.0);
        Some(([c[0] - half[0], c[1] - half[1], c[0] + half[0], c[1] + half[1]], size))
    }

    pub fn start_select(&mut self, id: u64, at: [f64; 2]) {
        if let Some((b, size)) = self.selection_box() {
            let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
            let near = |h: [f64; 2]| (at[0] - h[0]).abs() <= HANDLE_REACH_PX && (at[1] - h[1]).abs() <= HANDLE_REACH_PX;
            let corners = [[b[0], b[1]], [b[2], b[1]], [b[2], b[3]], [b[0], b[3]]];
            let grab = if self.interaction.select.embeds.is_empty() && near([c[0], b[1] - ROTATE_HANDLE_PX]) {
                Some((Drag::Rotate, c))
            } else if let Some(i) = (0..4).find(|&i| near(corners[i]) && !self.selects_window()) {
                Some((Drag::Resize, corners[(i + 2) % 4]))
            } else if near(c) || (at[0] >= b[0] && at[0] <= b[2] && at[1] >= b[1] && at[1] <= b[3]) {
                Some((Drag::Move, c))
            } else {
                None
            };
            if let Some((kind, pivot)) = grab {
                if self.active_selection_context().is_some() {
                    let select = &mut self.interaction.select;
                    select.drags += 1;
                    select.rested.take_if(|rested| !Arc::ptr_eq(&rested.strokes, &select.strokes));
                    select.gesture = Some(Selecting::Drag {
                        id, serial: select.drags, kind, pivot, start: at, now: at, size: size[0].max(size[1]),
                    });
                    self.bump_nav();
                    return;
                }
            }
        }
        let target_page_id = match &self.document.space {
            Space::Infinite { .. } => Some(0),
            Space::Pages { .. } => self.hit_page_at(at[0], at[1]).map(|(_, pid, _)| pid),
        };
        self.interaction.select.gesture = Some(Selecting::Lasso { id, points: vec![at], target_page_id });
    }

    pub fn drag_amount(kind: Drag, pivot: [f64; 2], start: [f64; 2], now: [f64; 2], size: f64) -> (f64, f64, [f64; 2]) {
        let from = [start[0] - pivot[0], start[1] - pivot[1]];
        let to = [now[0] - pivot[0], now[1] - pivot[1]];
        match kind {
            Drag::Move => (1.0, 0.0, [now[0] - start[0], now[1] - start[1]]),
            Drag::Resize => {
                let k = to[0].hypot(to[1]) / from[0].hypot(from[1]);
                let smallest = if size > 0.0 { (4.0 / size).min(1.0) } else { 1.0 };
                (if k.is_finite() { k.max(smallest) } else { 1.0 }, 0.0, [0.0; 2])
            }
            Drag::Rotate => (1.0, to[1].atan2(to[0]) - from[1].atan2(from[0]), [0.0; 2]),
        }
    }

    pub(crate) fn finish_select(&mut self) {
        let Some(gesture) = self.interaction.select.gesture.take() else { return; };
        match gesture {
            Selecting::Lasso { points, target_page_id, .. } => {
                let start = points[0];
                let tap = points.iter().all(|p| (p[0] - start[0]).hypot(p[1] - start[1]) < TAP_PX);
                self.clear_selection();
                let poly = if self.tools.select_mode == SelectMode::Rectangle {
                    corners(start, *points.last().unwrap()).to_vec()
                } else {
                    points
                };
                let viewport = self.view.viewport;
                let hits = |scene: &Scene, cam: &Camera| {
                    if tap {
                        let ink: Vec<_> = scene.pick_at(cam, viewport, start, TAP_PX).into_iter().collect();
                        let embeds = if ink.is_empty() {
                            scene.embed_at(cam, viewport, start).into_iter().collect()
                        } else {
                            vec![]
                        };
                        (ink, embeds)
                    } else {
                        let ink = scene.select(cam, viewport, &poly);
                        let embeds = scene.embed_rects(cam, viewport)
                            .filter(|(_, rect)| canvas_model::embed::lasso_picks(&poly, *rect))
                            .map(|(embed, _)| embed.id)
                            .collect();
                        (ink, embeds)
                    }
                };
                let picked = match &self.document.space {
                    Space::Infinite { scene, .. } => Some((0, hits(scene, &self.view.camera))),
                    Space::Pages { pages, .. } => pages.iter().zip(page_rects_for(pages))
                        .filter(|(page, _)| target_page_id.is_none_or(|pid| page.id == pid))
                        .find_map(|(page, rect)| {
                            let picked = hits(&page.scene, &page_camera_for(&self.view.camera, rect));
                            (!picked.0.is_empty() || !picked.1.is_empty()).then_some((page.id, picked))
                        }),
                };
                if let Some((pid, (ink, embeds))) = picked {
                    self.interaction.select.page_id = pid;
                    self.interaction.select.strokes = ink.into();
                    self.interaction.select.embeds = embeds;
                    self.bump_nav();
                }
            }
            Selecting::Drag { serial, kind, pivot, start, now, size, .. } => {
                self.bump_nav();
                let (scale, angle, moved) = Self::drag_amount(kind, pivot, start, now, size);
                let before = self.snapshot();
                self.transform_selection(pivot, scale, angle, moved);
                self.interaction.select.rest(if Arc::ptr_eq(&before, &self.snapshot()) {
                    DragState::at_home(serial, pivot)
                } else {
                    DragState { id: serial, pivot, scale, angle, moved }
                });
            }
        }
    }

    pub fn transform_selection(&mut self, pivot: [f64; 2], k: f64, theta: f64, d: [f64; 2]) {
        if !k.is_finite() || k <= 0.0 || !theta.is_finite() {
            return;
        }
        let (sin, cos) = theta.sin_cos();
        self.transform_selection_affine(pivot, [k * cos, -k * sin, k * sin, k * cos], d);
    }

    pub fn transform_selection_affine(&mut self, pivot: [f64; 2], linear: [f64; 4], d: [f64; 2]) {
        let [m00, m01, m10, m11] = linear;
        let det = m00 * m11 - m01 * m10;
        if !linear.iter().all(|v| v.is_finite())
            || !d.iter().all(|v| v.is_finite())
            || !pivot.iter().all(|v| v.is_finite())
            || !det.is_finite()
            || det == 0.0
            || (linear == [1.0, 0.0, 0.0, 1.0] && d == [0.0; 2])
        {
            return;
        }
        let is_uniform_unrotated = m01 == 0.0 && m10 == 0.0 && m00 > 0.0 && (m00 - m11).abs() <= 1e-9;
        if !is_uniform_unrotated && !self.interaction.select.embeds.is_empty() {
            return;
        }
        let pid = self.interaction.select.page_id;
        let sel = self.interaction.select.strokes.clone();
        let ids = self.interaction.select.embeds.clone();
        let vp = self.view.viewport;
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let placed = if is_uniform_unrotated { self.move_pinned(pid, &ids, &cam, pivot, m00, d) } else { Vec::new() };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let changes = scene.transform_affine(&cam, vp, &sel, pivot, linear, d);
        let strokes: Vec<_> = changes.into_iter().map(|c| (pid, c)).collect();
        self.record_edit(strokes, placed);
    }

    pub fn nudge_selection(&mut self, dx: f64, dy: f64) {
        if self.embeds_idle() && dx.is_finite() && dy.is_finite() {
            self.transform_selection([0.0; 2], 1.0, 0.0, [dx, dy]);
        }
    }

    pub fn resize_selection_step(&mut self, px: f64) {
        if !self.embeds_idle() || !px.is_finite() || px == 0.0 { return; }
        let Some((bounds, [w, h])) = self.selection_box() else { return; };
        let side = w.max(h);
        if side > 0.0 {
            let pivot = [(bounds[0] + bounds[2] - w) / 2.0, (bounds[1] + bounds[3] - h) / 2.0];
            self.transform_selection(pivot, (side + px).max(4.0) / side, 0.0, [0.0; 2]);
        }
    }

    pub fn delete_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let pid = self.interaction.select.page_id;
        let sel = self.interaction.select.strokes.clone();
        let vp = self.view.viewport;
        let ids = std::mem::take(&mut self.interaction.select.embeds);
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let removed = self.remove_pinned(pid, &ids);
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let changes = scene.edit(&cam, vp, &sel, [0.0; 2], |_, _, _| StrokeEdit::Delete);
        let wrapped = changes.into_iter().map(|c| (pid, c)).collect();
        self.record_edit(wrapped, removed);
        self.interaction.select.strokes = Arc::default();
        self.interaction.select.page_id = 0;
    }

    pub(crate) fn copied(&self) -> (Vec<Clip>, Vec<(usize, usize)>, [f64; 2]) {
        let Some((scene, cam)) = self.active_selection_context() else {
            return (vec![], vec![], [0.0; 2]);
        };
        let Some((b, [w, h])) = self.selection_box() else { return (vec![], vec![], [0.0; 2]); };
        let at = [(b[0] + b[2] - w) / 2.0, (b[1] + b[3] - h) / 2.0];
        let (copied, mut clips): (Vec<_>, Vec<_>) = scene
            .screen_instances(&cam, self.view.viewport, &self.interaction.select.strokes, at)
            .into_iter()
            .map(|s| (s.tile_index, Clip::Ink(s)))
            .unzip();
        clips.extend(scene.embed_rects(&cam, self.view.viewport)
            .filter(|(e, [_, _, w, h])| self.interaction.select.embeds.contains(&e.id) && canvas_model::embed::valid_size([*w, *h]))
            .filter_map(|(e, [x, y, w, h])| self.embed_clip(e, [x - at[0], y - at[1], w, h])));
        (clips, copied, at)
    }

    pub fn copy_selection(&mut self) -> bool {
        let (clips, _, _) = self.copied();
        if clips.is_empty() { return false; }
        self.clipboard = clips;
        true
    }

    pub fn cut_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let (clips, copied, _) = self.copied();
        if clips.is_empty() {
            return;
        }
        self.interaction.select.embeds.retain(|id| clips.iter().any(|clip|
            matches!(clip, Clip::Embed { source_id, .. } if source_id == id)));
        self.clipboard = clips;
        self.interaction.select.strokes = copied.into();
        self.delete_selection();
    }

    pub fn clone_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let pid = self.interaction.select.page_id;
        if self.interaction.select.embeds.is_empty() && !self.interaction.select.strokes.is_empty() {
            if let (Some(cam), Some((b, [w, h]))) = (self.page_camera_for_id(pid), self.selection_box()) {
                let at = [(b[0] + b[2] - w) / 2.0, (b[1] + b[3] - h) / 2.0];
                let viewport = self.view.viewport;
                let selection = self.interaction.select.strokes.clone();
                if let Some(scene) = self.scene_by_id_mut(pid) {
                    let has_hidden = scene.selection_has_hidden(&cam, viewport, &selection, at);
                    if selection.len() >= 64 || has_hidden {
                        let (tile_changes, new_sel) =
                            scene.clone_selected_strokes(&selection, &cam, [CLONE_SHIFT_PX, CLONE_SHIFT_PX]);
                        if !tile_changes.is_empty() {
                            let changes = tile_changes.into_iter().map(|c| (pid, c)).collect();
                            self.clear_selection();
                            self.interaction.select.strokes = new_sel.into();
                            self.interaction.select.page_id = pid;
                            self.record_edit(changes, Vec::new());
                            return;
                        }
                    }
                }
            }
        }
        let (clips, _, at) = self.copied();
        self.paste_clips(&clips, [at[0] + CLONE_SHIFT_PX, at[1] + CLONE_SHIFT_PX], Some(pid));
    }

    pub fn paste(&mut self, x: f64, y: f64) {
        if !self.embeds_idle() || !x.is_finite() || !y.is_finite() {
            return;
        }
        let target_pid = match &self.document.space {
            Space::Infinite { .. } => Some(0),
            Space::Pages { pages, .. } => self
                .hit_page_at(x, y)
                .map(|(_, pid, _)| pid)
                .or_else(|| pages.get(self.view.active_page_idx.min(pages.len().saturating_sub(1))).map(|p| p.id)),
        };
        let clips = std::mem::take(&mut self.clipboard);
        self.paste_clips(&clips, [x, y], target_pid);
        self.clipboard = clips;
    }

    pub(crate) fn paste_clips(&mut self, clips: &[Clip], at: [f64; 2], target_page_id: Option<u64>) {
        if clips.is_empty() { return; }
        let Some(pid) = target_page_id else { return; };
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(places) = self.place_embed_clips(clips, at, &cam) else { return; };
        self.clear_selection();
        let added = self.add_embed_clips(pid, places);
        self.interaction.select.embeds = added.iter().filter_map(|change| match change {
            EmbedChange::Added(_, _, embed) => Some(embed.id),
            _ => None,
        }).collect();
        let [w, h] = self.view.viewport;
        let anchor = cam.screen_to_canvas(at[0], at[1], w, h).at_level(cam.view_level);
        let zoom = cam.zoom as f32;
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let mut groups = HashMap::new();
        let mut changes = Vec::new();
        let mut sel = Vec::new();
        let mut scratch = Vec::new();
        scene.start_fresh_tile();
        for clip in clips {
            let Clip::Ink(ink) = clip else { continue; };
            let group = *groups.entry(ink.group).or_insert_with(|| scene.new_group());
            let change = scene.insert_shared(&anchor, ink.style, group, zoom, ink.pasted_at(zoom), &mut scratch);
            sel.push(change.tile_index());
            changes.push((pid, change));
        }
        scene.start_fresh_tile();
        self.interaction.select.strokes = sel.into();
        self.interaction.select.page_id = pid;
        self.record_edit(changes, added);
    }

    pub fn restyle_selection(&mut self, highlighter: bool, color: Option<u32>, width_px: Option<f32>, merge: bool) {
        if !self.idle() {
            return;
        }
        let kind = if highlighter { BrushKind::Highlight } else { BrushKind::Pen };
        let color = color.map(|c| c | 0xFF00_0000);
        let width_px = width_px.filter(|w| w.is_finite() && *w > 0.0);
        let pid = self.interaction.select.page_id;
        let sel = self.interaction.select.strokes.clone();
        let vp = self.view.viewport;
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let changes = scene.edit(&cam, vp, &sel, [0.0; 2], |s, scale, _| {
            if s.style.kind != kind {
                return StrokeEdit::Keep;
            }
            let style = StrokeStyle { kind, color: color.unwrap_or(s.style.color) };
            let widest = s.iter_points().map(|p| p.width).fold(0.0f32, f32::max);
            let factor = width_px.map_or(1.0, |w| (f64::from(w) / scale) as f32 / widest);
            let resize = factor.is_finite() && factor != 1.0;
            if style == s.style && !resize {
                return StrokeEdit::Keep;
            }
            if !resize {
                return StrokeEdit::Replace(s.restyled(style));
            }
            let points = s.iter_points().map(|p| Point { width: p.width * factor, ..p }).collect();
            StrokeEdit::Replace(TileStroke::new(style, s.group, points, s.offset, s.drawn_zoom))
        });
        if changes.is_empty() {
            return;
        }
        let wrapped: Vec<(u64, Change)> = changes.into_iter().map(|c| (pid, c)).collect();
        match self.history.undo.last_mut() {
            Some(UndoAction::Edit { strokes: last, embeds }) if merge && self.history.restyled && embeds.is_empty() => {
                last.extend(wrapped);
                self.history.redo.clear();
                self.bump_nav();
                self.publish();
            }
            _ => self.record_strokes(wrapped),
        }
        self.history.restyled = true;
    }

}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Tool;
    use canvas_model::document::Space;

    fn total_strokes(session: &Session) -> usize {
        match &session.document.space {
            Space::Infinite { scene, .. } => scene.tiles().iter().map(|t| t.strokes.len()).sum(),
            Space::Pages { pages, .. } => pages.iter().flat_map(|p| p.scene.tiles()).map(|t| t.strokes.len()).sum(),
        }
    }

    fn draw_strokes(session: &mut Session, count: usize, start_id: u64, x0: f64, y0: f64) {
        session.set_tool(Tool::Draw);
        for i in 0..count {
            let id = start_id + i as u64;
            let x = x0 + (i % 10) as f64 * 4.0;
            let y = y0 + (i / 10) as f64 * 4.0;
            let t = id * 1000;
            session.pointer_down(id, x, y, None, t);
            session.pointer_move(id, x + 2.0, y + 2.0, None, t + 100);
            session.pointer_up(id, t + 200);
        }
    }

    #[test]
    fn hidden_1000x_and_mixed_selection_clone_copy_paste_cut_across_thresholds() {
        for count in [1usize, 63, 64, 65] {
            let mut session = Session::default();
            session.set_viewport(800.0, 600.0);
            session.set_zoom_log10(3.0, false);
            draw_strokes(&mut session, count, 1, 380.0, 280.0);
            assert_eq!(total_strokes(&session), count);

            session.set_zoom_log10(0.0, false);
            session.set_tool(Tool::Select);
            session.set_select_mode(SelectMode::Rectangle);
            session.pointer_down(10_000, 300.0, 200.0, None, 900_000);
            session.pointer_move(10_000, 500.0, 400.0, None, 900_100);
            session.pointer_up(10_000, 900_200);
            assert_eq!(session.selection_count() as usize, count);

            session.clone_selection();
            assert_eq!(
                total_strokes(&session),
                count * 2,
                "clone_selection lost hidden 1000x strokes at count={count}"
            );
            assert_eq!(session.selection_count() as usize, count);

            session.undo();
            assert_eq!(total_strokes(&session), count);
            session.redo();
            assert_eq!(total_strokes(&session), count * 2);

            session.undo();
            session.pointer_down(10_001, 300.0, 200.0, None, 910_000);
            session.pointer_move(10_001, 500.0, 400.0, None, 910_100);
            session.pointer_up(10_001, 910_200);
            assert!(!session.copy_selection());
            session.cut_selection();
            assert_eq!(total_strokes(&session), count);
        }
    }

    #[test]
    fn mixed_depth_partial_and_whole_clone_preserves_unselected_and_reopen_precision() {
        let mut session = Session::default();
        session.set_viewport(800.0, 600.0);
        draw_strokes(&mut session, 20, 1, 360.0, 260.0);
        draw_strokes(&mut session, 10, 100, 50.0, 50.0);

        session.set_zoom_log10(3.0, false);
        draw_strokes(&mut session, 70, 200, 380.0, 280.0);

        session.set_zoom_log10(0.0, false);
        session.set_tool(Tool::Select);
        session.set_select_mode(SelectMode::Rectangle);
        session.pointer_down(20_000, 340.0, 240.0, None, 950_000);
        session.pointer_move(20_000, 460.0, 360.0, None, 950_100);
        session.pointer_up(20_000, 950_200);
        assert_eq!(session.selection_count(), 90);

        session.clone_selection();
        assert_eq!(total_strokes(&session), 190);
        assert_eq!(session.selection_count(), 90);

        session.set_zoom_log10(3.0, false);
        let snap = session.snapshot();
        let reloaded = snap.scene.reloaded();
        assert_eq!(reloaded.tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 190);
    }
}
