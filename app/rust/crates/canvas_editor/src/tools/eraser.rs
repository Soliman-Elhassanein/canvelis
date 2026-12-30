use canvas_model::document::Space;
use canvas_model::paper::page_camera_for;
use canvas_model::scene::{Change, EraseLayers, EraseMode};

use crate::session::{page_rects_for, Session};

pub const ERASER_RADIUS_PX: f64 = 8.0;

#[derive(Default)]
pub struct EraserState {
    gesture: Option<Erasing>,
}

struct Erasing {
    id: u64,
    last: [f64; 2],
    mode: EraseMode,
    changes: Vec<(u64, Change)>,
    layers: std::collections::HashMap<u64, EraseLayers>,
}

impl EraserState {
    pub fn is_erasing(&self) -> bool { self.gesture.is_some() }

    pub fn changes(&self) -> &[(u64, Change)] { self.gesture.as_ref().map_or(&[], |gesture| &gesture.changes) }

    pub(crate) fn owns(&self, id: u64) -> bool { self.gesture.as_ref().is_some_and(|gesture| gesture.id == id) }

    pub(crate) fn changes_on(&self, page_id: u64) -> Vec<Change> {
        self.changes().iter().filter(|(pid, _)| *pid == page_id).map(|(_, change)| change.clone()).collect()
    }
}

impl Session {
    pub(crate) fn take_erase_changes(&mut self) -> Vec<(u64, Change)> {
        self.interaction.eraser.gesture.take().map(|gesture| gesture.changes).unwrap_or_default()
    }

    pub(crate) fn start_erase(&mut self, id: u64, x: f64, y: f64, mode: EraseMode) {
        self.interaction.eraser.gesture = Some(Erasing { id, last: [x, y], mode, changes: Vec::new(), layers: Default::default() });
        self.erase_to(x, y);
    }

    pub(crate) fn erase_to(&mut self, x: f64, y: f64) {
        let Some(gesture) = &mut self.interaction.eraser.gesture else { return; };
        let before = gesture.changes.len();
        let sweep = [gesture.last, [x, y]];
        let visible = |id| !self.view.minimized_recorders.contains(&id);
        match &mut self.document.space {
            Space::Infinite { scene, .. } => {
                let mut local = Vec::new();
                let eraser = (ERASER_RADIUS_PX, gesture.mode, gesture.layers.entry(0).or_default());
                scene.erase_with_visibility(&self.view.camera, self.view.viewport, sweep, eraser, visible, &mut local);
                for ch in local {
                    gesture.changes.push((0, ch));
                }
            }
            Space::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                for (page, rect) in pages.iter_mut().zip(rects) {
                    let page_cam = page_camera_for(&self.view.camera, rect);
                    let mut local = Vec::new();
                    let eraser = (ERASER_RADIUS_PX, gesture.mode, gesture.layers.entry(page.id).or_default());
                    page.scene.erase_with_visibility(&page_cam, self.view.viewport, sweep, eraser, visible, &mut local);
                    for ch in local {
                        gesture.changes.push((page.id, ch));
                    }
                }
            }
        }
        let changed = gesture.changes.len() != before;
        gesture.last = [x, y];
        if changed {
            self.bump_nav();
        }
    }

    pub(crate) fn cancel_erase(&mut self) {
        let changes = self.take_erase_changes();
        if !changes.is_empty() {
            self.apply_stroke_changes(&changes, false);
            self.publish();
            self.bump_nav();
        }
    }
}
