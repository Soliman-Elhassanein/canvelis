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
