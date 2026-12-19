//! The published snapshot changes once per committed document change and at no other time.

use std::sync::Arc;

use canvas_model::asset::{sha256, ImageMime};
use canvas_model::embed::{EmbedPlace, FloatingState};

use crate::images::{AddAt, IntakeItem};
use crate::navigation::MinimapSnapshot;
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

/// Asserts the snapshot is still `before`, shared, and nothing was published.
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
    let _: MinimapSnapshot = s.minimap_snapshot(1.5);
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

#[test]
fn held_floating_drag_keeps_the_committed_snapshot_until_commit() {
    let mut s = session();
    let ticket = s.begin_add_images(AddAt::Center);
    let id = s.add_images(&ticket, &[image()]).added[0];
    assert!(s.float_embed(id));
    let committed = s.snapshot();
    let EmbedPlace::Floating { rect: start, state: FloatingState::Open } = committed.floating_embeds[0].place else {
        panic!("not an open floating embed");
    };
    let n = s.publishes;
    let moved = [start[0] + 50.0, start[1] + 30.0, start[2], start[3]];
    assert!(s.move_floating_embed(id, moved, false));
    unchanged(&s, &committed, n);
    assert_eq!(s.document_now().floating_embeds[0].place, committed.floating_embeds[0].place);
    assert!(s.move_floating_embed(id, moved, true));
    assert_eq!(s.publishes, n + 1);
    assert!(matches!(s.snapshot().floating_embeds[0].place, EmbedPlace::Floating { rect, .. } if rect == moved));
}
