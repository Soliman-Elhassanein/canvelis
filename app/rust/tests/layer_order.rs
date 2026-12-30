use std::path::PathBuf;
use std::sync::Mutex;

use canvas_model::order::OrderKey;
use canvelis_core::api::*;

static TEST_LOCK: Mutex<()> = Mutex::new(());
const W: f64 = 1280.0;
const H: f64 = 800.0;
const ID: [u8; 16] = [0x42; 16];

fn fresh(space_kind: SpaceKind) {
    new_configured_canvas(NewCanvasConfig {
        space_kind,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: space_kind == SpaceKind::Infinite,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: vec![],
    });
    frame(W, H, 8_333, None, None);
}

fn draw_line(id: u64, x0: f64, y0: f64, x1: f64, y1: f64) {
    set_tool(Tool::Draw);
    let t = id * 1000;
    pointer_down(id, x0, y0, Some(0.5), t);
    pointer_move(id, x1, y1, Some(0.5), t + 100);
    pointer_up(id, t + 200);
    frame(W, H, 8_333, None, None);
}

fn draw_line_flat(id: u64, x0: f64, y0: f64, x1: f64, y1: f64) {
    set_tool(Tool::Draw);
    let t = id * 1000;
    pointer_down(id, x0, y0, None, t);
    pointer_move(id, x1, y1, None, t + 100);
    pointer_up(id, t + 200);
    frame(W, H, 8_333, None, None);
}

fn add_image_at(x: f64, y: f64) -> u32 {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../test/fixtures/embeds/clean/opaque.png");
    let bytes = std::fs::read(path).unwrap();
    let ticket = begin_add_images(Some((x, y)));
    let item = intake_bytes(bytes, add_budget(&ticket), None).unwrap().item.unwrap();
    add_images(&ticket, vec![item]).added[0]
}

fn version(bytes: &[u8]) -> u16 {
    u16::from_le_bytes([bytes[4], bytes[5]])
}

#[test]
fn raise_write_undo_redo_save_reopen_and_write_again_keep_order() {
    let _guard = TEST_LOCK.lock().unwrap();
    for kind in [SpaceKind::Infinite, SpaceKind::Pages] {
        fresh(kind);
        draw_line(1, 560.0, 360.0, 720.0, 440.0);
        let img = add_image_at(640.0, 400.0);
        assert!(!reorder_embed(img, LayerStep::Top));
        draw_line(2, 580.0, 380.0, 700.0, 420.0);

        let after_write = save_document(ID.to_vec()).unwrap();
        assert_eq!(version(&after_write), 14);
        let parsed = canvas_format::parse(&after_write).unwrap();
        let (tiles, embeds) = if kind == SpaceKind::Infinite {
            (&parsed.tiles, &parsed.meta.embeds)
        } else {
            (&parsed.meta.pages[0].tiles, &parsed.meta.pages[0].embeds)
        };
        let raised = embeds[0].order.clone();
        assert!(raised > OrderKey::default());
        assert_eq!(tiles.len(), 2);
        assert_eq!(tiles[0].order, OrderKey::default());
        assert_eq!(tiles[1].order, raised);

        undo();
        let undone_write = save_document(ID.to_vec()).unwrap();
        let parsed_undone = canvas_format::parse(&undone_write).unwrap();
        let undone_tiles = if kind == SpaceKind::Infinite { &parsed_undone.tiles } else { &parsed_undone.meta.pages[0].tiles };
        assert_eq!(undone_tiles[0].strokes.len(), 1);
        assert_eq!(undone_tiles[0].order, OrderKey::default());
        assert!(undone_tiles[1..].iter().all(|t| t.strokes.is_empty()));

        undo();
        let unraised = save_document(ID.to_vec()).unwrap();
        assert!(version(&unraised) < 14);

        redo();
        redo();
        let redone = save_document(ID.to_vec()).unwrap();
        assert_eq!(version(&redone), 14);

        fresh(SpaceKind::Infinite);
        open_document(redone.clone()).unwrap();
        assert_eq!(save_document(ID.to_vec()).unwrap(), redone);

        draw_line(3, 590.0, 390.0, 690.0, 410.0);
        let after_reopen_write = save_document(ID.to_vec()).unwrap();
        let parsed_again = canvas_format::parse(&after_reopen_write).unwrap();
        let (tiles_again, embeds_again) = if kind == SpaceKind::Infinite {
            (&parsed_again.tiles, &parsed_again.meta.embeds)
        } else {
            (&parsed_again.meta.pages[0].tiles, &parsed_again.meta.pages[0].embeds)
        };
        assert_eq!(embeds_again[0].order, raised);
        assert_eq!(tiles_again.len(), 2);
        assert_eq!(tiles_again[1].order, raised);
        assert_eq!(tiles_again[1].strokes.len(), 2);
    }
}

#[test]
fn float_pin_copy_paste_clone_move_and_erase_keep_order() {
    let _guard = TEST_LOCK.lock().unwrap();
    fresh(SpaceKind::Infinite);
    draw_line(1, 200.0, 200.0, 320.0, 220.0);
    let img = add_image_at(260.0, 210.0);
    assert!(!reorder_embed(img, LayerStep::Top));
    draw_line(2, 220.0, 210.0, 340.0, 230.0);

    let saved_initial = save_document(ID.to_vec()).unwrap();
    let raised = canvas_format::parse(&saved_initial).unwrap().meta.embeds[0].order.clone();

    assert!(float_embed(img));
    assert!(pin_embed(img, vec![400.0, 300.0, 64.0, 48.0], None));
    let after_float_pin = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
    assert_eq!(after_float_pin.meta.embeds[0].order, raised);

    set_tool(Tool::Select);
    set_select_mode(SelectMode::Rectangle);
    pointer_down(3, 180.0, 180.0, None, 3000);
    pointer_move(3, 500.0, 380.0, None, 3100);
    pointer_up(3, 3200);
    nudge_selection(20.0, 10.0);
    let after_move = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
    assert_eq!(after_move.meta.embeds[0].order, raised);
    assert_eq!(after_move.tiles[0].order, OrderKey::default());
    assert_eq!(after_move.tiles[1].order, raised);

    assert!(copy_selection());
    paste(700.0, 450.0);
    let after_paste = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
    assert_eq!(after_paste.meta.embeds.len(), 2);
    assert!(after_paste.meta.embeds[1].order > raised);

    set_tool(Tool::ErasePart);
    pointer_down(4, 260.0, 190.0, None, 4000);
    pointer_move(4, 260.0, 250.0, None, 4100);
    pointer_up(4, 4200);
    let after_erase = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
    assert_eq!(after_erase.tiles[0].order, OrderKey::default());
    assert_eq!(after_erase.tiles[1].order, raised);
}

#[test]
fn every_corpus_fixture_opens_and_resaves_to_exact_same_bytes() {
    let _guard = TEST_LOCK.lock().unwrap();
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../test/fixtures/corpus");
    let mut files: Vec<_> = std::fs::read_dir(&dir)
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|ext| ext == "cnvl"))
        .collect();
    files.sort();
    assert_eq!(files.len(), 6);
    for file in files {
        let original = std::fs::read(&file).unwrap();
        let canvas_id = open_document(original.clone()).unwrap();
        let resaved = save_document(canvas_id).unwrap();
        assert_eq!(resaved, original, "{}", file.display());
    }
}

#[test]
fn damaged_or_oversized_key_leaves_loaded_canvas_untouched() {
    let _guard = TEST_LOCK.lock().unwrap();
    fresh(SpaceKind::Infinite);
    draw_line(1, 300.0, 300.0, 400.0, 320.0);
    let img = add_image_at(350.0, 310.0);
    assert!(!reorder_embed(img, LayerStep::Top));
    let good = save_document(ID.to_vec()).unwrap();
    assert_eq!(version(&good), 14);

    let key_at = good.windows(3).position(|w| w == [1, 0, 0x81]).unwrap();
    for bad in [vec![0x00], vec![0x80, 0x00], vec![0x80; 1025]] {
        let mut broken = good[..key_at].to_vec();
        broken.extend_from_slice(&(bad.len() as u16).to_le_bytes());
        broken.extend_from_slice(&bad);
        broken.extend_from_slice(&good[key_at + 3..]);
        assert!(open_document(broken).is_err(), "bad key len {}", bad.len());
        assert_eq!(save_document(ID.to_vec()).unwrap(), good);
    }
}

#[test]
fn write_after_reopening_above_raised_embed_starts_new_tile() {
    let _guard = TEST_LOCK.lock().unwrap();
    for kind in [SpaceKind::Infinite, SpaceKind::Pages] {
        fresh(kind);
        draw_line(1, 560.0, 360.0, 720.0, 440.0);
        let img = add_image_at(640.0, 400.0);
        assert!(!reorder_embed(img, LayerStep::Top));
        let saved = save_document(ID.to_vec()).unwrap();
        assert_eq!(version(&saved), 14);

        fresh(SpaceKind::Infinite);
        open_document(saved).unwrap();
        draw_line(2, 580.0, 380.0, 700.0, 420.0);
        let after = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
        let (tiles, embeds) = if kind == SpaceKind::Infinite {
            (&after.tiles, &after.meta.embeds)
        } else {
            (&after.meta.pages[0].tiles, &after.meta.pages[0].embeds)
        };
        let raised = embeds[0].order.clone();
        assert!(raised > OrderKey::default());
        assert_eq!(tiles.len(), 2);
        assert_eq!(tiles[0].order, OrderKey::default());
        assert_eq!(tiles[1].order, raised);
    }
}

#[test]
fn top_without_ink_above_last_embed_keeps_old_format_and_undoes() {
    let _guard = TEST_LOCK.lock().unwrap();
    fresh(SpaceKind::Infinite);
    let first = add_image_at(300.0, 300.0);
    let second = add_image_at(310.0, 300.0);
    let before_bytes = save_document(ID.to_vec()).unwrap();
    let old_version = version(&before_bytes);
    assert!(old_version < 14);

    assert!(reorder_embed(first, LayerStep::Top));
    let after_bytes = save_document(ID.to_vec()).unwrap();
    assert_eq!(version(&after_bytes), old_version);
    let parsed = canvas_format::parse(&after_bytes).unwrap();
    assert_eq!(parsed.meta.embeds.iter().map(|e| e.id).collect::<Vec<_>>(), [second, first]);
    assert!(parsed.meta.embeds.iter().all(|e| e.order.is_default()));

    undo();
    let undone = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
    assert_eq!(undone.meta.embeds.iter().map(|e| e.id).collect::<Vec<_>>(), [first, second]);

    redo();
    let redone = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
    assert_eq!(redone.meta.embeds.iter().map(|e| e.id).collect::<Vec<_>>(), [second, first]);
}

fn add_named_image(file: &str, rect: [f64; 4]) -> u32 {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../test/fixtures/embeds/clean").join(file);
    let bytes = std::fs::read(path).unwrap();
    let ticket = begin_add_images(Some((rect[0] + rect[2] / 2.0, rect[1] + rect[3] / 2.0)));
    let item = intake_bytes(bytes, add_budget(&ticket), None).unwrap().item.unwrap();
    let id = add_images(&ticket, vec![item]).added[0];
    assert!(resize_pinned_embed(id, rect.to_vec(), None, true));
    frame(W, H, 8_333, None, None);
    id
}

fn add_text_box(rect: [f64; 4]) -> u32 {
    assert!(start_text(rect[0], rect[1]));
    let id = add_styled_text("note".into(), 0xFF00_0000, 18.0, 0.0, rect[2], rect[3], None).unwrap();
    frame(W, H, 8_333, None, None);
    id
}

fn sweep(tool: Tool, id: u64, x0: f64, y0: f64, x1: f64, y1: f64) {
    set_tool(tool);
    let t = id * 10_000;
    pointer_down(id, x0, y0, None, t);
    for step in 1..=10 {
        let f = step as f64 / 10.0;
        pointer_move(id, x0 + (x1 - x0) * f, y0 + (y1 - y0) * f, None, t + step * 500);
    }
    pointer_up(id, t + 6_000);
    frame(W, H, 8_333, None, None);
}

fn tap_select(id: u64, x: f64, y: f64) -> FrameOut {
    clear_selection();
    set_tool(Tool::Select);
    let t = id * 10_000;
    pointer_down(id, x, y, None, t);
    pointer_up(id, t + 200);
    frame(W, H, 8_333, None, None)
}

fn area_select(mode: SelectMode, id: u64, [l, t_y, r, b]: [f64; 4]) -> FrameOut {
    clear_selection();
    set_tool(Tool::Select);
    set_select_mode(mode);
    let t = id * 10_000;
    if mode == SelectMode::Rectangle {
        pointer_down(id, l, t_y, None, t);
        pointer_move(id, r, b, None, t + 500);
        pointer_up(id, t + 1_000);
    } else {
        pointer_down(id, l, t_y, None, t);
        pointer_move(id, r, t_y, None, t + 300);
        pointer_move(id, r, b, None, t + 600);
        pointer_move(id, l, b, None, t + 900);
        pointer_up(id, t + 1_200);
    }
    frame(W, H, 8_333, None, None)
}

fn stroke_points_x(bytes: &[u8]) -> Vec<(f32, f32)> {
    let parsed = canvas_format::parse(bytes).unwrap();
    let tiles = if parsed.meta.space_kind == SpaceKind::Infinite {
        &parsed.tiles
    } else {
        &parsed.meta.pages[0].tiles
    };
    let mut spans = Vec::new();
    for tile in tiles {
        for s in &tile.strokes {
            let xs = s.points.iter().map(|p| p.x + s.offset[0]).collect::<Vec<_>>();
            spans.push((xs.iter().copied().fold(f32::INFINITY, f32::min), xs.iter().copied().fold(f32::NEG_INFINITY, f32::max)));
        }
    }
    spans.sort_by(|a, b| a.0.total_cmp(&b.0));
    spans
}

fn stroke_points_y_span(bytes: &[u8]) -> f32 {
    let parsed = canvas_format::parse(bytes).unwrap();
    let tiles = if parsed.meta.space_kind == SpaceKind::Infinite {
        &parsed.tiles
    } else {
        &parsed.meta.pages[0].tiles
    };
    let mut lo = f32::INFINITY;
    let mut hi = f32::NEG_INFINITY;
    for tile in tiles {
        for s in &tile.strokes {
            for p in s.points.iter() {
                let y = p.y + s.offset[1];
                lo = lo.min(y);
                hi = hi.max(y);
            }
        }
    }
    hi - lo
}

fn stroke_x_ink_bounds(bytes: &[u8]) -> Vec<(f32, f32)> {
    let parsed = canvas_format::parse(bytes).unwrap();
    let tiles = if parsed.meta.space_kind == SpaceKind::Infinite {
        &parsed.tiles
    } else {
        &parsed.meta.pages[0].tiles
    };
    let mut spans = Vec::new();
    for tile in tiles {
        for s in &tile.strokes {
            let mut lo = f32::INFINITY;
            let mut hi = f32::NEG_INFINITY;
            for p in s.points.iter() {
                let x = p.x + s.offset[0];
                let h = p.width * 0.5;
                lo = lo.min(x - h);
                hi = hi.max(x + h);
            }
            spans.push((lo, hi));
        }
    }
    spans.sort_by(|a, b| a.0.total_cmp(&b.0));
    spans
}

fn page_stroke_count(page: usize) -> usize {
    let parsed = canvas_format::parse(&save_document(ID.to_vec()).unwrap()).unwrap();
    let tiles = if parsed.meta.space_kind == SpaceKind::Infinite {
        &parsed.tiles
    } else {
        &parsed.meta.pages[page].tiles
    };
    tiles.iter().map(|t| t.strokes.len()).sum()
}

fn stroke_count() -> usize {
    page_stroke_count(0)
}

#[test]
fn eraser_leaves_hidden_ink_alone_in_both_modes_and_keeps_edge_undo_and_cancel() {
    let _guard = TEST_LOCK.lock().unwrap();
    for file in ["opaque.png", "transparent.png"] {
        for mode in [Tool::EraseStroke, Tool::ErasePart] {
            fresh(SpaceKind::Infinite);
            draw_line(1, 500.0, 400.0, 780.0, 400.0);
            let card = add_named_image(file, [580.0, 340.0, 120.0, 120.0]);
            assert!(!reorder_embed(card, LayerStep::Top));
            draw_line(2, 600.0, 430.0, 680.0, 430.0);
            assert_eq!(stroke_count(), 2);

            sweep(mode, 10, 600.0, 400.0, 680.0, 400.0);
            assert_eq!(stroke_count(), 2, "{file} {mode:?}: hidden ink must survive");

            sweep(mode, 11, 600.0, 430.0, 680.0, 430.0);
            assert_eq!(stroke_count(), 1, "{file} {mode:?}: ink above card must erase");

            sweep(mode, 12, 584.0, 400.0, 584.0, 400.0);
            if mode == Tool::ErasePart {
                let spans = stroke_points_x(&save_document(ID.to_vec()).unwrap());
                let ink = stroke_x_ink_bounds(&save_document(ID.to_vec()).unwrap());
                assert_eq!(spans.len(), 2, "{file}: ink just outside card edge must erase while eraser middle is on card: {spans:?}");
                assert!(spans[0].0.abs() < 1.0 && spans[0].1 < 76.0, "{file}: {spans:?}");
                assert!((ink[1].0 - 80.0).abs() < 0.05 && (spans[1].1 - 280.0).abs() < 1.0, "{file}: ink={ink:?} spans={spans:?}");
                undo();
                let restored = stroke_points_x(&save_document(ID.to_vec()).unwrap());
                assert_eq!(restored.len(), 1, "{file}: undo restores whole stroke");
                assert!(restored[0].0.abs() < 1.0 && (restored[0].1 - 280.0).abs() < 1.0, "{file}: {restored:?}");
                redo();
                let redone = stroke_points_x(&save_document(ID.to_vec()).unwrap());
                assert_eq!(redone, spans, "{file}: redo reapplies edge cut");
            } else {
                assert_eq!(stroke_count(), 0, "{file}: EraseStroke touching exposed ink just outside edge removes stroke");
            }
        }
    }

    fresh(SpaceKind::Infinite);
    draw_line(1, 300.0, 400.0, 800.0, 400.0);
    let c1 = add_named_image("opaque.png", [400.0, 340.0, 120.0, 120.0]);
    let c2 = add_named_image("opaque.png", [480.0, 340.0, 100.0, 120.0]);
    let c3 = add_named_image("opaque.png", [640.0, 340.0, 80.0, 120.0]);
    assert!(reorder_embed(c1, LayerStep::Top));
    assert!(reorder_embed(c2, LayerStep::Top));
    assert!(!reorder_embed(c3, LayerStep::Top));
    sweep(Tool::ErasePart, 20, 290.0, 400.0, 810.0, 400.0);
    assert_eq!(stroke_count(), 2, "only the two shielded spans remain");
    undo();
    assert_eq!(stroke_count(), 1, "undo restores the original unsplit stroke");
    redo();
    assert_eq!(stroke_count(), 2, "redo reapplies the part erase");

    fresh(SpaceKind::Infinite);
    draw_line(1, 400.0, 400.0, 700.0, 400.0);
    let card = add_named_image("opaque.png", [500.0, 340.0, 100.0, 120.0]);
    assert!(!reorder_embed(card, LayerStep::Top));
    let before = save_document(ID.to_vec()).unwrap();
    set_tool(Tool::ErasePart);
    pointer_down(30, 450.0, 400.0, None, 300_000);
    pointer_move(30, 650.0, 400.0, None, 301_000);
    cancel_stroke();
    frame(W, H, 8_333, None, None);
    assert_eq!(save_document(ID.to_vec()).unwrap(), before, "cancelled erase changes nothing");

    fresh(SpaceKind::Infinite);
    draw_line(1, 400.0, 400.0, 700.0, 400.0);
    let card = add_named_image("opaque.png", [500.0, 340.0, 100.0, 120.0]);
    assert!(!reorder_embed(card, LayerStep::Top));
    sweep(Tool::EraseStroke, 40, 450.0, 400.0, 650.0, 400.0);
    assert_eq!(stroke_count(), 0);
}

#[test]
fn tap_and_lasso_and_rectangle_respect_shields_across_cards_text_floating_pages_rotated_and_deep_zoom() {
    let _guard = TEST_LOCK.lock().unwrap();
    fresh(SpaceKind::Infinite);
    draw_line(1, 520.0, 400.0, 580.0, 400.0);
    draw_line(2, 420.0, 420.0, 700.0, 420.0);
    draw_line(3, 250.0, 400.0, 340.0, 400.0);
    let card = add_named_image("opaque.png", [480.0, 340.0, 140.0, 120.0]);
    assert!(!reorder_embed(card, LayerStep::Top));
    draw_line(4, 510.0, 370.0, 590.0, 370.0);

    let tap_hidden = tap_select(10, 550.0, 400.0);
    let sel = tap_hidden.selection.unwrap();
    assert!(sel.has_embed && !sel.has_ink);

    let tap_above = tap_select(11, 550.0, 370.0);
    let sel = tap_above.selection.unwrap();
    assert!(sel.has_ink && !sel.has_embed);

    let tap_inside_edge = tap_select(12, 483.0, 420.0);
    let sel = tap_inside_edge.selection.unwrap();
    assert!(sel.has_embed && !sel.has_ink);

    let tap_outside = tap_select(13, 460.0, 420.0);
    let sel = tap_outside.selection.unwrap();
    assert!(sel.has_ink && !sel.has_embed);

    for mode in [SelectMode::Lasso, SelectMode::Rectangle] {
        let only_hidden = area_select(mode, 20, [460.0, 385.0, 640.0, 412.0]);
        assert_eq!(only_hidden.selection.as_ref().map(|s| (s.has_embed, s.has_ink)), None, "{mode:?}: hidden stroke skipped");
        let around_card = area_select(mode, 21, [410.0, 320.0, 710.0, 480.0]);
        let sel = around_card.selection.unwrap();
        assert!(sel.has_embed && sel.has_ink, "{mode:?}: card + crossing + top ink");
        assert_eq!(selection_count(), 3, "{mode:?}: skips hidden stroke (1), picks card + crossing (2) + top (4)");
    }

    let beside = area_select(SelectMode::Rectangle, 22, [220.0, 360.0, 380.0, 440.0]);
    let sel = beside.selection.unwrap();
    assert!(sel.has_ink && !sel.has_embed);
    assert_eq!(selection_count(), 1);

    fresh(SpaceKind::Infinite);
    draw_line(1, 482.0, 400.0, 580.0, 400.0);
    let edge_card = add_named_image("opaque.png", [480.0, 340.0, 140.0, 120.0]);
    assert!(!reorder_embed(edge_card, LayerStep::Top));
    assert!(tap_select(23, 477.0, 400.0).selection.is_none(), "tap 3px outside card must not pick hidden ink");

    fresh(SpaceKind::Infinite);
    draw_line(1, 520.0, 400.0, 580.0, 400.0);
    let trans = add_named_image("transparent.png", [480.0, 340.0, 140.0, 120.0]);
    assert!(!reorder_embed(trans, LayerStep::Top));
    assert!(tap_select(24, 550.0, 400.0).selection.unwrap().has_embed);
    for mode in [SelectMode::Lasso, SelectMode::Rectangle] {
        area_select(mode, 25, [460.0, 320.0, 640.0, 480.0]);
        assert_eq!(selection_count(), 1, "{mode:?}: transparent image must shield hidden ink");
    }

    fresh(SpaceKind::Infinite);
    draw_line(1, 520.0, 400.0, 580.0, 400.0);
    let unraised = add_named_image("opaque.png", [480.0, 340.0, 140.0, 120.0]);
    assert!(reorder_embed(unraised, LayerStep::Bottom));
    let unraised_tap = tap_select(26, 550.0, 400.0).selection.unwrap();
    assert!(unraised_tap.has_ink && !unraised_tap.has_embed, "unraised image lets tap pick ink");
    for mode in [SelectMode::Lasso, SelectMode::Rectangle] {
        area_select(mode, 27, [460.0, 320.0, 640.0, 480.0]);
        assert_eq!(selection_count(), 2, "{mode:?}: unraised image lets area select pick ink and image");
    }
    sweep(Tool::ErasePart, 28, 540.0, 400.0, 560.0, 400.0);
    assert_eq!(stroke_count(), 2, "unraised image lets ErasePart cut ink");
    sweep(Tool::EraseStroke, 29, 525.0, 400.0, 530.0, 400.0);
    assert_eq!(stroke_count(), 1, "unraised image lets EraseStroke delete ink");

    fresh(SpaceKind::Infinite);
    draw_line(1, 520.0, 400.0, 580.0, 400.0);
    let text = add_text_box([480.0, 340.0, 140.0, 120.0]);
    assert!(!reorder_embed(text, LayerStep::Top));
    let tap_text = tap_select(30, 550.0, 400.0);
    assert!(tap_text.selection.unwrap().has_ink);
    for mode in [SelectMode::Lasso, SelectMode::Rectangle] {
        area_select(mode, 31, [460.0, 320.0, 640.0, 480.0]);
        assert_eq!(selection_count(), 2, "{mode:?}: text box must not hide ink");
    }
    sweep(Tool::ErasePart, 32, 540.0, 400.0, 560.0, 400.0);
    assert_eq!(stroke_count(), 2, "text box lets ErasePart cut ink");
    sweep(Tool::EraseStroke, 33, 520.0, 400.0, 580.0, 400.0);
    assert_eq!(stroke_count(), 0, "text box lets EraseStroke delete ink");

    for state in [FloatingState::Open, FloatingState::Minimized] {
        fresh(SpaceKind::Infinite);
        draw_line(1, 520.0, 400.0, 580.0, 400.0);
        let img = add_named_image("opaque.png", [480.0, 340.0, 140.0, 120.0]);
        assert!(!reorder_embed(img, LayerStep::Top));
        assert!(float_embed(img));
        if state != FloatingState::Open {
            assert!(set_floating_embed_state(img, state));
        }
        let tap_f = tap_select(40, 550.0, 400.0);
        assert!(tap_f.selection.unwrap().has_ink, "{state:?}");
        for mode in [SelectMode::Lasso, SelectMode::Rectangle] {
            area_select(mode, 41, [460.0, 320.0, 640.0, 480.0]);
            assert_eq!(selection_count(), 1, "{state:?} {mode:?}");
        }
        sweep(Tool::EraseStroke, 42, 530.0, 400.0, 570.0, 400.0);
        assert_eq!(stroke_count(), 0, "{state:?}");
    }

    fresh(SpaceKind::Pages);
    add_page(true);
    frame(W, H, 8_333, None, None);
    jump_to_page(0, 1);
    let page_rect = frame(W, H, 8_333, None, None).pages[0].rect_screen.clone();
    let cx = f64::from(page_rect[0] + page_rect[2]) * 0.5;
    let cy = f64::from(page_rect[1] + page_rect[3]) * 0.5;
    draw_line(1, cx - 25.0, cy, cx + 25.0, cy);
    let pcard = add_named_image("opaque.png", [cx - 60.0, cy - 50.0, 120.0, 100.0]);
    assert!(!reorder_embed(pcard, LayerStep::Top));
    assert!(tap_select(50, cx, cy).selection.unwrap().has_embed);
    area_select(SelectMode::Lasso, 51, [cx - 80.0, cy - 70.0, cx + 80.0, cy + 70.0]);
    assert_eq!(selection_count(), 1);
    sweep(Tool::ErasePart, 52, cx - 20.0, cy, cx + 20.0, cy);
    assert_eq!(page_stroke_count(0), 1);

    let ox = f64::from(page_rect[2]) + 80.0;
    let oy = cy;
    draw_line(53, f64::from(page_rect[2]) - 30.0, oy, f64::from(page_rect[2]) - 5.0, oy);
    area_select(SelectMode::Rectangle, 530, [f64::from(page_rect[2]) - 40.0, oy - 20.0, f64::from(page_rect[2]) + 5.0, oy + 20.0]);
    nudge_selection(100.0, 0.0);
    clear_selection();
    assert_eq!(page_stroke_count(0), 2, "overflow stroke exists on page 0");
    let ocard = add_named_image("opaque.png", [ox - 60.0, oy - 50.0, 120.0, 100.0]);
    assert!(!reorder_embed(ocard, LayerStep::Top));
    assert!(tap_select(54, ox, oy).selection.unwrap().has_embed, "overflow card shields tap");
    area_select(SelectMode::Lasso, 55, [ox - 80.0, oy - 70.0, ox + 80.0, oy + 70.0]);
    assert_eq!(selection_count(), 1, "overflow card shields lasso");
    let before_overflow_erase = save_document(ID.to_vec()).unwrap();
    sweep(Tool::ErasePart, 56, ox - 20.0, oy, ox + 20.0, oy);
    assert_eq!(save_document(ID.to_vec()).unwrap(), before_overflow_erase, "overflow card shields eraser");

    assert!(jump_to_page(1, 1));
    let page2_rect = frame(W, H, 8_333, None, None).pages[1].rect_screen.clone();
    let p2x = f64::from(page2_rect[0] + page2_rect[2]) * 0.5;
    let p2y = f64::from(page2_rect[1] + page2_rect[3]) * 0.5;
    draw_line(57, p2x - 25.0, p2y, p2x + 25.0, p2y);
    let p2card = add_named_image("opaque.png", [p2x - 60.0, p2y - 50.0, 120.0, 100.0]);
    assert!(!reorder_embed(p2card, LayerStep::Top));
    assert!(tap_select(58, p2x, p2y).selection.unwrap().has_embed, "page 2 card shields tap");
    area_select(SelectMode::Lasso, 59, [p2x - 80.0, p2y - 70.0, p2x + 80.0, p2y + 70.0]);
    assert_eq!(selection_count(), 1, "page 2 card shields lasso");
    sweep(Tool::ErasePart, 590, p2x - 20.0, p2y, p2x + 20.0, p2y);
    assert_eq!(page_stroke_count(1), 1, "page 2 card shields eraser");

    fresh(SpaceKind::Infinite);
    draw_line(1, 510.0, 400.0, 590.0, 400.0);
    area_select(SelectMode::Rectangle, 60, [490.0, 380.0, 610.0, 420.0]);
    let sel_box = frame(W, H, 8_333, None, None).selection.unwrap().bounds;
    let rx = f64::from(sel_box[0] + sel_box[2]) * 0.5;
    let ry_top = f64::from(sel_box[1]) - 40.0;
    pointer_down(61, rx, ry_top, None, 610_000);
    pointer_move(61, rx + 30.0, ry_top + 10.0, None, 611_000);
    pointer_up(61, 612_000);
    clear_selection();
    let y_span = stroke_points_y_span(&save_document(ID.to_vec()).unwrap());
    assert!(y_span > 10.0, "stroke must actually rotate: y_span={y_span}");
    let rcard = add_named_image("opaque.png", [480.0, 330.0, 140.0, 140.0]);
    assert!(!reorder_embed(rcard, LayerStep::Top));
    assert!(tap_select(62, 550.0, 400.0).selection.unwrap().has_embed);
    area_select(SelectMode::Rectangle, 63, [460.0, 310.0, 640.0, 490.0]);
    assert_eq!(selection_count(), 1);
    sweep(Tool::EraseStroke, 64, 530.0, 380.0, 570.0, 420.0);
    assert_eq!(stroke_count(), 1);

    for zoom in [6.0, 30.0] {
        fresh(SpaceKind::Infinite);
        assert!(set_zoom_log10(zoom, false));
        frame(W, H, 8_333, None, None);
        draw_line(1, 610.0, 400.0, 670.0, 400.0);
        let zcard = add_named_image("opaque.png", [580.0, 340.0, 120.0, 120.0]);
        assert!(!reorder_embed(zcard, LayerStep::Top));
        assert!(tap_select(70, 640.0, 400.0).selection.unwrap().has_embed, "zoom {zoom}");
        area_select(SelectMode::Lasso, 71, [560.0, 320.0, 720.0, 480.0]);
        assert_eq!(selection_count(), 1, "zoom {zoom}");
        sweep(Tool::ErasePart, 72, 620.0, 400.0, 660.0, 400.0);
        assert_eq!(stroke_count(), 1, "zoom {zoom}");
    }
}

#[test]
fn edge_part_erase_then_stroke_erase_leaves_hidden_rest_and_no_undo_step_and_half_visible_edge_line_works() {
    let _guard = TEST_LOCK.lock().unwrap();
    for i in 0..20 {
        let edge_x = 580.0 + i as f64 * 0.13;
        fresh(SpaceKind::Infinite);
        set_pen_style(0xFF00_0000, 6.0);
        draw_line_flat(1, 500.0, 400.0, edge_x + 80.0, 400.0 + (i as f64 - 10.0) * 1.5);
        let card = add_named_image("opaque.png", [edge_x, 340.0, 120.0, 120.0]);
        assert!(!reorder_embed(card, LayerStep::Top));
        let wipe_x0 = 490.0;
        let wipe_x1 = edge_x - 2.0;
        sweep(Tool::ErasePart, 10, wipe_x0, 400.0, wipe_x1, 400.0);
        let after_part = save_document(ID.to_vec()).unwrap();
        let undo_after_part = debug_session_stats().undo_len;
        let count_after_part = stroke_count();
        assert!(count_after_part >= 1, "i={i}: hidden rest survives part erase");
        let ink = stroke_x_ink_bounds(&after_part);
        let rest_left = ink.last().unwrap().0 as f64;
        assert!((rest_left - (edge_x - 500.0)).abs() < 0.01, "i={i}: rest_left={rest_left} edge={}", edge_x - 500.0);

        sweep(Tool::EraseStroke, 11, wipe_x0, 400.0, wipe_x1, 400.0);
        assert_eq!(save_document(ID.to_vec()).unwrap(), after_part, "i={i}: stroke erase leaves hidden rest");
        assert_eq!(stroke_count(), count_after_part, "i={i}: stroke count unchanged");
        assert_eq!(debug_session_stats().undo_len, undo_after_part, "i={i}: no extra undo step");

        sweep(Tool::ErasePart, 12, wipe_x0, 400.0, wipe_x1, 400.0);
        assert_eq!(save_document(ID.to_vec()).unwrap(), after_part, "i={i}: repeat part erase leaves hidden rest");
        assert_eq!(debug_session_stats().undo_len, undo_after_part, "i={i}: repeat part erase adds no undo step");
    }

    fresh(SpaceKind::Infinite);
    set_pen_style(0xFF00_0000, 6.0);
    draw_line_flat(1, 440.0, 420.0, 560.0, 300.0);
    let corner_card = add_named_image("opaque.png", [480.0, 340.0, 120.0, 120.0]);
    assert!(!reorder_embed(corner_card, LayerStep::Top));
    sweep(Tool::ErasePart, 20, 430.0, 430.0, 570.0, 290.0);
    let after_corner = save_document(ID.to_vec()).unwrap();
    let undo_after_corner = debug_session_stats().undo_len;
    let count_after_corner = stroke_count();
    assert!(count_after_corner >= 1);
    sweep(Tool::EraseStroke, 21, 430.0, 430.0, 570.0, 290.0);
    assert_eq!(save_document(ID.to_vec()).unwrap(), after_corner);
    assert_eq!(debug_session_stats().undo_len, undo_after_corner);

    fresh(SpaceKind::Infinite);
    set_pen_style(0xFF00_0000, 6.0);
    draw_line_flat(1, 500.0, 341.0, 600.0, 341.0);
    let top_card = add_named_image("opaque.png", [480.0, 340.0, 140.0, 120.0]);
    assert!(!reorder_embed(top_card, LayerStep::Top));
    let tap_vis = tap_select(30, 550.0, 339.0).selection.unwrap();
    assert!(tap_vis.has_ink && !tap_vis.has_embed, "tap on visible half picks line");
    let tap_card = tap_select(31, 550.0, 344.0).selection.unwrap();
    assert!(tap_card.has_embed && !tap_card.has_ink, "tap on card picks card");
    sweep(Tool::ErasePart, 32, 500.0, 339.0, 600.0, 339.0);
    assert_eq!(stroke_count(), 0, "ErasePart erases half-visible edge line");

    fresh(SpaceKind::Infinite);
    set_pen_style(0xFF00_0000, 6.0);
    draw_line_flat(1, 500.0, 341.0, 600.0, 341.0);
    let top_card = add_named_image("opaque.png", [480.0, 340.0, 140.0, 120.0]);
    assert!(!reorder_embed(top_card, LayerStep::Top));
    sweep(Tool::EraseStroke, 33, 500.0, 339.0, 600.0, 339.0);
    assert_eq!(stroke_count(), 0, "EraseStroke erases half-visible edge line");
}

#[test]
fn layer_room_reports_touching_ink_and_embeds_on_endless_and_pages() {
    let _guard = TEST_LOCK.lock().unwrap();
    fresh(SpaceKind::Infinite);
    let alone = add_image_at(200.0, 200.0);
    assert_eq!(layer_room(alone), LayerRoom { above: false, below: false });

    draw_line(1, 780.0, 600.0, 820.0, 600.0);
    assert_eq!(layer_room(alone), LayerRoom { above: false, below: false });

    let card = add_image_at(800.0, 600.0);
    assert_eq!(layer_room(card), LayerRoom { above: false, below: true });
    assert!(reorder_embed(card, LayerStep::Bottom));
    assert_eq!(layer_room(card), LayerRoom { above: true, below: false });

    assert!(reorder_embed(card, LayerStep::Top));
    assert_eq!(layer_room(card), LayerRoom { above: false, below: true });
    let raised = frame(W, H, 8_333, None, None);
    assert_eq!(raised.pinned_embeds.iter().find(|e| e.id == card).unwrap().ink_from, Some(1));
    assert_eq!(raised.pinned_embeds.iter().find(|e| e.id == alone).unwrap().ink_from, None);

    draw_line(2, 780.0, 600.0, 820.0, 600.0);
    assert_eq!(layer_room(card), LayerRoom { above: true, below: true });

    let e1 = add_image_at(500.0, 300.0);
    let e2 = add_image_at(500.0, 300.0);
    let e3 = add_image_at(500.0, 300.0);
    assert_eq!(layer_room(e1), LayerRoom { above: true, below: false });
    assert_eq!(layer_room(e2), LayerRoom { above: true, below: true });
    assert_eq!(layer_room(e3), LayerRoom { above: false, below: true });
    assert_eq!(layer_room(999_999), LayerRoom { above: false, below: false });

    fresh(SpaceKind::Pages);
    draw_line(3, 620.0, 400.0, 660.0, 400.0);
    let p = add_image_at(640.0, 400.0);
    assert_eq!(layer_room(p), LayerRoom { above: false, below: true });
    assert!(reorder_embed(p, LayerStep::Bottom));
    assert_eq!(layer_room(p), LayerRoom { above: true, below: false });
    assert!(reorder_embed(p, LayerStep::Top));
    assert_eq!(layer_room(p), LayerRoom { above: false, below: true });
    let paged = frame(W, H, 8_333, None, None);
    assert_eq!(paged.pages[0].pinned_embeds[0].ink_from, Some(1));
}
