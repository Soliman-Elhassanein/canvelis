use crate::coords::Camera;
use crate::paper::SpaceKind;

/// What a frame needs of the view, copied out of the session.
#[derive(Clone, Debug, PartialEq)]
pub struct ViewState {
    pub camera: Camera,
    pub viewport: [f64; 2],
    pub nav_rev: u64,
    pub space_kind: SpaceKind,
    pub infinite_zoom: bool,
    /// The page nearest the middle of the screen; 0 on the infinite canvas.
    pub active_page: usize,
}
