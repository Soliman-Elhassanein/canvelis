use std::collections::HashMap;
use std::sync::Arc;

use canvas_model::coords::Camera;
use canvas_model::document::Space;
use canvas_model::interaction::{DragState, Rest};
use canvas_model::order::{self, OrderKey};
use canvas_model::paper::page_camera_for;
use canvas_model::scene::{AffineMap, Change, Scene, StrokeEdit, TileStroke};
use canvas_model::shape::{curve, curve_bounds};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};

use crate::embeds::{embed_lists, Clip, CLONE_SHIFT_PX};
use crate::history::{EmbedChange, UndoAction};
use crate::session::{page_rects_for, Session};

pub const SELECTION_MIN_PX: f64 = 96.0;
const HANDLE_REACH_PX: f64 = 48.0 / 2.0;
pub const ROTATE_HANDLE_PX: f64 = 40.0;
const TAP_PX: f64 = 8.0;
const PULL_SLOP_PX: f64 = 2.0;
const LEAST_PX: f64 = 4.0;
const STRAIGHT_PX: f64 = 1.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectMode {
    Lasso,
    Rectangle,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Corner { Shape, Size }

pub enum Drag { Move, Rotate, Size { size: [f64; 2] }, Shape { lines: Vec<Vec<Point>>, curves: Vec<Point> } }

impl Drag {
    fn state(&self, id: u64, pivot: [f64; 2], start: [f64; 2], now: [f64; 2]) -> DragState {
        let home = DragState::at_home(id, pivot);
        let by = [now[0] - start[0], now[1] - start[1]];
        let pulled = by[0].abs() + by[1].abs() > PULL_SLOP_PX;
        match self {
            Self::Move => DragState { moved: by, ..home },
            Self::Rotate => {
                let turn = |at: [f64; 2]| (at[1] - pivot[1]).atan2(at[0] - pivot[0]);
                DragState { angle: turn(now) - turn(start), ..home }
            }
            Self::Size { size: [w, h] } if pulled => {
                let least = (LEAST_PX / w.max(*h)).min(1.0);
                let scale = 1.0 + (h * by[1] - w * by[0]) / (w * w + h * h);
                DragState { scale: if scale.is_finite() { scale.max(least) } else { 1.0 }, ..home }
            }
            Self::Shape { lines, curves } if pulled => {
                let stretch = [0, 1].map(|axis| pulled_axis(curves, axis, by[axis]));
                let b = stretched_bounds(lines, stretch);
                let moved = [0, 1].map(|axis| -b[if stretch[axis] < 0.0 { axis + 2 } else { axis }]);
                DragState { stretch: Some(stretch), moved, ..home }
            }
            Self::Size { .. } => home,
            Self::Shape { .. } => DragState { stretch: Some([1.0; 2]), ..home },
        }
    }

    fn carried(&self, drag: &DragState, [left, top, right, bottom]: [f64; 4]) -> [f64; 4] {
        let at = |axis: usize, v: f64| drag.pivot[axis] + drag.moved[axis] + drag.scale * (v - drag.pivot[axis]);
        match (self, drag.stretch) {
            (Self::Shape { lines, .. }, Some(stretch)) => {
                let b = stretched_bounds(lines, stretch);
                [0, 1, 2, 3].map(|side| b[side] + drag.pivot[side % 2] + drag.moved[side % 2])
            }
            _ => [at(0, left), at(1, top), at(0, right), at(1, bottom)],
        }
    }
}

fn stretched_bounds(lines: &[Vec<Point>], [sx, sy]: [f64; 2]) -> [f64; 4] {
    let mut stretched = Vec::new();
    lines.iter().fold([f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY], |b, line| {
        stretched.clear();
        stretched.extend(line.iter().map(|p| Point { x: (f64::from(p.x) * sx) as f32, y: (f64::from(p.y) * sy) as f32, ..*p }));
        let l = curve_bounds(&stretched, [0.0; 2]).map(f64::from);
        [b[0].min(l[0]), b[1].min(l[1]), b[2].max(l[2]), b[3].max(l[3])]
    })
}

fn pulled_axis(curves: &[Point], axis: usize, by: f64) -> f64 {
    let line = curves.iter().map(|p| f64::from([p.x, p.y][axis]));
    let [low, high] = line.fold([f64::INFINITY, f64::NEG_INFINITY], |[low, high], at| [low.min(at), high.max(at)]);
    let long = |by: f64| {
        let [low, high] = curves.iter().fold([(f64::INFINITY, 0.0), (f64::NEG_INFINITY, 0.0)], |[low, high], p| {
            let at = f64::from([p.x, p.y][axis]);
            let half = f64::from(p.width) / 2.0;
            [
                if at * by - half < low.0 { (at * by - half, at) } else { low },
                if at * by + half > high.0 { (at * by + half, at) } else { high },
            ]
        });
        (high.0 - low.0, high.1 - low.1)
    };
    let (now, thinnest) = (long(1.0).0, long(0.0).0);
    if by == 0.0 || !by.is_finite() || !(high - low).is_finite() || high - low < STRAIGHT_PX {
        return 1.0;
    }
    let wanted = (now + by).abs().max(now.min(thinnest + LEAST_PX));
    let mut stretch = wanted / (high - low);
    for _ in 0..32 {
        let (reached, slope) = long(stretch);
        let next = stretch - (reached - wanted) / slope;
        if !next.is_finite() || (next - stretch).abs() <= 1e-9 * stretch {
            break;
        }
        stretch = next;
    }
    if now + by < 0.0 { -stretch } else { stretch }
}

pub enum Selecting {
    Lasso { id: u64, points: Vec<[f64; 2]>, target_page_id: Option<u64> },
    Drag { id: u64, serial: u64, kind: Drag, pivot: [f64; 2], start: [f64; 2], now: [f64; 2] },
}

impl Selecting {
    pub fn id(&self) -> u64 { match self { Self::Lasso { id, .. } | Self::Drag { id, .. } => *id } }
}

struct Rested {
    at: Rest,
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

    pub(crate) fn rested(&self, drag: Option<&DragState>) -> Option<Rest> {
        let rested = self.rested.as_ref()?.at;
        Some(drag.map_or(rested, |drag| rested.carried_by(drag)))
    }

    pub(crate) fn forget_rest(&mut self) { self.rested = None; }

    fn rest(&mut self, drag: &DragState) { self.rested = Some(Rested { at: drag.rest(), strokes: Arc::clone(&self.strokes) }); }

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
                self.interaction.select.rest(&DragState::at_home(serial, pivot));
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
            Some(Selecting::Drag { serial, kind, pivot, start, now, .. }) => {
                (Vec::new(), Some(kind.state(*serial, *pivot, *start, *now)))
            }
            None => (Vec::new(), None),
        }
    }

    pub(crate) fn layer_selection(&self) -> &SelectState { &self.interaction.select }

    pub(crate) fn moved_ink(&mut self, strokes: Vec<(usize, usize)>) {
        self.interaction.select.strokes = strokes.into();
        self.interaction.select.forget_rest();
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
        let wanted = |id: u32| ids.contains(&id) && !self.view.minimized_recorders.contains(&id);
        let Some((Some(pid), list)) = embed_lists(&self.document.space, &[])
            .find(|(_, list)| list.iter().any(|e| wanted(e.id)))
        else { return; };
        self.interaction.select.embeds = list.iter().filter(|e| wanted(e.id)).map(|e| e.id).collect();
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

    fn true_selection_box(&self) -> Option<[f64; 4]> {
        let select = &self.interaction.select;
        if select.strokes.is_empty() && select.embeds.is_empty() {
            return None;
        }
        let (scene, cam) = self.active_selection_context()?;
        let ink = scene.screen_bounds(&cam, self.view.viewport, &select.strokes);
        let b = self.selected_embed_rects().iter().fold(ink, |b, (_, [x, y, w, h])| {
            [b[0].min(*x), b[1].min(*y), b[2].max(x + w), b[3].max(y + h)]
        });
        b.iter().all(|v| v.is_finite()).then_some(b)
    }

    fn roomy(&self, b: [f64; 4]) -> [f64; 4] {
        let least = if self.interaction.select.embeds.is_empty() { SELECTION_MIN_PX } else { 0.0 };
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        let half = [b[2] - b[0], b[3] - b[1]].map(|s| s.max(least) / 2.0);
        [c[0] - half[0], c[1] - half[1], c[0] + half[0], c[1] + half[1]]
    }

    pub fn selection_box(&self) -> Option<([f64; 4], [f64; 2])> {
        let b = self.true_selection_box()?;
        Some((self.roomy(b), [b[2] - b[0], b[3] - b[1]]))
    }

    pub(crate) fn shown_selection_box(&self, drag: Option<&DragState>) -> Option<[f64; 4]> {
        let b = self.true_selection_box()?;
        Some(self.roomy(match (&self.interaction.select.gesture, drag) {
            (Some(Selecting::Drag { kind, .. }), Some(drag)) => kind.carried(drag, b),
            _ => b,
        }))
    }

    pub fn start_pull(&mut self, id: u64, at: [f64; 2], corner: Corner) {
        if !self.idle() || !at.iter().all(|v| v.is_finite()) {
            return;
        }
        let Some(b) = self.true_selection_box() else { return; };
        match corner {
            Corner::Size => self.grab(id, at, Drag::Size { size: [b[2] - b[0], b[3] - b[1]] }, [b[2], b[1]]),
            Corner::Shape if self.interaction.select.embeds.is_empty() => {
                let pivot = [b[0], b[1]];
                let Some((scene, cam)) = self.active_selection_context() else { return; };
                let lines = scene.screen_lines(&cam, self.view.viewport, &self.interaction.select.strokes, pivot);
                let mut curves = Vec::new();
                lines.iter().for_each(|line| curve(line, |p| curves.push(p)));
                self.grab(id, at, Drag::Shape { lines, curves }, pivot);
            }
            Corner::Shape => {}
        }
    }

    fn grab(&mut self, id: u64, at: [f64; 2], kind: Drag, pivot: [f64; 2]) {
        let select = &mut self.interaction.select;
        select.drags += 1;
        select.rested.take_if(|rested| !Arc::ptr_eq(&rested.strokes, &select.strokes));
        select.gesture = Some(Selecting::Drag { id, serial: select.drags, kind, pivot, start: at, now: at });
        self.bump_nav();
    }

    pub fn start_select(&mut self, id: u64, at: [f64; 2]) {
        if let Some((b, _)) = self.selection_box() {
            let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
            let near = |h: [f64; 2]| (at[0] - h[0]).abs() <= HANDLE_REACH_PX && (at[1] - h[1]).abs() <= HANDLE_REACH_PX;
            if self.interaction.select.embeds.is_empty() && near([c[0], b[1] - ROTATE_HANDLE_PX]) {
                return self.grab(id, at, Drag::Rotate, c);
            }
            if near(c) || (at[0] >= b[0] && at[0] <= b[2] && at[1] >= b[1] && at[1] <= b[3]) {
                return self.grab(id, at, Drag::Move, c);
            }
        }
        let target_page_id = match &self.document.space {
            Space::Infinite { .. } => Some(0),
            Space::Pages { .. } => self.hit_page_at(at[0], at[1]).map(|(_, pid, _)| pid),
        };
        self.interaction.select.gesture = Some(Selecting::Lasso { id, points: vec![at], target_page_id });
    }

    pub fn ink_above_embed(&self, x: f64, y: f64) -> bool {
        self.scene_by_id(0).is_some_and(|scene| {
            scene.pick_at_with_visibility(&self.view.camera, self.view.viewport, [x, y], TAP_PX,
                |id| !self.view.minimized_recorders.contains(&id)).is_some()
        })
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
                let visible = |id| !self.view.minimized_recorders.contains(&id);
                let hits = |scene: &Scene, cam: &Camera| {
                    if tap {
                        let ink: Vec<_> = scene.pick_at_with_visibility(cam, viewport, start, TAP_PX, visible).into_iter().collect();
                        let embeds = if ink.is_empty() {
                            scene.embed_at_with_visibility(cam, viewport, start, visible).into_iter().collect()
                        } else {
                            vec![]
                        };
                        (ink, embeds)
                    } else {
                        let ink = scene.select_with_visibility(cam, viewport, &poly, visible);
                        let embeds = scene.embed_rects(cam, viewport)
                            .filter(|(e, rect)| visible(e.id) && canvas_model::embed::lasso_picks(&poly, *rect))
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
            Selecting::Drag { serial, kind, pivot, start, now, .. } => {
                self.bump_nav();
                let drag = kind.state(serial, pivot, start, now);
                let before = self.snapshot();
                match drag.stretch {
                    Some([sx, sy]) => self.transform_by(pivot, [sx, 0.0, 0.0, sy], 1.0, drag.moved),
                    None => self.transform_selection(pivot, drag.scale, drag.angle, drag.moved),
                }
                let still = Arc::ptr_eq(&before, &self.snapshot());
                self.interaction.select.rest(&if still { DragState::at_home(serial, pivot) } else { drag });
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
        self.transform_by(pivot, linear, (m00 * m11 - m01 * m10).abs().sqrt(), d);
    }

    fn transform_by(&mut self, pivot: [f64; 2], linear: [f64; 4], pen: f64, d: [f64; 2]) {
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
        let changes = scene.transform_affine(&cam, vp, &sel, pivot, AffineMap { linear, translate: d, width_scale: pen });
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
        let mut entries = Vec::new();
        let mut copied = Vec::new();
        for ink in scene.screen_instances(&cam, self.view.viewport, &self.interaction.select.strokes, at) {
            let (tile, index) = ink.tile_index;
            let key = (scene.tiles()[tile].order.clone(), 1u8, tile, index);
            copied.push(ink.tile_index);
            entries.push((key, Clip::Ink(ink)));
        }
        let default_key = OrderKey::default();
        for (idx, (e, [x, y, w, h])) in scene.embed_rects(&cam, self.view.viewport).enumerate() {
            if !self.interaction.select.embeds.contains(&e.id) || !canvas_model::embed::valid_size([w, h]) {
                continue;
            }
            let raised = e.order > default_key || scene.has_ink_below(&e.order);
            if let Some(clip) = self.embed_clip(e, [x - at[0], y - at[1], w, h], raised) {
                entries.push(((e.order.clone(), 0u8, idx, 0usize), clip));
            }
        }
        entries.sort_by(|a, b| a.0.cmp(&b.0));
        let clips = entries.into_iter().map(|(_, clip)| clip).collect();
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
        let mut ceiling = self.scene_by_id(pid).map(|scene| scene.highest_key()).unwrap_or_default();
        for clip in clips {
            if matches!(clip, Clip::Embed { raised: true, .. }) {
                let Some(next) = order::after(&ceiling) else { return; };
                ceiling = next;
            }
        }
        self.clear_selection();
        let [w, h] = self.view.viewport;
        let anchor = cam.screen_to_canvas(at[0], at[1], w, h).at_level(cam.view_level);
        let zoom = cam.zoom as f32;
        let mut places = places.into_iter();
        let mut added = Vec::new();
        let mut groups = HashMap::new();
        let mut changes = Vec::new();
        let mut sel = Vec::new();
        let mut scratch = Vec::new();
        self.scene_by_id_mut(pid).unwrap().start_fresh_tile();
        for clip in clips {
            match clip {
                Clip::Embed { raised, .. } => {
                    let placed = places.next().expect("place per embed clip");
                    let key = {
                        let scene = self.scene_by_id(pid).unwrap();
                        if *raised {
                            order::after(&scene.highest_key()).expect("checked above")
                        } else {
                            scene.order_for_new_embed(&placed.place)
                        }
                    };
                    added.push(self.add_embed_clip(pid, placed, key));
                    if *raised {
                        self.scene_by_id_mut(pid).unwrap().start_fresh_tile();
                    }
                }
                Clip::FloatingWeb { name, address, size: [width, height] } => {
                    self.add_web(name, address, [at[0], at[1], *width, *height]);
                    return;
                }
                Clip::Ink(ink) => {
                    let scene = self.scene_by_id_mut(pid).unwrap();
                    let group = *groups.entry(ink.group).or_insert_with(|| scene.new_group());
                    let change = scene.insert_with(&anchor, |offset| {
                        TileStroke::shared(ink.style, group, ink.pasted_at(zoom), offset, zoom, &mut scratch).timed(ink.time)
                    });
                    sel.push(change.tile_index());
                    match (changes.last_mut(), change) {
                        (Some((_, Change::Splice { tile, index, inserted, .. })),
                         Change::Splice { tile: next_tile, index: next_index, inserted: next, .. })
                            if *tile == next_tile && *index + inserted.len() == next_index => inserted.extend(next),
                        (_, change) => changes.push((pid, change)),
                    }
                }
            }
        }
        self.scene_by_id_mut(pid).unwrap().start_fresh_tile();
        self.interaction.select.embeds = added.iter().filter_map(|change| match change {
            EmbedChange::Added(_, _, embed) => Some(embed.id),
            _ => None,
        }).collect();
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
            let style = StrokeStyle { dash: s.style.dash, kind, color: color.unwrap_or(s.style.color) };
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
