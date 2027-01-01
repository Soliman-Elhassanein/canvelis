use canvas_model::coords::cell_scale;
use canvas_model::document::{AssistantPin, DocumentSnapshot};
use canvas_model::embed::{valid_size, valid_window, EmbedPlace};
use canvas_model::exact::ExactView;
use canvas_model::paper::page_camera_for;
use canvas_model::view::ViewState;

use crate::session::page_rects_for;
use crate::{Session, UndoAction};

pub struct AssistantProjection {
    pub rect: Option<[f64; 4]>,
    pub logical_width: f64,
}

pub fn project_assistant_pin(document: &DocumentSnapshot, view: &ViewState) -> Option<AssistantProjection> {
    let pin = document.assistant_pin.as_ref()?;
    let camera = if pin.page_id == 0 {
        &view.camera
    } else {
        let index = document.pages.iter().position(|p| p.id == pin.page_id)?;
        &page_camera_for(&view.camera, page_rects_for(&document.pages)[index])
    };
    let [width, height] = view.viewport;
    let scale = cell_scale(pin.origin.level, camera.view_level, camera.zoom);
    let [w, h] = pin.size.map(|side| side * scale);
    let [x, y] = ExactView::new(camera, &pin.origin, width, height).screen_origin();
    let visible = valid_size(view.viewport) && valid_size([w, h])
        && x < width && y < height && x + w > 0.0 && y + h > 0.0;
    Some(AssistantProjection { rect: visible.then_some([x, y, w, h]), logical_width: pin.logical_width })
}

impl Session {
    pub fn set_assistant_pin(&mut self, shown: [f64; 4], logical_width: f64) -> bool {
        self.document.assistant_pin.is_none() && self.place_assistant(shown, logical_width, None)
    }

    pub fn move_assistant_pin(&mut self, shown: [f64; 4], logical_width: f64) -> bool {
        self.document.assistant_pin.is_some() && self.place_assistant(shown, logical_width, None)
    }

    pub fn resize_assistant_pin(&mut self, shown: [f64; 4], logical_width: f64) -> bool {
        let Some(pin) = &self.document.assistant_pin else { return false; };
        self.place_assistant(shown, logical_width, Some(pin.page_id))
    }

    fn place_assistant(&mut self, shown: [f64; 4], logical_width: f64, page: Option<u64>) -> bool {
        let [x, y, w, h] = shown;
        let [vw, vh] = self.view.viewport;
        if !self.embeds_idle() || !valid_size([vw, vh]) || !valid_size([w, h]) || !valid_window(logical_width, [w, h])
            || !(x + w).is_finite() || !(y + h).is_finite() {
            return false;
        }
        let pin = if let Some(page_id) = page {
            let Some(camera) = self.page_camera_for_id(page_id) else { return false; };
            let origin = camera.screen_to_canvas(x, y, vw, vh).at_level(camera.view_level);
            AssistantPin { page_id, origin, size: [w / camera.zoom, h / camera.zoom], logical_width }
        } else {
            let Some((page_id, EmbedPlace::Pinned { origin, size, .. })) = self.pinned_place(shown, logical_width) else {
                return false;
            };
            AssistantPin { page_id, origin, size, logical_width }
        };
        pin.is_valid() && self.commit_assistant_pin(Some(pin))
    }

    pub fn clear_assistant_pin(&mut self) -> bool {
        self.embeds_idle() && self.commit_assistant_pin(None)
    }

    fn commit_assistant_pin(&mut self, pin: Option<AssistantPin>) -> bool {
        if self.document.assistant_pin == pin { return false; }
        let previous = std::mem::replace(&mut self.document.assistant_pin, pin);
        self.record_action(UndoAction::AssistantPin(previous));
        true
    }

    pub fn reveal_assistant_pin(&mut self) -> bool {
        if !self.embeds_idle() || !valid_size(self.view.viewport) { return false; }
        let Some(pin) = self.document.assistant_pin.clone() else { return false; };
        self.frame_panel(pin.page_id, &pin.origin, pin.size, self.view.viewport, [0.0; 2]);
        true
    }
}
