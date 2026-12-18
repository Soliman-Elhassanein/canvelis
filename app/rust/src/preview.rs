use crate::api::{CoverSpecOut, PaperSpecOut, SpaceKind};
use crate::coords::{cell_scale, Camera, CanvasPos};
use crate::embed::{pinned_rects, Embed, EmbedContent};
use crate::document::{
    self, CoverKind, DocumentClass, DocumentStroke, DocumentTile, ImageAsset, ParsedDocument,
    PX_PER_MM,
};
use crate::stroke::BrushKind;

const REF_WIDTH: f64 = 1000.0;
const REF_HEIGHT: f64 = 1292.0;

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewStroke {
    /// Flat normalized `(x, y)` pairs in `[0, 1]` space relative to the saved view box.
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    /// Mean stroke width as a fraction of the view box width.
    pub width_norm: f32,
    /// Shared by the pieces an erase left of one drawn stroke.
    pub group: u32,
}

struct Candidate {
    points: Vec<[f32; 2]>,
    color: u32,
    is_highlighter: bool,
    width_norm: f32,
    group: u32,
}

impl Candidate {
    fn preview(&self, points: Vec<f32>) -> PreviewStroke {
        PreviewStroke {
            points,
            color: self.color,
            is_highlighter: self.is_highlighter,
            width_norm: self.width_norm,
            group: self.group,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewEmbed {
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

fn error_preview(newer_version: bool, message: &str) -> PreviewOut {
    PreviewOut {
        ok: false,
        newer_version,
        strokes: Vec::new(),
        embeds: Vec::new(),
        embed_images: Vec::new(),
        message: Some(message.to_string()),
        space_kind: SpaceKind::Infinite,
        page_count: 0,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        cover_image_bytes: None,
        paper_image_bytes: None,
    }
}

fn asset_bytes(assets: &[ImageAsset], id: Option<u32>) -> Option<Vec<u8>> {
    let target = id?;
    assets.iter().find(|a| a.id == target).map(|a| a.bytes.to_vec())
}

fn preview_embeds(
    embeds: &[Embed],
    assets: &[ImageAsset],
    camera: &Camera,
    [w, h]: [f64; 2],
) -> (Vec<PreviewEmbed>, Vec<Vec<u8>>) {
    const MAX_IMAGES: usize = 16;
    const MAX_BYTES: usize = 32 * 1024 * 1024;
    let mut visible: Vec<_> = pinned_rects(embeds, camera, [w, h])
        .filter_map(|(embed, [x, y, width, height])| {
            let (right, bottom) = (x + width, y + height);
            (x < w && y < h && right > 0.0 && bottom > 0.0
                && right.is_finite() && bottom.is_finite()).then_some((embed, PreviewEmbed {
                left: x / w, top: y / h, right: right / w, bottom: bottom / h, image: None,
            }))
        }).collect();
    let mut image_ids = Vec::new();
    let mut images = Vec::new();
    let mut used_bytes = 0;
    let mut accept_new_assets = true;
    for (embed, preview) in visible.iter_mut().rev() {
        if embed.damaged { continue; }
        let EmbedContent::Image { asset_id } = embed.content;
        if let Some(i) = image_ids.iter().position(|id| *id == asset_id) {
            preview.image = Some(i as u32);
        } else if accept_new_assets && images.len() < MAX_IMAGES {
            let Some(asset) = assets.iter().find(|a| a.id == asset_id) else { continue; };
            if asset.bytes.len() > MAX_BYTES - used_bytes {
                accept_new_assets = false;
                continue;
            }
            preview.image = Some(images.len() as u32);
            used_bytes += asset.bytes.len();
            image_ids.push(asset_id);
            images.push(asset.bytes.to_vec());
        }
    }
    (visible.into_iter().map(|(_, preview)| preview).collect(), images)
}

fn collect_candidates(
    tiles: &[DocumentTile],
    ref_w: f64,
    ref_h: f64,
    project_tile: impl Fn(&DocumentTile) -> (f64, [f64; 2]),
) -> Vec<Candidate> {
    let mut candidates = Vec::new();
    for tile in tiles {
        let (scale, origin) = project_tile(tile);
        if !scale.is_finite() || scale <= 0.0 || !origin[0].is_finite() || !origin[1].is_finite() {
            continue;
        }
        for DocumentStroke { style, group, offset, points: pts, .. } in &tile.strokes {
            if pts.is_empty() {
                continue;
            }
            let mut min_x = f32::INFINITY;
            let mut min_y = f32::INFINITY;
            let mut max_x = f32::NEG_INFINITY;
            let mut max_y = f32::NEG_INFINITY;
            let mut mapped = Vec::with_capacity(pts.len());
            for p in pts.iter() {
                let nx = (((f64::from(p.x) + f64::from(offset[0])) * scale + origin[0]) / ref_w) as f32;
                let ny = (((f64::from(p.y) + f64::from(offset[1])) * scale + origin[1]) / ref_h) as f32;
                if !nx.is_finite() || !ny.is_finite() {
                    continue;
                }
                min_x = min_x.min(nx);
                min_y = min_y.min(ny);
                max_x = max_x.max(nx);
                max_y = max_y.max(ny);
                mapped.push([nx, ny]);
            }
            if mapped.is_empty() {
                continue;
            }
            if max_x >= -0.05 && min_x <= 1.05 && max_y >= -0.05 && min_y <= 1.05 {
                let mean_width = pts.iter().map(|p| f64::from(p.width)).sum::<f64>() / pts.len() as f64;
                candidates.push(Candidate {
                    points: mapped,
                    color: style.color,
                    is_highlighter: style.kind == BrushKind::Highlight,
                    width_norm: (mean_width * scale / ref_w) as f32,
                    group: *group,
                });
            }
        }
    }
    candidates
}

fn decimate_candidates(candidates: Vec<Candidate>, budget: usize) -> Vec<PreviewStroke> {
    if budget == 0 {
        return Vec::new();
    }
    let total: usize = candidates.iter().map(|c| c.points.len()).sum();
    let mut strokes = Vec::new();
    let mut used = 0usize;
    if total <= budget {
        for candidate in candidates {
            let flat = candidate.points.iter().flatten().copied().collect();
            strokes.push(candidate.preview(flat));
        }
        return strokes;
    }
    for candidate in candidates {
        let pts = &candidate.points;
        let remaining_budget = budget.saturating_sub(used);
        if remaining_budget == 0 {
            break;
        }
        let share = ((pts.len() * budget) / total.max(1)).max(if pts.len() == 1 { 1 } else { 2 });
        let keep = share.min(remaining_budget).min(pts.len());
        if keep == 0 {
            continue;
        }
        let mut flat = Vec::with_capacity(keep * 2);
        if keep == 1 || pts.len() == 1 {
            flat.push(pts[0][0]);
            flat.push(pts[0][1]);
        } else {
            for i in 0..keep {
                let idx = i * (pts.len() - 1) / (keep - 1);
                flat.push(pts[idx][0]);
                flat.push(pts[idx][1]);
            }
        }
        used += flat.len() / 2;
        strokes.push(candidate.preview(flat));
    }
    strokes
}

/// Extracts strokes visible at the document's saved view without touching the global Core.
pub fn preview_strokes(bytes: &[u8], max_points: u32) -> PreviewOut {
    match document::classify(bytes) {
        DocumentClass::NewerVersion => return error_preview(true, "made by a newer version"),
        DocumentClass::Corrupt => return error_preview(false, "corrupt canvas"),
        DocumentClass::Readable => {}
    }

    let Ok(ParsedDocument { camera, tiles, meta, .. }) = document::parse(bytes) else {
        return error_preview(false, "corrupt canvas");
    };

    let budget = max_points as usize;
    match meta.space_kind {
        SpaceKind::Infinite => {
            let candidates = if budget == 0 {
                Vec::new()
            } else {
                collect_candidates(&tiles, REF_WIDTH, REF_HEIGHT, |tile| {
                    (
                        cell_scale(tile.origin.level, camera.view_level, camera.zoom),
                        camera.canvas_to_screen(&tile.origin, REF_WIDTH, REF_HEIGHT),
                    )
                })
            };
            let (embeds, embed_images) =
                preview_embeds(&meta.embeds, &meta.assets, &camera, [REF_WIDTH, REF_HEIGHT]);
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes: decimate_candidates(candidates, budget),
                embeds,
                embed_images,
                message: None,
                space_kind: SpaceKind::Infinite,
                page_count: 0,
                page_width_mm: meta.page_width_mm,
                page_height_mm: meta.page_height_mm,
                paper: meta.default_paper,
                cover: CoverSpecOut::none(),
                cover_image_bytes: None,
                paper_image_bytes: None,
            }
        }
        SpaceKind::Pages => {
            let first = &meta.pages[0];
            let page_w_px = (first.width_mm * PX_PER_MM).max(1.0);
            let page_h_px = (first.height_mm * PX_PER_MM).max(1.0);
            let origin_zero = CanvasPos::default();
            let candidates = if budget == 0 {
                Vec::new()
            } else {
                collect_candidates(&first.tiles, page_w_px, page_h_px, |tile| {
                    (
                        cell_scale(tile.origin.level, 0, 1.0),
                        tile.origin.relative_to(&origin_zero, 0, 1.0),
                    )
                })
            };
            let cover_asset = match meta.cover {
                CoverKind::Image { asset_id } => Some(asset_id),
                _ => None,
            };
            let paper_image_bytes = asset_bytes(&meta.assets, first.paper.image_asset_id);
            let cover_image_bytes = asset_bytes(&meta.assets, cover_asset);
            let page_camera = Camera {
                pos: origin_zero.shifted([page_w_px / 2.0, page_h_px / 2.0]),
                view_level: 0,
                zoom: 1.0,
            };
            let (embeds, embed_images) = if meta.cover == CoverKind::None {
                preview_embeds(&first.embeds, &meta.assets, &page_camera, [page_w_px, page_h_px])
            } else {
                (Vec::new(), Vec::new())
            };
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes: decimate_candidates(candidates, budget),
                embeds,
                embed_images,
                message: None,
                space_kind: SpaceKind::Pages,
                page_count: meta.pages.len() as u32,
                page_width_mm: first.width_mm,
                page_height_mm: first.height_mm,
                paper: first.paper.clone(),
                cover: meta.cover.to_out(),
                cover_image_bytes,
                paper_image_bytes,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::{Core, ImageAssetIn, NewCanvasConfig, PaperPattern, Tool};

    fn pinned_preview(id: u32, asset_id: u32, x: f64) -> Embed {
        Embed {
            id,
            name: format!("Image {id}"),
            content: EmbedContent::Image { asset_id },
            place: crate::embed::EmbedPlace::Pinned {
                origin: CanvasPos::default().shifted([x, 0.0]),
                size: [20.0, 10.0],
            },
            damaged: false,
        }
    }

    fn preview_asset(id: u32, bytes: std::sync::Arc<[u8]>) -> ImageAsset {
        ImageAsset {
            id,
            mime: document::ImageMime::Png,
            width_px: 64,
            height_px: 48,
            bytes,
            sha256: [0; 32],
        }
    }

    #[test]
    fn saved_preview_keeps_draw_order_and_returns_shared_asset_only_once() {
        let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
        let mut meta = document::DocumentMeta::infinite_default();
        meta.assets.push(preview_asset(1, png.as_slice().into()));
        meta.embeds = vec![pinned_preview(1, 1, 0.0), pinned_preview(2, 1, 10.0),
            pinned_preview(3, 1, REF_WIDTH)];
        let bytes = document::serialize(&[], &Camera::default(), &[7; 16], &[], &meta).unwrap();
        let out = preview_strokes(&bytes, 0);
        assert!(out.ok, "{:?}", out.message);
        assert_eq!(out.embed_images, [png.to_vec()]);
        assert_eq!(out.embeds.len(), 2);
        assert_eq!((out.embeds[0].image, out.embeds[1].image), (Some(0), Some(0)));
        assert!((out.embeds[0].left - 0.5).abs() < 1e-8);
        assert!((out.embeds[1].left - 0.51).abs() < 1e-8);
    }

    #[test]
    fn preview_image_caps_favor_the_front_and_keep_boxes_for_the_rest() {
        let embeds: Vec<_> = (1..=17).map(|id| pinned_preview(id, id, f64::from(id))).collect();
        let assets: Vec<_> = (1..=17).map(|id| preview_asset(id, vec![id as u8].into())).collect();
        let (rects, images) = preview_embeds(&embeds, &assets, &Camera::default(), [REF_WIDTH, REF_HEIGHT]);
        assert_eq!(images.len(), 16);
        assert_eq!(images[0], [17]);
        assert_eq!(rects[0].image, None);
        assert_eq!(rects[16].image, Some(0));

        let large: std::sync::Arc<[u8]> = vec![0; 16 * 1024 * 1024].into();
        let assets: Vec<_> = (1..=3).map(|id| preview_asset(id, large.clone())).collect();
        let (rects, images) = preview_embeds(&embeds[..3], &assets, &Camera::default(), [REF_WIDTH, REF_HEIGHT]);
        assert_eq!(images.iter().map(Vec::len).sum::<usize>(), 32 * 1024 * 1024);
        assert_eq!(rects.iter().map(|r| r.image).collect::<Vec<_>>(), [None, Some(1), Some(0)]);
    }

    #[test]
    fn preview_is_deterministic_handles_errors_and_leaves_core_untouched() {
        let mut doc_core = Core::default();
        doc_core.frame(1000.0, 1292.0, 16_667);
        for i in 0..4_u64 {
            doc_core.pointer_down(i, 200.0 + i as f64 * 80.0, 300.0, None, 0);
            for step in 1..=20 {
                doc_core.pointer_move(
                    i,
                    200.0 + i as f64 * 80.0 + step as f64 * 8.0,
                    300.0 + step as f64 * 12.0,
                    None,
                    step * 1000,
                );
            }
            doc_core.pointer_up(i, 25_000);
        }
        let bytes = doc_core.save_document(&[7u8; 16]).unwrap();

        let mut active_core = Core::default();
        active_core.frame(1000.0, 800.0, 16_667);
        active_core.pointer_down(1, 50.0, 50.0, None, 0);
        active_core.pointer_move(1, 150.0, 50.0, None, 1000);
        active_core.pointer_up(1, 2000);
        let before_bytes = active_core.save_document(&[9u8; 16]).unwrap();

        let a = preview_strokes(&bytes, 30);
        let b = preview_strokes(&bytes, 30);
        assert!(a.ok && !a.newer_version);
        assert_eq!(a.space_kind, SpaceKind::Infinite);
        assert_eq!(a.page_count, 0);
        assert_eq!(a, b);
        assert!(!a.strokes.is_empty());
        let total_pts: usize = a.strokes.iter().map(|s| s.points.len() / 2).sum();
        assert!(total_pts <= 30);

        assert_eq!(active_core.save_document(&[9u8; 16]).unwrap(), before_bytes);

        let corrupt = preview_strokes(b"not-a-canvas", 100);
        assert!(!corrupt.ok && !corrupt.newer_version);

        let mut newer = bytes.clone();
        newer[4] = (crate::document::FORMAT_VERSION + 1) as u8;
        newer[5] = 0;
        let newer_out = preview_strokes(&newer, 100);
        assert!(!newer_out.ok && newer_out.newer_version);
    }

    #[test]
    fn previews_keep_each_stroke_color_brush_and_width() {
        let mut core = Core::default();
        core.frame(1000.0, 1292.0, 16_667);
        core.set_pen_style(0xFFD9_3025, 8.0);
        core.set_highlighter_style(0xFF38_BDF8, 40.0);
        for (id, tool, y) in [(1, Tool::Draw, 300.0), (2, Tool::Highlight, 500.0)] {
            core.set_tool(tool);
            core.pointer_down(id, 200.0, y, Some(1.0), 0);
            core.pointer_move(id, 600.0, y, Some(1.0), 10_000);
            core.pointer_up(id, 20_000);
        }
        let out = preview_strokes(&core.save_document(&[1u8; 16]).unwrap(), 100);
        assert!(out.ok);
        let styles: Vec<_> = out.strokes.iter().map(|s| (s.color, s.is_highlighter)).collect();
        assert_eq!(styles, [(0xFFD9_3025, false), (0xFF38_BDF8, true)]);
        assert!((out.strokes[0].width_norm - 0.008).abs() < 1e-4, "{}", out.strokes[0].width_norm);
        assert!((out.strokes[1].width_norm - 0.04).abs() < 1e-4, "{}", out.strokes[1].width_norm);
    }

    #[test]
    fn paged_preview_extracts_page1_strokes_paper_cover_and_page_count() {
        let png = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1];
        let mut core = Core::default();
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut {
                pattern: PaperPattern::Grid,
                paper_color: 0xFFFD_F6E3,
                ..PaperSpecOut::default()
            },
            cover: CoverSpecOut {
                has_cover: true,
                built_in_design: None,
                show_title: false,
                image_asset_id: Some(1),
                pdf_page_index: None,
            },
            assets: vec![ImageAssetIn {
                id: 1,
                mime_is_jpeg: false,
                width_px: 100,
                height_px: 140,
                bytes: png.clone(),
            }],
        });
        let frame = core.frame(1000.0, 1200.0, 16_667);
        let rect = &frame.pages[0].rect_screen;
        core.pointer_down(1, f64::from((rect[0] + rect[2]) * 0.5), f64::from((rect[1] + rect[3]) * 0.5), None, 0);
        core.pointer_move(1, f64::from(rect[2]) - 10.0, f64::from((rect[1] + rect[3]) * 0.5), None, 5_000);
        core.pointer_up(1, 10_000);
        core.add_page(true);

        let bytes = core.save_document(&[2u8; 16]).unwrap();
        let out = preview_strokes(&bytes, 100);
        assert!(out.ok);
        assert_eq!(out.space_kind, SpaceKind::Pages);
        assert_eq!(out.page_count, 2);
        assert_eq!(out.page_width_mm, 210.0);
        assert_eq!(out.page_height_mm, 297.0);
        assert_eq!(out.paper.pattern, PaperPattern::Grid);
        assert_eq!(out.paper.paper_color, 0xFFFD_F6E3);
        assert!(out.cover.has_cover);
        assert_eq!(out.cover_image_bytes.as_deref(), Some(png.as_slice()));
        assert!(!out.strokes.is_empty());
        assert!((out.strokes[0].points[0] - 0.5).abs() < 0.05);
    }
}
