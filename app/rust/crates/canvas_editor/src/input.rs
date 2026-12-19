use canvas_model::coords::cell_scale;
use canvas_model::document::Space;
use canvas_model::paper::page_camera_for;
use canvas_model::scene::{Change, EraseMode};
use canvas_model::stroke::{BrushKind, Stroke, StrokeStyle, MAX_SMOOTHING};

use crate::selection::{SelectMode, Selecting};
use crate::session::{page_rects_for, Session};

/// Eraser radius in logical pixels at the current view.
pub const ERASER_RADIUS_PX: f64 = 8.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tool {
    Draw,
    Highlight,
    ErasePart,
    EraseStroke,
    Select,
}

/// An erase gesture: its live changes are in the document but not yet published or recorded.
pub struct Erasing {
    pub id: u64,
    last: [f64; 2],
    mode: EraseMode,
    pub changes: Vec<(u64, Change)>,
}
fn brush(color: u32, width_px: f32, max_px: f32) -> Option<(u32, f32)> {
    width_px.is_finite().then(|| (color | 0xFF00_0000, width_px.clamp(1.0, max_px)))
}

impl Session {
    pub fn pointer_down(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() || !self.idle() {
            return;
        }
        self.view.needs_initial_fit = false;
        let (kind, (color, width_px)) = match self.tools.tool {
            Tool::Draw => (BrushKind::Pen, self.tools.pen),
            Tool::Highlight => (BrushKind::Highlight, self.tools.highlighter),
            Tool::ErasePart => return self.start_erase(id, x, y, EraseMode::Part),
            Tool::EraseStroke => return self.start_erase(id, x, y, EraseMode::Stroke),
            Tool::Select => return self.start_select(id, [x, y]),
        };

        let (page_id, page_cam) = match &self.document.space {
            Space::Infinite { .. } => (0_u64, self.view.camera.clone()),
            Space::Pages { .. } => {
                let Some((idx, pid, rect)) = self.hit_page_at(x, y) else {
                    return;
                };
                self.view.active_page_idx = idx;
                self.bump_nav();
                (pid, page_camera_for(&self.view.camera, rect))
            }
        };

        let anchor = page_cam
            .screen_to_canvas(x, y, self.view.viewport[0], self.view.viewport[1])
            .at_level(page_cam.view_level);
        let mut stroke = Stroke::new(anchor, (f64::from(width_px) / page_cam.zoom) as f32, page_cam.zoom)
            .styled(StrokeStyle { kind, color })
            .smoothed(self.tools.smoothing);
        stroke.push(0.0, 0.0, pressure, t_us);
        self.interaction.active = Some((id, stroke));
        self.interaction.active_page_id = page_id;
    }

    pub fn pointer_move(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() {
            return;
        }
        match &mut self.interaction.selecting {
            Some(Selecting::Lasso { id: owner, points, .. }) if *owner == id => {
                if self.tools.select_mode == SelectMode::Rectangle {
                    points.truncate(1);
                }
                points.push([x, y]);
                return;
            }
            Some(Selecting::Drag { id: owner, now, .. }) if *owner == id => {
                *now = [x, y];
                return;
            }
            _ => {}
        }
        if self.interaction.erasing.as_ref().is_some_and(|erasing| erasing.id == id) {
            self.erase_to(x, y);
            return;
        }
        if self.interaction.active.as_ref().is_some_and(|(active_id, _)| *active_id == id) {
            let Some(page_cam) = self.page_camera_for_id(self.interaction.active_page_id) else { return; };
            let (_, stroke) = self.interaction.active.as_mut().unwrap();
            let screen_anchor = page_cam.canvas_to_screen(&stroke.anchor, self.view.viewport[0], self.view.viewport[1]);
            let scale = cell_scale(stroke.anchor.level, page_cam.view_level, page_cam.zoom);
            stroke.push(
                ((x - screen_anchor[0]) / scale) as f32,
                ((y - screen_anchor[1]) / scale) as f32,
                pressure,
                t_us,
            );
        }
    }

    pub fn pointer_up(&mut self, id: u64, _t_us: u64) {
        if self.interaction.active.as_ref().is_some_and(|(active_id, _)| *active_id == id)
            || self.interaction.erasing.as_ref().is_some_and(|erasing| erasing.id == id)
            || self.interaction.selecting.as_ref().is_some_and(|selecting| selecting.id() == id)
        {
            self.finish_stroke();
        }
    }

    pub(crate) fn start_erase(&mut self, id: u64, x: f64, y: f64, mode: EraseMode) {
        self.interaction.erasing = Some(Erasing { id, last: [x, y], mode, changes: Vec::new() });
        self.erase_to(x, y);
    }

    pub(crate) fn erase_to(&mut self, x: f64, y: f64) {
        let Some(erasing) = &mut self.interaction.erasing else { return; };
        let before = erasing.changes.len();
        let sweep = [erasing.last, [x, y]];
        let mode = erasing.mode;
        match &mut self.document.space {
            Space::Infinite { scene, .. } => {
                let mut local = Vec::new();
                scene.erase(&self.view.camera, self.view.viewport, sweep, ERASER_RADIUS_PX, mode, &mut local);
                for ch in local {
                    erasing.changes.push((0, ch));
                }
            }
            Space::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                for (page, rect) in pages.iter_mut().zip(rects) {
                    let page_cam = page_camera_for(&self.view.camera, rect);
                    let mut local = Vec::new();
                    page.scene.erase(&page_cam, self.view.viewport, sweep, ERASER_RADIUS_PX, mode, &mut local);
                    for ch in local {
                        erasing.changes.push((page.id, ch));
                    }
                }
            }
        }
        let changed = erasing.changes.len() != before;
        erasing.last = [x, y];
        if changed {
            self.bump_nav();
        }
    }

    /// Ends the current draw or erase gesture and records it as one edit.
    pub fn finish_stroke(&mut self) {
        if let Some(selecting) = self.interaction.selecting.take() {
            return self.finish_select(selecting);
        }
        let changes: Vec<(u64, Change)> = match (self.interaction.active.take(), self.interaction.erasing.take()) {
            (Some((_, stroke)), _) => {
                let page_id = self.interaction.active_page_id;
                self.interaction.active_page_id = 0;
                self.scene_by_id_mut(page_id)
                    .and_then(|scene| scene.add(stroke))
                    .map(|ch| vec![(page_id, ch)])
                    .unwrap_or_default()
            }
            (None, Some(erasing)) => erasing.changes,
            (None, None) => Vec::new(),
        };
        if !changes.is_empty() {
            self.record_strokes(changes);
        }
    }

    /// Drops the current gesture: live ink disappears and erased ink comes back.
    pub fn cancel_stroke(&mut self) {
        if self.interaction.selecting.take().is_some() {
            self.bump_nav();
        }
        self.interaction.active = None;
        self.interaction.active_page_id = 0;
        if let Some(erasing) = self.interaction.erasing.take() {
            let empty = erasing.changes.is_empty();
            self.apply_stroke_changes(&erasing.changes, false);
            if !empty {
                self.publish();
                self.bump_nav();
            }
        }
    }

    /// Any tool but Select clears the selection.
    pub fn set_tool(&mut self, tool: Tool) {
        if tool != Tool::Select {
            self.clear_selection();
        }
        self.tools.tool = tool;
    }

    /// Pen color (made opaque) and width in pixels, from the next stroke.
    pub fn set_pen_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 64.0) {
            self.tools.pen = style;
        }
    }

    /// Highlighter color (made opaque) and width in pixels, from the next stroke.
    pub fn set_highlighter_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 96.0) {
            self.tools.highlighter = style;
        }
    }

    /// Smoothing strength from 0 (off) to 1; it applies from the next stroke.
    pub fn set_smoothing(&mut self, strength: f64) {
        if strength.is_finite() {
            self.tools.smoothing = (strength.clamp(0.0, 1.0) * MAX_SMOOTHING as f64).round() as usize;
        }
    }


    pub fn set_prediction(&mut self, on: bool) {
        self.tools.prediction = on;
    }
}
