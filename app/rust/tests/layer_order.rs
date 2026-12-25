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
    frame(W, H, 8_333);
}

fn draw_line(id: u64, x0: f64, y0: f64, x1: f64, y1: f64) {
    set_tool(Tool::Draw);
    let t = id * 1000;
    pointer_down(id, x0, y0, Some(0.5), t);
    pointer_move(id, x1, y1, Some(0.5), t + 100);
    pointer_up(id, t + 200);
    frame(W, H, 8_333);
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
        assert!(reorder_embed(img, LayerStep::Top));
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
    assert!(reorder_embed(img, LayerStep::Top));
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
    assert!(reorder_embed(img, LayerStep::Top));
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
        assert!(reorder_embed(img, LayerStep::Top));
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
    let second = add_image_at(500.0, 300.0);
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
