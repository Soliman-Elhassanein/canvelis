use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use canvas_model::coords::Camera;
use canvas_model::document::{DocumentRevision, Space};
use canvas_model::interaction::{DragState, Rest};
use canvas_model::order::{self, OrderKey};
use canvas_model::paper::page_camera_for;
use canvas_model::scene::{AffineMap, Change, Scene, StrokeEdit, TileRevision, TileStroke};
use canvas_model::shape::{curve, curve_bounds};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};
use canvas_model::view::ViewState;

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

pub(crate) struct Held {
    pub(crate) drag: DragState,
    stretched: Option<[f64; 4]>,
}

impl From<DragState> for Held {
    fn from(drag: DragState) -> Self { Self { drag, stretched: None } }
}

impl Drag {
    fn held(&self, id: u64, pivot: [f64; 2], start: [f64; 2], now: [f64; 2]) -> Held {
        let home = DragState::at_home(id, pivot);
        let by = [now[0] - start[0], now[1] - start[1]];
        let pulled = by[0].abs() + by[1].abs() > PULL_SLOP_PX;
        match self {
            Self::Move => DragState { moved: by, ..home }.into(),
            Self::Rotate => {
                let turn = |at: [f64; 2]| (at[1] - pivot[1]).atan2(at[0] - pivot[0]);
                DragState { angle: turn(now) - turn(start), ..home }.into()
            }
            Self::Size { size: [w, h] } if pulled => {
                let least = (LEAST_PX / w.max(*h)).min(1.0);
                let scale = 1.0 + (h * by[1] - w * by[0]) / (w * w + h * h);
                DragState { scale: if scale.is_finite() { scale.max(least) } else { 1.0 }, ..home }.into()
            }
            Self::Shape { lines, curves } if pulled => {
                let stretch = [0, 1].map(|axis| pulled_axis(curves, axis, by[axis]));
                let b = stretched_bounds(lines, stretch);
                let moved = [0, 1].map(|axis| -b[if stretch[axis] < 0.0 { axis + 2 } else { axis }]);
                Held { drag: DragState { stretch: Some(stretch), moved, ..home }, stretched: Some(b) }
            }
            Self::Size { .. } => home.into(),
            Self::Shape { .. } => DragState { stretch: Some([1.0; 2]), ..home }.into(),
        }
    }

    fn carried(&self, Held { drag, stretched }: &Held, [left, top, right, bottom]: [f64; 4]) -> [f64; 4] {
        let at = |axis: usize, v: f64| drag.pivot[axis] + drag.moved[axis] + drag.scale * (v - drag.pivot[axis]);
        match (self, drag.stretch) {
            (Self::Shape { lines, .. }, Some(stretch)) => {
                let b = stretched.unwrap_or_else(|| stretched_bounds(lines, stretch));
                [0, 1, 2, 3].map(|side| b[side] + drag.pivot[side % 2] + drag.moved[side % 2])
            }
            _ => [at(0, left), at(1, top), at(0, right), at(1, bottom)],
        }
    }
}

fn stretched_bounds(lines: &[Vec<Point>], [sx, sy]: [f64; 2]) -> [f64; 4] {
    #[cfg(test)]
    tests::MEASURED.set(tests::MEASURED.get() + 1);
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

struct InkBounds {
    revision: DocumentRevision,
    view: ViewState,
    page: u64,
    camera: Camera,
    tiles: Vec<(usize, TileRevision)>,
    rect: [f64; 4],
}

#[derive(Default)]
pub struct SelectState {
    gesture: Option<Selecting>,
    strokes: Arc<[(usize, usize)]>,
    embeds: Vec<u32>,
    page_id: u64,
    drags: u64,
    rested: Option<Rested>,
    bounds: Mutex<Option<Box<InkBounds>>>,
}

impl SelectState {
    pub fn gesture(&self) -> Option<&Selecting> { self.gesture.as_ref() }
    pub fn strokes(&self) -> &Arc<[(usize, usize)]> { &self.strokes }
    pub fn embeds(&self) -> &[u32] { &self.embeds }
    pub fn page_id(&self) -> u64 { self.page_id }

    fn replace_strokes(&mut self, strokes: Arc<[(usize, usize)]>) {
        self.bounds = Mutex::default();
        self.strokes = strokes;
    }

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

    pub(crate) fn select_preview(&self) -> (Vec<[f64; 2]>, Option<Held>) {
        match &self.interaction.select.gesture {
            Some(Selecting::Lasso { points, .. }) => {
                let rectangle = self.tools.select_mode == SelectMode::Rectangle && points.len() > 1;
                (if rectangle { corners(points[0], points[points.len() - 1]).to_vec() } else { points.clone() }, None)
            }
            Some(Selecting::Drag { serial, kind, pivot, start, now, .. }) => {
                (Vec::new(), Some(kind.held(*serial, *pivot, *start, *now)))
            }
            None => (Vec::new(), None),
        }
    }

    pub(crate) fn layer_selection(&self) -> &SelectState { &self.interaction.select }

    pub(crate) fn moved_ink(&mut self, strokes: Vec<(usize, usize)>) {
        self.interaction.select.replace_strokes(strokes.into());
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
            self.interaction.select.replace_strokes(Arc::default());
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

    fn selected_ink_bounds(&self, scene: &Scene, camera: Camera) -> [f64; 4] {
        let select = &self.interaction.select;
        let strokes = &select.strokes;
        if strokes.len() < 2 || !select.embeds.is_empty() {
            return scene.screen_bounds(&camera, self.view.viewport, strokes);
        }
        let revision = self.snapshot().revision;
        let view = self.view();
        let page = select.page_id;
        let mut cache = select.bounds.lock().unwrap();
        if let Some(bounds) = cache.as_ref().filter(|bounds| {
            bounds.revision == revision && bounds.page == page && bounds.view == view && bounds.camera == camera
                && bounds.tiles.iter().all(|&(id, rev)| scene.tiles()[id].revision == rev)
        }) {
            return bounds.rect;
        }
        let rect = scene.screen_bounds(&camera, view.viewport, strokes);
        let tiles = strokes.chunk_by(|a, b| a.0 == b.0).map(|run| {
            let id = run[0].0;
            (id, scene.tiles()[id].revision)
        }).collect();
        *cache = Some(Box::new(InkBounds { revision, view, page, camera, tiles, rect }));
        rect
    }

    fn true_selection_box(&self) -> Option<[f64; 4]> {
        let select = &self.interaction.select;
        if select.strokes.is_empty() && select.embeds.is_empty() {
            return None;
        }
        let (scene, cam) = self.active_selection_context()?;
        let ink = self.selected_ink_bounds(scene, cam);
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

    pub(crate) fn shown_selection_box(&self, held: Option<&Held>) -> Option<[f64; 4]> {
        let b = self.true_selection_box()?;
        Some(self.roomy(match (&self.interaction.select.gesture, held) {
            (Some(Selecting::Drag { kind, .. }), Some(held)) => kind.carried(held, b),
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
                    self.interaction.select.replace_strokes(ink.into());
                    self.interaction.select.embeds = embeds;
                    self.bump_nav();
                }
            }
            Selecting::Drag { serial, kind, pivot, start, now, .. } => {
                self.bump_nav();
                let drag = kind.held(serial, pivot, start, now).drag;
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
        self.interaction.select.replace_strokes(Arc::default());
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
        self.interaction.select.replace_strokes(copied.into());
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
                            self.interaction.select.replace_strokes(new_sel.into());
                            self.interaction.select.page_id = pid;
                            self.record_edit(changes, Vec::new());
                            return;
                        }
                    }
                }
            }
        }
        let (clips, _, at) = self.copied();
        let _ = self.paste_clips(&clips, [at[0] + CLONE_SHIFT_PX, at[1] + CLONE_SHIFT_PX], Some(pid));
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
        let _ = self.paste_clips(&clips, [x, y], target_pid);
        self.clipboard = clips;
    }

    /// Encode the current selection into standalone clip bytes without touching
    /// the in-memory clipboard.
    pub fn capture_selection_clip(&self) -> Option<Vec<u8>> {
        let (clips, _, _) = self.copied();
        if clips.is_empty() {
            return None;
        }
        crate::embeds::clip_codec::encode_clips(&clips).ok()
    }

    /// Decode selection clip bytes and paste them at the viewport centre on the
    /// same target page `paste(x, y)` would use. Does not touch the clipboard.
    pub fn paste_clip_here(&mut self, bytes: &[u8]) -> Result<bool, String> {
        let clips = crate::embeds::clip_codec::decode_clips(bytes)?;
        if clips.is_empty() || !self.embeds_idle() {
            return Ok(false);
        }
        // With a zero/unset viewport there is no visible centre; [0, 0] maps to
        // the camera position because screen_to_canvas subtracts width/2.
        let center = [0, 1].map(|axis| {
            let side = self.view.viewport[axis];
            if side.is_finite() && side > 0.0 { side / 2.0 } else { 0.0 }
        });
        let target_pid = match &self.document.space {
            Space::Infinite { .. } => Some(0),
            Space::Pages { pages, .. } => self
                .hit_page_at(center[0], center[1])
                .map(|(_, pid, _)| pid)
                .or_else(|| pages.get(self.view.active_page_idx.min(pages.len().saturating_sub(1))).map(|p| p.id)),
        };
        let Some(pid) = target_pid else { return Ok(false); };
        if self.scene_by_id(pid).is_none() {
            return Ok(false);
        }
        Ok(self.paste_clips(&clips, center, Some(pid)))
    }

    pub(crate) fn paste_clips(&mut self, clips: &[Clip], at: [f64; 2], target_page_id: Option<u64>) -> bool {
        if clips.is_empty() { return false; }
        let Some(pid) = target_page_id else { return false; };
        let Some(cam) = self.page_camera_for_id(pid) else { return false; };
        let Some(places) = self.place_embed_clips(clips, at, &cam) else { return false; };
        let mut ceiling = self.scene_by_id(pid).map(|scene| scene.highest_key()).unwrap_or_default();
        for clip in clips {
            if matches!(clip, Clip::Embed { raised: true, .. }) {
                let Some(next) = order::after(&ceiling) else { return false; };
                ceiling = next;
            }
        }
        self.clear_selection();
        let [w, h] = self.view.viewport;
        let anchor = cam.screen_to_canvas(at[0], at[1], w, h).at_level(cam.view_level);
        let zoom = cam.zoom as f32;
        let mut places = places.into_iter();
        let mut added = Vec::new();
        let mut floating = Vec::new();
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
                Clip::FloatingWeb { name, address, size } => {
                    floating.push((name.as_str(), address.clone(), *size));
                }
                Clip::Ink(ink) => {
                    let scene = self.scene_by_id_mut(pid).unwrap();
                    let group = *groups.entry(ink.group).or_insert_with(|| scene.new_group());
                    let change = scene.insert_with(&anchor, |offset| {
                        TileStroke::shared(ink.style, group, ink.pasted_at(zoom), offset, zoom, &mut scratch)
                            .timed(ink.time).with_sample_offsets(ink.sample_offsets.clone())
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
        let mut applied = !changes.is_empty() || !added.is_empty();
        self.interaction.select.embeds = added.iter().filter_map(|change| match change {
            EmbedChange::Added(_, _, embed) => Some(embed.id),
            _ => None,
        }).collect();
        self.interaction.select.replace_strokes(sel.into());
        self.interaction.select.page_id = pid;
        self.record_edit(changes, added);
        for (name, address, [width, height]) in floating {
            if self.add_web(name, address.as_ref(), [at[0], at[1], width, height]).is_some() {
                applied = true;
            }
        }
        applied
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
            let style = StrokeStyle { kind, color: color.unwrap_or(s.style.color), ..s.style };
            let factor = width_px.map_or(1.0, |w| {
                let widest = s.iter_points().map(|p| p.width).fold(0.0f32, f32::max);
                (f64::from(w) / scale) as f32 / widest
            });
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
    use std::cell::Cell;

    thread_local! { pub(super) static MEASURED: Cell<usize> = const { Cell::new(0) }; }

    fn measures<T>(step: impl FnOnce() -> T) -> (T, usize) {
        let before = MEASURED.get();
        let result = step();
        (result, MEASURED.get() - before)
    }

    fn curved_selection(zoom_log10: f64) -> Session {
        let mut session = Session::default();
        session.set_viewport(800.0, 600.0);
        for (id, points) in [
            (1, [[340.0, 240.0], [390.0, 330.0], [430.0, 230.0], [470.0, 350.0]]),
            (2, [[350.0, 360.0], [380.0, 300.0], [450.0, 370.0], [480.0, 260.0]]),
        ] {
            session.pointer_down(id, points[0][0], points[0][1], Some(0.3), 0);
            for (i, [x, y]) in points.into_iter().enumerate().skip(1) {
                session.pointer_move(id, x, y, Some(0.8), i as u64 * 4_000);
            }
            session.pointer_up(id, 16_000);
        }
        session.set_zoom_log10(zoom_log10, false);
        session.set_tool(Tool::Select);
        session.set_select_mode(SelectMode::Rectangle);
        session.pointer_down(3, 2.0, 2.0, None, 20_000);
        session.pointer_move(3, 798.0, 598.0, None, 24_000);
        session.pointer_up(3, 28_000);
        assert_eq!(session.selection_count(), 2);
        session
    }

    fn grab_shape(session: &mut Session) -> [f64; 2] {
        let (b, _) = session.selection_box().unwrap();
        session.start_pull(9, [b[2], b[3]], Corner::Shape);
        [b[2], b[3]]
    }

    fn pull_to(session: &mut Session, at: [f64; 2], by: [f64; 2]) {
        session.pointer_move(9, at[0] + by[0], at[1] + by[1], None, 0);
    }

    fn measured_apart(session: &Session) -> (DragState, [f64; 4]) {
        let Some(Selecting::Drag { serial, kind: Drag::Shape { lines, curves }, pivot, start, now, .. }) =
            &session.interaction.select.gesture else { panic!("the shape corner is held") };
        let by = [now[0] - start[0], now[1] - start[1]];
        let mut drag = DragState { stretch: Some([1.0; 2]), ..DragState::at_home(*serial, *pivot) };
        if by[0].abs() + by[1].abs() > PULL_SLOP_PX {
            let stretch = [0, 1].map(|axis| pulled_axis(curves, axis, by[axis]));
            let b = stretched_bounds(lines, stretch);
            drag.stretch = Some(stretch);
            drag.moved = [0, 1].map(|axis| -b[if stretch[axis] < 0.0 { axis + 2 } else { axis }]);
        }
        let b = stretched_bounds(lines, drag.stretch.unwrap());
        let carried = [0, 1, 2, 3].map(|side| b[side] + drag.pivot[side % 2] + drag.moved[side % 2]);
        (drag, session.roomy(carried))
    }

    fn assert_measured_once(session: &Session) {
        let (shown, count) = measures(|| session.interaction());
        let (drag, bounds) = measured_apart(session);
        assert_eq!(format!("{:?}", (shown.drag, shown.selection_box)), format!("{:?}", (Some(drag), Some(bounds))));
        assert_eq!(count, 1, "one input sample measures the stretched ink once");
    }

    fn settled(session: &Session) -> String {
        let Space::Infinite { scene, .. } = &session.document.space else { panic!("an endless canvas") };
        let ink: Vec<_> = scene.tiles().iter().flat_map(|tile| &tile.strokes)
            .map(|stroke| (stroke.offset, stroke.bounds, stroke.points().clone())).collect();
        let shown = session.interaction();
        format!("{:?}", (ink, shown.selection, shown.selection_box, shown.drag, shown.rested))
    }

    #[test]
    fn a_reshape_measures_each_sample_once_and_keeps_its_exact_pose() {
        for zoom_log10 in [-0.2, 0.0, 0.2] {
            let mut session = curved_selection(zoom_log10);
            let at = grab_shape(&mut session);
            assert_measured_once(&session);
            for by in [
                [0.0, 0.0], [1.0, -1.0], [60.0, -30.0], [60.0, -30.0], [-40.0, 90.0],
                [-700.0, 20.0], [15.0, -700.0], [-700.0, -600.0], [0.0, 0.0],
            ] {
                pull_to(&mut session, at, by);
                assert_measured_once(&session);
            }
        }
    }

    #[test]
    fn earlier_reshape_samples_leave_no_trace_on_release_regrab_or_cancel() {
        let mut shown = curved_selection(0.0);
        let mut unseen = curved_selection(0.0);
        for last in [[-300.0, 45.0], [70.0, -20.0]] {
            let at = grab_shape(&mut shown);
            assert_eq!(grab_shape(&mut unseen), at);
            for by in [[25.0, 10.0], [-500.0, -400.0], last] {
                pull_to(&mut shown, at, by);
                assert_measured_once(&shown);
            }
            pull_to(&mut unseen, at, last);
            let ((), count) = measures(|| shown.pointer_up(9, 0));
            assert_eq!(count, 1, "letting go measures the last sample once");
            unseen.pointer_up(9, 0);
            assert_eq!(settled(&shown), settled(&unseen));
        }

        let (document, before) = (shown.snapshot(), shown.interaction());
        let at = grab_shape(&mut shown);
        pull_to(&mut shown, at, [90.0, 80.0]);
        assert_measured_once(&shown);
        let (held, _) = measured_apart(&shown);
        shown.cancel_stroke();
        let after = shown.interaction();
        assert!(Arc::ptr_eq(&document, &shown.snapshot()));
        assert_eq!((after.drag, after.selection_box, after.selection), (None, before.selection_box, before.selection));
        assert_eq!(after.rested, Some(DragState::at_home(held.id, held.pivot).rest()));

        let at = grab_shape(&mut shown);
        pull_to(&mut shown, at, [1.0, -1.0]);
        assert_measured_once(&shown);
        let ((), count) = measures(|| shown.pointer_up(9, 0));
        assert_eq!(count, 0, "a press that never pulled has nothing to measure");
        assert!(Arc::ptr_eq(&document, &shown.snapshot()));
    }

    #[test]
    fn moving_turning_and_sizing_never_measure_stretched_ink() {
        for start in [
            |session: &mut Session, [x, y]: [f64; 2], _: f64| session.start_select(9, [x, y]),
            |session: &mut Session, [x, _]: [f64; 2], top: f64| session.start_select(9, [x, top - ROTATE_HANDLE_PX]),
            |session: &mut Session, at: [f64; 2], _: f64| session.start_pull(9, at, Corner::Size),
        ] {
            let mut session = curved_selection(0.0);
            let (b, _) = session.selection_box().unwrap();
            let center = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
            start(&mut session, center, b[1]);
            pull_to(&mut session, center, [-30.0, 40.0]);
            let (shown, count) = measures(|| session.interaction());
            assert!(shown.drag.is_some_and(|drag| drag.stretch.is_none()));
            assert_eq!(count, 0);
        }
    }

    fn selected_ink(count: usize, selected: usize) -> Session {
        let mut session = Session::default();
        session.set_viewport(800.0, 600.0);
        session.set_tool(Tool::Select);
        let anchor = session.view.camera.pos.clone();
        let scene = session.infinite_scene_mut();
        let mut ids = Vec::new();
        for i in 0..count {
            let x = (i % 400) as f32;
            let y = (i / 400) as f32;
            let points = [x, x + 10.0].map(|x| Point { x, y, width: 2.0 });
            let change = scene.insert(&anchor, StrokeStyle::DEFAULT_PEN, i as u32 + 1, 1.0, points.into());
            if i < selected {
                ids.push(change.tile_index());
            }
        }
        session.moved_ink(ids);
        session.publish();
        session
    }

    fn check_bounds(session: &Session) -> [f64; 4] {
        let (scene, camera) = session.active_selection_context().unwrap();
        let expected = scene.screen_bounds(&camera, session.view.viewport, session.interaction.select.strokes());
        assert_eq!(session.true_selection_box().unwrap().map(f64::to_bits), expected.map(f64::to_bits));
        expected
    }

    #[test]
    fn seeded_box_matches_every_stroke_in_the_viewport() {
        seeded_box();
    }

    fn seeded_box() -> Session {
        let mut session = Session::default();
        session.load_scene(0, 100_000);
        session.set_viewport(1440.0, 900.0);
        session.set_tool(Tool::Select);
        session.set_select_mode(SelectMode::Rectangle);
        let before = session.snapshot();
        let mut expected = Vec::new();
        let camera = &session.view.camera;
        for id in before.scene.drawing_ids() {
            let tile = &before.scene.tiles()[id];
            let [x, y] = camera.canvas_to_screen(&tile.origin, 1440.0, 900.0);
            let scale = canvas_model::coords::cell_scale(tile.origin.level, camera.view_level, camera.zoom);
            for (index, stroke) in tile.strokes.iter().enumerate() {
                let hits = stroke.iter_points().filter(|p| {
                    let screen_x = x + scale * (f64::from(stroke.offset[0]) + f64::from(p.x));
                    let screen_y = y + scale * (f64::from(stroke.offset[1]) + f64::from(p.y));
                    (594.0..846.0).contains(&screen_x) && (324.0..576.0).contains(&screen_y)
                }).count();
                if hits * 2 >= stroke.point_count() { expected.push((id, index)); }
            }
        }
        assert_eq!(expected.len(), 10_419);
        session.pointer_down(1, 594.0, 324.0, None, 0);
        session.pointer_move(1, 846.0, 576.0, None, 4000);
        session.pointer_up(1, 8000);
        assert_eq!(session.interaction().selection.as_ref(), expected.as_slice());
        check_bounds(&session);
        assert!(Arc::ptr_eq(&before, &session.snapshot()));
        assert!(!session.can_undo());
        session
    }

    #[test]
    fn seeded_selection_commits_each_preview_once_and_cancels_without_history() {
        let mut session = seeded_box();
        let ids = session.interaction().selection;
        let selected: std::collections::HashSet<_> = ids.iter().copied().collect();
        let mut states = vec![session.snapshot()];
        let camera = session.view.camera.clone();
        let check = |before: &Scene, after: &Scene, drag: Option<&DragState>, recolor: bool| {
            assert_eq!(before.tiles().len(), after.tiles().len());
            for (id, (old, new)) in before.tiles().iter().zip(after.tiles()).enumerate() {
                assert_eq!(old.order, new.order);
                assert_eq!(old.strokes.len(), new.strokes.len());
                let scale = canvas_model::coords::cell_scale(old.origin.level, camera.view_level, camera.zoom);
                let relocated = old.origin != new.origin;
                if relocated {
                    let pose = drag.unwrap();
                    assert_eq!(pose.moved, [120.0, 60.0]);
                    assert_eq!(new.origin, old.origin.shifted(pose.moved.map(|v| v / scale)));
                }
                for (index, (p, q)) in old.strokes.iter().zip(&new.strokes).enumerate() {
                    let picked = selected.contains(&(id, index));
                    assert!(!relocated || picked);
                    let mut style = p.style;
                    if picked && recolor { style.color = 0xffd93025; }
                    assert_eq!((q.style, q.time, q.group), (style, p.time, p.group));
                    let Some(pose) = drag.filter(|_| picked && !relocated) else {
                        assert_eq!((q.offset, q.bounds, q.drawn_zoom), (p.offset, p.bounds, p.drawn_zoom));
                        assert!(p.iter_points().eq(q.iter_points()));
                        continue;
                    };
                    let pivot = camera.screen_to_canvas(pose.pivot[0], pose.pivot[1], 1440.0, 900.0);
                    let base = pivot.relative_to(&old.origin, old.origin.level, 1.0);
                    let [a, b, c, d] = pose.rest().linear;
                    let map = |x: f64, y: f64| [a * x + b * y, c * x + d * y];
                    let delta = map(f64::from(p.offset[0]) - base[0], f64::from(p.offset[1]) - base[1]);
                    assert_eq!(q.offset, [0, 1].map(|i| (base[i] + delta[i] + pose.moved[i] / scale) as f32));
                    assert_eq!(p.point_count(), q.point_count());
                    for (source, target) in p.iter_points().zip(q.iter_points()) {
                        let [x, y] = map(f64::from(source.x), f64::from(source.y));
                        let width = (f64::from(source.width) * pose.scale) as f32;
                        assert_eq!(target, Point { x: x as f32, y: y as f32, width });
                    }
                }
            }
        };

        for (step, by) in [[120.0, 60.0], [-60.0, 60.0], [60.0, 120.0], [180.0, 180.0]].into_iter().enumerate() {
            let before = session.snapshot();
            let (bounds @ [l, t, r, b], _) = session.selection_box().unwrap();
            let at = [[720.0, 450.0], [l, b], [r, b], [(l + r) / 2.0, t - ROTATE_HANDLE_PX]][step];
            for cancel in [true, false] {
                match step {
                    1 => session.start_pull(9, at, Corner::Size),
                    2 => session.start_pull(9, at, Corner::Shape),
                    _ => session.pointer_down(9, at[0], at[1], None, 0),
                }
                pull_to(&mut session, at, by.map(|v| v / 2.0));
                assert_eq!(session.interaction().hidden, ids);
                pull_to(&mut session, at, by);
                let drag = session.interaction().drag.unwrap();
                match step {
                    0 => assert_eq!(drag.moved, by),
                    1 => assert!(drag.scale > 1.0),
                    2 => assert!(drag.stretch.is_some_and(|[x, y]| y > x && x > 1.0)),
                    _ => assert!(drag.angle > 0.0),
                }
                if cancel {
                    session.cancel_stroke();
                    assert_eq!(session.selection_box().unwrap().0, bounds);
                    assert!(Arc::ptr_eq(&before, &session.snapshot()));
                    check(&before.scene, session.infinite_scene(), None, false);
                    assert_eq!(session.history.undo.len(), step);
                } else {
                    session.pointer_up(9, 0);
                    assert_eq!(session.interaction().rested, Some(drag.rest()));
                    check(&before.scene, session.infinite_scene(), Some(&drag), false);
                    assert_eq!(session.history.undo.len(), step + 1);
                    states.push(session.snapshot());
                }
                let shown = session.interaction();
                assert_eq!(shown.selection, ids);
                assert!(shown.hidden.is_empty() && shown.drag.is_none());
                check_bounds(&session);
            }
        }
        session.restyle_selection(false, Some(0xffd93025), None, false);
        assert_eq!(session.interaction().selection, ids);
        check(&states[4].scene, session.infinite_scene(), None, true);
        assert_eq!(session.history.undo.len(), 5);
        states.push(session.snapshot());
        for state in states.iter().rev().skip(1) {
            session.undo();
            assert_eq!(session.selection_count(), 0);
            check(&state.scene, session.infinite_scene(), None, false);
        }
        assert!(!session.can_undo());
        for state in states.iter().skip(1) {
            session.redo();
            check(&state.scene, session.infinite_scene(), None, false);
        }
        assert!(!session.can_redo());
    }

    #[test]
    fn selection_bounds_follow_live_tiles_membership_and_view() {
        let mut session = selected_ink(513, 513);
        let original = check_bounds(&session);
        let scene = session.infinite_scene_mut();
        let before = scene.tiles()[1].origin.clone();
        let after = before.shifted([600.0, 0.0]);
        scene.apply_all(&[Change::MoveTile { tile: 1, origins: Box::new((before, after)) }], true);
        assert_ne!(check_bounds(&session), original);
        session.moved_ink(vec![(0, 0), (0, 1)]);
        let first = check_bounds(&session);
        session.moved_ink(vec![(0, 1), (0, 2)]);
        assert_ne!(check_bounds(&session), first);
        session.view.camera.pan(12.0, 20.0);
        check_bounds(&session);
        session.view.camera.zoom *= 2.0;
        check_bounds(&session);
        session.view.viewport[0] += 160.0;
        let before = check_bounds(&session);
        session.transform_selection([0.0; 2], 1.5, 0.2, [40.0, 20.0]);
        assert_ne!(check_bounds(&session), before);
    }

    #[test]
    fn selection_bounds_follow_page_layout_before_publication() {
        use canvas_model::document::Page;
        use canvas_model::paper::CoverKind;

        let mut session = selected_ink(2, 2);
        let page = Page {
            id: 1, width_mm: 210.0, height_mm: 297.0, paper: Default::default(), scene: session.infinite_scene().clone(),
        };
        session.document.space = Space::Pages {
            page_width_mm: 210.0, page_height_mm: 297.0, default_paper: Default::default(), cover: CoverKind::None,
            pages: vec![page.clone(), Page { id: 2, ..page }], next_page_id: 3,
        };
        session.interaction.select.page_id = 1;
        let first = check_bounds(&session);
        session.interaction.select.page_id = 2;
        let second = check_bounds(&session);
        assert_ne!(first, second);
        let Space::Pages { pages, .. } = &mut session.document.space else { unreachable!() };
        pages[0].height_mm += 10.0;
        assert_ne!(check_bounds(&session), second);
    }

    #[test]
    fn selection_bounds_reuse_original_ink_during_drag_and_cancel() {
        let mut session = selected_ink(513, 513);
        let original = check_bounds(&session);
        session.grab(1, [0.0; 2], Drag::Move, [0.0; 2]);
        let held = session.interaction();
        let home = held.selection_box.unwrap();
        let cached = |s: &Session| s.interaction.select.bounds.lock().unwrap().as_ref().unwrap().tiles.as_ptr();
        let tiles = cached(&session);
        for dx in [10.0, 10.0, 29.0] {
            session.select_to([dx, 0.0]);
            assert_eq!(session.interaction().selection_box.unwrap(), [home[0] + dx, home[1], home[2] + dx, home[3]]);
            assert_eq!(cached(&session), tiles);
        }
        session.cancel_select();
        assert_eq!(check_bounds(&session), original);
        session.publish();
        assert_eq!(check_bounds(&session), original);
        let revision = session.interaction.select.bounds.lock().unwrap().as_ref().unwrap().revision;
        assert_eq!(revision, session.snapshot().revision);
        session.clear_selection();
        assert!(session.selection_box().is_none());
        assert!(session.interaction.select.bounds.lock().unwrap().is_none());
        assert_eq!(held.selection_box, Some(home));
        assert_eq!(held.selection.len(), 513);
    }

    #[test]
    fn cancelled_drags_keep_the_ink_and_each_partial_transform_is_one_undo_step() {
        let ink = |session: &Session| session.infinite_scene().tiles().iter().flat_map(|tile| &tile.strokes)
            .map(|s| format!("{:?}", (s.group, s.offset, s.bounds, s.drawn_zoom, s.iter_points().collect::<Vec<_>>())))
            .collect::<Vec<_>>();
        let contiguous: Vec<_> = (20..120).map(|index| (0, index)).collect();
        let interleaved: Vec<_> = (0..200).step_by(2).map(|index| (0, index)).chain([(1, 3), (1, 4)]).collect();
        for places in [contiguous, interleaved] {
            let mut session = selected_ink(600, 0);
            session.moved_ink(places.clone());
            session.publish();
            let mut states = vec![ink(&session)];
            for (scale, angle, by) in [(1.0, 0.0, [17.3, -4.1]), (1.0, 0.7, [0.0; 2]), (1.9, 0.0, [0.0; 2])] {
                let document = session.snapshot();
                let steps = session.history.undo.len();
                session.grab(1, [0.0; 2], Drag::Move, [0.0; 2]);
                session.select_to([40.0, 25.0]);
                session.cancel_stroke();
                assert!(Arc::ptr_eq(&document, &session.snapshot()));
                assert_eq!(session.history.undo.len(), steps);

                session.transform_selection([400.0, 300.0], scale, angle, by);
                assert_eq!(session.history.undo.len(), steps + 1);
                assert_eq!(**session.interaction.select.strokes(), *places);
                let now = ink(&session);
                assert_ne!(Some(&now), states.last());
                states.push(now);
            }
            for state in states.iter().rev().skip(1) {
                session.undo();
                assert_eq!(&ink(&session), state);
            }
            assert!(!session.can_undo());
            for state in &states[1..] {
                session.redo();
                assert_eq!(&ink(&session), state);
            }
            assert!(!session.can_redo());
        }
    }

    #[test]
    fn profile_selection_bounds() {
        if std::env::var_os("CANVELIS_PROFILE_SELECTION_BOUNDS").is_none() { return; }
        let session = selected_ink(100_000, 10_419);
        let mut samples = Vec::with_capacity(101);
        for _ in 0..101 {
            let start = std::time::Instant::now();
            std::hint::black_box(session.selection_box().unwrap());
            samples.push(start.elapsed().as_nanos());
        }
        check_bounds(&session);
        eprintln!("selection bounds cold_ns={} warm_ns={:?}", samples[0], &samples[1..]);
    }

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
