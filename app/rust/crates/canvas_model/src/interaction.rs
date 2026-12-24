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

    pub fn carried_by(&self, drag: &DragState) -> Self {
        let (sin, cos) = drag.angle.sin_cos();
        let arm = [0, 1].map(|axis| self.pivot[axis] + self.moved[axis] - drag.pivot[axis]);
        let turned = [cos * arm[0] - sin * arm[1], sin * arm[0] + cos * arm[1]];
        Self {
            id: self.id,
            pivot: self.pivot,
            scale: self.scale * drag.scale,
            angle: self.angle + drag.angle,
            moved: [0, 1].map(|axis| {
                drag.pivot[axis] + drag.moved[axis] + drag.scale * turned[axis] - self.pivot[axis]
            }),
        }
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
    pub window_corners: bool,
    pub drag: Option<DragState>,
    pub rested: Option<DragState>,
    pub hidden: Arc<[(usize, usize)]>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_rested_drag_is_carried_by_the_next_one() {
        let place = |drag: &DragState, p: [f64; 2]| {
            let (sin, cos) = drag.angle.sin_cos();
            let [x, y] = [0, 1].map(|axis| p[axis] - drag.pivot[axis]);
            [cos * x - sin * y, sin * x + cos * y]
                .iter()
                .enumerate()
                .map(|(axis, v)| drag.pivot[axis] + drag.moved[axis] + drag.scale * v)
                .collect::<Vec<_>>()
        };
        let first = DragState { id: 1, pivot: [10.0, 20.0], scale: 1.5, angle: 0.3, moved: [5.0, -7.0] };
        let next = DragState { id: 2, pivot: [40.0, -3.0], scale: 0.8, angle: -1.1, moved: [2.0, 9.0] };
        for p in [[0.0, 0.0], [31.0, 4.0]] {
            let once = place(&first, p);
            let twice = place(&next, [once[0], once[1]]);
            let carried = place(&first.carried_by(&next), p);
            assert!(twice.iter().zip(&carried).all(|(a, b)| (a - b).abs() < 1e-9), "{twice:?} {carried:?}");
        }
    }
}
