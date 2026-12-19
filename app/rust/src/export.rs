use std::sync::Arc;

pub use canvas_export::{ExportEmbed, ExportFormat, ExportRange, ExportStroke, ExportSurvey, ExportUnit};
use canvas_model::shape::Mesh;

use crate::api::PaperSpecOut;
use crate::scene::InfinitePatternFrame;

#[flutter_rust_bridge::frb(mirror(ExportRange))]
pub enum _ExportRange {
    Screen,
    AllPages,
    PageRange,
    WholeCanvas,
}

#[flutter_rust_bridge::frb(mirror(ExportFormat))]
pub enum _ExportFormat {
    Png,
    Pdf,
    Svg,
    Canvelis,
}

/// Points for PDF; screen pixels for SVG and PNG.
#[flutter_rust_bridge::frb(mirror(ExportUnit))]
pub enum _ExportUnit {
    Pt,
    Px,
}

/// The canvas as it was when Export was pressed. Later edits do not reach it.
#[flutter_rust_bridge::frb(opaque)]
pub struct ExportSnapshotHandle(pub(crate) Arc<canvas_export::ExportSnapshot>);

impl ExportSnapshotHandle {
    pub(crate) fn new(snapshot: canvas_export::ExportSnapshot) -> Self { Self(Arc::new(snapshot)) }
}

/// What the Export sheet shows before anything is written.
#[flutter_rust_bridge::frb(mirror(ExportSurvey))]
pub struct _ExportSurvey {
    pub has_ink: bool,
    /// Items in the range too small for other apps to draw.
    pub deep_ink_count: u32,
    pub has_deep_embed: bool,
    pub floating_left_out: u32,
    pub png_width: u32,
    pub png_height: u32,
    /// The image is smaller than it would be because of this device's pixel cap.
    pub png_limited: bool,
}

/// The paper of an infinite canvas behind a page, its pattern in screen pixels.
#[derive(Clone, Debug, PartialEq)]
pub struct ExportInfinitePaper {
    pub paper: PaperSpecOut,
    pub pattern: Option<InfinitePatternFrame>,
}

impl From<canvas_export::ExportInfinitePaper> for ExportInfinitePaper {
    fn from(paper: canvas_export::ExportInfinitePaper) -> Self {
        Self { paper: paper.paper.into(), pattern: paper.pattern.map(Into::into) }
    }
}

/// One page sheet drawn on an export page, in export units.
#[derive(Clone, Debug, PartialEq)]
pub struct ExportSheet {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpecOut,
    /// Draw the thin page edge around the sheet, as the screen does.
    pub edge: bool,
}

impl From<canvas_export::ExportSheet> for ExportSheet {
    fn from(sheet: canvas_export::ExportSheet) -> Self {
        let canvas_export::ExportSheet { left, top, right, bottom, width_mm, height_mm, paper, edge } = sheet;
        Self { left, top, right, bottom, width_mm, height_mm, paper: paper.into(), edge }
    }
}

/// A run of the page mesh painted one way: neighboring pens of one color, or one highlighter.
#[flutter_rust_bridge::frb(mirror(ExportStroke))]
pub struct _ExportStroke {
    pub color: u32,
    pub highlighter: bool,
    /// The sheet this ink belongs to and is clipped to; none on an infinite canvas.
    pub sheet: Option<u32>,
    /// Some of it lies outside its sheet, where the screen shows it faint.
    pub overflow: bool,
    pub index_start: u32,
    pub index_count: u32,
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
    /// Left, top, right, bottom around the run's vertices.
    pub bounds: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportPage {
    pub width: f64,
    pub height: f64,
    /// Where this page sits when every page is drawn on one image.
    pub left: f64,
    pub top: f64,
    /// The backdrop filling the page behind its sheets.
    pub desk: Option<u32>,
    pub infinite_paper: Option<ExportInfinitePaper>,
    pub sheets: Vec<ExportSheet>,
    pub embeds: Vec<ExportEmbed>,
    /// Triangles in export units from the page's top left.
    pub mesh: Mesh,
    pub strokes: Vec<ExportStroke>,
}

impl From<canvas_export::ExportPage> for ExportPage {
    fn from(page: canvas_export::ExportPage) -> Self {
        let canvas_export::ExportPage { width, height, left, top, desk, infinite_paper, sheets, embeds, mesh, strokes } = page;
        Self {
            width,
            height,
            left,
            top,
            desk,
            infinite_paper: infinite_paper.map(Into::into),
            sheets: sheets.into_iter().map(Into::into).collect(),
            embeds,
            mesh,
            strokes,
        }
    }
}

#[flutter_rust_bridge::frb(mirror(ExportEmbed))]
pub struct _ExportEmbed {
    pub asset_id: u32,
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub sheet: Option<u32>,
    pub overflow: bool,
    pub damaged: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportImage {
    pub asset_id: u32,
    pub jpeg: bool,
    pub width_px: u32,
    pub height_px: u32,
    pub bytes: Vec<u8>,
}

impl From<canvas_export::ExportImage> for ExportImage {
    fn from(image: canvas_export::ExportImage) -> Self {
        let canvas_export::ExportImage { asset_id, jpeg, width_px, height_px, bytes } = image;
        Self { asset_id, jpeg, width_px, height_px, bytes: bytes.to_vec() }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportGeometry {
    pub pages: Vec<ExportPage>,
    pub dropped_deep_ink: u32,
    /// Export units per screen pixel; paper patterns and page edges are sized in screen pixels.
    pub unit_per_px: f64,
    /// The size of one image holding every page, stacked with the screen's gap.
    pub stack_width: f64,
    pub stack_height: f64,
    pub images: Vec<ExportImage>,
}

impl From<canvas_export::ExportGeometry> for ExportGeometry {
    fn from(geometry: canvas_export::ExportGeometry) -> Self {
        let canvas_export::ExportGeometry { pages, dropped_deep_ink, unit_per_px, stack_width, stack_height, images } =
            geometry;
        Self {
            pages: pages.into_iter().map(Into::into).collect(),
            dropped_deep_ink,
            unit_per_px,
            stack_width,
            stack_height,
            images: images.into_iter().map(Into::into).collect(),
        }
    }
}

pub fn export_survey_of(
    handle: &ExportSnapshotHandle,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    format: ExportFormat,
    png_cap_px: u32,
) -> ExportSurvey {
    #[cfg(feature = "lock-hooks")]
    crate::lock_hooks::pause(crate::lock_hooks::Stage::Export);
    canvas_export::survey(&handle.0, range, page_from, page_to, format, png_cap_px)
}

pub fn export_geometry_of(
    handle: &ExportSnapshotHandle,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> ExportGeometry {
    #[cfg(feature = "lock-hooks")]
    crate::lock_hooks::pause(crate::lock_hooks::Stage::Export);
    canvas_export::geometry(&handle.0, range, page_from, page_to, unit).into()
}
