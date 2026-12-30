mod eraser;
mod pen;
mod select;

use canvas_model::figure::ShapeKind;
use canvas_model::scene::EraseMode;
use canvas_model::stroke::{BrushKind, StrokeStyle, MAX_SMOOTHING};

use crate::embeds::EmbedState;
use crate::session::Session;
pub use eraser::{EraserState, ERASER_RADIUS_PX};
pub use pen::PenState;
pub use select::{corners, Corner, Drag, SelectMode, SelectState, Selecting, ROTATE_HANDLE_PX};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tool {
    Draw,
    Highlight,
    ErasePart,
    EraseStroke,
    Select,
    Shape,
    Text,
}

pub struct Tools {
    pub pen_kind: canvas_model::stroke::PenKind,
    pub tool: Tool,
    pub pen: (u32, f32),
    pub highlighter: (u32, f32),
    pub smoothing: usize,
    pub prediction: bool,
    pub select_mode: SelectMode,
    pub shape: ShapeKind,
    pub shape_exact: bool,
    pub shape_dashed: bool,
    pub shape_fill: u8,
}

#[derive(Default)]
pub struct Interaction {
    pub pen: PenState,
    pub eraser: EraserState,
    pub select: SelectState,
    pub embeds: EmbedState,
}

impl Interaction {
    pub(crate) fn reset(&mut self) {
        self.pen = PenState::default();
        self.eraser = EraserState::default();
        self.select.reset();
        self.embeds = EmbedState::default();
    }
}

fn brush(color: u32, width_px: f32, max_px: f32) -> Option<(u32, f32)> {
    width_px.is_finite().then(|| (color | 0xFF00_0000, width_px.clamp(1.0, max_px)))
}

impl Session {
    pub fn idle(&self) -> bool {
        let Interaction { pen, eraser, select, .. } = &self.interaction;
        pen.stroke().is_none() && !eraser.is_erasing() && select.gesture().is_none()
    }

    pub fn pointer_down(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() || !self.idle() {
            return;
        }
        self.view.needs_initial_fit = false;
        let (kind, (color, width_px)) = match self.tools.tool {
            Tool::Draw | Tool::Shape => (BrushKind::Pen, self.tools.pen),
            Tool::Highlight => (BrushKind::Highlight, self.tools.highlighter),
            Tool::ErasePart => return self.start_erase(id, x, y, EraseMode::Part),
            Tool::EraseStroke => return self.start_erase(id, x, y, EraseMode::Stroke),
            Tool::Select => return self.start_select(id, [x, y]),
            Tool::Text => return,
        };
        self.start_draw(id, [x, y], pressure, t_us, StrokeStyle { fill_opacity: 0, dash: None, kind, color }, width_px);
    }

    pub fn pointer_move(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() {
            return;
        }
        if self.interaction.select.owns(id) {
            self.select_to([x, y]);
        } else if self.interaction.eraser.owns(id) {
            self.erase_to(x, y);
        } else if self.interaction.pen.owns(id) {
            self.draw_to([x, y], pressure, t_us);
        }
    }

    pub fn pointer_up(&mut self, id: u64, _t_us: u64) {
        let Interaction { pen, eraser, select, .. } = &self.interaction;
        if pen.owns(id) || eraser.owns(id) || select.owns(id) {
            self.finish_stroke();
        }
    }

    pub fn finish_stroke(&mut self) {
        if self.interaction.select.gesture().is_some() {
            return self.finish_select();
        }
        let erased = self.take_erase_changes();
        let changes = self.finish_draw().unwrap_or(erased);
        if !changes.is_empty() {
            self.record_strokes(changes);
        }
    }

    pub fn cancel_stroke(&mut self) {
        self.cancel_select();
        self.interaction.pen = PenState::default();
        self.cancel_erase();
    }

    pub fn set_tool(&mut self, tool: Tool) {
        if tool != Tool::Select {
            self.clear_selection();
        }
        self.tools.tool = tool;
    }

    pub fn set_shape_kind(&mut self, kind: ShapeKind) { self.tools.shape = kind; }

    pub fn set_pen_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 64.0) {
            self.tools.pen = style;
        }
    }

    pub fn set_highlighter_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 96.0) {
            self.tools.highlighter = style;
        }
    }

    pub fn set_smoothing(&mut self, strength: f64) {
        if strength.is_finite() {
            self.tools.smoothing = (strength.clamp(0.0, 1.0) * MAX_SMOOTHING as f64).round() as usize;
        }
    }

    pub fn set_prediction(&mut self, on: bool) {
        self.tools.prediction = on;
    }
}
