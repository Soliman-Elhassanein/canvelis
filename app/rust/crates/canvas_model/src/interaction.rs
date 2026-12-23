use std::sync::Arc;

use crate::stroke::Stroke;

#[derive(Clone, Debug)]
pub struct LiveStroke {
    pub stroke: Stroke,
    pub page: u64,
    pub prediction: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct DragState {
    pub id: u64,
    pub pivot: [f64; 2],
    pub scale: f64,
    pub angle: f64,
    pub moved: [f64; 2],
}

impl DragState {
    pub fn at_home(id: u64, pivot: [f64; 2]) -> Self {
        Self { id, pivot, scale: 1.0, angle: 0.0, moved: [0.0; 2] }
    }
}

#[derive(Clone, Debug, Default)]
pub struct InteractionSnapshot {
    pub live: Option<LiveStroke>,
    pub lasso: Vec<[f64; 2]>,
    pub selection: Arc<[(usize, usize)]>,
    pub selected_embeds: Vec<u32>,
    pub selection_page: u64,
    pub selection_box: Option<[f64; 4]>,
    pub drag: Option<DragState>,
    pub rested: Option<DragState>,
    pub hidden: Arc<[(usize, usize)]>,
}
