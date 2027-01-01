use std::sync::Arc;

pub use canvas_export::glyphs::{FontPart, ShapedText, ShapedWord, TextWord, WordGlyph};
pub use canvas_export::{ExportFormat, ExportRange, ExportStroke, ExportSurvey, ExportUnit};
use canvas_model::embed::TextEmbed;
use canvas_model::shape::Mesh;

use crate::api::{PaperSpecOut, TypedPageOut};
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

#[flutter_rust_bridge::frb(mirror(ExportUnit))]
pub enum _ExportUnit {
    Pt,
    Px,
}

#[flutter_rust_bridge::frb(opaque)]
pub struct ExportSnapshotHandle(pub(crate) Arc<canvas_export::ExportSnapshot>);

impl ExportSnapshotHandle {
    pub(crate) fn new(snapshot: canvas_export::ExportSnapshot) -> Self { Self(Arc::new(snapshot)) }
}

#[flutter_rust_bridge::frb(mirror(ExportSurvey))]
pub struct _ExportSurvey {
    pub has_ink: bool,
    pub deep_ink_count: u32,
    pub has_deep_embed: bool,
    pub floating_left_out: u32,
    pub png_width: u32,
    pub png_height: u32,
    pub png_limited: bool,
}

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

#[derive(Clone, Debug, PartialEq)]
pub struct ExportSheet {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpecOut,
    pub edge: bool,
}

impl From<canvas_export::ExportSheet> for ExportSheet {
    fn from(sheet: canvas_export::ExportSheet) -> Self {
        let canvas_export::ExportSheet { left, top, right, bottom, width_mm, height_mm, paper, edge } = sheet;
        Self { left, top, right, bottom, width_mm, height_mm, paper: paper.into(), edge }
    }
}

#[flutter_rust_bridge::frb(mirror(TextWord))]
pub struct _TextWord {
    pub text: String,
    pub fonts: Vec<u32>,
    pub right_to_left: bool,
}

#[flutter_rust_bridge::frb(mirror(WordGlyph))]
pub struct _WordGlyph {
    pub font: u32,
    pub glyph: u32,
    pub letter: u32,
    pub x: f64,
    pub y: f64,
    pub advance: f64,
}

#[flutter_rust_bridge::frb(mirror(ShapedWord))]
pub struct _ShapedWord {
    pub glyphs: Vec<WordGlyph>,
    pub width: f64,
}

#[flutter_rust_bridge::frb(mirror(FontPart))]
pub struct _FontPart {
    pub font: u32,
    pub blank: u32,
    pub file: Vec<u8>,
    pub ascent: f64,
    pub descent: f64,
    pub bounds: Vec<f64>,
    pub outlines: Vec<(u32, String)>,
}

#[flutter_rust_bridge::frb(mirror(ShapedText))]
pub struct _ShapedText {
    pub words: Vec<ShapedWord>,
    pub fonts: Vec<FontPart>,
}

#[flutter_rust_bridge::frb(mirror(ExportStroke))]
pub struct _ExportStroke {
    pub color: u32,
    pub highlighter: bool,
    pub sheet: Option<u32>,
    pub overflow: bool,
    pub index_start: u32,
    pub index_count: u32,
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
    pub bounds: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportPage {
    pub width: f64,
    pub height: f64,
    pub left: f64,
    pub top: f64,
    pub desk: Option<u32>,
    pub infinite_paper: Option<ExportInfinitePaper>,
    pub sheets: Vec<ExportSheet>,
    pub embeds: Vec<ExportEmbed>,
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
            embeds: embeds.into_iter().map(Into::into).collect(),
            mesh,
            strokes,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportEmbed {
    pub asset_id: u32,
    pub pdf: Option<u32>,
    pub pdf_window_height: Option<f64>,
    pub text: Option<TextEmbed>,
    pub page: Option<TypedPageOut>,
    pub mind_map: Option<crate::api::MindMapOut>,
    pub sound: Option<(String, u64)>,
    pub page_width: f64,
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub sheet: Option<u32>,
    pub overflow: bool,
    pub damaged: bool,
    pub ink_from: u32,
}

impl From<canvas_export::ExportEmbed> for ExportEmbed {
    fn from(embed: canvas_export::ExportEmbed) -> Self {
        let canvas_export::ExportEmbed {
            asset_id, pdf, pdf_window_height, text, page, mind_map, sound, page_width, left, top, right, bottom, sheet, overflow,
            damaged, ink_from,
        } = embed;
        Self {
            asset_id,
            pdf,
            pdf_window_height,
            text,
            page: page.map(Into::into),
            mind_map: mind_map.map(Into::into),
            sound,
            page_width,
            left,
            top,
            right,
            bottom,
            sheet,
            overflow,
            damaged,
            ink_from,
        }
    }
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
    pub unit_per_px: f64,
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
