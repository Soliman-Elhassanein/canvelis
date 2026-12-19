use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use canvas_model::coords::{cell_scale, Camera, CanvasPos};
use canvas_model::document::Space;
use canvas_model::embed::{Embed, EmbedContent, EmbedPlace, FloatingState};
use canvas_model::paper::page_camera_for;
use canvas_model::scene::{Change, Scene, StrokeEdit, TileStroke};
use canvas_model::select::transformed;
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};

use crate::history::{EmbedChange, UndoAction};
use crate::images::IntakeItem;
use crate::session::{embed_lists, page_rects_for, Session};

/// A selection box is never drawn smaller than this, so its handles never overlap.
pub const SELECTION_MIN_PX: f64 = 96.0;
const HANDLE_REACH_PX: f64 = 48.0 / 2.0;
/// The rotate handle sits this far above the box's top edge.
pub const ROTATE_HANDLE_PX: f64 = 40.0;
const TAP_PX: f64 = 8.0;
pub(crate) const CLONE_SHIFT_PX: f64 = 24.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectMode {
    Lasso,
    Rectangle,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Drag { Move, Resize, Rotate }

pub enum Selecting {
    Lasso { id: u64, points: Vec<[f64; 2]>, target_page_id: Option<u64> },
    /// While dragged, frames leave the selection out and draw a floating copy that follows the
    /// pointer. `serial` is new for every drag.
    Drag { id: u64, serial: u64, kind: Drag, pivot: [f64; 2], start: [f64; 2], now: [f64; 2], size: f64 },
}

impl Selecting {
    pub fn id(&self) -> u64 { match self { Self::Lasso { id, .. } | Self::Drag { id, .. } => *id } }
}

pub fn corners(a: [f64; 2], b: [f64; 2]) -> [[f64; 2]; 4] { [a, [b[0], a[1]], b, [a[0], b[1]]] }

/// A pinned place scaled by `k` around the screen point `pivot`, then moved `d` screen px. The
/// origin is refined to the view's level first, so a small move keeps its precision when zoomed in.
fn moved_place(
    origin: &CanvasPos, size: [f64; 2], cam: &Camera, [w, h]: [f64; 2], pivot: [f64; 2], k: f64, d: [f64; 2],
) -> Option<EmbedPlace> {
    let level = origin.level.max(cam.view_level);
    let units = cell_scale(origin.level, level, 1.0);
    let origin = origin.at_level(level);
    let scale = cell_scale(level, cam.view_level, cam.zoom);
    let p = cam.canvas_to_screen(&origin, w, h);
    let delta: [f64; 2] = std::array::from_fn(|i| ((k - 1.0) * (p[i] - pivot[i]) + d[i]) / scale);
    let size = size.map(|side| side * units * k);
    (delta.iter().chain(&size).all(|v| v.is_finite()) && size.iter().all(|v| *v > 0.0))
        .then(|| EmbedPlace::Pinned { origin: origin.shifted(delta), size })
}

/// A clipboard entry: ink at screen offsets from the copied box, or an image.
pub enum Clip {
    Ink { style: StrokeStyle, group: u32, points: Vec<Point> },
    Embed { source_id: u32, name: String, rect: [f64; 4], asset: Option<IntakeItem> },
}

impl Session {
    pub fn set_select_mode(&mut self, mode: SelectMode) { self.tools.select_mode = mode; }

    pub fn selection_count(&self) -> u32 { (self.interaction.selection.len() + self.interaction.selected_embeds.len()) as u32 }

    pub fn can_paste(&self) -> bool { !self.clipboard.is_empty() }

    pub fn clear_selection(&mut self) {
        self.history.restyled = false;
        self.interaction.selecting = None;
        if !self.interaction.selected_embeds.is_empty() {
            self.interaction.selected_embeds.clear();
            self.bump_nav();
        }
        if !self.interaction.selection.is_empty() {
            self.interaction.selection = Arc::default();
            self.interaction.selection_page_id = 0;
            self.bump_nav();
        }
    }

    /// Selects pinned embeds of one scene, as after an add; ids in other scenes are left out.
    pub fn select_embeds(&mut self, ids: &[u32]) {
        if !self.idle() {
            return;
        }
        self.clear_selection();
        let Some((Some(pid), list)) = embed_lists(&self.document.space, &[])
            .find(|(_, list)| list.iter().any(|e| ids.contains(&e.id)))
        else { return; };
        self.interaction.selected_embeds = list.iter().filter(|e| ids.contains(&e.id)).map(|e| e.id).collect();
        self.interaction.selection_page_id = pid;
        self.bump_nav();
    }

    /// The selected pinned embeds with their exact screen rectangles.
    pub fn selected_embed_rects(&self) -> Vec<(u32, [f64; 4])> {
        if self.interaction.selected_embeds.is_empty() {
            return vec![];
        }
        let Some((scene, cam)) = self.active_selection_context() else { return vec![]; };
        scene.embed_rects(&cam, self.view.viewport)
            .filter(|(e, _)| self.interaction.selected_embeds.contains(&e.id))
            .map(|(e, r)| (e.id, r)).collect()
    }

    /// The selection box and its unpadded size. A box with an embed is its exact outline, so the
    /// corner handles sit on the picture's corners.
    pub fn selection_box(&self) -> Option<([f64; 4], [f64; 2])> {
        if self.interaction.selection.is_empty() && self.interaction.selected_embeds.is_empty() {
            return None;
        }
        let (scene, cam) = self.active_selection_context()?;
        let mut b = if self.interaction.selection.is_empty() {
            [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY]
        } else {
            scene.screen_bounds(&cam, self.view.viewport, &self.interaction.selection)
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
            let grab = if self.interaction.selected_embeds.is_empty() && near([c[0], b[1] - ROTATE_HANDLE_PX]) {
                Some((Drag::Rotate, c))
            } else if let Some(i) = (0..4).find(|&i| near(corners[i])) {
                Some((Drag::Resize, corners[(i + 2) % 4]))
            } else if near(c) || (at[0] >= b[0] && at[0] <= b[2] && at[1] >= b[1] && at[1] <= b[3]) {
                Some((Drag::Move, c))
            } else {
                None
            };
            if let Some((kind, pivot)) = grab {
                if self.active_selection_context().is_some() {
                    self.interaction.drags += 1;
                    self.interaction.selecting = Some(Selecting::Drag {
                        id, serial: self.interaction.drags, kind, pivot, start: at, now: at, size: size[0].max(size[1]),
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
        self.interaction.selecting = Some(Selecting::Lasso { id, points: vec![at], target_page_id });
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

    pub(crate) fn finish_select(&mut self, selecting: Selecting) {
        match selecting {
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
                    self.interaction.selection_page_id = pid;
                    self.interaction.selection = ink.into();
                    self.interaction.selected_embeds = embeds;
                    self.bump_nav();
                }
            }
            Selecting::Drag { kind, pivot, start, now, size, .. } => {
                self.bump_nav();
                let (k, theta, d) = Self::drag_amount(kind, pivot, start, now, size);
                self.transform_selection(pivot, k, theta, d);
            }
        }
    }

    pub fn transform_selection(&mut self, pivot: [f64; 2], k: f64, theta: f64, d: [f64; 2]) {
        if !k.is_finite() || k <= 0.0 || (theta != 0.0 && !self.interaction.selected_embeds.is_empty())
            || (k == 1.0 && theta == 0.0 && d == [0.0; 2])
        {
            return;
        }
        let pid = self.interaction.selection_page_id;
        let sel = self.interaction.selection.clone();
        let ids = self.interaction.selected_embeds.clone();
        let vp = self.view.viewport;
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let mut placed = Vec::new();
        for (index, e) in scene.embeds.iter_mut().enumerate() {
            let EmbedPlace::Pinned { origin, size } = &e.place else { continue; };
            if !ids.contains(&e.id) {
                continue;
            }
            if let Some(after) = moved_place(origin, *size, &cam, vp, pivot, k, d) {
                let before = std::mem::replace(&mut e.place, after.clone());
                placed.push(EmbedChange::Placed {
                    id: e.id, before, after, before_scene: Some(pid), after_scene: Some(pid),
                    before_index: index, after_index: index,
                });
            }
        }
        let changes = scene.edit(&cam, vp, &sel, pivot, |s, scale, pu| {
            let (offset, points) = transformed(s.offset, &s.points, pu, k, theta, [d[0] / scale, d[1] / scale]);
            if !offset.iter().all(|v| v.is_finite())
                || points
                    .as_ref()
                    .is_some_and(|ps| ps.iter().any(|p| !p.x.is_finite() || !p.y.is_finite() || !p.width.is_finite()))
            {
                return StrokeEdit::Keep;
            }
            let drawn_zoom = if s.drawn_zoom > 0.0 && k.is_finite() && k > 0.0 {
                let scaled = (f64::from(s.drawn_zoom) / k) as f32;
                if scaled.is_finite() && scaled > 0.0 { scaled } else { s.drawn_zoom }
            } else {
                s.drawn_zoom
            };
            StrokeEdit::Replace(TileStroke::new(
                s.style,
                s.group,
                points.unwrap_or_else(|| s.points.clone()),
                offset,
                drawn_zoom,
            ))
        });
        let strokes: Vec<_> = changes.into_iter().map(|c| (pid, c)).collect();
        self.record_edit(strokes, placed);
    }

    pub(crate) fn record_edit(&mut self, strokes: Vec<(u64, Change)>, embeds: Vec<EmbedChange>) {
        if embeds.is_empty() {
            return self.record_strokes(strokes);
        }
        self.record_action(UndoAction::Edit { strokes, embeds });
    }

    /// Moves the selection by screen pixels, as one undo step (arrow keys).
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
        let pid = self.interaction.selection_page_id;
        let sel = self.interaction.selection.clone();
        let vp = self.view.viewport;
        let ids = std::mem::take(&mut self.interaction.selected_embeds);
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let mut removed = Vec::new();
        for index in (0..scene.embeds.len()).rev() {
            if ids.contains(&scene.embeds[index].id) {
                removed.push(EmbedChange::Removed(Some(pid), index, scene.embeds.remove(index)));
            }
        }
        let changes = scene.edit(&cam, vp, &sel, [0.0; 2], |_, _, _| StrokeEdit::Delete);
        let wrapped = changes.into_iter().map(|c| (pid, c)).collect();
        self.record_edit(wrapped, removed);
        self.interaction.selection = Arc::default();
        self.interaction.selection_page_id = 0;
    }

    pub(crate) fn copied(&self) -> (Vec<Clip>, Vec<(usize, usize)>, [f64; 2]) {
        let Some((scene, cam)) = self.active_selection_context() else {
            return (vec![], vec![], [0.0; 2]);
        };
        let Some((b, [w, h])) = self.selection_box() else { return (vec![], vec![], [0.0; 2]); };
        let at = [(b[0] + b[2] - w) / 2.0, (b[1] + b[3] - h) / 2.0];
        let (copied, mut clips): (Vec<_>, Vec<_>) = scene
            .screen_strokes(&cam, self.view.viewport, &self.interaction.selection, at)
            .into_iter()
            .map(|s| (s.tile_index, Clip::Ink { style: s.style, group: s.group, points: s.points }))
            .unzip();
        clips.extend(scene.embed_rects(&cam, self.view.viewport)
            .filter(|(e, [_, _, w, h])| self.interaction.selected_embeds.contains(&e.id) && canvas_model::embed::valid_size([*w, *h]))
            .map(|(e, [x, y, w, h])| self.embed_clip(e, [x - at[0], y - at[1], w, h])));
        (clips, copied, at)
    }

    pub fn copy_floating_embed(&mut self, id: u32, cut: bool) -> bool {
        if !self.embeds_idle() {
            return false;
        }
        let Some(embed) = self.document.floating_embeds.iter().find(|embed| embed.id == id) else {
            return false;
        };
        let EmbedPlace::Floating { rect: [_, _, width, height], state: FloatingState::Open } = embed.place else {
            return false;
        };
        let clip = self.embed_clip(embed, [0.0, 0.0, width, height]);
        if cut && !self.delete_embed(id) {
            return false;
        }
        self.clipboard = vec![clip];
        true
    }

    pub(crate) fn embed_clip(&self, embed: &Embed, rect: [f64; 4]) -> Clip {
        let EmbedContent::Image { asset_id } = embed.content;
        let asset = self.document.assets.iter().find(|a| a.id == asset_id && !embed.damaged).map(|a| IntakeItem {
            bytes: a.bytes.clone(), mime: a.mime, width_px: a.width_px, height_px: a.height_px,
            name: embed.name.clone(), sha256: a.sha256,
        });
        Clip::Embed { source_id: embed.id, name: embed.name.clone(), rect, asset }
    }

    pub fn copy_selection(&mut self) -> bool {
        let (clips, _, _) = self.copied();
        if clips.is_empty() { return false; }
        self.clipboard = clips;
        true
    }

    /// Copies, then deletes only what was copied, so strokes too small to copy are never lost.
    pub fn cut_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let (clips, copied, _) = self.copied();
        if clips.is_empty() {
            return;
        }
        self.interaction.selected_embeds.retain(|id| clips.iter().any(|clip|
            matches!(clip, Clip::Embed { source_id, .. } if source_id == id)));
        self.clipboard = clips;
        self.interaction.selection = copied.into();
        self.delete_selection();
    }

    pub fn clone_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let pid = self.interaction.selection_page_id;
        let (clips, _, at) = self.copied();
        self.paste_clips(&clips, [at[0] + CLONE_SHIFT_PX, at[1] + CLONE_SHIFT_PX], Some(pid));
    }

    /// Pastes the clipboard with its box's top-left corner at screen point (x, y).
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
        let [w, h] = self.view.viewport;
        let mut places = Vec::new();
        for clip in clips {
            let Clip::Embed { name, rect: [x, y, width, height], asset, .. } = clip else { continue; };
            let point = [at[0] + x, at[1] + y];
            let size = [width / cam.zoom, height / cam.zoom];
            if !point.iter().all(|v| v.is_finite()) || !canvas_model::embed::valid_size(size) { return; }
            let origin = cam.screen_to_canvas(point[0], point[1], w, h).at_level(cam.view_level);
            places.push((name, EmbedPlace::Pinned { origin, size }, asset));
        }
        if !places.is_empty() {
            if !self.can_add_embed_copies(places.len()) { return; }
            let budget = self.add_budget();
            let mut hashes: HashSet<_> = budget.hashes.into_iter().collect();
            let bytes: usize = places.iter().filter_map(|(_, _, asset)| asset.as_ref())
                .filter(|a| hashes.insert(a.sha256.to_vec())).map(|a| a.bytes.len()).sum();
            if bytes > budget.bytes_left as usize { return; }
        }
        self.clear_selection();
        let mut added = Vec::new();
        for (name, place, asset) in places {
            let asset_id = if let Some(asset) = asset {
                self.register_asset_internal(asset, false).expect("validated clipboard image")
            } else {
                let id = self.allocate_asset_id();
                self.missing_asset_ids.insert(id);
                id
            };
            let id = self.next_embed_id as u32;
            self.next_embed_id += 1;
            let embed = Embed {
                id, name: name.clone(), place, content: EmbedContent::Image { asset_id }, damaged: asset.is_none(),
            };
            let list = self.embed_list_mut(Some(pid));
            added.push(EmbedChange::Added(Some(pid), list.len(), embed.clone()));
            list.push(embed);
            self.interaction.selected_embeds.push(id);
        }
        let anchor = cam.screen_to_canvas(at[0], at[1], w, h).at_level(cam.view_level);
        let zoom = cam.zoom as f32;
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let mut groups = HashMap::new();
        let mut changes = Vec::new();
        let mut sel = Vec::new();
        scene.start_fresh_tile();
        for clip in clips {
            let Clip::Ink { style, group, points } = clip else { continue; };
            let group = *groups.entry(*group).or_insert_with(|| scene.new_group());
            let points = points.iter()
                .map(|p| Point { x: p.x / zoom, y: p.y / zoom, width: p.width / zoom })
                .collect();
            let change = scene.insert(&anchor, *style, group, zoom, points);
            sel.push(change.tile_index());
            changes.push((pid, change));
        }
        scene.start_fresh_tile();
        self.interaction.selection = sel.into();
        self.interaction.selection_page_id = pid;
        self.record_edit(changes, added);
    }

    /// Recolors or resizes the width of selected strokes of one kind only.
    pub fn restyle_selection(&mut self, highlighter: bool, color: Option<u32>, width_px: Option<f32>, merge: bool) {
        if !self.idle() {
            return;
        }
        let kind = if highlighter { BrushKind::Highlight } else { BrushKind::Pen };
        let color = color.map(|c| c | 0xFF00_0000);
        let width_px = width_px.filter(|w| w.is_finite() && *w > 0.0);
        let pid = self.interaction.selection_page_id;
        let sel = self.interaction.selection.clone();
        let vp = self.view.viewport;
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let changes = scene.edit(&cam, vp, &sel, [0.0; 2], |s, scale, _| {
            if s.style.kind != kind {
                return StrokeEdit::Keep;
            }
            let style = StrokeStyle { kind, color: color.unwrap_or(s.style.color) };
            let widest = s.points.iter().map(|p| p.width).fold(0.0f32, f32::max);
            let factor = width_px.map_or(1.0, |w| (f64::from(w) / scale) as f32 / widest);
            let resize = factor.is_finite() && factor != 1.0;
            if style == s.style && !resize {
                return StrokeEdit::Keep;
            }
            let points = if resize {
                s.points.iter().map(|p| Point { width: p.width * factor, ..*p }).collect()
            } else {
                s.points.clone()
            };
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
