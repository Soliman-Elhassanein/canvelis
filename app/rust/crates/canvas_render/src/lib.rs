//! Scheduling: which tiles a frame shows, which of them need new content, and what a selection
//! drag floats. A `TileProducer` builds the content; this crate decides only when and where.

mod scheduler;

use canvas_model::coords::Camera;
use canvas_model::document::DocumentSnapshot;
use canvas_model::exact::ExactView;
use canvas_model::interaction::InteractionSnapshot;
use canvas_model::scene::{TileData, TileRevision};
use canvas_model::stroke::{Point, StrokeStyle};
use canvas_model::view::ViewState;

pub use scheduler::{Scheduler, TileCache};

/// A tile's id in a plan: its index in its scene, or on a page `(page id << 32) | index`.
pub type TileId = u64;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Transform {
    pub scale: f32,
    pub translate_x: f32,
    pub translate_y: f32,
}

impl Transform {
    pub const IDENTITY: Self = Self { scale: 1.0, translate_x: 0.0, translate_y: 0.0 };

    /// `None` when the placement does not fit in `f32`.
    pub fn new(scale: f64, offset: [f64; 2]) -> Option<Self> {
        if [scale, offset[0], offset[1]].iter().any(|value| !value.is_finite() || value.abs() > f32::MAX as f64) {
            return None;
        }
        Some(Self { scale: scale as f32, translate_x: offset[0] as f32, translate_y: offset[1] as f32 })
    }
}

/// Where a producer puts a tile's strokes.
#[derive(Clone, Copy)]
pub enum Placement<'a> {
    /// Tile-local: each stroke at its offset minus `center`, drawn with the plan's transform.
    Centered { center: [f32; 2] },
    /// The tile is magnified past what `f32` places exactly: strokes clipped to the view, in
    /// screen pixels, drawn with the identity transform.
    Exact(&'a ExactView),
}

/// One tile to build content for.
pub struct TileJob<'a> {
    pub id: TileId,
    pub revision: TileRevision,
    pub tile: &'a TileData,
    pub placement: Placement<'a>,
    /// Screen pixels per tile-local unit where the job is placed: the plan's transform scale for
    /// `Centered`, already applied by the exact view for `Exact`.
    pub scale: f64,
    /// Indices into `tile.strokes` to draw, in draw order; hidden strokes are already left out.
    pub strokes: &'a [usize],
}

/// A dragged stroke in screen pixels around the drag's pivot.
pub struct PlacedStroke<'a> {
    pub style: StrokeStyle,
    pub group: u32,
    pub points: &'a [Point],
}

/// Builds what a renderer draws for a tile or a dragged selection.
pub trait TileProducer {
    type Content;
    /// Content for one tile at one revision. Pure: same job, same content. Never called with the
    /// session lock held.
    fn produce(&mut self, job: &TileJob<'_>) -> Self::Content;
    /// Content for the strokes of a selection drag, in their stacking order.
    fn floating(&mut self, strokes: &[PlacedStroke<'_>], pivot: [f64; 2]) -> Self::Content;
    /// True when `content` draws nothing; a magnified tile whose clipped content is blank is left
    /// out of the plan.
    fn is_blank(&self, _content: &Self::Content) -> bool {
        false
    }
    /// True when centered content built at scale `built` must not be drawn at scale `now`.
    /// By default content is tile-local and drawn with the plan's transform, so it holds at every
    /// scale and survives zoom. A producer whose output depends on the scale (a raster, a
    /// tessellation tuned to pixel size) returns true to get new content when the scale moves.
    fn rebuilds_for_scale(&self, _built: f64, _now: f64) -> bool {
        false
    }
    fn clear(&mut self) {}
}

/// Everything a plan reads: copies taken from the session, no lock and no reference into it.
pub struct FrameInput<'a> {
    pub document: &'a DocumentSnapshot,
    pub view: &'a ViewState,
    pub interaction: &'a InteractionSnapshot,
}

/// A tile in a plan. `content` is new content to show from this frame on; `None` keeps what the
/// renderer last got for this id.
#[derive(Clone, Debug)]
pub struct PlannedTile<C> {
    pub id: TileId,
    pub transform: Transform,
    /// Screen rectangle (left, top, right, bottom) holding all of the tile's ink.
    pub bounds: [f32; 4],
    pub content: Option<C>,
    pub content_generation: u64,
    pub cloned_from: Option<TileId>,
}

/// The tiles of one scene: the infinite canvas (page 0), or one page on screen.
pub struct ScenePlan<C> {
    pub page: u64,
    /// The page's place in the document; 0 on the infinite canvas.
    pub index: usize,
    /// The page's corners on screen (left, top, right, bottom), unclamped; the viewport on the
    /// infinite canvas.
    pub screen: [f64; 4],
    pub camera: Camera,
    pub tiles: Vec<PlannedTile<C>>,
}

pub struct RenderPlan<C> {
    pub scenes: Vec<ScenePlan<C>>,
}

/// What a selection drag shows instead of its strokes, sent once per drag.
pub enum Floating<C> {
    Content(C),
    /// The dragged strokes are whole tiles whose last content holds exactly them: those tiles at
    /// their transforms. They leave the plan until the drag ends.
    Lifted(Vec<PlannedTile<C>>),
}
