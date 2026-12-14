use crate::api::{CoverSpecOut, PaperSpecOut, SpaceKind};
use crate::coords::{cell_scale, CanvasPos};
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
pub struct PreviewOut {
    pub ok: bool,
    pub newer_version: bool,
    pub strokes: Vec<PreviewStroke>,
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
    assets.iter().find(|a| a.id == target).map(|a| a.bytes.clone())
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
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes: decimate_candidates(candidates, budget),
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
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes: decimate_candidates(candidates, budget),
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
            zoom_min_mag: None,
            zoom_max_mag: None,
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
