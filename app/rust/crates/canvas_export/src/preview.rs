use canvas_format::{DocumentClass, DocumentStroke, DocumentTile, ParsedDocument};
use canvas_model::asset::ImageAsset;
use canvas_model::coords::{cell_scale, Camera, CanvasPos};
use canvas_model::embed::{pinned_rects, Embed, EmbedPlace, TextEmbed, TypedPageEmbed};
use canvas_model::order::OrderKey;
use canvas_model::paper::{CoverKind, PaperSpec, SpaceKind, PX_PER_MM};
use canvas_model::stroke::BrushKind;

const REF_WIDTH: f64 = 1000.0;
const REF_HEIGHT: f64 = 1292.0;

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewStroke {
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    pub width_norm: f32,
    pub group: u32,
}

struct Candidate<'a> {
    order: &'a OrderKey,
    points: Vec<[f32; 2]>,
    color: u32,
    is_highlighter: bool,
    width_norm: f32,
    group: u32,
}

impl Candidate<'_> {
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
    pub text: Option<TextEmbed>,
    pub page: Option<TypedPageEmbed>,
    pub sound: Option<(String, u64)>,
    pub page_images: Vec<(u32, u32)>,
    pub page_width: f64,
    pub ink_from: u32,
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
    pub paper: PaperSpec,
    pub cover: CoverKind,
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
        paper: PaperSpec::default(),
        cover: CoverKind::None,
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
    stroke_orders: &[&OrderKey],
) -> (Vec<PreviewEmbed>, Vec<Vec<u8>>) {
    const MAX_IMAGES: usize = 16;
    const MAX_BYTES: usize = 32 * 1024 * 1024;
    let mut visible: Vec<_> = pinned_rects(embeds, camera, [w, h])
        .filter_map(|(embed, [x, y, width, height])| {
            let height = embed.content.pdf_window(width).map_or(height, |size| size[1]);
            let (right, bottom) = (x + width, y + height);
            let (EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. }) = embed.place;
            (x < w && y < h && right > 0.0 && bottom > 0.0
                && right.is_finite() && bottom.is_finite()).then_some((embed, PreviewEmbed {
                left: x / w, top: y / h, right: right / w, bottom: bottom / h, image: None,
                text: embed.content.text().cloned(),
                page: embed.content.page().cloned(),
                sound: embed.sound_label(),
                page_images: Vec::new(),
                page_width: window,
                ink_from: stroke_orders.partition_point(|&order| order < &embed.order) as u32,
            }))
        }).collect();
    let mut image_ids = Vec::new();
    let mut images = Vec::new();
    let mut used_bytes = 0;
    let mut accept_new_assets = true;
    for (embed, preview) in visible.iter_mut().rev() {
        if embed.damaged { continue; }
        let mut take_asset = |asset_id: u32| -> Option<u32> {
            if let Some(i) = image_ids.iter().position(|id| *id == asset_id) {
                return Some(i as u32);
            }
            if accept_new_assets && images.len() < MAX_IMAGES {
                let asset = assets.iter().find(|a| a.id == asset_id)?;
                if asset.bytes.len() > MAX_BYTES - used_bytes {
                    accept_new_assets = false;
                    return None;
                }
                let idx = images.len() as u32;
                used_bytes += asset.bytes.len();
                image_ids.push(asset_id);
                images.push(asset.bytes.to_vec());
                return Some(idx);
            }
            None
        };
        if let Some(asset_id) = embed.content.asset_id() {
            preview.image = take_asset(asset_id);
        } else if let Some(page) = embed.content.page() {
            for &asset_id in &page.images {
                if let Some(idx) = take_asset(asset_id) {
                    preview.page_images.push((asset_id, idx));
                }
            }
        }
    }
    (visible.into_iter().map(|(_, preview)| preview).collect(), images)
}

fn collect_candidates<'a>(
    tiles: &'a [DocumentTile],
    ref_w: f64,
    ref_h: f64,
    mut dash_points: usize,
    project_tile: impl Fn(&DocumentTile) -> (f64, [f64; 2]),
) -> Vec<Candidate<'a>> {
    let mut tiles: Vec<_> = tiles.iter().collect();
    tiles.sort_by(|a, b| a.order.cmp(&b.order));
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
            let mut add = |pts: &[canvas_model::stroke::Point]| {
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
                    return;
                }
                if max_x >= -0.05 && min_x <= 1.05 && max_y >= -0.05 && min_y <= 1.05 {
                    let mean_width = pts.iter().map(|p| f64::from(p.width)).sum::<f64>() / pts.len() as f64;
                    candidates.push(Candidate {
                        order: &tile.order,
                        points: mapped,
                        color: style.color,
                        is_highlighter: style.kind == BrushKind::Highlight,
                        width_norm: (mean_width * scale / ref_w) as f32,
                        group: *group,
                    });
                }
            };
            if let Some(dash) = style.dash { dash.preview_runs(pts, &mut dash_points, add); } else { add(pts); }
        }
    }
    candidates
}

fn decimate_candidates<'a>(candidates: Vec<Candidate<'a>>, budget: usize) -> (Vec<PreviewStroke>, Vec<&'a OrderKey>) {
    if budget == 0 {
        return (Vec::new(), Vec::new());
    }
    let total: usize = candidates.iter().map(|c| c.points.len()).sum();
    let mut strokes = Vec::new();
    let mut orders = Vec::new();
    let mut used = 0usize;
    if total <= budget {
        for candidate in candidates {
            let flat = candidate.points.iter().flatten().copied().collect();
            orders.push(candidate.order);
            strokes.push(candidate.preview(flat));
        }
        return (strokes, orders);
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
        orders.push(candidate.order);
        strokes.push(candidate.preview(flat));
    }
    (strokes, orders)
}

pub fn preview_strokes(bytes: &[u8], max_points: u32) -> PreviewOut {
    match canvas_format::classify(bytes) {
        DocumentClass::NewerVersion => return error_preview(true, "made by a newer version"),
        DocumentClass::Corrupt => return error_preview(false, "corrupt canvas"),
        DocumentClass::Readable => {}
    }

    let Ok(ParsedDocument { camera, tiles, meta, .. }) = canvas_format::parse(bytes) else {
        return error_preview(false, "corrupt canvas");
    };

    let budget = max_points as usize;
    match meta.space_kind {
        SpaceKind::Infinite => {
            let candidates = if budget == 0 {
                Vec::new()
            } else {
                collect_candidates(&tiles, REF_WIDTH, REF_HEIGHT, budget, |tile| {
                    (
                        cell_scale(tile.origin.level, camera.view_level, camera.zoom),
                        camera.canvas_to_screen(&tile.origin, REF_WIDTH, REF_HEIGHT),
                    )
                })
            };
            let (strokes, stroke_orders) = decimate_candidates(candidates, budget);
            let (embeds, embed_images) =
                preview_embeds(&meta.embeds, &meta.assets, &camera, [REF_WIDTH, REF_HEIGHT], &stroke_orders);
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes,
                embeds,
                embed_images,
                message: None,
                space_kind: SpaceKind::Infinite,
                page_count: 0,
                page_width_mm: meta.page_width_mm,
                page_height_mm: meta.page_height_mm,
                paper: meta.default_paper,
                cover: CoverKind::None,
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
                collect_candidates(&first.tiles, page_w_px, page_h_px, budget, |tile| {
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
            let (strokes, stroke_orders) = decimate_candidates(candidates, budget);
            let (embeds, embed_images) = if meta.cover == CoverKind::None {
                preview_embeds(&first.embeds, &meta.assets, &page_camera, [page_w_px, page_h_px], &stroke_orders)
            } else {
                (Vec::new(), Vec::new())
            };
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes,
                embeds,
                embed_images,
                message: None,
                space_kind: SpaceKind::Pages,
                page_count: meta.pages.len() as u32,
                page_width_mm: first.width_mm,
                page_height_mm: first.height_mm,
                paper: first.paper.clone(),
                cover: meta.cover,
                cover_image_bytes,
                paper_image_bytes,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn thumbnail_bounds_dash_runs_and_shows_the_rest_as_solid_lines() {
        use canvas_model::stroke::{Point, StrokeStyle};
        let style = StrokeStyle { dash: Some(Default::default()), ..StrokeStyle::DEFAULT_PEN };
        let points = |group| [0., if group == 0 { 60. } else { 196_608. }].map(|x| Point { x, y: 0., width: 1. });
        let strokes = (0..8).map(|group| DocumentStroke {
            sample_offsets: None, time: None,
            style, group, offset: [0.; 2], drawn_zoom: 1., points: points(group).into(),
        }).collect();
        let tiles = [DocumentTile { origin: Default::default(), order: Default::default(), strokes }];
        let candidates = collect_candidates(&tiles, 200_000., 100., 32, |_| (1., [0.; 2]));
        assert_eq!(candidates.len(), 10 + 7);
    }

    fn pinned_preview(id: u32, asset_id: u32, x: f64) -> Embed {
        Embed {
            id,
            name: format!("Image {id}"),
            content: canvas_model::embed::EmbedContent::Image { asset_id },
            place: canvas_model::embed::EmbedPlace::Pinned {
                origin: CanvasPos::default().shifted([x, 0.0]),
                size: [20.0, 10.0],
                window: 340.0,
            },
            order: canvas_model::order::OrderKey::default(),
            damaged: false,
        }
    }

    fn preview_asset(id: u32, bytes: std::sync::Arc<[u8]>) -> ImageAsset {
        let see_through = canvas_model::asset::may_be_see_through(canvas_model::asset::ImageMime::Png, &bytes);
        ImageAsset {
            id,
            mime: canvas_model::asset::ImageMime::Png,
            width_px: 64,
            height_px: 48,
            bytes,
            sha256: [0; 32],
            see_through,
        }
    }

    #[test]
    fn saved_preview_keeps_draw_order_and_returns_shared_asset_only_once() {
        let png = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
        let mut meta = canvas_format::DocumentMeta::infinite_default();
        meta.assets.push(preview_asset(1, png.as_slice().into()));
        meta.embeds = vec![pinned_preview(1, 1, 0.0), pinned_preview(2, 1, 10.0),
            pinned_preview(3, 1, REF_WIDTH)];
        let document = canvas_format::snapshot_of(vec![], vec![], meta);
        let bytes = canvas_format::serialize(&document, &Camera::default(), &[7; 16]).unwrap();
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
        let (rects, images) = preview_embeds(&embeds, &assets, &Camera::default(), [REF_WIDTH, REF_HEIGHT], &[]);
        assert_eq!(images.len(), 16);
        assert_eq!(images[0], [17]);
        assert_eq!(rects[0].image, None);
        assert_eq!(rects[16].image, Some(0));

        let large: std::sync::Arc<[u8]> = vec![0; 16 * 1024 * 1024].into();
        let assets: Vec<_> = (1..=3).map(|id| preview_asset(id, large.clone())).collect();
        let (rects, images) = preview_embeds(&embeds[..3], &assets, &Camera::default(), [REF_WIDTH, REF_HEIGHT], &[]);
        assert_eq!(images.iter().map(Vec::len).sum::<usize>(), 32 * 1024 * 1024);
        assert_eq!(rects.iter().map(|r| r.image).collect::<Vec<_>>(), [None, Some(1), Some(0)]);
    }

    #[test]
    fn preview_collects_inline_typed_page_images() {
        let png = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
        let page = Embed {
            id: 4,
            name: "Notes".into(),
            content: canvas_model::embed::EmbedContent::Page(std::sync::Arc::new(TypedPageEmbed::new(
                "![p](asset:9)".into(), vec![9], Some([210.0, 297.0]),
            ))),
            place: EmbedPlace::Pinned {
                origin: CanvasPos::default(),
                size: [400.0, 500.0],
                window: 400.0,
            },
            order: OrderKey::default(),
            damaged: false,
        };
        let (rects, images) = preview_embeds(&[page], &[preview_asset(9, png.as_slice().into())], &Camera::default(), [REF_WIDTH, REF_HEIGHT], &[]);
        assert_eq!(rects.len(), 1);
        assert_eq!(rects[0].page_images, vec![(9, 0)]);
        assert_eq!(rects[0].page.as_ref().unwrap().paper_mm, Some([210.0, 297.0]));
        assert_eq!(images, vec![png.to_vec()]);
    }
}
