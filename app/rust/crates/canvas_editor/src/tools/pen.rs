use canvas_model::coords::cell_scale;
use canvas_model::document::Space;
use canvas_model::interaction::LiveStroke;
use canvas_model::paper::page_camera_for;
use canvas_model::scene::Change;
use canvas_model::stroke::{Stroke, StrokeStyle};

use crate::session::Session;

#[derive(Default)]
pub struct PenState {
    stroke: Option<(u64, Stroke)>,
    page_id: u64,
}

impl PenState {
    pub fn stroke(&self) -> Option<&(u64, Stroke)> { self.stroke.as_ref() }

    pub(crate) fn owns(&self, id: u64) -> bool { self.stroke.as_ref().is_some_and(|(owner, _)| *owner == id) }

    pub(crate) fn live(&self, prediction: bool) -> Option<LiveStroke> {
        self.stroke().map(|(_, stroke)| LiveStroke { stroke: stroke.clone(), page: self.page_id, prediction })
    }
}

impl Session {
    pub(crate) fn start_draw(
        &mut self, id: u64, [x, y]: [f64; 2], pressure: Option<f32>, t_us: u64, style: StrokeStyle, width_px: f32,
    ) {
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
            .styled(style)
            .smoothed(self.tools.smoothing);
        stroke.push(0.0, 0.0, pressure, t_us);
        self.interaction.pen = PenState { stroke: Some((id, stroke)), page_id };
    }

    pub(crate) fn draw_to(&mut self, [x, y]: [f64; 2], pressure: Option<f32>, t_us: u64) {
        let Some(page_cam) = self.page_camera_for_id(self.interaction.pen.page_id) else { return; };
        let Some((_, stroke)) = &mut self.interaction.pen.stroke else { return; };
        let screen_anchor = page_cam.canvas_to_screen(&stroke.anchor, self.view.viewport[0], self.view.viewport[1]);
        let scale = cell_scale(stroke.anchor.level, page_cam.view_level, page_cam.zoom);
        stroke.push(
            ((x - screen_anchor[0]) / scale) as f32,
            ((y - screen_anchor[1]) / scale) as f32,
            pressure,
            t_us,
        );
    }

    pub(crate) fn finish_draw(&mut self) -> Option<Vec<(u64, Change)>> {
        let PenState { stroke, page_id } = std::mem::take(&mut self.interaction.pen);
        let (_, stroke) = stroke?;
        let change = self.scene_by_id_mut(page_id).and_then(|scene| scene.add(stroke));
        Some(change.map(|change| (page_id, change)).into_iter().collect())
    }
}
