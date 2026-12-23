use crate::coords::Camera;
use crate::paper::SpaceKind;

#[derive(Clone, Debug, PartialEq)]
pub struct ViewState {
    pub camera: Camera,
    pub viewport: [f64; 2],
    pub nav_rev: u64,
    pub space_kind: SpaceKind,
    pub infinite_zoom: bool,
    pub active_page: usize,
}
