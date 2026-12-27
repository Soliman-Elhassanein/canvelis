use super::selection_tests::{gesture, lasso, H, W};
use super::*;
use std::sync::Arc;
use canvas_model::document::DocumentSnapshot;
use crate::frames::Canvas;
use canvas_model::scene::{Scene, TileRevision};
use std::collections::BTreeSet;

const ID: [u8; 16] = [3; 16];

fn unshared(old: &Scene, new: &Scene) -> Vec<usize> {
    (0..new.tiles().len())
        .filter(|&i| old.tiles().get(i).is_none_or(|tile| !Arc::ptr_eq(tile, &new.tiles()[i])))
        .collect()
}

#[test]
fn snapshot_shares_unchanged_tiles() {
    let mut core = Canvas::default();
    core.load_scene(7, 10_000);
    core.frame(W, H, 0);
    let before = core.snapshot();
    let strokes = |document: &DocumentSnapshot| document.scene.tiles().iter().map(|t| t.strokes.len()).sum::<usize>();
    assert_eq!(strokes(&before), 10_000);
    assert!(before.scene.tiles().len() >= 20, "{} tiles", before.scene.tiles().len());

    gesture(&mut core, &[[480.0, 390.0], [500.0, 400.0], [520.0, 410.0]]);
    let drawn = core.snapshot();
    assert_eq!(unshared(&before.scene, &drawn.scene).len(), 1, "one stroke copies one tile");
    assert_eq!(strokes(&drawn), 10_001);

    core.undo();
    let undone = core.snapshot();
    assert_eq!(unshared(&drawn.scene, &undone.scene), unshared(&before.scene, &drawn.scene),
        "undo copies only the tile it changes");
    assert_eq!((strokes(&before), strokes(&drawn), strokes(&undone)), (10_000, 10_001, 10_000),
        "edits never reach an older snapshot");
}

#[test]
fn undo_and_redo_of_a_drag_publish_new_revisions_and_resend_every_touched_tile() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    for (i, [x, y]) in [[100.0, 100.0], [700.0, 100.0], [100.0, 650.0], [700.0, 650.0]].into_iter().enumerate() {
        core.pointer_down(i as u64, x, y, None, 0);
        core.pointer_move(i as u64, x + 150.0, y + 20.0, None, 4_000);
        core.pointer_up(i as u64, 8_000);
        core.infinite_scene_mut().start_fresh_tile();
    }
    core.set_tool(Tool::Select);
    lasso(&mut core, 50.0, 50.0, 950.0, 750.0);
    let touched: BTreeSet<usize> = core.interaction.select.strokes().iter().map(|&(tile, _)| tile).collect();
    assert!(touched.len() >= 4, "the selection spans {touched:?}");
    let revisions = |document: &DocumentSnapshot| -> Vec<TileRevision> {
        touched.iter().map(|&i| document.scene.tiles()[i].revision).collect()
    };
    let grew = |old: &DocumentSnapshot, new: &DocumentSnapshot| {
        new.revision > old.revision && revisions(old).iter().zip(revisions(new)).all(|(old, new)| new > *old)
    };
    let resent = |core: &mut Canvas| {
        let frame = core.frame(W, H, 0);
        touched.iter().all(|&i| frame.tiles.iter().any(|t| t.id == i as u64 && t.changed_mesh.is_some()))
    };
    core.frame(W, H, 0);
    let before = core.snapshot();

    gesture(&mut core, &[[500.0, 400.0], [520.0, 430.0], [540.0, 460.0]]);
    core.frame(W, H, 0);
    let dragged = core.snapshot();
    assert!(grew(&before, &dragged));

    core.undo();
    let undone = core.snapshot();
    assert!(grew(&dragged, &undone), "undo publishes new revisions");
    assert!(touched.iter().all(|&i| !Arc::ptr_eq(&undone.scene.tiles()[i], &before.scene.tiles()[i])),
        "undo never brings back an old snapshot's tile");
    assert_eq!(crate::scene::ink(&undone.scene), crate::scene::ink(&before.scene));
    assert!(resent(&mut core), "the frame after undo sends new content for every touched tile");

    core.redo();
    let redone = core.snapshot();
    assert!(grew(&undone, &redone), "redo publishes new revisions");
    assert_eq!(crate::scene::ink(&redone.scene), crate::scene::ink(&dragged.scene));
    assert!(resent(&mut core), "the frame after redo sends new content for every touched tile");

    let saved = core.save_document(&ID).unwrap();
    core.open_document(&saved).unwrap();
    let loaded = core.snapshot();
    assert!(grew(&redone, &loaded), "a load publishes new revisions");
}

#[test]
fn a_save_in_progress_writes_its_snapshot_while_edits_continue() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    for y in [300.0, 400.0, 500.0] { gesture(&mut core, &[[400.0, y], [500.0, y], [600.0, y]]); }
    let expected = core.save_document(&ID).unwrap();
    let (document, camera) = (core.snapshot(), core.view.camera.clone());

    gesture(&mut core, &[[400.0, 600.0], [600.0, 650.0]]);
    core.set_tool(Tool::EraseStroke);
    gesture(&mut core, &[[500.0, 280.0], [500.0, 520.0]]);
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    gesture(&mut core, &[[500.0, 400.0], [500.0, 450.0]]);
    core.undo();
    core.pan(40.0, 30.0);
    assert_ne!(core.save_document(&ID).unwrap(), expected, "the live document moved on");

    assert_eq!(canvas_format::serialize(&document, &camera, &ID).unwrap(), expected,
        "the save writes the snapshot taken when it started");
    assert!(core.snapshot().revision > document.revision);
}

#[test]
fn snapshots_saves_and_exports_share_image_bytes() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
    let item = images::intake::parse(png, None, String::new(), None).unwrap().item.unwrap().into();
    let ticket = core.begin_add_images(AddAt::Center);
    assert_eq!(core.add_images(&ticket, &[item]).added.len(), 1);
    let live = core.document.assets[0].bytes.clone();

    let first = core.snapshot();
    gesture(&mut core, &[[100.0, 100.0], [200.0, 120.0]]);
    let second = core.snapshot();
    let export = core.export_snapshot(W, H);
    for shared in [&first.assets[0].bytes, &second.assets[0].bytes, &export.0.document.assets[0].bytes] {
        assert!(Arc::ptr_eq(shared, &live), "a snapshot shares the image bytes");
    }
    let geometry = canvas_export::geometry(&export.0, crate::export::ExportRange::Screen, None, None,
        crate::export::ExportUnit::Px);
    assert_eq!(geometry.images[0].bytes.as_ptr(), live.as_ptr(), "export geometry shares the image bytes");
    let bridged = crate::export::ExportGeometry::from(geometry);
    assert_eq!(bridged.images[0].bytes, *live, "the bridge gets a copy of the bytes");

    let saved = core.save_document(&ID).unwrap();
    assert!(Arc::ptr_eq(&core.document.assets[0].bytes, &live), "a save leaves the image bytes shared");
    let mut reopened = Canvas::default();
    reopened.open_document(&saved).unwrap();
    assert_eq!(*reopened.snapshot().assets[0].bytes, *live);
}
