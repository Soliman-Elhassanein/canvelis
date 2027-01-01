use super::selection_tests::{gesture, lasso, H, W};
use super::*;
use canvas_editor::embeds::images::IntakeItem;
use canvas_editor::{pages_margin_fraction, Selecting};
use canvas_model::asset::{ImageMime, MAX_TOTAL_ASSET_BYTES};
use canvas_model::coords::{cell_scale, CanvasPos, NORMAL_MAX_MAG, NORMAL_MIN_MAG};
use canvas_model::document::Space;
use canvas_model::embed::{Embed, EmbedContent, EmbedPlace, MAX_EMBED_BYTES};
use canvas_model::paper::MAX_PAGES;
use crate::frames::Canvas;
use sha2::{Digest, Sha256};
use tiny_images::{tiny_jpeg, tiny_png};

#[path = "../crates/canvas_format/src/tiny_images.rs"]
mod tiny_images;

fn a4_pages_core(infinite_zoom: bool) -> Canvas {
    let mut core = Canvas::default();
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    core.frame(1000.0, 1200.0, 16_667);
    core
}

#[test]
fn legacy_deleted_page_laser_ends_at_the_surviving_terminal_sample() {
    use canvas_model::document::LaserSample;
    let mut core = a4_pages_core(false);
    let id = core.add_recorder().unwrap();
    assert!(core.set_sound(id, 17, 60000));
    let mut document = (*core.snapshot()).clone();
    let page = document.pages[0].id;
    let down = LaserSample { key: 17, at: 100, phase: 0, page, pos: CanvasPos::default() };
    let encode = |doc: &canvas_model::document::DocumentSnapshot| {
        canvas_format::serialize(doc, &core.view.camera, &[5; 16]).unwrap()
    };
    let start = encode(&document).len();
    document.laser = vec![down.clone()].into();
    let terminal = encode(&document).len() - 32;
    for phase in [2, 3] {
        document.laser = vec![down.clone(), LaserSample { phase, at: 5020, ..down.clone() }].into();
        let mut bytes = encode(&document);
        bytes[terminal + 21..terminal + 29].copy_from_slice(&99u64.to_le_bytes());
        let end = bytes.len() - 32;
        let digest = Sha256::digest(&bytes[start..end]);
        bytes[end..].copy_from_slice(&digest);
        for _ in 0..2 {
            assert_eq!(bytes[4], 19);
            let mut reopened = Canvas::default();
            reopened.frame(1000., 1200., 0);
            reopened.open_document(&bytes).unwrap();
            for at in [100, 5000, 5019, 5020, 59000, 100, 59000] {
                assert_eq!(reopened.laser_replay(17, at).len(), usize::from(at < 5020));
            }
            assert_eq!(*reopened.snapshot().laser, [down.clone(), LaserSample { phase: 3, at: 5020, ..down.clone() }]);
            bytes = reopened.save_document(&[5; 16]).unwrap();
        }
    }
}

#[test]
fn laser_crossing_without_a_margin_sample_ends_on_the_original_page_after_reopen() {
    let mut core = a4_pages_core(false);
    core.frame(1000., 800., 0);
    core.add_page(true);
    core.jump_to_page(0, 1);
    let id = core.add_recorder().unwrap();
    assert!(core.set_sound(id, 17, 0));
    let clock = std::sync::Arc::new(canvas_editor::Recording::new(17));
    core.recording = Some(clock.clone());
    core.zoom_at(500., 400., 0.5);
    core.jump_to_page(0, 0);
    core.track_active_page();
    for (at, phase, y) in [(100, 0, 450.), (5000, 1, 700.), (5020, 2, 0.)] {
        clock.update(at);
        core.record_laser(phase, 500., y);
    }
    clock.stop(60000);
    assert!(core.finish_sound(17, 60000));
    core.recording = None;
    assert_eq!(core.laser_replay(17, 5020).len(), 2);
    for delete in [false, true] {
        if delete { assert_eq!(core.delete_page(1), None); }
        core.jump_to_page(0, 1);
        let bytes = core.save_document(&[5; 16]).unwrap();
        assert_eq!(bytes[4], 19);
        let mut reopened = Canvas::default();
        reopened.frame(1000., 800., 0);
        reopened.open_document(&bytes).unwrap();
        reopened.jump_to_page(0, 1);
        for view in [&core, &reopened] {
            for at in [100, 4999, 5000, 5020, 21000, 59000, 100, 59000] {
                assert_eq!(view.laser_replay(17, at).len(), usize::from(at < 5000));
            }
        }
    }
}

fn stroke_points(core: &mut Canvas, id: u64, pts: &[[f64; 2]]) {
    core.pointer_down(id, pts[0][0], pts[0][1], None, 0);
    for (i, p) in pts.iter().enumerate().skip(1) {
        core.pointer_move(id, p[0], p[1], None, i as u64 * 4_000);
    }
    core.pointer_up(id, pts.len() as u64 * 4_000);
}

fn page_ids(core: &Canvas) -> Vec<u64> {
    let Space::Pages { pages, .. } = &core.document.space else { return vec![] };
    let mut ids: Vec<u64> = pages.iter().map(|page| page.id).collect();
    ids.sort_unstable();
    ids
}

fn cached_ids(core: &mut Canvas) -> Vec<u64> {
    let mut ids: Vec<u64> = core.tile_caches().keys().copied().collect();
    ids.sort_unstable();
    ids
}

#[test]
fn page_caches_follow_deleted_restored_and_replaced_pages() {
    let mut core = a4_pages_core(false);
    stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
    assert!(core.frame(1000.0, 1200.0, 16_667).pages[0].tiles.iter().any(|t| t.changed_mesh.is_some()));
    let first = page_ids(&core)[0];
    let home = core.view.camera.clone();
    core.add_page(true);
    core.add_page(true);
    core.defer_meshes(Vec::new());
    assert_eq!(cached_ids(&mut core), page_ids(&core), "every page has a cache");

    let gone = page_ids(&core).into_iter().find(|&id| id != first).unwrap();
    let index = core.list_pages().iter().position(|page| page.page_id == gone).unwrap();
    core.delete_page(index as u32);
    core.view.camera = home.clone();
    for _ in 0..2 {
        let frame = core.frame(1000.0, 1200.0, 16_667);
        let kept = frame.pages.iter().find(|page| page.page_id == first).unwrap();
        assert!(!kept.tiles.is_empty() && kept.tiles.iter().all(|t| t.changed_mesh.is_none()),
            "the surviving page keeps its sent mesh");
        assert_eq!(cached_ids(&mut core), page_ids(&core), "the deleted page's cache is dropped");
    }

    core.undo();
    core.defer_meshes(Vec::new());
    core.frame(1000.0, 1200.0, 16_667);
    assert_eq!(cached_ids(&mut core), page_ids(&core), "undo brings the page and its cache back");
    assert!(page_ids(&core).contains(&gone));
    core.redo();
    core.frame(1000.0, 1200.0, 16_667);
    assert_eq!(cached_ids(&mut core), page_ids(&core), "redo drops it again");

    let mut other = a4_pages_core(false);
    for _ in 0..3 { other.add_page(true); }
    other.delete_page(0);
    let bytes = other.save_document(&[3; 16]).unwrap();
    core.open_document(&bytes).unwrap();
    core.defer_meshes(Vec::new());
    core.frame(1000.0, 1200.0, 16_667);
    assert_eq!(cached_ids(&mut core), page_ids(&other), "an opened canvas keeps no cache of the pages it replaced");

    core.new_canvas();
    core.frame(1000.0, 1200.0, 16_667);
    assert_eq!(cached_ids(&mut core), [0], "the infinite canvas keeps only its own cache");
}

#[test]
fn a_deleted_page_drops_its_cache_while_far_pages_have_none() {
    let mut core = a4_pages_core(false);
    stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
    core.frame(1000.0, 1200.0, 16_667);
    let inked = page_ids(&core)[0];
    for _ in 0..5 { core.add_page(false); }
    core.jump_to_page(0, 1);
    core.frame(1000.0, 1200.0, 16_667);
    assert!(core.tile_caches().contains_key(&inked));
    assert!(core.tile_caches().len() < page_ids(&core).len(), "far pages are never framed");
    core.delete_page(0);
    assert!(!core.tile_caches().contains_key(&inked), "deleting drops the page's meshes at once");
    core.frame(1000.0, 1200.0, 16_667);
    assert!(!core.tile_caches().contains_key(&inked));
    core.undo();
    core.frame(1000.0, 1200.0, 16_667);
    assert!(core.tile_caches().contains_key(&inked), "undo frames the page again");
    core.redo();
    assert!(!core.tile_caches().contains_key(&inked), "redo deletes it again");
    core.undo();
    core.frame(1000.0, 1200.0, 16_667);
    let added = core.list_pages().last().unwrap().page_id;
    let last = core.list_pages().len() as u32 - 1;
    core.jump_to_page(last, 1);
    core.frame(1000.0, 1200.0, 16_667);
    assert!(core.tile_caches().contains_key(&added));
    core.undo();
    assert!(!page_ids(&core).contains(&added) && !core.tile_caches().contains_key(&added),
        "undoing an added page drops its meshes");
}

#[test]
fn replacing_the_document_clears_every_cache_even_for_reused_page_ids() {
    let mut core = a4_pages_core(false);
    stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
    core.frame(1000.0, 1200.0, 16_667);
    assert!(!core.tile_caches().is_empty());
    let other = a4_pages_core(false);
    assert_eq!(page_ids(&other), page_ids(&core), "the opened canvas reuses the page id");
    core.open_document(&other.save_document(&[4; 16]).unwrap()).unwrap();
    assert!(core.tile_caches().is_empty(), "no meshes of the replaced document stay");
    core.frame(1000.0, 1200.0, 16_667);
    assert!(!core.tile_caches().is_empty());
    core.new_canvas();
    assert!(core.tile_caches().is_empty());
    core.frame(1000.0, 1200.0, 16_667);
    core.load_scene(1, 10);
    assert!(core.tile_caches().is_empty());
    core.frame(1000.0, 1200.0, 16_667);
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    assert!(core.tile_caches().is_empty());
}

#[test]
fn at_the_page_limit_a_delete_drops_one_cache_and_keeps_the_rest() {
    let mut core = a4_pages_core(false);
    while page_ids(&core).len() < MAX_PAGES { core.add_page(true); }
    core.defer_meshes(Vec::new());
    for _ in 0..3 { core.frame(1000.0, 1200.0, 16_667); }
    assert_eq!(cached_ids(&mut core), page_ids(&core));
    let gone = core.list_pages()[5].page_id;
    core.delete_page(5);
    assert_eq!(cached_ids(&mut core), page_ids(&core), "only the deleted page's cache goes");
    assert!(!core.tile_caches().contains_key(&gone) && core.tile_caches().len() == MAX_PAGES - 1);
    core.frame(1000.0, 1200.0, 16_667);
    assert_eq!(core.tile_caches().len(), MAX_PAGES - 1);
}

#[test]
fn dragging_on_a_page_sends_a_mesh_since_page_tiles_go_out_under_other_ids() {
    let mut core = a4_pages_core(false);
    let paper = PaperSpecOut { paper_color: 0xff1c1c1e, ..PaperSpecOut::default() };
    assert!(core.set_paper(paper, false).is_none());
    stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
    core.frame(1000.0, 1200.0, 16_667);
    core.set_tool(Tool::Select);
    stroke_points(&mut core, 2, &[[430.0, 580.0], [570.0, 580.0], [570.0, 620.0], [430.0, 620.0], [430.0, 581.0]]);
    assert_eq!(core.selection_count(), 1);
    core.frame(1000.0, 1200.0, 16_667);
    core.pointer_down(3, 500.0, 600.0, None, 0);
    core.pointer_move(3, 500.0, 650.0, None, 4_000);
    let frame = core.frame(1000.0, 1200.0, 16_667);
    let selection = frame.selection.or_else(|| frame.pages.iter().find_map(|page| page.selection.clone())).unwrap();
    assert!(selection.lifted.is_none() && selection.mesh.is_some());
    assert_eq!(selection.paper_color, Some(0xff1c1c1e));
}

#[test]
fn configured_canvas_initial_fit_empty_desk_and_faint_overflow() {
    let mut core = a4_pages_core(false);
    let info = core.canvas_space_info();
    assert_eq!(info.space_kind, SpaceKind::Pages);
    assert!(!info.infinite_zoom);
    assert_eq!(info.page_count, 1);

    let frame = core.frame(1000.0, 1200.0, 16_667);
    assert_eq!(frame.pages.len(), 1);
    let r = &frame.pages[0].rect_screen;
    assert!(r[0] > 40.0 && r[2] < 960.0 && r[1] > 30.0 && r[3] < 1170.0, "{r:?}");
    assert!(!frame.pages[0].has_overflow);
    assert!(frame.last_page_bottom_y.is_some());

    stroke_points(&mut core, 1, &[[r[0] as f64 - 25.0, 400.0], [r[2] as f64 - 10.0, 400.0]]);
    assert!(!core.can_undo());
    assert!(!core.minimap_update(1.4, 0).snapshot.unwrap().has_ink);

    let cx = f64::from((r[0] + r[2]) * 0.5);
    let cy = f64::from((r[1] + r[3]) * 0.5);
    stroke_points(&mut core, 2, &[[cx - 30.0, cy], [cx + 30.0, cy]]);
    assert!(!core.frame(1000.0, 1200.0, 16_667).pages[0].has_overflow);

    stroke_points(&mut core, 3, &[[f64::from(r[2]) - 15.0, cy], [f64::from(r[2]) + 40.0, cy]]);
    let after = core.frame(1000.0, 1200.0, 16_667);
    assert!(after.pages[0].has_overflow);
    assert!(after.pages[0].tiles.len() == 1);
}

#[test]
fn normal_zoom_bounds_and_deep_zoom_turn_off_guard() {
    let mut a1_phone = Canvas::default();
    a1_phone.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages,
        page_width_mm: 594.0,
        page_height_mm: 841.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    let a1_fit = a1_phone.frame(375.0, 740.0, 16_667);
    assert!(a1_fit.pages[0].rect_screen[0] >= 0.0 && a1_fit.pages[0].rect_screen[2] <= 375.0);

    let mut phone = Canvas::default();
    phone.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages,
        page_width_mm: 2000.0,
        page_height_mm: 2000.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    phone.frame(375.0, 740.0, 16_667);
    phone.zoom_at(187.5, 370.0, 1e-6);
    let (min_mag, _) = phone.normal_zoom_bounds();
    assert!(min_mag < 0.06, "2000 mm sheet on phone needs wider zoom-out floor, got {min_mag}");
    let zoomed_out_mag = cell_scale(0, phone.view.camera.view_level, phone.view.camera.zoom);
    assert!((zoomed_out_mag - min_mag).abs() < 1e-4);

    phone.zoom_at(187.5, 370.0, 1e6);
    let zoomed_in_mag = cell_scale(0, phone.view.camera.view_level, phone.view.camera.zoom);
    assert!((zoomed_in_mag - 16.0).abs() < 1e-4, "max normal zoom clamps at 16x, got {zoomed_in_mag}");

    assert!(phone.set_infinite_zoom(true).is_some());
    assert!(!phone.canvas_space_info().infinite_zoom);

    let mut inf = Canvas::default();
    inf.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Infinite,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    inf.frame(375.0, 740.0, 16_667);
    assert!(inf.set_infinite_zoom(true).is_none());
    inf.zoom_at(187.5, 370.0, 100_000.0);
    assert!(cell_scale(0, inf.view.camera.view_level, inf.view.camera.zoom) > 4_000.0);
    stroke_points(&mut inf, 10, &[[180.0, 370.0], [195.0, 370.0]]);
    assert!(inf.set_infinite_zoom(false).is_some());
    assert!(inf.canvas_space_info().infinite_zoom);

    inf.undo();
    assert!(inf.set_infinite_zoom(false).is_none());
    assert!(!inf.canvas_space_info().infinite_zoom);
    let clamped = cell_scale(0, inf.view.camera.view_level, inf.view.camera.zoom);
    assert!(clamped <= 16.0 + 1e-6);
}

#[test]
fn pages_mode_keeps_pages_centered_on_pan_and_zoom_and_caps_zoom() {
    let mut core = a4_pages_core(true);
    assert!(!core.canvas_space_info().infinite_zoom, "Pages forces limited zoom");
    assert!(core.set_infinite_zoom(true).is_some());

    core.frame(1200.0, 900.0, 16_667);
    core.pan(500.0, 0.0);
    let after_right = core.frame(1200.0, 900.0, 16_667);
    let cx_right = (after_right.pages[0].rect_screen[0] + after_right.pages[0].rect_screen[2]) * 0.5;
    assert!((cx_right - 600.0).abs() < 1.0, "fit-page horizontal pan keeps page centered: {cx_right}");

    core.pan(-900.0, 0.0);
    let after_left = core.frame(1200.0, 900.0, 16_667);
    let cx_left = (after_left.pages[0].rect_screen[0] + after_left.pages[0].rect_screen[2]) * 0.5;
    assert!((cx_left - 600.0).abs() < 1.0, "left pan keeps page centered: {cx_left}");

    let (min_mag, max_mag) = core.normal_zoom_bounds();
    let cur_before_2x = cell_scale(0, core.view.camera.view_level, core.view.camera.zoom);
    core.zoom_at(600.0, 450.0, 2.0 / cur_before_2x);
    let frac_2x = pages_margin_fraction(2.0, min_mag, max_mag);
    let exp_2x_x = (1200.0 * frac_2x) as f32;
    let exp_2x_y = (900.0 * frac_2x) as f32;
    assert!(exp_2x_x > 10.0 && exp_2x_x <= 240.0 + 0.5);
    assert!(exp_2x_y > 10.0 && exp_2x_y <= 180.0 + 0.5);

    core.pan(20_000.0, 20_000.0);
    let tl_2x_frame = core.frame(1200.0, 900.0, 16_667);
    let tl_2x = &tl_2x_frame.pages[0].rect_screen;
    assert!((tl_2x[0] - exp_2x_x).abs() < 1.5, "2x left margin: got {}, want {exp_2x_x}", tl_2x[0]);
    assert!((tl_2x[1] - exp_2x_y).abs() < 1.5, "2x top margin: got {}, want {exp_2x_y}", tl_2x[1]);

    core.pan(-40_000.0, -40_000.0);
    let br_2x_frame = core.frame(1200.0, 900.0, 16_667);
    let br_2x = &br_2x_frame.pages[0].rect_screen;
    assert!(((1200.0 - br_2x[2]) - exp_2x_x).abs() < 1.5, "2x right margin: got {}, want {exp_2x_x}", 1200.0 - br_2x[2]);
    assert!(((900.0 - br_2x[3]) - exp_2x_y).abs() < 1.5, "2x bottom margin: got {}, want {exp_2x_y}", 900.0 - br_2x[3]);

    for _ in 0..8 {
        core.zoom_at(980.0, 120.0, 1.5);
    }
    let cur_in = cell_scale(0, core.view.camera.view_level, core.view.camera.zoom);
    assert!((cur_in - max_mag).abs() < 1e-4, "max zoom caps at {max_mag}, got {cur_in}");
    assert!(!core.zoom_step(1.5), "zoom_step stops at max limit");

    let frac_16x = pages_margin_fraction(max_mag, min_mag, max_mag);
    let exp_16x_x = (1200.0 * frac_16x) as f32;
    let exp_16x_y = (900.0 * frac_16x) as f32;
    assert!(exp_16x_x > 1.0 && exp_16x_x < exp_2x_x - 10.0);
    assert!(exp_16x_y > 1.0 && exp_16x_y < exp_2x_y - 10.0);

    core.pan(20_000.0, 20_000.0);
    let tl_16x_frame = core.frame(1200.0, 900.0, 16_667);
    let tl_16x = &tl_16x_frame.pages[0].rect_screen;
    assert!((tl_16x[0] - exp_16x_x).abs() < 1.5, "16x left margin: got {}, want {exp_16x_x}", tl_16x[0]);
    assert!((tl_16x[1] - exp_16x_y).abs() < 1.5, "16x top margin: got {}, want {exp_16x_y}", tl_16x[1]);

    core.pan(-40_000.0, -40_000.0);
    let br_16x_frame = core.frame(1200.0, 900.0, 16_667);
    let br_16x = &br_16x_frame.pages[0].rect_screen;
    assert!(((1200.0 - br_16x[2]) - exp_16x_x).abs() < 1.5, "16x right margin: got {}, want {exp_16x_x}", 1200.0 - br_16x[2]);
    assert!(((900.0 - br_16x[3]) - exp_16x_y).abs() < 1.5, "16x bottom margin: got {}, want {exp_16x_y}", 900.0 - br_16x[3]);

    for _ in 0..20 {
        core.zoom_at(100.0, 820.0, 0.7);
    }
    let cur_out = cell_scale(0, core.view.camera.view_level, core.view.camera.zoom);
    assert!((cur_out - min_mag).abs() < 1e-4, "min zoom caps at {min_mag}, got {cur_out}");
    assert!(!core.zoom_step(0.7), "zoom_step stops at min limit");
    let recentered_frame = core.frame(1200.0, 900.0, 16_667);
    let recentered = &recentered_frame.pages[0].rect_screen;
    let recentered_x = (recentered[0] + recentered[2]) * 0.5;
    assert!((recentered_x - 600.0).abs() < 1.0, "zooming out recenters horizontally: {recentered_x}");
    let recentered_y = (recentered[1] + recentered[3]) * 0.5;
    assert!((recentered_y - 450.0).abs() < 1.0, "zooming out recenters vertically: {recentered_y}");

    for _ in 0..8 {
        core.add_page(true);
    }
    core.zoom_at(600.0, 450.0, 0.01);
    core.pan(0.0, 20_000.0);
    let tall_top_frame = core.frame(1200.0, 900.0, 16_667);
    let tall_top = tall_top_frame.pages.first().unwrap().rect_screen[1];
    assert!(tall_top > 170.0 && tall_top <= 900.0 * 0.20 + 1.5, "min-zoom tall top margin caps at 20%: {tall_top}");
    core.pan(0.0, -40_000.0);
    let tall_bot_frame = core.frame(1200.0, 900.0, 16_667);
    let tall_bot_margin = 900.0 - tall_bot_frame.pages.last().unwrap().rect_screen[3];
    assert!(
        tall_bot_margin > 170.0 && tall_bot_margin <= 900.0 * 0.20 + 1.5,
        "min-zoom tall bottom margin caps at 20%: {tall_bot_margin}"
    );
}

#[test]
fn zoom_gauge_reports_bounds_floor_and_bookmarks_without_moving() {
    let mut core = a4_pages_core(false);
    core.frame(375.0, 740.0, 16_667);
    let rev = core.navigation_revision();
    let gauge = core.zoom_gauge();
    assert_eq!(core.navigation_revision(), rev, "zoom_gauge is read-only");
    let (min_mag, max_mag) = core.normal_zoom_bounds();
    assert_eq!(gauge.min_log10, Some(min_mag.log10()));
    assert_eq!(gauge.max_log10, Some(max_mag.log10()));
    assert!((gauge.current_log10 - core.magnification_log10()).abs() < 1e-12);

    core.zoom_at(187.5, 370.0, 1e-6);
    assert!(core.zoom_gauge().at_min, "at_min once zoom_at clamps to the floor");
    core.zoom_at(187.5, 370.0, 1.01);
    assert!(!core.zoom_gauge().at_min, "just above the floor is not at_min");

    assert!(core.save_bookmark("Near".to_string()).is_none());
    core.zoom_at(187.5, 370.0, 8.0);
    assert!(core.save_bookmark("Close".to_string()).is_none());
    let gauge = core.zoom_gauge();
    assert_eq!(gauge.bookmark_log10.len(), core.bookmarks().len());
    assert!(gauge.bookmark_log10[1] > gauge.bookmark_log10[0]);

    let mut open_core = Canvas::default();
    open_core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Infinite,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    assert!(open_core.set_infinite_zoom(true).is_none());
    let open = open_core.zoom_gauge();
    assert_eq!(open.min_log10, Some(NORMAL_MIN_MAG.log10()));
    assert_eq!(open.max_log10, Some(NORMAL_MAX_MAG.log10()));
    assert!(!open.at_min);
}

#[test]
fn infinite_zoom_gauge_tracks_drawn_elements_and_shrinks_on_delete() {
    let mut core = Canvas::default();
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Infinite,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: true,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    core.frame(1000.0, 800.0, 16_667);

    let empty = core.zoom_gauge();
    assert_eq!(empty.min_log10, Some(NORMAL_MIN_MAG.log10()));
    assert_eq!(empty.max_log10, Some(NORMAL_MAX_MAG.log10()));
    assert!(!empty.at_min);

    stroke_points(&mut core, 1, &[[460.0, 400.0], [540.0, 400.0]]);
    assert!(core.set_zoom_log10(4.0_f64.log10(), true));
    stroke_points(&mut core, 2, &[[460.0, 400.0], [540.0, 400.0]]);
    let two = core.zoom_gauge();
    assert!((two.min_log10.unwrap() - 0.0).abs() < 1e-4, "min {two:?}");
    assert!((two.max_log10.unwrap() - 4.0_f64.log10()).abs() < 1e-4, "max {two:?}");

    assert!(core.set_zoom_log10(500.0_f64.log10(), true));
    assert!((core.zoom_gauge().max_log10.unwrap() - 4.0_f64.log10()).abs() < 1e-4);

    stroke_points(&mut core, 3, &[[460.0, 400.0], [540.0, 400.0]]);
    let after_deep = core.zoom_gauge();
    assert!((after_deep.max_log10.unwrap() - 500.0_f64.log10()).abs() < 1e-4);

    assert!(core.set_zoom_log10(0.01_f64.log10(), true));
    stroke_points(&mut core, 4, &[[460.0, 400.0], [540.0, 400.0]]);
    let after_wide = core.zoom_gauge();
    assert!((after_wide.min_log10.unwrap() - (-2.0)).abs() < 1e-4);

    assert!(core.set_zoom_log10(5000.0_f64.log10(), false));
    let scrolled_away = core.zoom_gauge();
    assert!((scrolled_away.min_log10.unwrap() - (-2.0)).abs() < 1e-4);
    assert!((scrolled_away.max_log10.unwrap() - 500.0_f64.log10()).abs() < 1e-4);
    assert!(!scrolled_away.at_min);

    core.undo();
    assert!((core.zoom_gauge().min_log10.unwrap() - 0.0).abs() < 1e-4);
    assert!((core.zoom_gauge().max_log10.unwrap() - 500.0_f64.log10()).abs() < 1e-4);

    core.undo();
    assert!((core.zoom_gauge().max_log10.unwrap() - 4.0_f64.log10()).abs() < 1e-4);

    core.undo();
    core.undo();
    let back_empty = core.zoom_gauge();
    assert_eq!(back_empty.min_log10, Some(NORMAL_MIN_MAG.log10()));
    assert_eq!(back_empty.max_log10, Some(NORMAL_MAX_MAG.log10()));
}

#[test]
fn limited_zoom_uses_fixed_bounds_and_clamps_gauge_scrub() {
    let mut core = Canvas::default();
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Infinite,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    core.frame(1000.0, 800.0, 16_667);

    let g1 = core.zoom_gauge();
    assert!((g1.min_log10.unwrap() - NORMAL_MIN_MAG.log10()).abs() < 1e-9);
    assert!((g1.max_log10.unwrap() - NORMAL_MAX_MAG.log10()).abs() < 1e-9);
    assert!(!g1.at_min);

    assert!(core.set_zoom_log10(-3.0, false));
    let at_abs_min = core.zoom_gauge();
    assert!((at_abs_min.current_log10 - NORMAL_MIN_MAG.log10()).abs() < 1e-6);
    assert!(at_abs_min.at_min);

    assert!(core.set_zoom_log10(3.0, true));
    let at_abs_max = core.zoom_gauge();
    assert!((at_abs_max.current_log10 - NORMAL_MAX_MAG.log10()).abs() < 1e-6);
    assert!(!at_abs_max.at_min);
}

#[test]
fn set_zoom_log10_handles_extreme_ranges_without_camera_drift() {
    let mut core = Canvas::default();
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Infinite,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: true,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    core.frame(1000.0, 800.0, 16_667);
    assert!(core.set_zoom_log10(40.0, false));
    core.pan(-123.5, 47.25);
    let anchor_pos = core.view.camera.pos.clone();

    assert!(core.set_zoom_log10(-20.0, true));
    assert!((core.magnification_log10() - (-20.0)).abs() < 1e-4);
    assert!(core.can_view_back());

    assert!(core.set_zoom_log10(40.0, false));
    assert!((core.magnification_log10() - 40.0).abs() < 1e-4);
    assert_eq!(core.view.camera.pos.relative_to(&anchor_pos, 0, 1.0), [0.0, 0.0]);
}

#[test]
fn the_mark_of_pages_changes_only_when_a_page_that_stays_has_moved() {
    let mut core = a4_pages_core(false);
    core.frame(1000.0, 800.0, 0);
    selection_tests::gesture(&mut core, &[[480.0, 400.0], [520.0, 400.0]]);
    let parts = |core: &mut Canvas| {
        let mut frame = core.frame(1000.0, 800.0, 0);
        (frame.mark.expect("pages have a mark"), frame.pages.remove(0))
    };
    let (mark, page) = parts(&mut core);
    let near = |a: f32, b: f32, scale: f64, from: f64, to: f64| {
        let place = to + (f64::from(a) - from) * scale;
        assert!((place - f64::from(b)).abs() < 1.0 / 64.0, "{place} != {b}");
    };
    for (factor, dx) in [(1.0, 37.5), (2.0, -30.0), (0.4, 4.0)] {
        core.pan(dx, dx / 2.0);
        core.zoom_at(500.0, 400.0, factor);
        let (now, moved) = parts(&mut core);
        assert_eq!(now.id, mark.id, "moving the view");
        let scale = now.scale / mark.scale;
        for corner in [0, 2] {
            near(page.rect_screen[corner], moved.rect_screen[corner], scale, mark.x, now.x);
            near(page.rect_screen[corner + 1], moved.rect_screen[corner + 1], scale, mark.y, now.y);
        }
        near(page.tiles[0].transform.translate_x, moved.tiles[0].transform.translate_x, scale, mark.x, now.x);
        near(page.tiles[0].transform.translate_y, moved.tiles[0].transform.translate_y, scale, mark.y, now.y);
    }
    let mut id = mark.id;
    let mut change = |what: &str, moves: bool, act: &dyn Fn(&mut Canvas)| {
        act(&mut core);
        let now = core.frame(1000.0, 800.0, 0).mark.unwrap().id;
        assert_eq!(now != id, moves, "{what}");
        id = now;
    };
    change("a page added at the end", false, &|c| { c.add_page(false); });
    change("the empty last page undone", true, &|c| c.undo());
    change("the empty last page back", false, &|c| c.redo());
    change("the empty last page deleted", true, &|c| assert!(c.delete_page(1).is_none()));
    change("the last page with ink copied", true, &|c| assert!(c.duplicate_page(0)));
    change("the copy undone", true, &|c| c.undo());
    change("the copy back", true, &|c| c.redo());
    change("the last page with ink deleted", true, &|c| assert!(c.delete_page(1).is_none()));
    change("the last page with ink back", true, &|c| c.undo());
    change("a third page at the end", false, &|c| { c.add_page(false); });
    change("two pages swapped", true, &|c| assert!(c.move_page(0, 1)));
    change("a page put between two others", true, &|c| assert!(c.duplicate_page(0)));
    change("a page above taken away", true, &|c| assert!(c.delete_page(0).is_none()));
    change("a page above back", true, &|c| c.undo());
    change("new paper", false, &|c| {
        assert!(c.set_paper(PaperSpecOut { pattern: PaperPattern::Dotted, ..PaperSpecOut::default() }, false).is_none());
    });
    change("another canvas", true, &|c| *c = a4_pages_core(false));
}

#[test]
fn paper_customization_image_deduplication_cover_and_undo() {
    let mut core = a4_pages_core(false);
    assert_eq!(core.add_page(true), 1);

    let img_id = core.register_image_asset(tiny_png(), 64, 64, false).unwrap();
    let dup_id = core.register_image_asset(tiny_png(), 64, 64, false).unwrap();
    assert_eq!(img_id, dup_id, "identical image bytes reuse one asset id");
    assert!(core.register_image_asset(b"bad".to_vec(), 10, 10, false).is_err());

    let jpg_id = core.register_image_asset(tiny_jpeg(), 100, 140, true).unwrap();
    assert!(core.set_cover(CoverSpecOut {
        has_cover: true,
        built_in_design: None,
        show_title: false,
        image_asset_id: Some(jpg_id),
        pdf_page_index: None,
    })
    .is_none());

    let custom = PaperSpecOut {
        pattern: PaperPattern::CustomImage,
        paper_color: 0xFF23_262E,
        image_asset_id: Some(img_id),
        image_cover_fit: true,
        ..PaperSpecOut::default()
    };
    assert!(core.set_paper(custom.clone(), false).is_none());
    assert_eq!(core.list_pages()[0].paper, PaperSpecOut::default());
    assert_eq!(core.list_pages()[1].paper, custom);

    core.undo();
    assert_eq!(core.list_pages()[1].paper, PaperSpecOut::default());
    core.redo();
    assert_eq!(core.list_pages()[1].paper, custom);

    assert!(core.set_paper(custom.clone(), true).is_none());
    let saved = core.save_document(&[21_u8; 16]).unwrap();
    let mut reopened = Canvas::default();
    reopened.open_document(&saved).unwrap();
    assert_eq!(reopened.list_pages().len(), 2);
    assert!(reopened.list_pages().iter().all(|p| p.paper == custom));
    assert_eq!(reopened.image_asset_bytes(img_id).as_deref(), Some(tiny_png().as_slice()));
    assert_eq!(reopened.canvas_space_info().cover.image_asset_id, Some(jpg_id));
}

#[test]
fn save_snapshots_share_image_bytes_and_reopened_assets_deduplicate() {
    let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
    let mut core = a4_pages_core(false);
    let id = core.register_image_asset(png.to_vec(), 64, 48, false).unwrap();
    let paper = PaperSpecOut {
        pattern: PaperPattern::CustomImage,
        image_asset_id: Some(id),
        ..PaperSpecOut::default()
    };
    assert!(core.set_paper(paper, true).is_none());
    let snapshot = core.snapshot();
    assert!(std::sync::Arc::ptr_eq(&core.document.assets[0].bytes, &snapshot.assets[0].bytes));

    let canvas_id = [21; 16];
    let saved = core.save_document(&canvas_id).unwrap();
    let mut reopened = Canvas::default();
    reopened.open_document(&saved).unwrap();
    assert_eq!(reopened.register_image_asset(png.to_vec(), 64, 48, false).unwrap(), id);
    assert_eq!(reopened.document.assets.len(), 1);
    assert_eq!(reopened.save_document(&canvas_id).unwrap(), saved);
}

#[test]
fn a_copy_with_a_new_id_keeps_pages_paper_assets_bookmarks_and_ink_on_three_levels() {
    let mut core = a4_pages_core(false);
    assert_eq!(core.add_page(true), 1);
    let image = core.register_image_asset(tiny_png(), 64, 64, false).unwrap();
    let cover = core.register_image_asset(tiny_jpeg(), 100, 140, true).unwrap();
    assert!(core.set_cover(CoverSpecOut {
        has_cover: true,
        built_in_design: None,
        show_title: true,
        image_asset_id: Some(cover),
        pdf_page_index: None,
    }).is_none());
    let custom = PaperSpecOut {
        pattern: PaperPattern::CustomImage,
        paper_color: 0xFF23_262E,
        image_asset_id: Some(image),
        image_cover_fit: true,
        ..PaperSpecOut::default()
    };
    assert!(core.set_paper(custom.clone(), false).is_none());

    for (id, zoom) in [(1, 0.25), (2, 16.0)] {
        core.jump_to_page(0, 1);
        let r = core.frame(1000.0, 1200.0, 16_667).pages[0].rect_screen.clone();
        let c = [f64::from((r[0] + r[2]) * 0.5), f64::from((r[1] + r[3]) * 0.5)];
        core.zoom_at(c[0], c[1], zoom);
        let r_after = core.frame(1000.0, 1200.0, 16_667).pages[0].rect_screen.clone();
        let p = [f64::from((r_after[0] + r_after[2]) * 0.5), f64::from((r_after[1] + r_after[3]) * 0.5)];
        stroke_points(&mut core, id, &[[p[0] - 30.0, p[1]], [p[0], p[1] + 10.0], [p[0] + 30.0, p[1]]]);
    }
    assert!(core.save_bookmark("Close".to_string()).is_none());

    let page_ink = |core: &Canvas| {
        let Space::Pages { pages, .. } = &core.document.space else {
            panic!("expected a page canvas");
        };
        pages.iter().map(|page| {
            let levels: Vec<_> = page.scene.tiles().iter().map(|tile| tile.origin.level).collect();
            (levels, crate::scene::ink(&page.scene))
        }).collect::<Vec<_>>()
    };
    let ink = page_ink(&core);
    let mut levels = ink[0].0.clone();
    levels.sort_unstable();
    levels.dedup();
    assert_eq!(levels.len(), 2, "Pages ink across two levels: {levels:?}");
    assert_eq!(ink[0].1.len(), 2);
    let pages = core.list_pages();
    let info = core.canvas_space_info();
    let bookmarks = core.bookmarks();
    let original_id = [7_u8; 16];
    let original = core.save_document(&original_id).unwrap();

    let copy_id = [9_u8; 16];
    let copy = core.save_document(&copy_id).unwrap();
    assert_eq!(page_ink(&core), ink, "exporting leaves the open canvas as it was");
    assert_eq!(core.save_document(&original_id).unwrap(), original, "and its saved bytes too");
    assert_eq!(
        canvas_format::replace_canvas_id(&copy, &original_id).as_deref(),
        Some(original.as_slice()),
        "the copy differs from the canvas only in its ID",
    );

    let mut reopened = Canvas::default();
    assert_eq!(reopened.open_document(&copy).unwrap(), copy_id);
    assert_eq!(page_ink(&reopened), ink);
    assert_eq!(reopened.list_pages(), pages);
    assert_eq!(reopened.list_pages()[1].paper, custom);
    assert_eq!(reopened.canvas_space_info(), info);
    assert_eq!(reopened.bookmarks(), bookmarks);
    assert_eq!(reopened.image_asset_bytes(image).as_deref(), Some(tiny_png().as_slice()));
    assert_eq!(reopened.image_asset_bytes(cover).as_deref(), Some(tiny_jpeg().as_slice()));

    let mut deep = Canvas::default();
    deep.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Infinite,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: true,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    deep.frame(1000.0, 1200.0, 16_667);
    for (id, zoom) in [(1, 1.0), (2, 1e6), (3, 1e5)] {
        deep.zoom_at(500.0, 600.0, zoom);
        stroke_points(&mut deep, id, &[[470.0, 600.0], [530.0, 600.0]]);
    }
    let deep_orig_id = [11_u8; 16];
    let deep_copy_id = [12_u8; 16];
    let deep_copy = deep.save_document(&deep_copy_id).unwrap();
    assert_eq!(
        canvas_format::replace_canvas_id(&deep_copy, &deep_orig_id).as_deref(),
        Some(deep.save_document(&deep_orig_id).unwrap().as_slice()),
    );
    let mut deep_reopened = Canvas::default();
    assert_eq!(deep_reopened.open_document(&deep_copy).unwrap(), deep_copy_id);
    let Space::Infinite { scene, .. } = &deep_reopened.document.space else { panic!("expected infinite"); };
    let mut deep_levels: Vec<_> = scene.tiles().iter().map(|tile| tile.origin.level).collect();
    deep_levels.sort_unstable();
    deep_levels.dedup();
    assert_eq!(deep_levels.len(), 3, "infinite ink preserves all three levels: {deep_levels:?}");
}

#[test]
fn bookmark_follows_its_page() {
    let mut core = a4_pages_core(false);
    core.frame(1000.0, 1200.0, 0);
    assert!(core.save_bookmark("A".into()).is_none());
    core.add_page(true);
    assert!(core.move_page(0, 1));
    assert!(core.jump_to_bookmark(0));
    assert_eq!(core.canvas_space_info().active_page_index, 1);
    assert!(core.delete_page(1).is_none());
    assert!(core.bookmarks().is_empty());
}

#[test]
fn page_crud_undo_bookmarks_and_last_page_guard() {
    let mut core = a4_pages_core(false);
    assert!(core.delete_page(0).is_some(), "cannot delete last remaining page");

    let r1 = core.frame(1000.0, 1200.0, 16_667).pages[0].rect_screen.clone();
    let p1_center = [f64::from((r1[0] + r1[2]) * 0.5), f64::from((r1[1] + r1[3]) * 0.5)];
    stroke_points(&mut core, 1, &[[p1_center[0] - 20.0, p1_center[1]], [p1_center[0] + 20.0, p1_center[1]]]);

    assert_eq!(core.add_page(true), 1);
    core.jump_to_page(1, 1);
    core.set_pen_style(0xFFD9_3025, 4.0);
    let r2 = core.frame(1000.0, 1200.0, 16_667).pages.iter().find(|p| p.page_number == 2).unwrap().rect_screen.clone();
    stroke_points(
        &mut core,
        2,
        &[
            [f64::from((r2[0] + r2[2]) * 0.5) - 25.0, f64::from((r2[1] + r2[3]) * 0.5)],
            [f64::from((r2[0] + r2[2]) * 0.5) + 25.0, f64::from((r2[1] + r2[3]) * 0.5)],
        ],
    );
    assert!(core.save_bookmark("Red Sheet".to_string()).is_none());

    assert!(core.duplicate_page(1));
    assert_eq!(core.list_pages().len(), 3);
    let red_bm_page_id = core.list_pages()[1].page_id;

    assert!(core.move_page(1, 0));
    assert_eq!(core.list_pages()[0].page_id, red_bm_page_id);
    core.jump_to_page(2, 1);
    assert!(core.jump_to_bookmark(0));
    assert_eq!(core.canvas_space_info().active_page_index, 0);

    assert!(core.delete_page(0).is_none());
    assert_eq!(core.list_pages().len(), 2);
    assert!(core.bookmarks().is_empty());

    core.undo();
    assert_eq!(core.list_pages().len(), 3);
    assert_eq!(core.list_pages()[0].page_id, red_bm_page_id);
    assert_eq!(core.bookmarks().len(), 1);

    let snap = core.minimap_update(1.4, 0).snapshot.unwrap();
    assert_eq!(snap.page_rects.len(), 3);
    assert_eq!(snap.pins.len(), 1);
}

#[test]
fn infinite_space_emits_adaptive_pattern_frame_and_supports_home_fit() {
    let mut core = Canvas::default();
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Infinite,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: true,
        default_paper: PaperSpecOut {
            pattern: PaperPattern::Dotted,
            spacing_mm: 10.0,
            ..PaperSpecOut::default()
        },
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    let f1 = core.frame(1000.0, 800.0, 16_667);
    assert_eq!(f1.space_kind, SpaceKind::Infinite);
    assert!(f1.pages.is_empty());
    assert!(f1.last_page_bottom_y.is_none());
    assert!(f1.infinite_pattern.is_some());

    core.zoom_at(500.0, 400.0, 1e80);
    let f2 = core.frame(1000.0, 800.0, 16_667);
    let p = f2.infinite_pattern.unwrap();
    assert!((72.0..288.0).contains(&p.coarse_spacing_px));
    assert!((18.0..72.0).contains(&p.fine_spacing_px));
}

fn image_canvas() -> Canvas {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    add_centered(&mut core, &[clean_item()]);
    core.set_tool(Tool::Select);
    core.clear_selection();
    core
}

#[test]
fn full_length_pdf_frames_keep_fractional_places_and_refuse_page_canvases() {
    for (mut core, allowed) in [(Canvas::default(), true), (a4_pages_core(false), false)] {
        core.frame(W, H, 0);
        let rect = [20.0, 30.0, 540.0, 500.0];
        let id = core.add_pdf("Book", PdfLink::Copy { file_name: "book.pdf".into() },
            vec![PageRange { first: 0, count: 20000 }], rect).unwrap();
        assert!(core.pin_embed(id, rect, None));
        assert_eq!(core.set_pdf_length(id, Some(10_001_000.375)), allowed);
        if allowed {
            assert!(core.resize_pinned_embed(id, [20.0, -10_000_000.25, 540.0, 10_001_000.375], None, true));
            let frame = image_frame(&mut core);
            assert!(frame.full_length);
            assert!((frame.rect[1] + 10_000_000.25).abs() < 0.1);
            assert!((frame.rect[1] + frame.rect[3] - 1000.125).abs() < 0.1);
        }
    }
}

fn image_frame(core: &mut Canvas) -> EmbedFrame {
    core.frame(W, H, 0).pinned_embeds.remove(0)
}

#[test]
fn pen_writes_over_image_and_ink_wins_tap() {
    let mut core = image_canvas();
    let before = image_frame(&mut core).rect;
    core.set_tool(Tool::Draw);
    gesture(&mut core, &[[480.,400.],[500.,400.],[520.,400.]]);
    assert!(core.infinite_scene().has_ink());
    assert!(!image_frame(&mut core).selected);
    assert_eq!(image_frame(&mut core).rect, before);
    core.set_tool(Tool::Select);
    gesture(&mut core, &[[500.,400.]]);
    assert_eq!(core.selection_count(), 1);
    assert!(!image_frame(&mut core).selected);
}

#[test]
fn only_a_selected_image_moves_and_undo_restores_it() {
    let mut core = image_canvas();
    let before = image_frame(&mut core).rect;
    core.pointer_down(9, 500.,400., None, 0);
    core.pointer_move(9, 560.,420., None, 4000);
    assert!(matches!(core.interaction.select.gesture(), Some(Selecting::Lasso { .. })));
    core.pointer_up(9,8000);
    assert_eq!(image_frame(&mut core).rect, before);
    gesture(&mut core, &[[500.,400.]]);
    assert!(image_frame(&mut core).selected);
    gesture(&mut core, &[[500.,400.],[520.,410.],[560.,420.]]);
    assert_eq!(image_frame(&mut core).rect,[before[0]+60.,before[1]+20.,before[2],before[3]]);
    core.undo();
    assert_eq!(image_frame(&mut core).rect, before);
}

#[test]
fn a_stretched_image_keeps_its_shape_when_saved_undone_and_unpinned() {
    let mut core = image_canvas();
    let before = image_frame(&mut core);
    let [x, y] = [0, 1].map(|i| before.rect[i]);
    let wide = [x, y, 400.0, 60.0];
    for bad in [0.0, -1.0, f64::NAN, f64::INFINITY] {
        assert!(!core.resize_pinned_embed(before.id, wide, Some(bad), true), "{bad}");
    }
    assert!(core.resize_pinned_embed(before.id, [x, y, 300.0, 50.0], Some(1593.75), false));
    assert!(core.resize_pinned_embed(before.id, wide, Some(2125.0), true));
    let is_wide = |rect: &[f64]| rect.iter().zip(wide).all(|(a, b)| (*a - b).abs() < 1e-3);
    let shown = |core: &mut Canvas| { let image = image_frame(core); (is_wide(&image.rect), image.page_width) };
    assert_eq!(shown(&mut core), (true, 2125.0));
    core.undo();
    assert_eq!((image_frame(&mut core).rect, image_frame(&mut core).page_width), (before.rect, 340.0));
    core.redo();
    assert_eq!(shown(&mut core), (true, 2125.0));

    let bytes = core.save_document(&[1; 16]).unwrap();
    let mut opened = Canvas::default();
    opened.open_document(&bytes).unwrap();
    assert_eq!(shown(&mut opened), (true, 2125.0));

    assert!(core.float_embed(before.id));
    assert_eq!(core.frame(W, H, 0).floating_embeds[0].page_width, 2125.0);
    let floating = core.frame(W, H, 0).floating_embeds[0].rect.clone();
    assert!((floating[2] / floating[3] - 400.0 / 60.0).abs() < 1e-3, "{floating:?}");
}

#[test]
fn added_images_select_drag_live_and_delete_in_one_step() {
    for mut core in [image_canvas(), a4_pages_core(false)] {
        core.set_tool(Tool::Select);
        if core.space_kind() == SpaceKind::Pages {
            core.frame(W, H, 0);
            add_centered(&mut core, &[clean_item()]);
        }
        let id = core.frame(W, H, 0).pages.first().map_or_else(
            || image_frame(&mut core).id, |p| p.pinned_embeds[0].id);
        core.select_embeds(&[id, 999]);
        let frame = core.frame(W, H, 0);
        let selection = frame.selection.unwrap();
        assert!(selection.has_embed && core.selection_count() == 1);
        let [x, y, w, h] = frame.pages.first().map_or_else(|| frame.pinned_embeds[0].rect.clone(),
            |p| p.pinned_embeds[0].rect.clone())[..] else { unreachable!() };
        for (a, b) in selection.bounds.iter().zip([x, y, x + w, y + h]) { assert!((f64::from(*a) - b).abs() < 1e-3); }
        let center = [x + w / 2.0, y + h / 2.0];
        core.pointer_down(9, center[0], center[1], None, 0);
        core.pointer_move(9, center[0] + 30.0, center[1], None, 4000);
        let live = core.frame(W, H, 0);
        let moved = live.pages.first().map_or_else(|| live.pinned_embeds[0].clone(), |p| p.pinned_embeds[0].clone());
        assert!(moved.selected && (moved.rect[0] - x - 30.0).abs() < 1e-3);
        core.cancel_stroke();
        core.delete_selection();
        assert_eq!(core.selection_count(), 0);
        let gone = core.frame(W, H, 0);
        assert!(gone.pinned_embeds.is_empty() && gone.pages.iter().all(|p| p.pinned_embeds.is_empty()));
        core.undo();
        let back = core.frame(W, H, 0);
        assert_eq!(back.pinned_embeds.len() + back.pages.iter().map(|p| p.pinned_embeds.len()).sum::<usize>(), 1);
        core.select_embeds(&[id]);
        assert!(core.delete_embed(id));
        assert_eq!(core.selection_count(), 0);
    }
}

fn clean_item() -> IntakeItem {
    let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
    IntakeItem {
        bytes: png.as_slice().into(), width_px: 64, height_px: 48,
        mime: ImageMime::Png, name: "photo.png".into(), sha256: Sha256::digest(png).into(),
    }
}

fn sized_item(len: usize) -> IntakeItem {
    let mut bytes = tiny_png();
    bytes.resize(len, 0);
    IntakeItem { sha256: Sha256::digest(&bytes).into(), bytes: bytes.into(), ..clean_item() }
}

fn add_centered(core: &mut Canvas, items: &[IntakeItem]) -> AddOutcome {
    let ticket = core.begin_add_images(AddAt::Center);
    core.add_images(&ticket, items)
}

#[test]
fn pinned_embed_frames_keep_draw_order_damage_and_page_overflow() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let ids = add_centered(&mut core, &[clean_item(), clean_item()]).added;
    core.infinite_scene_mut().embeds[1].damaged = true;
    core.publish();
    let frame = core.frame(W, H, 0);
    assert_eq!(frame.pinned_embeds.iter().map(|e| e.id).collect::<Vec<_>>(), ids);
    assert!(!frame.pinned_embeds[0].damaged);
    assert!(frame.pinned_embeds[1].damaged);
    assert_eq!(frame.pinned_embeds[0].asset_id, frame.pinned_embeds[1].asset_id);
    assert!(frame.pinned_embeds[0].rect[0] < frame.pinned_embeds[1].rect[0]);

    let mut pages = a4_pages_core(false);
    let id = add_centered(&mut pages, &[clean_item()]).added[0];
    let frame = pages.frame(1000.0, 1200.0, 0);
    assert!(frame.pinned_embeds.is_empty());
    let page = &frame.pages[0];
    assert_eq!(page.pinned_embeds[0].id, id);
    assert!(!page.has_overflow);
    pages.embed_list_mut(Some(page.page_id))[0].place = EmbedPlace::Pinned {
        origin: CanvasPos::default().shifted([-10.0, 40.0]), size: [64.0, 48.0], window: 340.0,
    };
    pages.publish();
    let frame = pages.frame(1000.0, 1200.0, 0);
    let page = &frame.pages[0];
    assert!(page.has_overflow);
    assert!(page.pinned_embeds[0].rect[0] < f64::from(page.rect_screen[0]));
}

#[test]
fn closed_five_mib_image_survives_without_pinned_frames() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    add_centered(&mut core, &[sized_item(5 * 1024 * 1024)]);
    let mut closed = core.infinite_scene_mut().embeds.pop().unwrap();
    closed.place = EmbedPlace::Floating {
        rect: [10.0, 15.0, 64.0, 48.0], window: 340.0, state: canvas_model::embed::FloatingState::Closed,
    };
    core.document.floating_embeds.push(closed.clone());
    core.publish();
    let bytes = core.save_document(&[7; 16]).unwrap();
    core.new_canvas();
    core.open_document(&bytes).unwrap();
    assert_eq!(core.document.floating_embeds, [closed]);
    assert_eq!(core.document.assets[0].bytes.len(), 5 * 1024 * 1024);
    assert!(core.frame(W, H, 0).pinned_embeds.is_empty());
}

#[test]
fn add_ticket_is_atomic_across_strokes_pan_zoom_and_replacement() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let ticket = core.begin_add_images(AddAt::Point(100.0, 120.0));
    let camera = core.view.camera.clone();
    let mut invalid = clean_item();
    invalid.width_px = 0;
    assert_eq!(core.add_images(&ticket, &[clean_item(), invalid]).status, AddStatus::Failed);
    assert!(core.document.assets.is_empty() && core.history.undo.is_empty());
    core.pan(40.0, 60.0);
    core.zoom_at(300.0, 200.0, 5.0);
    core.pointer_down(1, 300.0, 300.0, None, 0);
    assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Busy);
    assert!(core.document.assets.is_empty() && core.history.undo.is_empty());
    core.pointer_move(1, 390.0, 300.0, None, 4000);
    core.pointer_up(1, 8000);
    assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Added);
    let EmbedPlace::Pinned { origin, size, .. } = &core.infinite_scene().embeds[0].place else { panic!() };
    assert_eq!(camera.canvas_to_screen(origin, W, H), [68.0, 96.0]);
    assert_eq!(*size, [64.0, 48.0]);
    core.undo();
    assert!(core.infinite_scene().embeds.is_empty() && core.infinite_scene().has_ink());
    let saved = core.save_document(&[2; 16]).unwrap();
    core.open_document(&saved).unwrap();
    assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Stale);
    let ticket = core.begin_add_images(AddAt::Center);
    core.new_canvas();
    assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Stale);
    assert!(core.document.assets.is_empty() && core.history.undo.is_empty());
}

#[test]
fn pages_keep_pinned_images_by_id_and_leave_closed_images_alone() {
    let mut core = a4_pages_core(false);
    let ticket = core.begin_add_images(AddAt::Center);
    let pid = ticket.target_page_id.unwrap();
    core.add_page(true);
    assert!(core.move_page(0, 1));
    let added = core.add_images(&ticket, &[clean_item(), sized_item(100)]);
    assert_eq!(added.added.len(), 2);
    let mut closed = core.embed_list_mut(Some(pid)).pop().unwrap();
    closed.place = EmbedPlace::Floating {
        rect: [10.0, 15.0, 64.0, 48.0], window: 340.0, state: canvas_model::embed::FloatingState::Closed,
    };
    core.document.floating_embeds.push(closed.clone());
    core.publish();
    let original = core.embed_list_mut(Some(pid))[0].clone();
    let saved = core.save_document(&[5; 16]).unwrap();
    core.open_document(&saved).unwrap();
    assert_eq!(core.document.assets.len(), 2);
    assert_eq!(core.document.floating_embeds, [closed.clone()]);
    assert!(core.duplicate_page(1));
    let duplicate = core.snapshot().pages[2].scene.embeds[0].clone();
    assert_ne!(duplicate.id, original.id);
    assert_eq!(duplicate.content, original.content);
    core.undo();
    assert_eq!(core.list_pages().len(), 2);
    core.redo();
    assert!(core.move_page(1, 0));
    assert_eq!(core.snapshot().pages[0].scene.embeds.as_slice(), std::slice::from_ref(&original));
    core.undo();
    assert_eq!(core.snapshot().pages[1].scene.embeds.as_slice(), std::slice::from_ref(&original));
    core.redo();
    assert!(core.jump_to_page(0, 0));
    let pending = core.begin_add_images(AddAt::Center);
    assert_eq!(pending.target_page_id, Some(pid));
    assert!(core.delete_page(0).is_none());
    assert!(core.scene_by_id_mut(pid).is_none());
    core.undo();
    assert_eq!(core.embed_list_mut(Some(pid)).as_slice(), &[original]);
    core.redo();
    let fallback = core.begin_add_images(AddAt::Center).target_page_id;
    let added = core.add_images(&pending, &[clean_item()]);
    assert_eq!(core.embed_list_mut(fallback).last().unwrap().id, added.added[0]);
    assert_eq!(core.document.floating_embeds, [closed]);
}

#[test]
fn add_rechecks_each_image_and_undo_restores_full_budget() {
    const MB: usize = 1 << 20;
    let x = clean_item();
    let d = sized_item(MB);
    let items = [sized_item(2 * MB), sized_item(5 * MB), x.clone(), d.clone(), sized_item(MB / 2), d];
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let ticket = core.begin_add_images(AddAt::Center);
    let large = sized_item(97 * MB - x.bytes.len());
    add_centered(&mut core, &[large, x.clone()]);
    for _ in 0..9 { add_centered(&mut core, &vec![x.clone(); 20]); }
    add_centered(&mut core, &vec![x.clone(); 8]);
    let before = core.infinite_scene().embeds.clone();
    assert_eq!(before.len(), 190);
    let result = core.add_images(&ticket, &items);
    assert_eq!(result.skipped, [(SkipReason::ByteLimit, 2)]);
    assert_eq!(result.added.len(), 4);
    assert_eq!(core.add_budget().bytes_left, 0);
    let after = core.infinite_scene().embeds.clone();
    assert_eq!(after[191].content, before[1].content);
    assert_eq!(after[192].content, after[193].content);
    assert_eq!(core.document.assets.len(), 4);
    core.undo();
    assert_eq!(core.infinite_scene().embeds, before);
    core.redo();
    assert_eq!(core.infinite_scene().embeds, after);
    core.undo();
    add_centered(&mut core, &vec![x; 9]);
    let result = core.add_images(&ticket, &items);
    assert_eq!(result.added.len(), 1);
    assert_eq!(result.skipped, [(SkipReason::EmbedLimit, 5)]);
    assert_eq!(core.add_budget().bytes_left, MB as u32);
    let history = core.history.undo.len();
    assert!(core.add_images(&ticket, &items).added.is_empty());
    assert_eq!(core.history.undo.len(), history);
}

#[test]
fn paper_and_embeds_share_storage_but_have_separate_limits() {
    let mut core = a4_pages_core(false);
    let item = clean_item();
    let id = core.register_image_asset(item.bytes.to_vec(), 64, 48, false).unwrap();
    let paper = PaperSpecOut {
        pattern: PaperPattern::CustomImage, image_asset_id: Some(id), ..PaperSpecOut::default()
    };
    assert!(core.set_paper(paper, true).is_none());
    assert_eq!(core.add_budget().bytes_left as usize, MAX_EMBED_BYTES);
    let result = add_centered(&mut core, &[item.clone(), item.clone(), sized_item(MAX_TOTAL_ASSET_BYTES)]);
    assert_eq!(result.added.len(), 3);
    assert_eq!(core.add_budget().bytes_left as usize, MAX_EMBED_BYTES - item.bytes.len() - MAX_TOTAL_ASSET_BYTES);
    assert_eq!(core.document.assets.len(), 2);
    assert_eq!(core.snapshot().pages[0].scene.embeds[0].content, EmbedContent::Image { asset_id: id });
    for len in 20..100 {
        core.register_image_asset(sized_item(len).bytes.to_vec(), 64, 48, false).unwrap();
    }
    assert_eq!(core.snapshot().assets.len(), 2);
    assert_eq!(core.register_image_asset(item.bytes.to_vec(), 64, 48, false).unwrap(), id);
}

#[test]
fn drawing_and_erasing_leave_images_and_delete_history_intact() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let id = add_centered(&mut core, &[clean_item()]).added[0];
    let before = core.infinite_scene().embeds.clone();
    for tool in [Tool::Draw, Tool::ErasePart, Tool::EraseStroke] {
        core.set_tool(tool);
        stroke_points(&mut core, 1, &[[450.0, 400.0], [550.0, 400.0]]);
        assert_eq!(core.infinite_scene().embeds, before);
    }
    assert!(core.delete_embed(id));
    assert!(core.snapshot().assets.is_empty());
    add_centered(&mut core, &[sized_item(99)]);
    core.undo();
    core.undo();
    assert_eq!(core.infinite_scene().embeds, before);
    assert_eq!(core.snapshot().assets[0].bytes, clean_item().bytes);
    core.redo();
    assert!(core.infinite_scene().embeds.is_empty());
    core.zoom_at(500.0, 400.0, 1e100);
    add_centered(&mut core, &[clean_item()]);
    assert!(core.set_infinite_zoom(false).is_some());
}

#[test]
fn missing_image_ids_stay_reserved_across_delete_and_undo() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let id = add_centered(&mut core, &[clean_item()]).added[0];
    let mut document = std::sync::Arc::unwrap_or_clone(core.snapshot());
    document.assets.clear();
    let saved = canvas_format::serialize(&document, &core.view.camera, &[1; 16]).unwrap();
    core.open_document(&saved).unwrap();
    assert!(core.delete_embed(id));
    let other = core.register_image_asset(tiny_png(), 1, 1, false).unwrap();
    assert_ne!(other, 1);
    core.undo();
    assert!(core.infinite_scene().embeds[0].damaged);
    assert!(core.snapshot().assets.is_empty());
}

#[test]
fn group_fits_width_and_restyles_merge_only_with_ink() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    add_centered(&mut core, &vec![clean_item(); 10]);
    for (i, e) in core.infinite_scene().embeds.iter().enumerate() {
        let EmbedPlace::Pinned { origin, size, .. } = &e.place else { panic!() };
        assert_eq!(*size, [60.0, 45.0]);
        assert_eq!(core.view.camera.canvas_to_screen(origin, W, H)[0], 200.0 + 60.0 * i as f64);
    }
    let depth = core.history.undo.len();
    core.history.restyled = true;
    core.restyle_selection(false, Some(0x123456), None, true);
    core.restyle_selection(false, Some(0x654321), None, true);
    assert_eq!(core.history.undo.len(), depth + 1);
    core.undo();
    assert_eq!(core.infinite_scene().embeds.len(), 10);
    core.undo();
    assert!(core.infinite_scene().embeds.is_empty());
}

fn pinned_rect(core: &mut Canvas, id: u32) -> Option<[f64; 4]> {
    let frame = core.frame(W, H, 0);
    frame.pinned_embeds.iter().chain(frame.pages.iter().flat_map(|p| &p.pinned_embeds))
        .find(|e| e.id == id).map(|e| std::array::from_fn(|i| e.rect[i]))
}

fn floating_rect(core: &mut Canvas, id: u32) -> Option<[f64; 4]> {
    core.frame(W, H, 0).floating_embeds.iter().find(|e| e.id == id).map(|e| std::array::from_fn(|i| e.rect[i]))
}

fn near(a: [f64; 4], b: [f64; 4], px: f64) -> bool {
    a.iter().zip(b).all(|(x, y)| (x - y).abs() <= px)
}

fn zoomed_canvas(pages: bool, zoom: f64) -> (Canvas, u32) {
    let mut core = if pages { a4_pages_core(true) } else { Canvas::default() };
    core.frame(W, H, 0);
    if zoom != 1.0 { assert!(core.set_zoom_log10(zoom.log10(), false)); }
    core.frame(W, H, 0);
    let id = add_centered(&mut core, &[clean_item()]).added[0];
    (core, id)
}

#[test]
fn float_then_pin_keeps_the_screen_rect_and_undoes_one_switch_at_a_time() {
    for pages in [false, true] {
        for zoom in [0.1, 1.0, 16.0, 1e6, 1e100] {
            let (mut core, id) = zoomed_canvas(pages, zoom);
            let pinned = pinned_rect(&mut core, id).unwrap();
            let steps = core.history.undo.len();
            assert!(core.float_embed(id));
            assert_eq!(core.history.undo.len(), steps + 1);
            let floated = floating_rect(&mut core, id).unwrap();
            assert!(near(floated, pinned, 1.0), "{pages} {zoom}: {floated:?} {pinned:?}");
            assert_eq!(pinned_rect(&mut core, id), None);
            assert!(!core.float_embed(id));

            let shown = [floated[0] + 3.5, floated[1] + 2.25, floated[2], floated[3]];
            assert!(core.pin_embed(id, shown, None));
            assert_eq!(core.history.undo.len(), steps + 2);
            assert_eq!(floating_rect(&mut core, id), None);
            let back = pinned_rect(&mut core, id).unwrap();
            assert!(near(back, shown, 1.0), "{pages} {zoom}: {back:?} {shown:?}");

            core.undo();
            assert!(near(floating_rect(&mut core, id).unwrap(), floated, 1e-9));
            assert_eq!(pinned_rect(&mut core, id), None);
            core.undo();
            assert!(near(pinned_rect(&mut core, id).unwrap(), pinned, 1.0));
            assert!(core.frame(W, H, 0).floating_embeds.is_empty());
            core.redo();
            assert!(near(floating_rect(&mut core, id).unwrap(), floated, 1e-9));
            core.redo();
            assert!(near(pinned_rect(&mut core, id).unwrap(), shown, 1.0));
        }
    }
}

#[test]
fn a_floating_embed_keeps_its_screen_rect_while_the_view_moves() {
    let (mut core, id) = zoomed_canvas(true, 1.0);
    assert!(core.float_embed(id));
    let floated = floating_rect(&mut core, id).unwrap();
    core.pan(-400.0, 900.0);
    core.zoom_at(200.0, 300.0, 1e6);
    assert_eq!(floating_rect(&mut core, id), Some(floated));
}

#[test]
fn pinning_over_the_desk_moves_the_center_onto_the_nearest_page() {
    let (mut core, id) = zoomed_canvas(true, 0.3);
    assert!(core.float_embed(id));
    let page = core.frame(W, H, 0).pages[0].rect_screen.clone();
    let left = f64::from(page[0]);
    assert!(left > 120.0);
    let shown = [left - 110.0, 300.0, 80.0, 60.0];
    assert!(core.pin_embed(id, shown, None));
    let [x, y, w, h] = pinned_rect(&mut core, id).unwrap();
    assert!((x + w / 2.0 - left).abs() <= 1.0, "{x} {w} {left}");
    assert!((y - 300.0).abs() <= 1.0 && (w - 80.0).abs() <= 1.0 && (h - 60.0).abs() <= 1.0);
    assert_eq!(core.list_embeds()[0].page_index, Some(0));
}

#[test]
fn a_floating_drag_records_one_step_and_holds_undo_until_it_ends() {
    let (mut core, id) = zoomed_canvas(false, 1.0);
    assert!(core.float_embed(id));
    let start = floating_rect(&mut core, id).unwrap();
    let steps = core.history.undo.len();
    assert!(core.move_floating_embed(id, [10.0, 20.0, 64.0, 48.0], None, false));
    assert!(core.move_floating_embed(id, [30.0, 40.0, 64.0, 48.0], None, false));
    assert_eq!(core.history.undo.len(), steps);
    assert!(!core.can_undo());
    core.undo();
    assert_eq!(floating_rect(&mut core, id), Some([30.0, 40.0, 64.0, 48.0]));
    assert!(!core.pin_embed(id, [30.0, 40.0, 64.0, 48.0], None));
    core.pointer_down(9, 500.0, 400.0, None, 0);
    core.pointer_move(9, 540.0, 420.0, None, 4000);
    core.pointer_up(9, 8000);
    assert!(core.infinite_scene().has_ink());
    let steps = core.history.undo.len();
    assert!(core.move_floating_embed(id, [50.0, 60.0, 128.0, 96.0], None, true));
    assert_eq!(core.history.undo.len(), steps + 1);
    core.undo();
    assert_eq!(floating_rect(&mut core, id), Some(start));
    core.redo();
    assert_eq!(floating_rect(&mut core, id), Some([50.0, 60.0, 128.0, 96.0]));
    assert!(core.move_floating_embed(id, [50.0, 60.0, 128.0, 96.0], None, true));
    assert_eq!(core.history.undo.len(), steps + 1);
    for bad in [[f64::NAN, 0.0, 1.0, 1.0], [0.0, 0.0, 0.0, 1.0], [0.0, 0.0, 1.0, -1.0]] {
        assert!(!core.move_floating_embed(id, bad, None, true));
    }
}

#[test]
fn a_website_pinned_resized_and_renewed_at_any_zoom_can_be_saved_and_opened() {
    let picture = |shade: u8| sized_item(100 + usize::from(shade));
    for zoom in [-40.0, -2.0, 0.0, 2.5, 40.0] {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        core.document.infinite_zoom = true;
        core.set_zoom_log10(zoom, false);
        let id = core.add_web("a.example", "https://a.example/", [10.0, 20.0, 400.0, 300.0]).unwrap();
        assert!(core.pin_web(id, [10.0, 20.0, 400.0, 300.0], None, &picture(1)), "{zoom}");
        assert!(core.resize_pinned_embed(id, [10.0, 69.0, 700.0, 500.0], Some(700.0), true), "{zoom}");
        assert!(core.renew_web(id, "https://a.example/b", &picture(2)), "{zoom}");
        let bytes = core.save_document(&[7; 16]).unwrap();
        let kept = core.infinite_scene().embeds.clone();
        core.new_canvas();
        core.open_document(&bytes).unwrap();
        assert_eq!(core.infinite_scene().embeds, kept, "{zoom}");
    }
}

fn floating_state(core: &mut Canvas, id: u32) -> Option<FloatingState> {
    core.frame(W, H, 0).floating_embeds.iter().find(|e| e.id == id).map(|e| e.state)
}

#[test]
fn minimized_recorders_stay_pinned_through_restore_delete_and_undo() {
    for pages in [false, true] {
        let mut core = if pages { a4_pages_core(true) } else { Canvas::default() };
        core.frame(W, H, 0);
        let id = core.add_recorder().unwrap();
        assert!(core.set_sound(id, 11, 960));
        let rect = pinned_rect(&mut core, id).unwrap();
        let item = core.list_embeds()[0].clone();
        let steps = core.history.undo.len();
        core.select_embeds(&[id]);
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        assert_eq!(core.selection_count(), 0);
        assert_eq!(pinned_rect(&mut core, id), None);
        assert_eq!(floating_rect(&mut core, id), None);
        let hidden = &core.list_embeds()[0];
        assert!(!hidden.floating);
        assert_eq!(hidden.state, Some(FloatingState::Minimized));
        assert_eq!(hidden.page_index, item.page_index);
        assert_eq!(core.sound(id), Some((11, 960)));
        core.select_embeds(&[id]);
        assert_eq!(core.selection_count(), 0);
        assert!(core.set_floating_embed_state(id, FloatingState::Open));
        assert_eq!(pinned_rect(&mut core, id), Some(rect));
        assert_eq!(core.list_embeds(), [item]);
        assert_eq!(core.history.undo.len(), steps);
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        assert!(core.delete_embed(id));
        assert!(core.list_embeds().is_empty());
        core.finish_sound(11, 1920);
        core.undo();
        assert_eq!(pinned_rect(&mut core, id), Some(rect));
        assert_eq!(core.sound(id), Some((11, 1920)));
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        assert!(core.go_to_embed(id, W, H, [0.0; 2]));
        assert!(pinned_rect(&mut core, id).is_some());
        assert_eq!(core.interaction.select.embeds(), [id]);
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        let saved = core.save_document(&[9; 16]).unwrap();
        core.open_document(&saved).unwrap();
        assert_eq!(core.list_embeds()[0].state, None);
        assert_eq!(core.sound(id), Some((11, 1920)));
        assert!(pinned_rect(&mut core, id).is_some());
    }
}

#[test]
fn go_to_embed_frames_selects_and_keeps_the_previous_view() {
    for pages in [false, true] {
        let (mut core, id) = zoomed_canvas(pages, 1.0);
        core.zoom_at(W / 2.0, H / 2.0, 16.0);
        let previous = core.view.camera.clone();
        let undo = core.history.undo.len();
        let history = core.view.view_history.len();
        assert!(!core.go_to_embed(id, 0.0, H, [0.0; 2]));
        assert!(!core.go_to_embed(u32::MAX, W, H, [0.0; 2]));
        assert_eq!(core.view.view_history.len(), history);
        assert!(core.go_to_embed(id, W - 320.0, H, [-160.0, 0.0]));
        assert_eq!(core.view.view_history.len(), history + 1);
        assert_eq!(core.interaction.select.embeds(), [id]);
        let [x, y, w, h] = core.selected_embed_rects()[0].1;
        assert!(x >= 0.0 && y >= 0.0 && x + w <= W - 320.0 && y + h <= H);
        assert_eq!(core.history.undo.len(), undo);
        assert!(core.view_back());
        assert_eq!(core.view.camera, previous);
        assert_eq!(core.view.view_history.len(), history);
    }
}

#[test]
fn previous_view_restores_a_go_to_outside_page_pan_limits() {
    let (mut core, id) = zoomed_canvas(true, 1.0);
    let (scene, index) = core.find_embed(id).unwrap();
    let EmbedPlace::Pinned { origin, .. } = &mut core.embed_list_mut(scene)[index].place else { panic!("expected pinned image"); };
    *origin = origin.shifted_from_level([20_000.0, 0.0], 0);
    assert!(core.go_to_embed(id, W, H, [0.0; 2]));
    let framed = core.view.camera.clone();
    core.home();
    assert_ne!(core.view.camera, framed);
    assert!(core.view_back());
    assert_eq!(core.view.camera, framed);
}

#[test]
fn floating_clipboard_uses_the_pinned_paste_path_and_cut_can_undo() {
    let (mut core, id) = zoomed_canvas(false, 1.0);
    assert!(core.float_embed(id));
    assert!(!core.go_to_embed(id, W, H, [0.0; 2]));
    assert!(core.copy_floating_embed(id, false));
    core.paste(100.0, 200.0);
    let copy = core.interaction.select.embeds()[0];
    assert_ne!(copy, id);
    let rect = pinned_rect(&mut core, copy).unwrap();
    assert!(near(rect, [100.0, 200.0, 64.0, 48.0], 0.01));
    assert!(core.copy_floating_embed(id, true));
    assert!(core.find_embed(id).is_none());
    core.undo();
    assert_eq!(floating_state(&mut core, id), Some(FloatingState::Open));
}

#[test]
fn floating_states_record_no_undo_and_survive_save_and_reopen() {
    let mut core = a4_pages_core(false);
    core.frame(W, H, 0);
    let ids = add_centered(&mut core, &[clean_item(), clean_item(), clean_item(), sized_item(100)]).added;
    for &id in &ids[..3] { assert!(core.float_embed(id)); }
    assert!(core.move_floating_embed(ids[0], [12.5, 80.25, 64.0, 48.0], None, true));
    core.undo();
    let (undo, redo) = (core.history.undo.len(), core.history.redo.len());
    assert!(core.set_floating_embed_state(ids[1], FloatingState::Minimized));
    assert!(core.set_floating_embed_state(ids[2], FloatingState::Closed));
    assert!(!core.set_floating_embed_state(ids[2], FloatingState::Closed));
    assert!(!core.set_floating_embed_state(ids[3], FloatingState::Closed));
    assert_eq!((core.history.undo.len(), core.history.redo.len()), (undo, redo));
    let states = |core: &mut Canvas| ids[..3].iter().map(|&id| floating_state(core, id)).collect::<Vec<_>>();
    let expected = [Some(FloatingState::Open), Some(FloatingState::Minimized), Some(FloatingState::Closed)];
    assert_eq!(states(&mut core), expected);

    let list = core.list_embeds();
    let saved = core.save_document(&[9; 16]).unwrap();
    let mut reopened = Canvas::default();
    reopened.open_document(&saved).unwrap();
    assert_eq!(reopened.list_embeds(), list);
    assert_eq!(reopened.document.floating_embeds, core.document.floating_embeds);
    assert_eq!(states(&mut reopened), expected);
}

#[test]
fn undo_and_redo_keep_floating_states_and_reopen_unpinned_ones() {
    let (mut core, id) = zoomed_canvas(false, 1.0);
    assert!(core.float_embed(id));
    let start = floating_rect(&mut core, id).unwrap();
    assert!(core.move_floating_embed(id, [10.0, 20.0, 64.0, 48.0], None, true));
    assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
    core.undo();
    assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
    assert_eq!(floating_rect(&mut core, id), Some(start));
    core.redo();
    assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
    assert!(core.set_floating_embed_state(id, FloatingState::Open));
    assert!(core.pin_embed(id, [10.0, 20.0, 64.0, 48.0], None));
    core.undo();
    assert_eq!(floating_state(&mut core, id), Some(FloatingState::Open));
    assert!(core.set_floating_embed_state(id, FloatingState::Closed));
    core.redo();
    assert_eq!(floating_state(&mut core, id), None);
    core.undo();
    assert_eq!(floating_state(&mut core, id), Some(FloatingState::Open));
}

#[test]
fn leaving_the_screen_ends_a_floating_drag_as_one_move() {
    let (mut core, id) = zoomed_canvas(false, 1.0);
    assert!(core.float_embed(id));
    let start = floating_rect(&mut core, id).unwrap();
    let steps = core.history.undo.len();
    assert!(core.move_floating_embed(id, [30.0, 40.0, 64.0, 48.0], None, false));
    assert!(!core.can_undo());
    assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
    assert!(core.can_undo());
    assert_eq!(core.history.undo.len(), steps + 1);
    assert!(!core.move_floating_embed(id, [50.0, 60.0, 64.0, 48.0], None, false));
    assert!(!core.move_floating_embed(id, [50.0, 60.0, 64.0, 48.0], None, true));
    assert!(core.can_undo());
    assert_eq!(floating_rect(&mut core, id), Some([30.0, 40.0, 64.0, 48.0]));
    core.undo();
    assert_eq!(floating_rect(&mut core, id), Some(start));
    assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
}

fn order(list: &[Embed]) -> Vec<u32> { list.iter().map(|e| e.id).collect() }

#[test]
fn layer_steps_move_one_place_or_to_an_end_within_their_group() {
    let mut core = a4_pages_core(false);
    core.frame(W, H, 0);
    let pinned = add_centered(&mut core, &[clean_item(), clean_item(), clean_item()]).added;
    for &id in &pinned {
        assert!(core.resize_pinned_embed(id, [450.0, 350.0, 80.0, 60.0], None, true));
    }
    let floats = add_centered(&mut core, &[clean_item(), clean_item(), clean_item(), clean_item()]).added;
    for &id in &floats { assert!(core.float_embed(id)); }
    core.document.floating_embeds[1].place = EmbedPlace::Floating { rect: [0.0, 0.0, 9.0, 9.0], window: 340.0, state: FloatingState::Minimized };
    core.publish();
    let hidden = floats[1];
    let open = [floats[0], floats[2], floats[3]];
    let pid = core.list_embeds()[4].page_index.map(|_| core.frame(W, H, 0).pages[0].page_id).unwrap();

    let pinned_order = |core: &mut Canvas| order(core.embed_list_mut(Some(pid)));
    let open_order = |core: &Canvas| order(&core.document.floating_embeds).into_iter().filter(|id| *id != hidden).collect::<Vec<_>>();
    let [a, b, c] = pinned[..] else { unreachable!() };
    let [x, y, z] = open;
    let cases = [
        (b, LayerStep::Up, vec![a, c, b]), (b, LayerStep::Down, vec![b, a, c]),
        (a, LayerStep::Top, vec![b, c, a]), (c, LayerStep::Bottom, vec![c, a, b]),
    ];
    for (id, step, want) in cases {
        let steps = core.history.undo.len();
        assert!(core.reorder_embed(id, step));
        assert_eq!(pinned_order(&mut core), want);
        assert_eq!(core.history.undo.len(), steps + 1);
        core.undo();
        assert_eq!(pinned_order(&mut core), vec![a, b, c]);
        core.redo();
        assert_eq!(pinned_order(&mut core), want);
        core.undo();
    }
    for (id, step) in [(c, LayerStep::Up), (c, LayerStep::Top), (a, LayerStep::Down), (a, LayerStep::Bottom)] {
        let steps = core.history.undo.len();
        assert!(!core.reorder_embed(id, step));
        assert_eq!(core.history.undo.len(), steps);
    }

    let cases = [
        (y, LayerStep::Up, vec![x, z, y]), (y, LayerStep::Down, vec![y, x, z]),
        (x, LayerStep::Top, vec![y, z, x]), (z, LayerStep::Bottom, vec![z, x, y]),
        (x, LayerStep::Up, vec![y, x, z]),
    ];
    for (id, step, want) in cases {
        assert!(core.reorder_embed(id, step));
        assert_eq!(open_order(&core), want);
        core.undo();
        assert_eq!(open_order(&core), vec![x, y, z]);
        assert_eq!(order(&core.document.floating_embeds), vec![x, hidden, y, z]);
    }
    for (id, step) in [(z, LayerStep::Up), (x, LayerStep::Bottom), (hidden, LayerStep::Up), (hidden, LayerStep::Bottom)] {
        assert!(!core.reorder_embed(id, step));
    }

    assert!(core.reorder_embed(a, LayerStep::Top));
    assert!(core.reorder_embed(z, LayerStep::Bottom));
    let list = core.list_embeds();
    let places: Vec<_> = list.iter().map(|e| (e.id, e.floating, e.layer_index, e.layer_count)).collect();
    assert_eq!(places, [
        (y, true, 0, 3), (hidden, true, 0, 1), (x, true, 1, 3), (z, true, 2, 3),
        (a, false, 0, 3), (c, false, 1, 3), (b, false, 2, 3),
    ]);
    let saved = core.save_document(&[21; 16]).unwrap();
    let mut reopened = Canvas::default();
    reopened.open_document(&saved).unwrap();
    assert_eq!(reopened.list_embeds(), list);
}

#[test]
fn every_document_command_publishes_what_a_save_writes() {
    let same = |core: &Canvas, what: &str| {
        assert!(core.idle(), "{what}");
        let cam = &core.view.camera;
        let published = canvas_format::serialize(&core.snapshot(), cam, &[1; 16]).unwrap();
        let fresh = canvas_format::serialize(&core.document_now(), cam, &[1; 16]).unwrap();
        assert!(published == fresh, "{what} left the published snapshot stale");
    };
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let run = |core: &mut Canvas, what: &str, f: &dyn Fn(&mut Canvas)| { f(core); same(core, what); };
    run(&mut core, "load scene", &|c| c.load_scene(3, 40));
    run(&mut core, "draw", &|c| gesture(c, &[[300.0, 300.0], [400.0, 320.0], [500.0, 300.0]]));
    run(&mut core, "infinite zoom", &|c| { c.set_infinite_zoom(true); });
    run(&mut core, "paper", &|c| {
        assert!(c.set_paper(PaperSpecOut { pattern: PaperPattern::Grid, ..PaperSpecOut::default() }, true).is_none());
    });
    run(&mut core, "bookmark", &|c| assert!(c.save_bookmark("a".into()).is_none()));
    run(&mut core, "rename bookmark", &|c| assert!(c.rename_bookmark(0, "b".into()).is_none()));
    run(&mut core, "delete bookmark", &|c| assert!(c.delete_bookmark(0)));
    run(&mut core, "add image", &|c| { add_centered(c, &[clean_item()]); });
    let id = core.list_embeds()[0].id;
    run(&mut core, "float", &|c| assert!(c.float_embed(id)));
    run(&mut core, "clone image", &|c| { assert!(c.clone_embed(id).is_some()); });
    run(&mut core, "reorder", &|c| assert!(c.reorder_embed(id, LayerStep::Top)));
    run(&mut core, "drag floating", &|c| {
        let EmbedPlace::Floating { rect, .. } = c.document.floating_embeds[0].place else { panic!() };
        assert!(c.move_floating_embed(id, [rect[0] + 9.0, rect[1], rect[2], rect[3]], None, false));
        assert!(c.move_floating_embed(id, [rect[0] + 9.0, rect[1], rect[2], rect[3]], None, true));
    });
    run(&mut core, "minimize", &|c| assert!(c.set_floating_embed_state(id, canvas_model::embed::FloatingState::Minimized)));
    run(&mut core, "reopen", &|c| assert!(c.set_floating_embed_state(id, canvas_model::embed::FloatingState::Open)));
    run(&mut core, "pin", &|c| assert!(c.pin_embed(id, [100.0, 100.0, 64.0, 48.0], None)));
    run(&mut core, "delete image", &|c| assert!(c.delete_embed(id)));
    run(&mut core, "select", &|c| { c.set_tool(Tool::Select); lasso(c, 250.0, 250.0, 550.0, 350.0); });
    assert!(core.selection_count() > 0);
    run(&mut core, "nudge", &|c| c.nudge_selection(5.0, 0.0));
    run(&mut core, "resize step", &|c| c.resize_selection_step(4.0));
    run(&mut core, "drag selection", &|c| {
        let ([l, t, r, b], _) = c.selection_box().unwrap();
        let (x, y) = ((l + r) / 2.0, (t + b) / 2.0);
        gesture(c, &[[x, y], [x + 20.0, y + 10.0], [x + 40.0, y + 20.0]]);
    });
    run(&mut core, "restyle", &|c| c.restyle_selection(false, Some(0xFF00_00FF), None, false));
    run(&mut core, "restyle merge", &|c| c.restyle_selection(false, None, Some(9.0), true));
    run(&mut core, "clone", &|c| c.clone_selection());
    run(&mut core, "cut", &|c| c.cut_selection());
    run(&mut core, "paste", &|c| c.paste(500.0, 500.0));
    run(&mut core, "delete selection", &|c| c.delete_selection());
    run(&mut core, "erase", &|c| {
        c.set_tool(Tool::EraseStroke);
        gesture(c, &[[200.0, 0.0], [200.0, 800.0], [800.0, 800.0], [800.0, 0.0]]);
    });
    run(&mut core, "undo", &|c| c.undo());
    run(&mut core, "redo", &|c| c.redo());
    run(&mut core, "pages", &|c| *c = a4_pages_core(false));
    run(&mut core, "draw on page", &|c| gesture(c, &[[300.0, 300.0], [400.0, 320.0], [500.0, 300.0]]));
    run(&mut core, "add page", &|c| { c.add_page(true); });
    run(&mut core, "duplicate page", &|c| assert!(c.duplicate_page(0)));
    run(&mut core, "move page", &|c| assert!(c.move_page(0, 2)));
    run(&mut core, "page paper", &|c| {
        assert!(c.set_paper(PaperSpecOut { pattern: PaperPattern::Dotted, ..PaperSpecOut::default() }, false).is_none());
    });
    run(&mut core, "cover", &|c| {
        assert!(c.set_cover(CoverSpecOut { has_cover: true, built_in_design: Some(0), ..CoverSpecOut::none() }).is_none());
    });
    run(&mut core, "delete page", &|c| assert!(c.delete_page(1).is_none()));
    run(&mut core, "undo page", &|c| c.undo());
    run(&mut core, "reopen saved", &|c| {
        let bytes = c.save_document(&[1; 16]).unwrap();
        c.open_document(&bytes).unwrap();
    });
    run(&mut core, "new canvas", &|c| c.new_canvas());
}

fn tagged_photo(tag: u32) -> IntakeItem {
    let mut bytes = clean_item().bytes.to_vec();
    bytes.extend(tag.to_le_bytes());
    IntakeItem { sha256: Sha256::digest(&bytes).into(), bytes: bytes.into(), ..clean_item() }
}

fn fill_photo_maps(core: &mut Canvas, count: u32) -> u32 {
    use canvas_model::mind_map::{MapContent, MapEdit, MindMap};

    let mut last = 0;
    for tags in (0..count).collect::<Vec<_>>().chunks(200) {
        last = core.add_mind_map("", MindMap::default()).unwrap();
        for batch in tags.chunks(20) {
            let photos: Vec<_> = batch.iter().copied().map(tagged_photo).collect();
            let edits = batch.iter().map(|_| MapEdit::Add {
                topic: 1, content: MapContent::Photo { asset_id: 0, rect: [12., 12., 64., 48.] },
            }).collect();
            let map = core.mind_map(last).unwrap().clone();
            assert_eq!(core.edit_mind_map(last, &map, edits, &photos), Some(1));
        }
    }
    last
}

fn reopen_full_canvas(core: &Canvas) -> Canvas {
    let bytes = core.save_document(&[21; 16]).unwrap();
    let mut reopened = Canvas::default();
    reopened.open_document(&bytes).unwrap();
    assert_eq!(reopened.snapshot().assets.len(), 264);
    reopened
}

#[test]
fn full_map_assets_allow_duplicates_and_only_unshared_replacement() {
    use canvas_model::mind_map::{MapContent, MapEdit};

    let mut core = a4_pages_core(false);
    let id = fill_photo_maps(&mut core, 264);
    let history = core.history.undo.len();
    let result = add_centered(&mut core, &[tagged_photo(264)]);
    assert!(result.added.is_empty());
    assert_eq!(core.history.undo.len(), history);
    assert_eq!(core.document.assets.len(), 264);
    reopen_full_canvas(&core);
    let result = add_centered(&mut core, &[tagged_photo(264), tagged_photo(200)]);
    assert_eq!(result.added.len(), 1);
    let map = core.mind_map(id).unwrap().clone();
    let replace = || vec![MapEdit::Replace {
        topic: 1, item: 2, content: MapContent::Photo { asset_id: 0, rect: [12., 12., 64., 48.] },
    }];
    assert_eq!(core.edit_mind_map(id, &map, replace(), &[tagged_photo(264)]), None);
    assert_eq!(core.document.assets.len(), 264);
    core.undo();
    core.select_embeds(&[id]);
    assert!(core.copy_selection());
    assert_eq!(core.edit_mind_map(id, &map, replace(), &[tagged_photo(264)]), Some(1));
    let history = core.history.undo.len();
    core.paste(400., 400.);
    assert_eq!(core.history.undo.len(), history);
    reopen_full_canvas(&core);
    core.undo();
    assert_eq!(core.mind_map(id), Some(&map));
    core.paste(400., 400.);
    assert_eq!(core.list_embeds().len(), 3);
    reopen_full_canvas(&core);
}

#[test]
fn refresh_cannot_overfill_an_undo_or_redo_snapshot() {
    use canvas_model::mind_map::MapEdit;

    let mut core = a4_pages_core(false);
    let rect = [100., 80., 400., 300.];
    let visual = core.add_visual("", "graph", rect).unwrap();
    let web = core.add_web("", "https://a.example", rect).unwrap();
    let id = fill_photo_maps(&mut core, 264);
    assert!(!core.pin_web(web, rect, None, &tagged_photo(264)));
    let map = core.mind_map(id).unwrap().clone();
    core.edit_mind_map(id, &map, vec![MapEdit::Remove { topic: 1, item: 2 }], &[]).unwrap();
    assert!(!core.set_visual_picture(visual, &tagged_photo(264)));
    assert_eq!(core.document.assets.len(), 264);
    core.undo();
    assert_eq!(core.mind_map(id), Some(&map));
    reopen_full_canvas(&core);
    core.undo();
    assert!(!core.set_visual_picture(visual, &tagged_photo(264)));
    core.redo();
    reopen_full_canvas(&core);
}

#[test]
fn staged_page_and_paper_assets_count_only_when_attached() {
    let mut core = a4_pages_core(false);
    fill_photo_maps(&mut core, 263);
    let first = core.register_page_images(&[tagged_photo(263)]);
    let next = core.register_page_images(&[tagged_photo(264)]);
    let rect = [300., 450., 400., 300.];
    let page = core.add_typed_page("", "one".into(), first.clone(), None, rect).unwrap();
    let paper = |id| PaperSpecOut {
        pattern: PaperPattern::CustomImage, image_asset_id: Some(id), ..PaperSpecOut::default()
    };
    assert!(core.set_paper(paper(next[0]), true).is_some());
    assert!(core.set_cover(CoverSpecOut {
        has_cover: true, image_asset_id: Some(next[0]), ..CoverSpecOut::none()
    }).is_some());
    assert!(core.add_typed_page("", "extra".into(), next.clone(), None, rect).is_none());
    let both = vec![first[0], next[0]];
    assert_eq!(core.change_typed_page(page, "two".into(), both.clone(), 400., 300.), None);
    core.keep_typed_page(page, "two".into(), both, 400., 300.);
    assert_eq!(reopen_full_canvas(&core).typed_page_images(page), Some(first.clone()));
    core.keep_typed_page(page, "swap".into(), next.clone(), 400., 300.);
    assert_eq!(reopen_full_canvas(&core).typed_page_images(page), Some(next.clone()));
    assert_eq!(core.change_typed_page(page, "swap".into(), next.clone(), 400., 300.), Some(true));
    assert!(core.set_paper(paper(next[0]), true).is_none());
    assert!(core.delete_embed(page));
    assert!(core.set_paper(paper(first[0]), true).is_none());
    reopen_full_canvas(&core);
}

#[test]
fn renewed_web_picture_stays_shared_across_pin_redo() {
    let mut core = a4_pages_core(false);
    let rect = [100., 80., 400., 300.];
    let web = core.add_web("", "https://a.example", rect).unwrap();
    assert!(core.pin_web(web, rect, None, &tagged_photo(264)));
    assert!(core.renew_web(web, "https://a.example", &tagged_photo(0)));
    fill_photo_maps(&mut core, 264);
    let steps = core.history.undo.len() - 1;
    reopen_full_canvas(&core);
    for _ in 0..steps { core.undo(); }
    for _ in 0..steps { core.redo(); }
    reopen_full_canvas(&core);
    assert!(!core.renew_web(web, "https://a.example", &tagged_photo(265)));
    reopen_full_canvas(&core);
}

#[test]
fn full_canvas_accepts_a_neutral_visual_refresh() {
    let mut core = a4_pages_core(false);
    fill_photo_maps(&mut core, 263);
    let id = core.add_visual("", "graph", [100., 80., 400., 300.]).unwrap();
    assert!(core.set_visual_picture(id, &tagged_photo(263)));
    assert!(core.set_visual_picture(id, &tagged_photo(264)));
    reopen_full_canvas(&core);
    core.undo();
    core.redo();
    reopen_full_canvas(&core);
}

#[test]
fn page_cannot_guess_the_next_staged_image_id_at_capacity() {
    let mut core = a4_pages_core(false);
    fill_photo_maps(&mut core, 264);
    assert!(core.add_typed_page("", "guess".into(), vec![265], None, [300., 450., 400., 300.]).is_none());
    let _ = core.register_page_images(&[tagged_photo(264)]);
    assert!(core.add_visual("", "graph", [100., 80., 400., 300.]).is_ok());
    reopen_full_canvas(&core);
}
