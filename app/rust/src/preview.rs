pub use canvas_export::preview::PreviewStroke;
use canvas_model::embed::TextEmbed;
use canvas_model::paper::SpaceKind;

use crate::api::{CoverSpecOut, PaperSpecOut, TypedPageOut};

#[flutter_rust_bridge::frb(mirror(PreviewStroke))]
pub struct _PreviewStroke {
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    pub width_norm: f32,
    pub is_fill: bool,
    pub group: u32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewEmbed {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub image: Option<u32>,
    pub text: Option<TextEmbed>,
    pub page: Option<TypedPageOut>,
    pub mind_map: Option<crate::api::MindMapOut>,
    pub sound: Option<(String, u64)>,
    pub page_images: Vec<(u32, u32)>,
    pub page_width: f64,
    pub ink_from: u32,
}

impl From<canvas_export::preview::PreviewEmbed> for PreviewEmbed {
    fn from(embed: canvas_export::preview::PreviewEmbed) -> Self {
        let canvas_export::preview::PreviewEmbed {
            left, top, right, bottom, image, text, page, mind_map, sound, page_images, page_width, ink_from,
        } = embed;
        Self {
            left,
            top,
            right,
            bottom,
            image,
            text,
            page: page.map(Into::into),
            mind_map: mind_map.map(|frozen| {
                let mut map = crate::api::MindMapOut::from(frozen);
                for topic in &mut map.topics {
                    topic.items.retain(|item| item.content.photo.as_ref()
                        .is_none_or(|photo| page_images.iter().any(|&(id, _)| id == photo.asset_id)));
                }
                map
            }),
            sound,
            page_images,
            page_width,
            ink_from,
        }
    }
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
            embeds: embeds.into_iter().map(Into::into).collect(),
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

pub fn preview_strokes(bytes: &[u8], max_points: u32) -> PreviewOut {
    canvas_export::preview::preview_strokes(bytes, max_points).into()
}
