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
    pub stretch: Option<[f64; 2]>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rest {
    pub at: [f64; 2],
    pub linear: [f64; 4],
}

impl DragState {
    pub fn at_home(id: u64, pivot: [f64; 2]) -> Self {
        Self { id, pivot, scale: 1.0, angle: 0.0, moved: [0.0; 2], stretch: None }
    }

    pub fn rest(&self) -> Rest {
        let (sin, cos) = self.angle.sin_cos();
        let [sx, sy] = self.stretch.unwrap_or([1.0; 2]).map(|s| s * self.scale);
        Rest {
            at: [0, 1].map(|axis| self.pivot[axis] + self.moved[axis]),
            linear: [cos * sx, -sin * sy, sin * sx, cos * sy],
        }
    }
}

impl Rest {
    pub fn carried_by(&self, drag: &DragState) -> Self {
        let Rest { at, linear: [xx, xy, yx, yy] } = drag.rest();
        let turned = |[x, y]: [f64; 2]| [xx * x + xy * y, yx * x + yy * y];
        let arm = turned([self.at[0] - drag.pivot[0], self.at[1] - drag.pivot[1]]);
        let [right, down] = [0, 1].map(|axis| turned([self.linear[axis], self.linear[axis + 2]]));
        Self { at: [at[0] + arm[0], at[1] + arm[1]], linear: [right[0], down[0], right[1], down[1]] }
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
    pub rested: Option<Rest>,
    pub hidden: Arc<[(usize, usize)]>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_rested_drag_is_carried_by_the_next_one() {
        let place = |rest: Rest, pivot: [f64; 2], p: [f64; 2]| {
            let [x, y] = [0, 1].map(|axis| p[axis] - pivot[axis]);
            let [xx, xy, yx, yy] = rest.linear;
            [rest.at[0] + xx * x + xy * y, rest.at[1] + yx * x + yy * y]
        };
        let turn = DragState { id: 1, pivot: [10.0, 20.0], scale: 1.5, angle: 0.3, moved: [5.0, -7.0], stretch: None };
        let flip = DragState { id: 2, pivot: [40.0, -3.0], scale: 1.0, angle: 0.0, moved: [2.0, 9.0], stretch: Some([-1.4, 0.6]) };
        for (first, next) in [(&turn, &flip), (&flip, &turn)] {
            for p in [[0.0, 0.0], [31.0, 4.0]] {
                let twice = place(next.rest(), next.pivot, place(first.rest(), first.pivot, p));
                let carried = place(first.rest().carried_by(next), first.pivot, p);
                assert!(twice.iter().zip(&carried).all(|(a, b)| (a - b).abs() < 1e-9), "{twice:?} {carried:?}");
            }
        }
    }
}
