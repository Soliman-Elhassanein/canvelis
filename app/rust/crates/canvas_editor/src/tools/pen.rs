use canvas_model::coords::cell_scale;
use canvas_model::document::Space;
use canvas_model::figure::{ShapeKind, Spot};
use canvas_model::interaction::LiveStroke;
use canvas_model::paper::page_camera_for;
use canvas_model::scene::{Change, InkTime, StrokeEdit, TileStroke};
use canvas_model::stroke::{BrushKind, Stroke, StrokeStyle};

use crate::session::Session;
use crate::tools::Tool;

const LEAST_DRAG_PX: f64 = 4.0;

#[derive(Default)]
pub struct PenState {
    recording: Option<(std::sync::Arc<crate::Recording>, u64)>,
    offsets: Vec<u32>,
    stroke: Option<(u64, Stroke)>,
    page_id: u64,
    shape: Option<(ShapeKind, Spot, u8)>,
    rough: Option<Stroke>,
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
        if self.tools.tool == Tool::Draw { stroke = stroke.with_pen(self.tools.pen_kind); }
        if self.tools.tool == Tool::Shape && self.tools.shape_dashed {
            stroke = stroke.with_pen(canvas_model::stroke::PenKind::Dashed);
        }
        let shape = (self.tools.tool == Tool::Shape).then_some((self.tools.shape, [0.0; 2], self.tools.shape_fill));
        if shape.is_none() { stroke.push(0.0, 0.0, pressure, t_us); }
        let recording = self.recording.as_ref().filter(|r| r.running()).map(|r| (r.clone(), r.samples()));
        let offsets = if recording.is_some() && stroke.style.kind == BrushKind::Highlight { vec![0] } else { vec![] };
        self.interaction.pen = PenState { recording, offsets, stroke: Some((id, stroke)), page_id, shape, rough: None };
    }

    pub(crate) fn draw_to(&mut self, [x, y]: [f64; 2], pressure: Option<f32>, t_us: u64) {
        let Some(page_cam) = self.page_camera_for_id(self.interaction.pen.page_id) else { return; };
        let Some((_, stroke)) = &mut self.interaction.pen.stroke else { return; };
        let screen_anchor = page_cam.canvas_to_screen(&stroke.anchor, self.view.viewport[0], self.view.viewport[1]);
        let scale = cell_scale(stroke.anchor.level, page_cam.view_level, page_cam.zoom);
        let to = [(x - screen_anchor[0]) / scale, (y - screen_anchor[1]) / scale];
        if let Some((_, end, _)) = &mut self.interaction.pen.shape {
            *end = to.map(|v| v * stroke.px_per_unit());
            return self.redraw_shape();
        }
        stroke.push(to[0] as f32, to[1] as f32, pressure, t_us);
        if let Some((clock, start)) = &self.interaction.pen.recording {
            let offsets = &mut self.interaction.pen.offsets;
            if !offsets.is_empty() && stroke.points().len() > offsets.len() {
                let elapsed = clock.samples().saturating_sub(*start);
                offsets.push(u32::try_from(elapsed).unwrap_or(u32::MAX));
            }
        }
    }

    fn redraw_shape(&mut self) {
        let PenState { stroke: Some((_, stroke)), shape: Some((kind, to, opacity)), .. } = &mut self.interaction.pen else { return; };
        let dragged = to[0].hypot(to[1]) > LEAST_DRAG_PX;
        let closed = matches!(kind, ShapeKind::Rectangle | ShapeKind::Ellipse);
        let has_area = self.tools.shape_exact || (to[0] != 0. && to[1] != 0.);
        stroke.style.fill_opacity = if dragged && closed && has_area { *opacity } else { 0 };
        stroke.redraw(dragged.then(|| kind.between([0.0; 2], *to, self.tools.shape_exact)).as_ref());
    }

    pub fn set_shape_exact(&mut self, exact: bool) {
        self.tools.shape_exact = exact;
        self.redraw_shape();
    }

    pub fn straighten_stroke(&mut self) -> bool {
        let PenState { stroke: Some((_, stroke)), rough, recording, .. } = &mut self.interaction.pen else { return false; };
        if stroke.is_finished() { return false; }
        let clean = match stroke.style.kind {
            BrushKind::Highlight => stroke.straightened_highlight(recording.is_some()),
            BrushKind::Pen => stroke.straightened(),
        };
        let Some(clean) = clean else { return false; };
        *rough = Some(std::mem::replace(stroke, clean));
        true
    }

    pub(crate) fn finish_draw(&mut self) -> Option<Vec<(u64, Change)>> {
        let PenState { stroke, page_id, rough, recording, offsets, .. } = std::mem::take(&mut self.interaction.pen);
        let (_, stroke) = stroke?;
        let time = recording.map(|(r, start)| {
            let end = r.samples();
            InkTime { key: r.key, start: start.min(end), end }
        });
        let Some(rough) = rough else {
            let change = self.scene_by_id_mut(page_id).and_then(|scene| scene.add_timed(stroke, time, offsets));
            return Some(change.map(|change| (page_id, change)).into_iter().collect());
        };
        let drawn = self.scene_by_id_mut(page_id)?.add_timed(rough, time, offsets)?;
        let place = drawn.tile_index();
        self.record_strokes(vec![(page_id, drawn)]);
        let (camera, viewport) = (self.page_camera_for_id(page_id)?, self.view.viewport);
        let style = stroke.style;
        let points = stroke.into_points();
        let swapped = self.scene_by_id_mut(page_id)?.edit(&camera, viewport, &[place], [0.0; 2], |old, _, _| {
            StrokeEdit::Replace(TileStroke::new(style, old.group, points.clone(), old.offset, old.drawn_zoom))
        });
        Some(swapped.into_iter().map(|change| (page_id, change)).collect())
    }
}
