mod changed;
mod scheduler;

use canvas_model::coords::Camera;
use canvas_model::document::DocumentSnapshot;
use canvas_model::exact::ExactView;
use canvas_model::interaction::InteractionSnapshot;
use canvas_model::scene::{TileData, TileRevision};
use canvas_model::stroke::{Point, StrokeStyle};
use canvas_model::view::ViewState;

pub use changed::ChangedArea;
pub use scheduler::{Scheduler, TileCache};

pub type TileId = u64;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Transform {
    pub scale: f32,
    pub translate_x: f32,
    pub translate_y: f32,
}

impl Transform {
    pub const IDENTITY: Self = Self { scale: 1.0, translate_x: 0.0, translate_y: 0.0 };

    pub fn new(scale: f64, offset: [f64; 2]) -> Option<Self> {
        if [scale, offset[0], offset[1]].iter().any(|value| !value.is_finite() || value.abs() > f32::MAX as f64) {
            return None;
        }
        Some(Self { scale: scale as f32, translate_x: offset[0] as f32, translate_y: offset[1] as f32 })
    }
}

#[derive(Clone, Copy)]
pub enum Placement<'a> {
    Centered { center: [f32; 2] },
    Exact(&'a ExactView),
}

pub struct TileJob<'a> {
    pub id: TileId,
    pub revision: TileRevision,
    pub tile: &'a TileData,
    pub placement: Placement<'a>,
    pub scale: f64,
    pub strokes: &'a [usize],
}

pub struct PlacedStroke<'a> {
    pub style: StrokeStyle,
    pub group: u32,
    pub points: &'a [Point],
}

pub trait TileProducer {
    type Content;
    fn produce(&mut self, job: &TileJob<'_>) -> Self::Content;
    fn produce_all(&mut self, jobs: &[TileJob<'_>]) -> Vec<Self::Content> {
        jobs.iter().map(|job| self.produce(job)).collect()
    }
    fn floating(&mut self, strokes: &[PlacedStroke<'_>], pivot: [f64; 2]) -> Self::Content;
    fn is_blank(&self, _content: &Self::Content) -> bool {
        false
    }
    fn rebuilds_for_scale(&self, _built: f64, _now: f64) -> bool {
        false
    }
    fn clear(&mut self) {}
}

pub struct FrameInput<'a> {
    pub document: &'a DocumentSnapshot,
    pub view: &'a ViewState,
    pub interaction: &'a InteractionSnapshot,
}

#[derive(Clone, Debug)]
pub struct PlannedTile<C> {
    pub id: TileId,
    pub transform: Transform,
    pub bounds: [f32; 4],
    pub content: Option<C>,
    pub content_generation: u64,
    pub cloned_from: Option<TileId>,
    pub base: TileRevision,
    pub added: Option<C>,
    pub added_after: Option<usize>,
}

pub struct ScenePlan<C> {
    pub page: u64,
    pub index: usize,
    pub screen: [f64; 4],
    pub camera: Camera,
    pub tiles: Vec<PlannedTile<C>>,
}

pub struct RenderPlan<C> {
    pub scenes: Vec<ScenePlan<C>>,
    pub changed: Option<ChangedArea>,
}

pub enum Floating<C> {
    Content(C),
    Lifted(Vec<PlannedTile<C>>),
}
