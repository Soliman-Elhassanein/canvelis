use std::sync::Arc;

use crate::stroke::Stroke;

/// The stroke being drawn, the scene it goes to (page id, 0 on the infinite canvas), and whether
/// frames extend it to where the pen is predicted to be.
#[derive(Clone, Debug)]
pub struct LiveStroke {
    pub stroke: Stroke,
    pub page: u64,
    pub prediction: bool,
}

/// A selection drag. `id` is new for every drag, so a reader knows when the dragged content changed.
#[derive(Clone, Debug, PartialEq)]
pub struct DragState {
    pub id: u64,
    pub pivot: [f64; 2],
    pub scale: f64,
    pub angle: f64,
    pub moved: [f64; 2],
}

/// What the user is doing right now, which the document does not hold: the live stroke, the lasso,
/// the selection and its drag, and the strokes the drag hides. Strokes are `(tile, index)` pairs of
/// the scene `selection_page`; the selection is shared with the session, never copied.
#[derive(Clone, Debug, Default)]
pub struct InteractionSnapshot {
    pub live: Option<LiveStroke>,
    /// The lasso as drawn on screen: its path, or the four corners of a rectangle.
    pub lasso: Vec<[f64; 2]>,
    pub selection: Arc<[(usize, usize)]>,
    pub selected_embeds: Vec<u32>,
    pub selection_page: u64,
    /// The selection box on screen (left, top, right, bottom) before the drag, padded for its handles.
    pub selection_box: Option<[f64; 4]>,
    pub drag: Option<DragState>,
    pub hidden: Arc<[(usize, usize)]>,
}
