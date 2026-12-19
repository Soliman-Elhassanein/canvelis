pub use canvas_export::preview::{PreviewEmbed, PreviewStroke};
use canvas_model::paper::SpaceKind;

use crate::api::{CoverSpecOut, PaperSpecOut};

#[flutter_rust_bridge::frb(mirror(PreviewStroke))]
pub struct _PreviewStroke {
    /// Flat normalized `(x, y)` pairs in `[0, 1]` space relative to the saved view box.
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    /// Mean stroke width as a fraction of the view box width.
    pub width_norm: f32,
    /// Shared by the pieces an erase left of one drawn stroke.
    pub group: u32,
}

#[flutter_rust_bridge::frb(mirror(PreviewEmbed))]
pub struct _PreviewEmbed {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub image: Option<u32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewOut {
    pub ok: bool,
    pub newer_version: bool,
    pub strokes: Vec<PreviewStroke>,
    pub embeds: Vec<PreviewEmbed>,
    pub embed_images: Vec<Vec<u8>>,
    pub message: Option<String>,
    pub space_kind: SpaceKind,
    pub page_count: u32,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub paper: PaperSpecOut,
    pub cover: CoverSpecOut,
    pub cover_image_bytes: Option<Vec<u8>>,
    pub paper_image_bytes: Option<Vec<u8>>,
}

impl From<canvas_export::preview::PreviewOut> for PreviewOut {
    fn from(out: canvas_export::preview::PreviewOut) -> Self {
        let canvas_export::preview::PreviewOut {
            ok, newer_version, strokes, embeds, embed_images, message, space_kind, page_count, page_width_mm,
            page_height_mm, paper, cover, cover_image_bytes, paper_image_bytes,
        } = out;
        Self {
            ok,
            newer_version,
            strokes,
            embeds,
            embed_images,
            message,
            space_kind,
            page_count,
            page_width_mm,
            page_height_mm,
            paper: paper.into(),
            cover: cover.into(),
            cover_image_bytes,
            paper_image_bytes,
        }
    }
}

/// Extracts strokes visible at the document's saved view without touching the global session.
pub fn preview_strokes(bytes: &[u8], max_points: u32) -> PreviewOut {
    canvas_export::preview::preview_strokes(bytes, max_points).into()
}
