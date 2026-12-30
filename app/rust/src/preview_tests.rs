use crate::api::{CoverSpecOut, ImageAssetIn, NewCanvasConfig, PaperPattern, PaperSpecOut, SpaceKind, Tool};
use crate::preview::*;
use crate::frames::Canvas;

#[test]
fn preview_is_deterministic_handles_errors_and_leaves_core_untouched() {
    let mut doc_core = Canvas::default();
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

    let mut active_core = Canvas::default();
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
    newer[4] = (canvas_format::FORMAT_VERSION + 1) as u8;
    newer[5] = 0;
    let newer_out = preview_strokes(&newer, 100);
    assert!(!newer_out.ok && newer_out.newer_version);
}

#[test]
fn previews_keep_each_stroke_color_brush_and_width() {
    let mut core = Canvas::default();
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
    let mut core = Canvas::default();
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

fn add_preview_image(core: &mut Canvas, at: [f64; 2]) -> u32 {
    let bytes = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
    let ticket = core.begin_add_images(canvas_editor::embeds::images::AddAt::Point(at[0], at[1]));
    let item = canvas_editor::embeds::images::intake::parse(bytes, None, String::new(), Some(&core.add_budget()))
        .unwrap()
        .item
        .unwrap();
    core.add_images(&ticket, &[item.into()]).added[0]
}

fn preview_doc_tile(order: canvas_model::order::OrderKey, color: u32, y: f32) -> canvas_format::DocumentTile {
    use canvas_format::{DocumentStroke, DocumentTile};
    use canvas_model::coords::CanvasPos;
    use canvas_model::stroke::{BrushKind, Point, StrokeStyle};
    let points: std::sync::Arc<[Point]> = (0..10)
        .map(|i| Point { x: -100.0 + i as f32 * 20.0, y, width: 10.0 })
        .collect::<Vec<_>>()
        .into();
    DocumentTile {
        origin: CanvasPos::default(),
        order,
        strokes: vec![DocumentStroke {
            sample_offsets: None, time: None,
            style: StrokeStyle { fill_opacity: 0, dash: None, color, kind: BrushKind::Pen },
            group: 1,
            offset: [0.0, 0.0],
            drawn_zoom: 1.0,
            points,
        }],
    }
}

#[test]
fn preview_interleaves_raised_embed_between_old_and_new_ink_on_infinite_and_pages() {
    use canvas_editor::embeds::LayerStep;
    let red = 0xFFFF_0000;
    let blue = 0xFF00_00FF;

    let mut infinite = Canvas::default();
    infinite.frame(1000.0, 1292.0, 16_667);
    infinite.set_pen_style(red, 8.0);
    infinite.pointer_down(1, 300.0, 600.0, None, 0);
    infinite.pointer_move(1, 700.0, 600.0, None, 5_000);
    infinite.pointer_up(1, 10_000);
    let id = add_preview_image(&mut infinite, [500.0, 600.0]);
    assert!(!infinite.reorder_embed(id, LayerStep::Top));
    infinite.set_pen_style(blue, 8.0);
    infinite.pointer_down(2, 300.0, 620.0, None, 15_000);
    infinite.pointer_move(2, 700.0, 620.0, None, 20_000);
    infinite.pointer_up(2, 25_000);
    let inf_out = preview_strokes(&infinite.save_document(&[3u8; 16]).unwrap(), 600);
    assert!(inf_out.ok);
    assert_eq!(inf_out.strokes.iter().map(|s| s.color).collect::<Vec<_>>(), vec![red, blue]);
    assert_eq!(inf_out.embeds.len(), 1);
    assert_eq!(inf_out.embeds[0].ink_from, 1);

    let mut pages = Canvas::default();
    pages.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    let frame = pages.frame(1000.0, 1200.0, 16_667);
    let r = &frame.pages[0].rect_screen;
    let cx = f64::from((r[0] + r[2]) * 0.5);
    let cy = f64::from((r[1] + r[3]) * 0.5);
    pages.set_pen_style(red, 8.0);
    pages.pointer_down(1, cx - 100.0, cy, None, 0);
    pages.pointer_move(1, cx + 100.0, cy, None, 5_000);
    pages.pointer_up(1, 10_000);
    let id = add_preview_image(&mut pages, [cx, cy]);
    assert!(!pages.reorder_embed(id, LayerStep::Top));
    pages.set_pen_style(blue, 8.0);
    pages.pointer_down(2, cx - 100.0, cy + 20.0, None, 15_000);
    pages.pointer_move(2, cx + 100.0, cy + 20.0, None, 20_000);
    pages.pointer_up(2, 25_000);
    let page_out = preview_strokes(&pages.save_document(&[4u8; 16]).unwrap(), 600);
    assert!(page_out.ok);
    assert_eq!(page_out.strokes.iter().map(|s| s.color).collect::<Vec<_>>(), vec![red, blue]);
    assert_eq!(page_out.embeds.len(), 1);
    assert_eq!(page_out.embeds[0].ink_from, 1);
}

#[test]
fn preview_orders_out_of_order_tiles_and_tracks_ink_from_under_tight_decimation_budget() {
    use canvas_model::asset::{ImageAsset, ImageMime};
    use canvas_model::coords::{Camera, CanvasPos};
    use canvas_model::embed::{Embed, EmbedContent, EmbedPlace};
    use canvas_model::order::OrderKey;
    let key = |b: u8| OrderKey::from_bytes(&[b]).unwrap();
    let (red, blue) = (0xFFFF_0000, 0xFF00_00FF);
    let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");

    let mut meta = canvas_format::DocumentMeta::infinite_default();
    meta.assets.push(ImageAsset { id: 1, mime: ImageMime::Png, width_px: 64, height_px: 48, bytes: png.as_slice().into(), sha256: [0; 32], see_through: canvas_model::asset::may_be_see_through(ImageMime::Png, png) });
    meta.embeds.push(Embed {
        id: 1,
        name: "Raised".into(),
        content: EmbedContent::Image { asset_id: 1 },
        place: EmbedPlace::Pinned { origin: CanvasPos::default().shifted([-20.0, -20.0]), size: [80.0, 80.0], window: 340.0 },
        order: key(0x81),
        damaged: false,
    });
    let tiles = vec![
        preview_doc_tile(key(0x81), blue, 20.0),
        preview_doc_tile(OrderKey::default(), red, 0.0),
    ];
    let doc = canvas_format::snapshot_of(tiles, vec![], meta);
    let bytes = canvas_format::serialize(&doc, &Camera::default(), &[5u8; 16]).unwrap();

    let full = preview_strokes(&bytes, 600);
    assert!(full.ok);
    assert_eq!(full.strokes.iter().map(|s| s.color).collect::<Vec<_>>(), vec![red, blue]);
    assert_eq!(full.embeds[0].ink_from, 1);

    let tight = preview_strokes(&bytes, 2);
    assert!(tight.ok);
    assert_eq!(tight.strokes.len(), 1);
    assert_eq!(tight.embeds[0].ink_from, tight.strokes.len() as u32);

    let empty = preview_strokes(&bytes, 0);
    assert!(empty.ok);
    assert_eq!(empty.embeds[0].ink_from, 0);

    let mut unraised_meta = canvas_format::DocumentMeta::infinite_default();
    unraised_meta.assets.push(ImageAsset { id: 1, mime: ImageMime::Png, width_px: 64, height_px: 48, bytes: png.as_slice().into(), sha256: [0; 32], see_through: canvas_model::asset::may_be_see_through(ImageMime::Png, png) });
    unraised_meta.embeds.push(Embed {
        id: 1,
        name: "Flat".into(),
        content: EmbedContent::Image { asset_id: 1 },
        place: EmbedPlace::Pinned { origin: CanvasPos::default().shifted([-20.0, -20.0]), size: [80.0, 80.0], window: 340.0 },
        order: OrderKey::default(),
        damaged: false,
    });
    let unraised_doc = canvas_format::snapshot_of(
        vec![preview_doc_tile(OrderKey::default(), red, 0.0), preview_doc_tile(OrderKey::default(), blue, 20.0)],
        vec![],
        unraised_meta,
    );
    let unraised_bytes = canvas_format::serialize(&unraised_doc, &Camera::default(), &[6u8; 16]).unwrap();
    let unraised = preview_strokes(&unraised_bytes, 600);
    assert!(unraised.ok);
    assert_eq!(unraised.embeds[0].ink_from, 0);
}

#[test]
fn dashed_previews_and_minimap_leave_the_same_gaps() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 0);
    core.tools.pen_kind = canvas_model::stroke::PenKind::Dashed;
    core.pointer_down(1, 500.0, 400.0, None, 0);
    core.pointer_move(1, 545.0, 400.0, None, 4_000);
    core.pointer_up(1, 8_000);
    let preview = preview_strokes(&core.save_document(&[1; 16]).unwrap(), 100);
    let mini = core.infinite_scene().minimap_strokes(&Default::default(), 0, 1., [-500., -400., 500., 400.], 100);
    assert_eq!(preview.strokes.len(), 3);
    assert_eq!(mini.len(), 3);
    for (i, (a, b)) in preview.strokes.iter().zip(mini).enumerate() {
        assert_eq!(a.points, b.points);
        assert_eq!(a.points.len(), 4);
        assert!((a.points[0] - 0.5 - i as f32 * 0.018).abs() < 1e-6);
        assert!((a.points[2] - a.points[0] - 0.009).abs() < 1e-6);
    }
}
