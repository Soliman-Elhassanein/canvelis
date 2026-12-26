use std::sync::Arc;
use super::*;
use super::selection_tests::{gesture, H, W};
use crate::frames::Canvas;

fn line_points(a: [f64; 2], b: [f64; 2], steps: usize) -> Vec<[f64; 2]> {
    (0..steps)
        .map(|i| {
            let t = i as f64 / (steps - 1) as f64;
            [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]
        })
        .collect()
}

fn draw_stroke(core: &mut Canvas, pts: &[[f64; 2]]) {
    core.set_tool(Tool::Draw);
    gesture(core, pts);
}

fn all_strokes(scene: &canvas_model::scene::Scene) -> Vec<&canvas_model::scene::TileStroke> {
    let mut out = Vec::new();
    for tile in scene.tiles() {
        for stroke in &tile.strokes {
            out.push(stroke);
        }
    }
    out
}

#[test]
fn persistent_affine_duplicate_preserves_shared_root_across_transforms_and_release() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let s1 = line_points([200.0, 220.0], [320.0, 220.0], 16);
    let s2 = line_points([220.0, 260.0], [300.0, 340.0], 16);
    draw_stroke(&mut core, &s1);
    draw_stroke(&mut core, &s2);
    core.frame(W, H, 0);

    let orig_roots: Vec<_> = all_strokes(core.infinite_scene())
        .into_iter()
        .map(|s| Arc::clone(s.shared_points().root()))
        .collect();
    assert_eq!(orig_roots.len(), 2);

    core.set_tool(Tool::Select);
    core.set_select_mode(SelectMode::Rectangle);
    gesture(&mut core, &[[180.0, 200.0], [340.0, 360.0]]);
    assert_eq!(core.selection_count(), 2);

    core.clone_selection();
    assert_eq!(core.selection_count(), 2);
    let pivot = [400.0, 300.0];
    let transforms: [([f64; 4], [f64; 2]); 6] = [
        ([1.0, 0.0, 0.0, 1.0], [45.0, -20.0]),
        ([0.4f64.cos(), -0.4f64.sin(), 0.4f64.sin(), 0.4f64.cos()], [0.0, 0.0]),
        ([1.25, 0.0, 0.0, 1.25], [0.0, 0.0]),
        ([0.6, 0.0, 0.0, 1.35], [0.0, 0.0]),
        ([-1.0, 0.0, 0.0, 1.0], [0.0, 0.0]),
        ([1.0, 0.3, -0.15, 1.0], [12.0, 8.0]),
    ];
    for (linear, d) in transforms {
        core.transform_selection_affine(pivot, linear, d);
    }
    for _ in 0..8 {
        core.transform_selection_affine(pivot, [1.02, 0.05, -0.02, 0.98], [3.0, -1.5]);
    }
    core.frame(W, H, 0);
    core.clear_selection();
    core.frame(W, H, 0);

    let strokes = all_strokes(core.infinite_scene());
    assert_eq!(strokes.len(), 4);
    let copies: Vec<_> = strokes.iter().filter(|s| s.shared_points().is_lazy_shared()).collect();
    assert_eq!(copies.len(), 2);
    for (copy, orig_root) in copies.iter().zip(orig_roots.iter()) {
        assert!(Arc::ptr_eq(copy.shared_points().root(), orig_root));
    }
}

#[test]
fn left_edge_squeeze_with_right_edge_fixed_rotate_release_and_partial_edit() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    let s1 = line_points([140.0, 200.0], [260.0, 200.0], 16);
    let s2 = line_points([140.0, 320.0], [260.0, 320.0], 16);
    draw_stroke(&mut core, &s1);
    draw_stroke(&mut core, &s2);
    core.frame(W, H, 0);

    let orig_ink_before = crate::scene::ink(core.infinite_scene());
    let orig_roots: Vec<_> = all_strokes(core.infinite_scene())
        .into_iter()
        .map(|s| Arc::clone(s.shared_points().root()))
        .collect();
    assert_eq!(orig_roots.len(), 2);

    core.set_tool(Tool::Select);
    core.set_select_mode(SelectMode::Rectangle);
    gesture(&mut core, &[[120.0, 180.0], [280.0, 340.0]]);
    assert_eq!(core.selection_count(), 2);

    core.clone_selection();
    assert_eq!(core.selection_count(), 2);
    core.transform_selection_affine([0.0, 0.0], [1.0, 0.0, 0.0, 1.0], [260.0, 0.0]);
    let box_before_squeeze = core.infinite_scene().screen_bounds(
        &core.view.camera,
        [W, H],
        core.interaction.select.strokes(),
    );

    let right_edge = box_before_squeeze[2];
    let mid_y = (box_before_squeeze[1] + box_before_squeeze[3]) * 0.5;
    core.transform_selection_affine([right_edge, mid_y], [0.5, 0.0, 0.0, 1.0], [0.0, 0.0]);
    let box_after_squeeze = core.infinite_scene().screen_bounds(
        &core.view.camera,
        [W, H],
        core.interaction.select.strokes(),
    );
    assert!(
        (box_after_squeeze[2] - right_edge).abs() < 1.0,
        "before={box_before_squeeze:?} after={box_after_squeeze:?} right_edge={right_edge}"
    );
    let expected_left = (box_before_squeeze[0] + right_edge) * 0.5;
    assert!(
        (box_after_squeeze[0] - expected_left).abs() < 1.0,
        "before={box_before_squeeze:?} after={box_after_squeeze:?} expected_left={expected_left}"
    );

    let rot_pivot = [
        (box_after_squeeze[0] + box_after_squeeze[2]) * 0.5,
        (box_after_squeeze[1] + box_after_squeeze[3]) * 0.5,
    ];
    let theta = 0.45f64;
    core.transform_selection_affine(
        rot_pivot,
        [theta.cos(), -theta.sin(), theta.sin(), theta.cos()],
        [0.0, 0.0],
    );
    let (box_after_rot, _) = core.selection_box().expect("rotated box");
    let after_rot_frame = core.frame(W, H, 0);
    assert!(!after_rot_frame.tiles.is_empty());

    core.clear_selection();
    core.frame(W, H, 0);

    let after_release_strokes = all_strokes(core.infinite_scene());
    assert_eq!(after_release_strokes.len(), 4);
    assert!(Arc::ptr_eq(after_release_strokes[2].shared_points().root(), &orig_roots[0]));
    assert!(Arc::ptr_eq(after_release_strokes[3].shared_points().root(), &orig_roots[1]));
    assert!(after_release_strokes[2].shared_points().is_lazy_shared());
    assert!(after_release_strokes[3].shared_points().is_lazy_shared());

    let cam = &core.view.camera;
    let bounds = core
        .infinite_scene()
        .content_bounds(&cam.pos, cam.view_level, cam.zoom)
        .expect("scene bounds");
    assert!(bounds[2] > bounds[0] + 200.0);

    core.set_tool(Tool::Select);
    core.set_select_mode(SelectMode::Rectangle);
    gesture(
        &mut core,
        &[[box_after_rot[0] - 4.0, box_after_rot[1] - 4.0], [box_after_rot[2] + 4.0, box_after_rot[3] + 4.0]],
    );
    assert_eq!(core.selection_count(), 2);
    core.clear_selection();

    let copy_a_pts: Vec<_> = {
        let s = all_strokes(core.infinite_scene())[2];
        let tile = &core.infinite_scene().tiles()[1];
        let cam = &core.view.camera;
        let [ox, oy] = cam.canvas_to_screen(&tile.origin, W, H);
        let scale = cam.zoom * 2.0f64.powi((cam.view_level - tile.origin.level) as i32);
        s.iter_points()
            .map(|p| [ox + f64::from(s.offset[0] + p.x) * scale, oy + f64::from(s.offset[1] + p.y) * scale])
            .collect()
    };
    let mid_pt = copy_a_pts[copy_a_pts.len() / 2];

    core.set_tool(Tool::ErasePart);
    gesture(
        &mut core,
        &[[mid_pt[0], mid_pt[1] - 25.0], [mid_pt[0], mid_pt[1] + 25.0]],
    );
    core.frame(W, H, 0);

    let after_edit = all_strokes(core.infinite_scene());
    assert!(after_edit.len() >= 4);
    assert_eq!(crate::scene::ink(core.infinite_scene())[..2], orig_ink_before[..2]);
    let shared_b_count = after_edit
        .iter()
        .filter(|s| s.shared_points().is_lazy_shared() && Arc::ptr_eq(s.shared_points().root(), &orig_roots[1]))
        .count();
    assert_eq!(shared_b_count, 1);
    let shared_a_count = after_edit
        .iter()
        .filter(|s| s.shared_points().is_lazy_shared() && Arc::ptr_eq(s.shared_points().root(), &orig_roots[0]))
        .count();
    assert_eq!(shared_a_count, 0);

    let edited_ink = crate::scene::ink(core.infinite_scene());
    let saved = core.save_document(&[9; 16]).expect("save document");
    let export_before = canvas_export::geometry(
        &core.export_snapshot(W, H).0,
        crate::export::ExportRange::Screen,
        None,
        None,
        crate::export::ExportUnit::Px,
    );
    assert!(!export_before.pages.is_empty());

    let mut reopened = Canvas::default();
    reopened.open_document(&saved).expect("reopen document");
    reopened.frame(W, H, 0);
    let reopened_ink = crate::scene::ink(reopened.infinite_scene());
    assert_eq!(reopened_ink.len(), edited_ink.len());
    let export_after = canvas_export::geometry(
        &reopened.export_snapshot(W, H).0,
        crate::export::ExportRange::Screen,
        None,
        None,
        crate::export::ExportUnit::Px,
    );
    assert_eq!(export_before.pages.len(), export_after.pages.len());
    assert_eq!(export_before.pages[0].strokes.len(), export_after.pages[0].strokes.len());

    core.undo();
    let after_undo_edit = all_strokes(core.infinite_scene());
    assert_eq!(after_undo_edit.len(), 4);
    assert!(Arc::ptr_eq(after_undo_edit[2].shared_points().root(), &orig_roots[0]));
    assert!(Arc::ptr_eq(after_undo_edit[3].shared_points().root(), &orig_roots[1]));

    core.redo();
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), edited_ink.len());
}

#[test]
fn short_strokes_and_read_duplicates_keep_shared_roots_through_affines_release_and_undo() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    draw_stroke(&mut core, &[[150.0, 150.0]]);
    draw_stroke(&mut core, &[[170.0, 170.0], [210.0, 170.0]]);
    draw_stroke(&mut core, &[[170.0, 210.0], [200.0, 220.0], [230.0, 210.0]]);
    let long = line_points([170.0, 260.0], [310.0, 260.0], 24);
    draw_stroke(&mut core, &long);
    core.frame(W, H, 0);

    let orig_roots: Vec<_> = all_strokes(core.infinite_scene())
        .into_iter()
        .map(|s| Arc::clone(s.shared_points().root()))
        .collect();
    assert_eq!(orig_roots.len(), 4);

    core.set_tool(Tool::Select);
    core.set_select_mode(SelectMode::Rectangle);
    gesture(&mut core, &[[130.0, 130.0], [330.0, 290.0]]);
    assert_eq!(core.selection_count(), 4);

    core.clone_selection();
    assert_eq!(core.selection_count(), 4);
    for s in all_strokes(core.infinite_scene()).into_iter().skip(4) {
        let _ = s.points();
    }
    core.transform_selection_affine([250.0, 220.0], [0.7, 0.2, -0.1, 1.3], [80.0, 20.0]);
    core.clear_selection();
    core.frame(W, H, 0);

    let strokes = all_strokes(core.infinite_scene());
    assert_eq!(strokes.len(), 8);
    for (copy, orig_root) in strokes[4..8].iter().zip(orig_roots.iter()) {
        assert!(Arc::ptr_eq(copy.shared_points().root(), orig_root));
    }

    core.set_tool(Tool::Select);
    core.set_select_mode(SelectMode::Rectangle);
    gesture(&mut core, &[[180.0, 100.0], [520.0, 420.0]]);
    let picked = core.selection_count();
    assert!(picked >= 4);
    core.transform_selection_affine([320.0, 240.0], [1.0, 0.0, 0.0, 1.0], [30.0, -15.0]);
    core.clear_selection();

    core.undo();
    let after_undo = all_strokes(core.infinite_scene());
    assert_eq!(after_undo.len(), 8);
    for (copy, orig_root) in after_undo[4..8].iter().zip(orig_roots.iter()) {
        assert!(Arc::ptr_eq(copy.shared_points().root(), orig_root));
    }
}

#[test]
fn opt_in_retained_tile_handoff_skips_mesh_resend_when_acked_and_resends_on_any_invalidation() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    for i in 0..80 {
        let y = 120.0 + (i as f64) * 3.0;
        draw_stroke(&mut core, &[[140.0, y], [240.0, y]]);
    }
    core.frame(W, H, 0);

    core.set_tool(Tool::Select);
    core.set_select_mode(SelectMode::Rectangle);
    gesture(&mut core, &[[120.0, 100.0], [260.0, 400.0]]);
    assert_eq!(core.selection_count(), 80);

    core.clone_selection();
    let after_clone = core.frame(W, H, 0);
    let acks: Vec<(u64, u64)> = after_clone
        .tiles
        .iter()
        .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
        .collect();
    assert!(!acks.is_empty());

    let (b, _) = core.selection_box().expect("cloned box");
    let c = [(b[0] + b[2]) * 0.5, (b[1] + b[3]) * 0.5];

    core.acknowledge_retained_tiles(&acks);
    gesture(&mut core, &[c, [c[0] + 60.0, c[1] + 20.0]]);
    let retained_drop = core.frame(W, H, 0);
    assert!(retained_drop.tiles.iter().all(|t| t.changed_mesh.is_none()));
    assert!(retained_drop.tiles.iter().all(|t| t.content_generation.is_some()));

    let stale: Vec<(u64, u64)> = acks.iter().map(|&(id, g)| (id, g + 9999)).collect();
    core.acknowledge_retained_tiles(&stale);
    gesture(&mut core, &[[c[0] + 60.0, c[1] + 20.0], [c[0] + 100.0, c[1] + 40.0]]);
    let stale_drop = core.frame(W, H, 0);
    assert!(stale_drop.tiles.iter().any(|t| t.changed_mesh.is_some()));

    let fresh_acks: Vec<(u64, u64)> = stale_drop
        .tiles
        .iter()
        .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
        .collect();
    core.acknowledge_retained_tiles(&fresh_acks);
    core.transform_selection_affine([c[0] + 100.0, c[1] + 40.0], [0.5, 0.0, 0.0, 1.0], [0.0, 0.0]);
    let squeezed = core.frame(W, H, 0);
    assert!(squeezed.tiles.iter().any(|t| t.changed_mesh.is_some()));

    core.undo();
    let undo_squeeze = core.frame(W, H, 0);
    assert!(undo_squeeze.tiles.iter().any(|t| t.changed_mesh.is_some()));

    let post_undo_acks: Vec<(u64, u64)> = undo_squeeze
        .tiles
        .iter()
        .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
        .collect();
    core.acknowledge_retained_tiles(&post_undo_acks);
    core.undo();
    let retained_undo = core.frame(W, H, 0);
    assert!(retained_undo.tiles.iter().all(|t| t.changed_mesh.is_none()));

    core.redo();
    let retained_redo = core.frame(W, H, 0);
    assert!(retained_redo.tiles.iter().all(|t| t.changed_mesh.is_none()));

    core.acknowledge_retained_tiles(&[]);
    core.invalidate_tiles();
    let invalidated = core.frame(W, H, 0);
    assert!(invalidated.tiles.iter().any(|t| t.changed_mesh.is_some()));
}

#[test]
fn retained_handoff_transfer_bytes_legacy_cancel_partial_and_export_parity() {
    fn mesh_bytes(frame: &FrameOut) -> (usize, usize) {
        let mut count = 0usize;
        let mut bytes = 0usize;
        for t in &frame.tiles {
            if let Some(m) = &t.changed_mesh {
                count += 1;
                bytes += m.vertices.len() * 4
                    + m.indices.len() * 4
                    + m.outline_points.len() * 4
                    + m.outline_counts.len() * 4;
            }
        }
        (count, bytes)
    }

    let mut core = Canvas::default();
    core.frame(W, H, 0);
    for i in 0..80 {
        let y = 120.0 + (i as f64) * 3.0;
        draw_stroke(&mut core, &[[140.0, y], [240.0, y]]);
    }
    core.frame(W, H, 0);

    core.set_tool(Tool::Select);
    core.set_select_mode(SelectMode::Rectangle);
    gesture(&mut core, &[[120.0, 100.0], [260.0, 400.0]]);
    assert_eq!(core.selection_count(), 80);

    core.clone_selection();
    let after_clone = core.frame(W, H, 0);
    let (clone_meshes, clone_bytes) = mesh_bytes(&after_clone);
    assert!(clone_meshes > 0 && clone_bytes > 0);

    let (b, _) = core.selection_box().expect("cloned box");
    let c = [(b[0] + b[2]) * 0.5, (b[1] + b[3]) * 0.5];
    gesture(&mut core, &[c, [c[0] + 40.0, c[1] + 10.0]]);
    let legacy_drop = core.frame(W, H, 0);
    let (legacy_meshes, legacy_bytes) = mesh_bytes(&legacy_drop);
    assert!(legacy_meshes > 0 && legacy_bytes > 0);

    let acks: Vec<(u64, u64)> = legacy_drop
        .tiles
        .iter()
        .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
        .collect();
    core.acknowledge_retained_tiles(&acks);
    let (b2, _) = core.selection_box().expect("moved box");
    let c2 = [(b2[0] + b2[2]) * 0.5, (b2[1] + b2[3]) * 0.5];
    gesture(&mut core, &[c2, [c2[0] + 50.0, c2[1] + 25.0]]);
    let fast_drop = core.frame(W, H, 0);
    assert_eq!(mesh_bytes(&fast_drop), (0, 0));

    let saved = core.save_document(&[9; 16]).expect("save");
    let mut reopened = Canvas::default();
    reopened.open_document(&saved).expect("reopen");
    let reopened_frame = reopened.frame(W, H, 0);
    assert_eq!(reopened_frame.tiles.len(), fast_drop.tiles.len());

    selection_tests::pull(&mut core, Corner::Size, [-40.0, 40.0]);
    let resized = core.frame(W, H, 0);
    assert!(mesh_bytes(&resized).0 > 0);

    let (b4, _) = core.selection_box().expect("box before rotate");
    let top = [(b4[0] + b4[2]) * 0.5, b4[1] - 40.0];
    let acks_rot: Vec<(u64, u64)> = resized
        .tiles
        .iter()
        .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
        .collect();
    core.acknowledge_retained_tiles(&acks_rot);
    core.pointer_down(91, top[0], top[1], None, 10_030_000);
    core.pointer_move(91, top[0] + 50.0, top[1] + 20.0, None, 10_040_000);
    core.pointer_up(91, 10_050_000);
    let rotated = core.frame(W, H, 0);
    assert!(mesh_bytes(&rotated).0 > 0);

    core.clear_selection();
    gesture(&mut core, &[[120.0, 100.0], [260.0, 140.0]]);
    assert!(core.selection_count() > 0 && core.selection_count() < 80);
    let (bp, _) = core.selection_box().expect("partial box");
    let cp = [(bp[0] + bp[2]) * 0.5, (bp[1] + bp[3]) * 0.5];
    gesture(&mut core, &[cp, [cp[0] + 20.0, cp[1] + 10.0]]);
    let partial_drop = core.frame(W, H, 0);
    assert!(mesh_bytes(&partial_drop).0 > 0);

    core.set_paper(
        PaperSpecOut {
            pattern: PaperPattern::Blank,
            paper_color: 0xff111111,
            base_pattern: PaperPattern::Blank,
            spacing_mm: 8.0,
            margin_enabled: false,
            margin_mm: 20.0,
            line_color: 0xff333333,
            image_asset_id: None,
            image_cover_fit: false,
        },
        true,
    );
    let paper_changed = core.frame(W, H, 0);
    assert!(mesh_bytes(&paper_changed).0 > 0);
}
