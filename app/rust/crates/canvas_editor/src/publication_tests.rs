use std::sync::Arc;

use canvas_model::asset::{sha256, ImageMime};
use canvas_model::embed::{EmbedPlace, FloatingState};
use canvas_model::paper::SpaceKind;
use canvas_model::scene::Scene;

use crate::embeds::images::{AddAt, IntakeItem};
use crate::pages::{CanvasConfig, CoverRequest};
use crate::{Session, Tool};

const W: f64 = 1280.0;
const H: f64 = 800.0;

fn session() -> Session {
    let mut s = Session::default();
    s.set_viewport(W, H);
    s
}

fn stroke(s: &mut Session, id: u64, y: f64) {
    s.pointer_down(id, 200.0, y, None, 0);
    for i in 1..=8 {
        s.pointer_move(id, 200.0 + 40.0 * i as f64, y, None, i * 4000);
    }
    s.pointer_up(id, 40_000);
}

fn image() -> IntakeItem {
    let png = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
    IntakeItem {
        bytes: png.as_slice().into(), width_px: 64, height_px: 48,
        mime: ImageMime::Png, name: "photo.png".into(), sha256: sha256(png),
    }
}

fn unchanged(s: &Session, before: &Arc<canvas_model::document::DocumentSnapshot>, publishes: u64) {
    assert!(Arc::ptr_eq(&s.snapshot(), before));
    assert_eq!(s.publishes, publishes);
}

#[test]
fn reads_and_view_changes_keep_the_snapshot() {
    let mut s = session();
    stroke(&mut s, 1, 300.0);
    let before = s.snapshot();
    let n = s.publishes;
    for _ in 0..3 {
        let _ = s.snapshot();
        let _ = s.document_now();
        let _ = s.view();
        let _ = s.interaction();
        let _ = s.zoom_readout();
        let _ = s.zoom_gauge();
        let _ = s.bookmarks();
        let _ = s.list_embeds();
    }
    unchanged(&s, &before, n);
    s.pan(30.0, -20.0);
    s.zoom_at(400.0, 300.0, 3.0);
    s.set_zoom_log10(1.0, true);
    s.view_back();
    s.home();
    s.fit_all();
    s.set_viewport(900.0, 700.0);
    let _ = s.minimap_update(1.5, 0);
    s.minimap_begin_navigation(1.5);
    s.minimap_jump_normalized(0.2, 0.7);
    s.minimap_end_navigation();
    s.set_tool(Tool::Highlight);
    s.set_pen_style(0xFF00_FF00, 6.0);
    s.set_smoothing(0.3);
    s.set_prediction(false);
    s.set_tool(Tool::Select);
    s.pointer_down(2, 100.0, 100.0, None, 0);
    s.pointer_move(2, 900.0, 100.0, None, 4000);
    s.pointer_move(2, 900.0, 600.0, None, 8000);
    s.pointer_move(2, 100.0, 600.0, None, 12_000);
    s.pointer_up(2, 16_000);
    assert!(s.selection_count() > 0);
    assert!(s.copy_selection());
    s.clear_selection();
    unchanged(&s, &before, n);
}

#[test]
fn edits_undo_and_redo_publish_once_with_a_new_revision() {
    let mut s = session();
    let mut last = s.snapshot();
    let mut step = |s: &mut Session, edit: &dyn Fn(&mut Session)| {
        let n = s.publishes;
        edit(s);
        assert_eq!(s.publishes, n + 1);
        let now = s.snapshot();
        assert!(now.revision > last.revision);
        last = now;
    };
    step(&mut s, &|s| stroke(s, 1, 300.0));
    assert!(s.snapshot().scene.has_ink());
    step(&mut s, &|s| s.undo());
    assert!(!s.snapshot().scene.has_ink());
    step(&mut s, &|s| s.redo());
    assert!(s.snapshot().scene.has_ink());
    step(&mut s, &|s| assert!(s.save_bookmark("a".into()).is_none()));
    assert_eq!(s.snapshot().bookmarks.len(), 1);
    step(&mut s, &|s| assert!(s.delete_bookmark(0)));
    step(&mut s, &|s| {
        let ticket = s.begin_add_images(AddAt::Center);
        assert_eq!(s.add_images(&ticket, &[image()]).added.len(), 1);
    });
    assert_eq!(s.snapshot().assets.len(), 1);
}

#[test]
fn held_erase_keeps_the_committed_snapshot_until_release() {
    let mut s = session();
    stroke(&mut s, 1, 300.0);
    let committed = s.snapshot();
    let n = s.publishes;
    s.set_tool(Tool::EraseStroke);
    s.pointer_down(2, 300.0, 300.0, None, 0);
    s.pointer_move(2, 420.0, 300.0, None, 4000);
    assert!(!s.infinite_scene().has_ink());
    unchanged(&s, &committed, n);
    assert!(s.document_now().scene.has_ink());
    s.pointer_up(2, 8000);
    assert_eq!(s.publishes, n + 1);
    assert!(!s.snapshot().scene.has_ink());
    assert!(s.snapshot().revision > committed.revision);
}

fn shares_every_tile(a: &Scene, b: &Scene) -> bool {
    a.tiles().len() == b.tiles().len() && a.tiles().iter().zip(b.tiles()).all(|(a, b)| Arc::ptr_eq(a, b))
}

#[test]
fn an_erase_sweep_shares_the_published_snapshot_until_its_first_cut() {
    for tool in [Tool::ErasePart, Tool::EraseStroke] {
        let mut s = session();
        stroke(&mut s, 1, 300.0);
        let committed = s.snapshot();
        let n = s.publishes;
        s.set_tool(tool);

        s.pointer_down(2, 200.0, 600.0, None, 0);
        for i in 1..=4 {
            s.pointer_move(2, 200.0 + 50.0 * i as f64, 600.0, None, i * 4000);
            assert!(Arc::ptr_eq(&s.live_snapshot(), &committed), "{tool:?}");
        }
        s.undo();
        assert!(Arc::ptr_eq(&s.live_snapshot(), &committed), "{tool:?}");
        s.pointer_up(2, 20_000);
        assert!(Arc::ptr_eq(&s.live_snapshot(), &committed), "{tool:?}");

        s.pointer_down(3, 300.0, 600.0, None, 0);
        assert!(Arc::ptr_eq(&s.live_snapshot(), &committed), "{tool:?}");
        s.pointer_move(3, 300.0, 250.0, None, 4000);
        let first = s.live_snapshot();
        assert!(first.revision > committed.revision, "{tool:?}");
        assert!(shares_every_tile(&first.scene, s.infinite_scene()), "{tool:?}");
        assert!(!shares_every_tile(&first.scene, &committed.scene), "{tool:?}");
        unchanged(&s, &committed, n);
        s.cancel_stroke();
        let restored = s.live_snapshot();
        assert!(Arc::ptr_eq(&restored, &s.snapshot()), "{tool:?}");
        assert!(restored.revision > first.revision, "{tool:?}");
        assert!(shares_every_tile(&restored.scene, s.infinite_scene()), "{tool:?}");
        assert!(restored.scene.has_ink(), "{tool:?}");

        s.undo();
        assert!(Arc::ptr_eq(&s.live_snapshot(), &s.snapshot()), "{tool:?}");
        assert!(!s.live_snapshot().scene.has_ink(), "{tool:?}");
    }
}

#[test]
fn every_new_cut_reaches_the_live_snapshot() {
    let mut s = session();
    stroke(&mut s, 1, 300.0);
    s.set_tool(Tool::ErasePart);
    s.pointer_down(2, 260.0, 600.0, None, 0);
    s.pointer_move(2, 260.0, 250.0, None, 4000);
    let first = s.live_snapshot();
    s.pointer_move(2, 440.0, 250.0, None, 8000);
    assert!(shares_every_tile(&s.live_snapshot().scene, &first.scene));
    s.pointer_move(2, 440.0, 350.0, None, 12_000);
    let second = s.live_snapshot();
    assert!(second.revision > first.revision);
    assert!(shares_every_tile(&second.scene, s.infinite_scene()));
    assert!(!shares_every_tile(&second.scene, &first.scene));
    s.pointer_up(2, 16_000);
    assert!(Arc::ptr_eq(&s.live_snapshot(), &s.snapshot()));
    assert!(shares_every_tile(&s.live_snapshot().scene, s.infinite_scene()));
}

#[test]
fn an_unrelated_edit_replaces_the_snapshot_of_an_empty_sweep() {
    let mut s = session();
    stroke(&mut s, 1, 300.0);
    s.set_tool(Tool::EraseStroke);
    s.pointer_down(2, 200.0, 600.0, None, 0);
    let old = Arc::downgrade(&s.live_snapshot());
    assert!(s.save_bookmark("a".into()).is_none());
    assert!(old.upgrade().is_none());
    assert!(Arc::ptr_eq(&s.live_snapshot(), &s.snapshot()));
    assert_eq!(s.live_snapshot().bookmarks.len(), 1);

    s.load_scene(1, 10);
    assert!(s.idle());
    assert!(Arc::ptr_eq(&s.live_snapshot(), &s.snapshot()));
    assert!(shares_every_tile(&s.live_snapshot().scene, s.infinite_scene()));
}

#[test]
fn an_erase_sweep_carried_to_another_page_shows_the_cut_there() {
    let mut s = session();
    s.new_configured_canvas(CanvasConfig {
        space_kind: SpaceKind::Pages, page_width_mm: 210.0, page_height_mm: 297.0, infinite_zoom: false,
        default_paper: Default::default(),
        cover: CoverRequest {
            has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None,
        },
        assets: Vec::new(),
    });
    s.add_page(false);
    for page in [1, 0] {
        assert!(s.jump_to_page(page, 1));
        s.pointer_down(1, 500.0, 300.0, None, 0);
        s.pointer_move(1, 600.0, 300.0, None, 4000);
        s.pointer_move(1, 700.0, 300.0, None, 8000);
        s.pointer_up(1, 12_000);
    }
    let committed = s.snapshot();
    assert!(committed.pages.iter().all(|page| page.scene.has_ink()));
    s.set_tool(Tool::EraseStroke);
    s.pointer_down(2, 500.0, 600.0, None, 0);
    assert!(s.jump_to_page(1, 1));
    s.pointer_move(2, 600.0, 600.0, None, 4000);
    assert!(Arc::ptr_eq(&s.live_snapshot(), &committed));
    s.pointer_move(2, 600.0, 250.0, None, 8000);
    let live = s.live_snapshot();
    assert!(live.pages[0].scene.has_ink() && !live.pages[1].scene.has_ink());
    assert!(Arc::ptr_eq(&s.snapshot(), &committed));
}

#[test]
fn a_floating_drag_during_an_empty_sweep_reaches_the_live_snapshot() {
    let mut s = session();
    let ticket = s.begin_add_images(AddAt::Center);
    let id = s.add_images(&ticket, &[image()]).added[0];
    assert!(s.float_embed(id));
    let committed = s.snapshot();
    let EmbedPlace::Floating { rect: start, .. } = committed.floating_embeds[0].place else {
        panic!("not a floating embed");
    };
    s.set_tool(Tool::EraseStroke);
    s.pointer_down(2, 200.0, 600.0, None, 0);
    let moved = [start[0] + 50.0, start[1] + 30.0, start[2], start[3]];
    assert!(s.move_floating_embed(id, moved, None, false));
    assert!(matches!(s.live_snapshot().floating_embeds[0].place, EmbedPlace::Floating { rect, .. } if rect == moved));
    assert!(Arc::ptr_eq(&s.snapshot(), &committed));
    assert!(s.move_floating_embed(id, moved, None, true));
    assert!(Arc::ptr_eq(&s.live_snapshot(), &s.snapshot()));
    assert!(matches!(s.live_snapshot().floating_embeds[0].place, EmbedPlace::Floating { rect, .. } if rect == moved));
}

#[test]
fn held_floating_drag_keeps_the_committed_snapshot_until_commit() {
    let mut s = session();
    let ticket = s.begin_add_images(AddAt::Center);
    let id = s.add_images(&ticket, &[image()]).added[0];
    assert!(s.float_embed(id));
    let committed = s.snapshot();
    let EmbedPlace::Floating { rect: start, state: FloatingState::Open, .. } = committed.floating_embeds[0].place else {
        panic!("not an open floating embed");
    };
    let n = s.publishes;
    let moved = [start[0] + 50.0, start[1] + 30.0, start[2], start[3]];
    assert!(s.move_floating_embed(id, moved, None, false));
    unchanged(&s, &committed, n);
    assert_eq!(s.document_now().floating_embeds[0].place, committed.floating_embeds[0].place);
    assert!(s.move_floating_embed(id, moved, None, true));
    assert_eq!(s.publishes, n + 1);
    assert!(matches!(s.snapshot().floating_embeds[0].place, EmbedPlace::Floating { rect, .. } if rect == moved));
}
