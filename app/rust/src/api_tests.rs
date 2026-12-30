use super::*;
use std::collections::HashMap;
use canvas_editor::embeds::images::IntakeItem;
use canvas_editor::{Clip, ClipContent, Selecting, ERASER_RADIUS_PX, ROTATE_HANDLE_PX};
use canvas_model::asset::ImageMime;
use canvas_model::coords::Camera;
use canvas_model::embed::{EmbedPlace, MAX_EMBEDS};
use canvas_model::exact::covered;
use canvas_model::scene::Scene;
use canvas_model::stroke::{BrushKind, Stroke, StrokeStyle, PEN_WIDTH_PX};
use crate::frames::Canvas;
use crate::stroke::Mesh;
use sha2::{Digest, Sha256};

fn drawn(tiles: &[VisibleTile], cache: &mut HashMap<u64, Mesh>) -> Vec<[[f64; 2]; 3]> {
    for tile in tiles {
        if let Some(mesh) = &tile.changed_mesh { cache.insert(tile.id, mesh.clone()); }
    }
    tiles.iter().flat_map(|tile| {
        let t = tile.transform;
        let t = canvas_render::Transform { scale: t.scale, translate_x: t.translate_x, translate_y: t.translate_y };
        canvas_mesh::triangles(&cache[&tile.id], t).collect::<Vec<_>>()
    }).collect()
}

fn selection_canvas(with_ink: bool) -> Canvas {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 0);
    let bytes = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
    let item = IntakeItem {
        bytes: bytes.as_slice().into(), mime: ImageMime::Png, width_px: 64, height_px: 48,
        name: "picture".into(), sha256: Sha256::digest(bytes).into(),
    };
    let ticket = core.begin_add_images(AddAt::Center);
    assert_eq!(core.add_images(&ticket, &[item]).added, [1]);
    if with_ink {
        selection_tests::gesture(&mut core, &[[480.0, 400.0], [520.0, 400.0]]);
    }
    core.set_tool(Tool::Select);
    core
}

fn select_picture_and_ink(core: &mut Canvas) {
    selection_tests::lasso(core, 430.0, 340.0, 570.0, 460.0);
    assert_eq!(core.selection_count(), 2);
}

fn near_screen(actual: [f64; 4], expected: [f64; 4]) {
    assert!(actual.into_iter().zip(expected).all(|(a, b)| (a - b).abs() < 0.01),
        "{actual:?} != {expected:?}");
}

#[test]
fn lasso_and_rectangle_select_at_half_the_picture_area() {
    for mode in [SelectMode::Lasso, SelectMode::Rectangle] {
        let mut core = selection_canvas(false);
        core.set_select_mode(mode);
        let history = core.history.undo.len();
        for (right, count) in [(499.0, 0), (500.0, 1), (501.0, 1)] {
            core.clear_selection();
            if mode == SelectMode::Lasso {
                selection_tests::lasso(&mut core, 460.0, 370.0, right, 430.0);
            } else {
                selection_tests::gesture(&mut core, &[[460.0, 370.0], [right, 430.0]]);
            }
            assert_eq!(core.selection_count(), count);
        }
        assert_eq!(core.history.undo.len(), history);
    }
}

#[test]
fn a_mixed_drag_lifts_the_sent_ink_tile_while_the_picture_frame_follows() {
    let mut core = selection_canvas(true);
    select_picture_and_ink(&mut core);
    let shown = core.frame(1000.0, 800.0, 0);
    let rect = shown.pinned_embeds[0].rect.clone();
    core.pointer_down(9, 500.0, 400.0, None, 0);
    core.pointer_move(9, 500.0, 430.0, None, 4_000);
    let frame = core.frame(1000.0, 800.0, 0);
    let selection = frame.selection.unwrap();
    assert!(selection.mesh.is_none() && selection.has_embed && selection.has_ink);
    assert_eq!(selection.lifted.unwrap().iter().map(|t| t.id).collect::<Vec<_>>(), [0]);
    assert!(frame.tiles.is_empty(), "the lifted ink leaves the committed tiles");
    let dragged = &frame.pinned_embeds[0].rect;
    assert_eq!((dragged[0], dragged[1] - 30.0, dragged[2], dragged[3]), (rect[0], rect[1], rect[2], rect[3]));
    core.pointer_up(9, 8_000);
    let dropped = core.frame(1000.0, 800.0, 0);
    assert!(dropped.tiles.iter().any(|t| t.id == 0 && t.changed_mesh.is_some()), "a drop resends the moved ink");
    let landed = &dropped.pinned_embeds[0].rect;
    assert!((landed[1] - rect[1] - 30.0).abs() < 0.01 && landed[0] == rect[0], "{landed:?} from {rect:?}");
}

#[test]
fn the_bounds_sent_with_a_tile_hold_all_of_its_ink() {
    for (width, zoom) in [(0.5, 0.3), (3.0, 1.0), (40.0, 1.0), (40.0, 6.0), (8.0, 900.0)] {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 0);
        core.set_pen_style(0xFF00_0000, width);
        for (id, turn) in [(1, 0.4), (2, 1.3), (3, 2.8)] {
            let at = |i: i32| [300.0 + 60.0 * f64::from(i) * f64::cos(turn / 2.0), 400.0 + 90.0 * f64::sin(turn * f64::from(i))];
            core.pointer_down(id, at(0)[0], at(0)[1], Some(0.2), 0);
            for i in 1..8 {
                core.pointer_move(id, at(i)[0], at(i)[1], Some(0.2 + 0.1 * i as f32), i as u64 * 8_000);
            }
            core.pointer_up(id, 80_000);
        }
        core.zoom_at(420.0, 430.0, zoom);
        let mut points = 0;
        for tile in core.frame(1000.0, 800.0, 0).tiles {
            let mesh = tile.changed_mesh.expect("a tile zoomed to is sent anew");
            for point in mesh.outline_points.chunks(2).chain(mesh.vertices.chunks(2)) {
                points += 1;
                let x = point[0] * tile.transform.scale + tile.transform.translate_x;
                let y = point[1] * tile.transform.scale + tile.transform.translate_y;
                let past = (tile.bounds[0] - x).max(tile.bounds[1] - y).max(x - tile.bounds[2]).max(y - tile.bounds[3]);
                assert!(past < 0.5, "{past} px past the bounds, width {width}, zoom {zoom}");
            }
        }
        assert!(points > 0, "width {width}, zoom {zoom}");
    }
}

#[test]
fn mixed_drag_resize_nudge_and_restyle_use_joint_history() {
    let mut core = selection_canvas(true);
    select_picture_and_ink(&mut core);
    let original_embed = core.infinite_scene().embeds[0].clone();
    let original_ink = crate::scene::ink(core.infinite_scene());
    let ink_bounds = |core: &Canvas| core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, core.interaction.select.strokes());
    let original_ink_bounds = ink_bounds(&core);
    let history = core.history.undo.len();
    let original_bounds = [468.0, 376.0, 532.0, 424.0];

    core.transform_selection([500.0, 400.0], 1.0, 0.5, [0.0; 2]);
    assert_eq!(core.history.undo.len(), history, "rotation refuses the whole mixed selection");
    assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);
    near_screen(core.selection_box().unwrap().0, original_bounds);
    let rotate = [500.0, original_bounds[1] - ROTATE_HANDLE_PX];
    core.start_select(9, rotate);
    assert!(matches!(core.interaction.select.gesture(), Some(Selecting::Lasso { .. })));
    core.cancel_stroke();
    selection_tests::gesture(&mut core, &[[500.0, 400.0], [520.0, 435.0]]);
    near_screen(core.selection_box().unwrap().0, [488.0, 411.0, 552.0, 459.0]);
    near_screen(ink_bounds(&core), [
        original_ink_bounds[0] + 20.0, original_ink_bounds[1] + 35.0,
        original_ink_bounds[2] + 20.0, original_ink_bounds[3] + 35.0,
    ]);
    core.nudge_selection(1.0, -10.0);
    near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 553.0, 449.0]);
    let nudged_ink = ink_bounds(&core);
    core.start_pull(9, [550.0, 445.0], Corner::Shape);
    assert!(core.interaction().drag.is_none(), "ink with an image has no shape corner");
    near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 553.0, 449.0]);
    selection_tests::pull(&mut core, Corner::Size, [-64.0, 48.0]);
    near_screen(ink_bounds(&core), std::array::from_fn(|i| {
        let anchor = [553.0, 401.0][i % 2];
        anchor + (nudged_ink[i] - anchor) * 2.0
    }));
    near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 553.0, 497.0]);
    core.resize_selection_step(10.0);
    near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 563.0, 504.5]);
    core.resize_selection_step(-10.0);
    near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 553.0, 497.0]);
    let moved_embed = core.infinite_scene().embeds[0].clone();
    let moved_ink = crate::scene::ink(core.infinite_scene());
    core.restyle_selection(false, Some(0xAA5500), Some(6.0), false);
    assert_ne!(crate::scene::ink(core.infinite_scene()), moved_ink);
    assert_eq!(core.infinite_scene().embeds[0], moved_embed);
    core.resize_selection_step(-200.0);
    near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 429.0, 404.0]);
    assert_eq!(core.history.undo.len(), history + 7);
    core.undo();
    assert_eq!(core.infinite_scene().embeds[0], moved_embed);
    core.undo();
    assert_eq!(crate::scene::ink(core.infinite_scene()), moved_ink);
    for _ in 0..5 { core.undo(); }
    assert_eq!(core.infinite_scene().embeds[0], original_embed);
    assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);
}

#[test]
fn mixed_clone_cut_delete_and_cross_canvas_paste_undo_together() {
    let mut core = selection_canvas(true);
    select_picture_and_ink(&mut core);
    let original_embed = core.infinite_scene().embeds[0].clone();
    let original_ink = crate::scene::ink(core.infinite_scene());
    let history = core.history.undo.len();
    core.clone_selection();
    assert_eq!(core.selection_count(), 2);
    assert_eq!(core.infinite_scene().embeds.len(), 2);
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 2);
    near_screen(core.selection_box().unwrap().0, [492.0, 400.0, 556.0, 448.0]);
    assert_eq!(core.document.assets.len(), 1, "clone shares the image asset");
    assert!(!core.can_paste());
    assert_eq!(core.history.undo.len(), history + 1);
    core.undo();
    assert_eq!(core.selection_count(), 0);
    assert_eq!(core.infinite_scene().embeds.as_slice(), std::slice::from_ref(&original_embed));
    assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);

    select_picture_and_ink(&mut core);
    assert!(core.copy_selection());
    assert_eq!(core.history.undo.len(), history);
    assert_eq!(core.clipboard.len(), 2);
    core.cut_selection();
    assert_eq!(core.history.undo.len(), history + 1);
    assert!(core.infinite_scene().embeds.is_empty());
    assert!(crate::scene::ink(core.infinite_scene()).is_empty());
    core.undo();
    assert_eq!(core.infinite_scene().embeds, [original_embed]);
    assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);
    assert!(!core.copy_selection());
    assert!(core.can_paste());

    select_picture_and_ink(&mut core);
    core.copy_selection();
    let destination = Canvas::default().save_document(&[2; 16]).unwrap();
    core.open_document(&destination).unwrap();
    core.frame(1000.0, 800.0, 0);
    assert!(core.document.assets.is_empty(), "the source asset table was destroyed");
    core.paste(200.0, 300.0);
    assert_eq!(core.selection_count(), 2);
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1);
    assert_eq!(core.infinite_scene().embeds.len(), 1);
    let pasted = core.infinite_scene().embeds[0].clone();
    let frame = core.frame(1000.0, 800.0, 0);
    assert!(frame.floating_embeds.is_empty());
    assert_eq!(frame.pinned_embeds[0].rect, [200.0, 300.0, 64.0, 48.0]);
    let Clip::Embed { content: ClipContent::Image(Some(item)), .. } = &core.clipboard[0] else { panic!("image clipboard"); };
    assert!(std::sync::Arc::ptr_eq(&core.document.assets[0].bytes, &item.bytes));
    assert_eq!(core.history.undo.len(), 1);
    core.delete_selection();
    assert_eq!(core.history.undo.len(), 2);
    assert!(core.infinite_scene().embeds.is_empty());
    assert!(crate::scene::ink(core.infinite_scene()).is_empty());
    core.undo();
    assert_eq!(core.infinite_scene().embeds, [pasted]);
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1);
    core.undo();
    assert!(core.infinite_scene().embeds.is_empty());
    assert!(crate::scene::ink(core.infinite_scene()).is_empty());
}

#[test]
fn a_mixed_clone_at_the_embed_limit_leaves_the_whole_selection_unchanged() {
    let mut core = selection_canvas(true);
    select_picture_and_ink(&mut core);
    assert!(core.float_embed(1));
    for id in 1..MAX_EMBEDS as u32 {
        assert_eq!(core.clone_embed(id), Some(id + 1));
    }
    let rect = [468.0, 376.0, 64.0, 48.0];
    assert!(core.pin_embed(1, rect, None));
    core.clear_selection();
    select_picture_and_ink(&mut core);
    let history = core.history.undo.len();
    let original = crate::scene::ink(core.infinite_scene());
    core.clone_selection();
    assert_eq!(core.history.undo.len(), history);
    assert_eq!(core.selection_count(), 2);
    assert_eq!(crate::scene::ink(core.infinite_scene()), original);
    assert_eq!(core.infinite_scene().embeds.len(), 1);
    assert_eq!(core.clone_embed(2), None);
}

#[test]
fn floating_clone_and_delete_preserve_mode_and_geometry_through_undo() {
    let mut core = selection_canvas(false);
    assert!(core.float_embed(1));
    let original = core.document.floating_embeds[0].clone();
    let history = core.history.undo.len();
    let copy = core.clone_embed(1).unwrap();
    assert_ne!(copy, original.id);
    assert_eq!(core.document.floating_embeds[0], original);
    assert_eq!(core.document.floating_embeds[1].place,
        EmbedPlace::Floating { rect: [492.0, 400.0, 64.0, 48.0], window: 340.0, state: FloatingState::Open });
    assert_eq!(core.history.undo.len(), history + 1);
    assert!(core.set_floating_embed_state(copy, FloatingState::Minimized));
    let removed = core.document.floating_embeds[1].clone();
    assert!(core.delete_embed(copy));
    assert_eq!(core.history.undo.len(), history + 2);
    core.undo();
    assert_eq!(core.document.floating_embeds[1], removed);
    core.undo();
    assert_eq!(core.document.floating_embeds, [original]);
    core.redo();
    assert_eq!(core.document.floating_embeds[1].id, copy);
    assert_eq!(core.document.assets.len(), 1);
}

#[test]
fn the_mark_moves_with_the_ink_and_changes_with_the_canvas() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 0);
    selection_tests::gesture(&mut core, &[[480.0, 400.0], [520.0, 400.0]]);
    let parts = |frame: FrameOut| (frame.mark.unwrap(), frame.tiles[0].transform);
    let (mark, tile) = parts(core.frame(1000.0, 800.0, 0));
    for (factor, dx) in [(1.0, 37.5), (3.0, -30.0), (0.2, 4.0), (40.0, 0.0), (0.5, 80.0)] {
        core.pan(dx, dx / 2.0);
        core.zoom_at(500.0, 400.0, factor);
        let (now, moved) = parts(core.frame(1000.0, 800.0, 0));
        assert_eq!(now.id, mark.id);
        let scale = now.scale / mark.scale;
        let place = [now.x + (f64::from(tile.translate_x) - mark.x) * scale, now.y + (f64::from(tile.translate_y) - mark.y) * scale];
        assert!((place[0] - f64::from(moved.translate_x)).abs() < 1.0 / 64.0, "{place:?} != {moved:?}");
        assert!((place[1] - f64::from(moved.translate_y)).abs() < 1.0 / 64.0, "{place:?} != {moved:?}");
        assert!((f64::from(tile.scale) * scale / f64::from(moved.scale) - 1.0).abs() < 1e-6);
    }
    core.zoom_at(500.0, 400.0, 1e15);
    let deep = core.frame(1000.0, 800.0, 0).mark.unwrap();
    assert!(deep.id != mark.id && deep.scale < 1e9 && deep.x.abs() < 1e9);
    core.load_scene(1, 1);
    assert_ne!(core.frame(1000.0, 800.0, 0).mark.unwrap().id, deep.id);
}

#[test]
fn inverse_navigation_preserves_crossing_strokes_at_all_checkpoints() {
    let mut core = Canvas::default();
    let [width, height] = [1000.0, 800.0];
    let [x, y] = [573.25, 331.75];
    let endpoints = [[430.0, 380.0], [570.0, 420.0],
        [460.0, 450.0], [540.0, 350.0]];
    core.frame(width, height, 16_667);
    for (index, pair) in endpoints.as_chunks::<2>().0.iter().enumerate() {
        let id = index as u64;
        core.pointer_down(id, pair[0][0], pair[0][1], None, 0);
        core.pointer_move(id, pair[1][0], pair[1][1], None, 10_000);
        core.pointer_up(id, 20_000);
    }
    let mut cache = HashMap::new();
    let reference = drawn(&core.frame(width, height, 16_667).tiles, &mut cache);
    assert!(!reference.is_empty());
    let mut max_error: f64 = 0.0;
    for (step, count) in [(0.1_f64, 1), (1e-5, 10), (1e5, 10), (1e5, 20)] {
        for _ in 0..10 {
            let anchor = core.view.camera.screen_to_canvas(x, y, width, height);
            for _ in 0..count { core.zoom_at(x, y, step); }
            let at_depth = core.view.camera.canvas_to_screen(&anchor, width, height);
            assert!((at_depth[0] - x).hypot(at_depth[1] - y) <= 0.5);
            core.pan(64.25, -32.5);
            core.frame(width, height, 16_667);
            core.pan(-64.25, 32.5);
            for _ in 0..count { core.zoom_at(x, y, 1.0 / step); }
            let returned = drawn(&core.frame(width, height, 16_667).tiles, &mut cache);
            assert_eq!(reference.len(), returned.len());
            for (before, after) in reference.iter().flatten().zip(returned.iter().flatten()) {
                let error = (before[0] - after[0]).hypot(before[1] - after[1]);
                assert!(error.is_finite());
                max_error = max_error.max(error);
            }
        }
    }
    eprintln!("maximum return error: {max_error} px");
    assert!(max_error <= 0.5);
    for step in [1e-5_f64, 1e5] {
        let mut camera = Camera::default();
        for _ in 0..21 { camera.zoom_at(x, y, step, width, height); }
        assert!((camera.view_level as f64 * 16.0 + camera.zoom.log2()
            - 21.0 * step.log2()).abs() <= 1e-9);
    }
}

#[test]
fn cancel_drops_live_ink_without_committing_it() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.pointer_down(1, 500.0, 400.0, None, 0);
    core.pointer_move(1, 510.0, 400.0, None, 10);
    assert!(core.frame(1000.0, 800.0, 16_667).active_last.is_some());
    core.cancel_stroke();
    let frame = core.frame(1000.0, 800.0, 16_667);
    assert!(frame.tiles.is_empty());
    assert!(frame.active_mesh.indices.is_empty());
    assert!(frame.active_tip.is_none());
    assert!(frame.active_last.is_none());
}

#[test]
fn invalidating_tiles_resends_every_visible_mesh_once() {
    let mut core = Canvas::default();
    core.load_scene(42, 10_000);
    let initial = core.frame(1000.0, 800.0, 16_667);
    assert!(initial.tiles.len() > 1);
    assert!(initial.tiles.iter().all(|tile| tile.changed_mesh.is_some()));
    assert!(core.frame(1000.0, 800.0, 16_667).tiles.iter()
        .all(|tile| tile.changed_mesh.is_none()));
    core.invalidate_tiles();
    let refreshed = core.frame(1000.0, 800.0, 16_667);
    assert_eq!(refreshed.tiles.len(), initial.tiles.len());
    for (actual, expected) in refreshed.tiles.iter().zip(&initial.tiles) {
        assert_eq!(actual.id, expected.id);
        assert_eq!(actual.transform, expected.transform);
        assert_eq!(actual.changed_mesh, expected.changed_mesh);
    }
    assert!(core.frame(1000.0, 800.0, 16_667).tiles.iter()
        .all(|tile| tile.changed_mesh.is_none()));
}

#[test]
fn loading_a_scene_restores_its_visible_tiles_after_zoom_and_pan() {
    let mut core = Canvas::default();
    core.load_scene(42, 100);
    let initial = core.frame(1000.0, 800.0, 16_667);
    assert!(!initial.tiles.is_empty());
    core.pan(10_000.0, -10_000.0);
    core.zoom_at(500.0, 400.0, 1e100);
    assert!(core.frame(1000.0, 800.0, 16_667).tiles.is_empty());
    core.load_scene(42, 100);
    let reloaded = core.frame(1000.0, 800.0, 16_667);
    assert_eq!(reloaded.tiles.len(), initial.tiles.len());
    for (actual, expected) in reloaded.tiles.iter().zip(&initial.tiles) {
        assert_eq!(actual.id, expected.id);
        assert_eq!(actual.transform, expected.transform);
        assert_eq!(actual.changed_mesh, expected.changed_mesh);
    }
}

#[test]
fn drawing_panning_and_level_changes_stay_within_half_a_pixel_at_any_depth() {
    fn distance(actual: [f64; 2], expected: [f64; 2]) -> f64 {
        let error = (actual[0] - expected[0]).hypot(actual[1] - expected[1]);
        if error.is_finite() { error } else { f64::INFINITY }
    }

    fn draw(core: &mut Canvas, id: u64, points: [[f64; 2]; 2]) {
        core.pointer_down(id, points[0][0], points[0][1], None, 0);
        core.pointer_move(id, points[1][0], points[1][1], None, 10_000);
        core.pointer_up(id, 20_000);
    }

    fn stroke_error(triangles: &[[[f64; 2]; 3]], expected: [[f64; 2]; 2]) -> f64 {
        let length = distance(expected[1], expected[0]);
        let dir = [(expected[1][0] - expected[0][0]) / length, (expected[1][1] - expected[0][1]) / length];
        let normal = [-dir[1], dir[0]];
        let extent = |from: [f64; 2], axis: [f64; 2]| {
            let hits: Vec<f64> = (-500..=500).map(|i| i as f64 * 0.01)
                .filter(|t| covered(triangles, [from[0] + axis[0] * t, from[1] + axis[1] * t])).collect();
            (hits.first().copied(), hits.last().copied())
        };
        let mut error: f64 = 0.0;
        for (i, point) in expected.into_iter().enumerate() {
            let (Some(low), Some(high)) = extent(point, normal) else { return f64::INFINITY; };
            let half = (high - low) / 2.0;
            let outward = if i == 0 { [-dir[0], -dir[1]] } else { dir };
            let (_, Some(cap)) = extent(point, outward) else { return f64::INFINITY; };
            error = error.max(((low + high) / 2.0).hypot(cap - half));
        }
        error
    }

    let check_error = |name: &str, depth: &str, error: f64| {
        assert!((0.0..=0.5).contains(&error), "{name} at {depth}: {error} px");
    };
    for (depth, factor) in [("1", 1.0), ("1e50", 1e50), ("1e100", 1e100)] {
        let mut check = Canvas::default();
        check.frame(1000.0, 800.0, 16_667);
        check.pan(-231.25, 77.5);
        check.zoom_at(500.0, 400.0, factor);
        let points = [[271.25, 583.75], [291.25, 573.75]];
        draw(&mut check, 1, points);
        let mut cache = HashMap::new();
        let frame = check.frame(1000.0, 800.0, 16_667);
        check_error("draw", depth, stroke_error(&drawn(&frame.tiles, &mut cache), points));
        check.pan(73.5, -91.25);
        let frame = check.frame(1000.0, 800.0, 16_667);
        check_error("pan", depth,
            stroke_error(&drawn(&frame.tiles, &mut cache), points.map(|p| [p[0] + 73.5, p[1] - 91.25])));

        let boundary_factor = 65000.0 / check.view.camera.zoom;
        check.zoom_at(500.0, 400.0, boundary_factor);
        *check.infinite_scene_mut() = Scene::default();
        let center = [620.0, 310.0];
        let anchor = check.view.camera.screen_to_canvas(center[0], center[1], 1000.0, 800.0);
        let coarse = [[580.0, 340.0], [600.0, 340.0]];
        draw(&mut check, 2, coarse);
        let mut cache = HashMap::new();
        let frame = check.frame(1000.0, 800.0, 16_667);
        let mut error = stroke_error(&drawn(&frame.tiles, &mut cache), coarse);
        check.zoom_at(center[0], center[1], 1.02);
        error = error.max(distance(check.view.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
        let fine = [[650.0, 350.0], [670.0, 350.0]];
        draw(&mut check, 3, fine);
        let frame = check.frame(1000.0, 800.0, 16_667);
        let triangles = drawn(&frame.tiles, &mut cache);
        error = error.max(stroke_error(&triangles,
            coarse.map(|p| [center[0] + (p[0] - center[0]) * 1.02, center[1] + (p[1] - center[1]) * 1.02])));
        error = error.max(stroke_error(&triangles, fine));
        check.zoom_at(center[0], center[1], 1.0 / 1.02);
        error = error.max(distance(check.view.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
        let frame = check.frame(1000.0, 800.0, 16_667);
        let triangles = drawn(&frame.tiles, &mut cache);
        error = error.max(stroke_error(&triangles, coarse));
        error = error.max(stroke_error(&triangles,
            fine.map(|p| [center[0] + (p[0] - center[0]) / 1.02, center[1] + (p[1] - center[1]) / 1.02])));
        check_error("level_cross", depth, error);
    }
}

#[test]
fn increasing_deep_stroke_counts_produce_no_drawing_work_at_one_x() {
    for factor in [1e50, 1e100] {
        for count in [1, 100, 10_000] {
            let mut core = Canvas::default();
            let mut camera = Camera::default();
            camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
            for i in 0..count {
                let anchor = camera.screen_to_canvas(100.0 + (i % 500) as f64, 300.0, 1000.0, 800.0)
                    .at_level(camera.view_level);
                let mut stroke = Stroke::new(anchor, (f64::from(PEN_WIDTH_PX) / camera.zoom) as f32, camera.zoom);
                stroke.push(0.0, 0.0, None, 0);
                stroke.push((20.0 / camera.zoom) as f32, 0.0, None, 10_000);
                core.infinite_scene_mut().add(stroke);
            }
            core.publish();
            core.view.camera = camera.clone();
            let tiles = core.frame(1000.0, 800.0, 0).tiles;
            assert!(!tiles.is_empty(), "{count} strokes at {factor}x must first be drawable");
            core.view.camera.zoom_at(500.0, 400.0, 1.0 / factor, 1000.0, 800.0);
            for _ in 0..2 {
                let tiles = core.frame(1000.0, 800.0, 0).tiles;
                assert!(tiles.is_empty(), "{count} hidden strokes from {factor}x returned drawing work at 1x");
            }
        }
    }
}

#[test]
fn synchronous_api_keeps_samples_and_finishes_on_background() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.pointer_down(1, 500.0, 400.0, None, 0);
    core.pointer_down(2, 900.0, 700.0, None, 1);
    core.pointer_move(2, 900.0, 700.0, None, 2);
    for i in 1..1000 { core.pointer_move(1, 500.0 + i as f64 / 10.0, 400.0, Some(0.5), i * 100); }
    core.set_prediction(true);
    let frame = core.frame(1000.0, 800.0, 16_667);
    assert_eq!(frame.active_mesh.indices.len(), 1000 * 6 + 54);
    assert_eq!(core.interaction.pen.stroke().unwrap().1.points().len(), 1000);
    core.pointer_up(2, 100_000);
    assert!(core.interaction.pen.stroke().is_some());
    core.finish_stroke();
    let frame = core.frame(1000.0, 800.0, 16_667);
    assert!(frame.active_mesh.indices.is_empty());
    assert!(frame.active_transform.is_none());
    assert_eq!(frame.tiles[0].changed_mesh.as_ref().unwrap().indices.len(), 999 * 6 + 54);
    assert!(core.frame(1000.0, 800.0, 16_667).tiles[0].changed_mesh.is_none());
}

#[test]
fn api_drawing_and_pan_land_at_all_depths() {
    for zoom in [1.0, 1e50, 1e100] {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.zoom_at(500.0, 400.0, zoom);
        core.pointer_down(7, 620.0, 310.0, None, 0);
        core.pointer_move(7, 640.0, 330.0, None, 10_000);
        core.pointer_up(7, 20_000);
        core.pan(10.0, -20.0);
        let frame = core.frame(1000.0, 800.0, 16_667);
        let tile = &frame.tiles[0];
        let mesh = tile.changed_mesh.as_ref().unwrap();
        let midpoint = [(mesh.vertices[0] + mesh.vertices[2]) / 2.0, (mesh.vertices[1] + mesh.vertices[3]) / 2.0];
        let x = midpoint[0] * tile.transform.scale + tile.transform.translate_x;
        let y = midpoint[1] * tile.transform.scale + tile.transform.translate_y;
        assert!((x - 630.0).abs() <= 0.5, "{zoom}: {x}");
        assert!((y - 290.0).abs() <= 0.5, "{zoom}: {y}");
    }
}

#[test]
fn free_functions_expose_the_same_synchronous_contract() {
    load_scene(42, 0);
    frame(1000.0, 800.0, 16_667, None, None);
    set_prediction(false);
    pointer_down(1, 500.0, 400.0, None, 0);
    pointer_move(1, 520.0, 400.0, None, 10_000);
    pointer_up(1, 20_000);
    pan(1.0, 2.0, None);
    zoom_at(500.0, 400.0, 2.0);
    assert_eq!(frame(1000.0, 800.0, 16_667, None, None).tiles.len(), 1);
    finish_stroke();
}

#[test]
fn active_stroke_is_culled_after_zooming_out() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.zoom_at(500.0, 400.0, 1e100);
    core.pointer_down(1, 500.0, 400.0, None, 0);
    core.pointer_move(1, 520.0, 400.0, None, 10);
    core.zoom_at(500.0, 400.0, 1e-100);
    let frame = core.frame(1000.0, 800.0, 16_667);
    assert!(frame.active_mesh.vertices.is_empty());
    assert!(frame.active_transform.is_none());
}

#[test]
fn prediction_uses_the_shell_frame_interval() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 8_333);
    core.pointer_down(1, 400.0, 400.0, None, 0);
    for i in 1..=30u64 { core.pointer_move(1, 400.0 + 4.0 * i as f64, 400.0, None, i * 4_000); }
    core.set_prediction(true);
    for interval in [0, 4_167, 8_333, 16_667, 33_333] {
        let frame = core.frame(1000.0, 800.0, interval);
        let expected = 520.0 + interval as f64 / 1_000.0;
        let tip = frame.active_tip.unwrap().x;
        assert!((tip - expected).abs() < 0.1, "{interval}: {tip} != {expected}");
        let max_x = frame.active_mesh.vertices.as_chunks::<2>().0.iter()
            .map(|point| point[0]).fold(f32::NEG_INFINITY, f32::max);
        assert!((f64::from(max_x) - (tip - 400.0) - 1.5).abs() < 0.1);
        assert_eq!(core.interaction.pen.stroke().unwrap().1.points().len(), 31);
    }
    core.set_prediction(false);
    assert_eq!(core.frame(1000.0, 800.0, 8_333).active_tip.unwrap().x, 520.0);
}

fn draw(core: &mut Canvas, id: u64, points: &[[f64; 2]], pressure: Option<f32>) {
    core.pointer_down(id, points[0][0], points[0][1], pressure, 0);
    for (i, p) in points.iter().enumerate().skip(1) {
        core.pointer_move(id, p[0], p[1], pressure, i as u64 * 4_000);
    }
    core.pointer_up(id, points.len() as u64 * 4_000);
}

fn committed(core: &Canvas) -> Vec<(usize, [f32; 2], Vec<canvas_model::stroke::Point>, StrokeStyle)> {
    crate::scene::ink(core.infinite_scene())
}

fn noisy_line(seed: u64) -> Vec<[f64; 2]> {
    let mut state = seed;
    (0..=100).map(|i| {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let noise = ((state >> 33) as f64 / (1u64 << 31) as f64 - 0.5) * 3.0;
        [300.0 + i as f64 * 4.0, 400.0 + noise]
    }).collect()
}

#[test]
fn higher_pressure_plateaus_draw_wider_and_no_pressure_is_constant() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.pointer_down(1, 100.0, 400.0, Some(0.2), 0);
    for (i, pressure) in [0.2_f32, 0.4, 0.6, 0.8, 1.0].into_iter().enumerate() {
        for step in 0..10 {
            let x = 100.0 + (i * 10 + step) as f64 * 5.0;
            core.pointer_move(1, x, 400.0, Some(pressure), (i * 10 + step) as u64 * 4_000);
        }
    }
    core.pointer_up(1, 1_000_000);
    let widths: Vec<f32> = committed(&core)[0].2.iter().map(|p| p.width).collect();
    let plateaus: Vec<f32> = (0..5).map(|i| widths[i * 10 + 5]).collect();
    assert!(plateaus.windows(2).all(|pair| pair[1] > pair[0]), "{plateaus:?}");
    draw(&mut core, 2, &noisy_line(1), None);
    assert!(committed(&core)[1].2.iter().all(|p| p.width == PEN_WIDTH_PX));
}

#[test]
fn endpoints_stay_within_half_a_pixel_with_and_without_smoothing() {
    for strength in [0.0, 0.5, 1.0] {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(strength);
        let input = noisy_line(7);
        draw(&mut core, 1, &input, None);
        let points = &committed(&core)[0].2;
        let start = core.view.camera.canvas_to_screen(&core.view.camera.screen_to_canvas(input[0][0], input[0][1], 1000.0, 800.0), 1000.0, 800.0);
        for (point, expected) in [(points[0], input[0]), (*points.last().unwrap(), *input.last().unwrap())] {
            let x = start[0] + f64::from(point.x);
            let y = start[1] + f64::from(point.y);
            assert!((x - expected[0]).hypot(y - expected[1]) <= 0.5, "{strength}: {x},{y} vs {expected:?}");
        }
    }
}

#[test]
fn smoothing_straightens_a_noisy_line_and_prediction_never_changes_committed_ink() {
    let deviation = |strength: f64| {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(strength);
        draw(&mut core, 1, &noisy_line(3), None);
        let points = &committed(&core)[0].2;
        let mean = points.iter().map(|p| f64::from(p.y)).sum::<f64>() / points.len() as f64;
        (points.iter().map(|p| (f64::from(p.y) - mean).powi(2)).sum::<f64>() / points.len() as f64).sqrt()
    };
    let [off, half, full] = [0.0, 0.5, 1.0].map(deviation);
    assert!(half < off * 0.7 && full < half, "off {off}, half {half}, full {full}");

    for strength in [0.0, 0.5] {
        let ink = |prediction: bool| {
            let mut core = Canvas::default();
            core.frame(1000.0, 800.0, 16_667);
            core.set_smoothing(strength);
            core.set_prediction(prediction);
            let input = noisy_line(9);
            core.pointer_down(1, input[0][0], input[0][1], Some(0.5), 0);
            for (i, p) in input.iter().enumerate().skip(1) {
                core.pointer_move(1, p[0], p[1], Some(0.5), i as u64 * 4_000);
                core.frame(1000.0, 800.0, 16_667);
            }
            core.pointer_up(1, 1_000_000);
            committed(&core)
        };
        assert_eq!(ink(true), ink(false));
    }
}

#[test]
fn the_final_live_frame_matches_the_committed_smoothed_stroke() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.set_smoothing(0.5);
    let input = noisy_line(5);
    core.pointer_down(1, input[0][0], input[0][1], None, 0);
    for (i, p) in input.iter().enumerate().skip(1) { core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000); }
    let live = core.interaction.pen.stroke().unwrap().1.points().to_vec();
    core.pointer_up(1, 1_000_000);
    assert_eq!(committed(&core)[0].2, live);
}

fn crossing(core: &mut Canvas) {
    core.frame(1000.0, 800.0, 16_667);
    draw(core, 1, &[[300.0, 400.0], [500.0, 400.0], [700.0, 400.0]], None);
    draw(core, 2, &[[500.0, 300.0], [500.0, 500.0]], None);
    draw(core, 3, &[[300.0, 600.0], [700.0, 600.0]], None);
}

#[test]
fn partial_erase_splits_in_place_and_keeps_the_rest_untouched() {
    let mut core = Canvas::default();
    crossing(&mut core);
    let before = committed(&core);
    core.set_tool(Tool::ErasePart);
    draw(&mut core, 4, &[[400.0, 380.0], [400.0, 420.0]], None);
    let after = committed(&core);
    assert_eq!(after.len(), 4);
    assert_eq!(after[0].2[0], before[0].2[0]);
    assert_eq!(after[1].2.last(), before[0].2.last());
    assert_eq!(after[1].2[1..], before[0].2[1..]);
    assert_eq!(after[2..], before[1..], "later strokes keep geometry and order");
    let gap = after[1].2[0].x - after[0].2.last().unwrap().x;
    assert!((gap - (2.0 * ERASER_RADIUS_PX as f32 + PEN_WIDTH_PX)).abs() < 1e-3, "{gap}");
    assert!(core.can_undo());
    core.undo();
    assert_eq!(committed(&core), before);
    core.redo();
    assert_eq!(committed(&core), after);
}

#[test]
fn whole_stroke_erase_removes_only_hit_strokes() {
    let mut core = Canvas::default();
    crossing(&mut core);
    let before = committed(&core);
    core.set_tool(Tool::EraseStroke);
    draw(&mut core, 4, &[[500.0, 350.0], [500.0, 360.0]], None);
    assert_eq!(committed(&core), vec![before[0].clone(), before[2].clone()]);
    core.undo();
    assert_eq!(committed(&core), before);
}

#[test]
fn empty_erases_cancels_and_navigation_leave_history_alone() {
    let mut core = Canvas::default();
    crossing(&mut core);
    core.undo();
    let before = committed(&core);
    core.set_tool(Tool::ErasePart);
    draw(&mut core, 4, &[[100.0, 100.0], [150.0, 120.0]], None);
    core.pan(30.0, -20.0);
    core.zoom_at(500.0, 400.0, 1e50);
    core.zoom_at(500.0, 400.0, 1e-50);
    core.pan(-30.0, 20.0);
    core.pointer_down(5, 300.0, 380.0, None, 0);
    core.pointer_move(5, 700.0, 420.0, None, 10);
    assert!(committed(&core) != before, "erasing shows while the gesture runs");
    assert!(!core.can_undo() && !core.can_redo(), "history waits for the gesture to end");
    core.undo();
    core.cancel_stroke();
    assert_eq!(committed(&core), before);
    assert_eq!((core.history.undo.len(), core.history.redo.len()), (2, 1));
    core.set_tool(Tool::Draw);
    core.pointer_down(6, 10.0, 10.0, None, 0);
    core.cancel_stroke();
    assert_eq!((core.history.undo.len(), core.history.redo.len()), (2, 1));
    core.redo();
    assert_eq!(committed(&core).len(), 3);
    core.undo();
    draw(&mut core, 7, &[[100.0, 700.0], [200.0, 700.0]], None);
    assert!(core.history.redo.is_empty(), "a new edit clears redo");
    assert!(!core.can_redo());
}

#[test]
fn a_cancelled_erase_resends_the_restored_tile_under_a_newer_revision() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 0);
    draw(&mut core, 1, &[[450.0, 400.0], [550.0, 400.0]], None);
    let full = core.frame(1000.0, 800.0, 0).tiles[0].changed_mesh.as_ref().unwrap().indices.len();
    let before = core.snapshot();
    core.set_tool(Tool::EraseStroke);
    core.pointer_down(2, 500.0, 400.0, None, 0);
    assert!(core.frame(1000.0, 800.0, 0).tiles.is_empty(), "the held erase hides the stroke");
    assert!(std::sync::Arc::ptr_eq(&core.snapshot(), &before), "committed reads stay put while the erase is held");
    let erased = core.live_snapshot().scene.tiles()[0].revision;
    core.cancel_stroke();
    let restored = core.frame(1000.0, 800.0, 0);
    assert_eq!(restored.tiles[0].changed_mesh.as_ref().unwrap().indices.len(), full);
    assert!(core.snapshot().scene.tiles()[0].revision > erased);
    assert_eq!(committed(&core), crate::scene::ink(&before.scene));
    assert_eq!(core.history.undo.len(), 1, "the cancel adds no undo step");
}

#[test]
fn thirty_mixed_edits_undo_and_redo_to_every_state() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.set_smoothing(0.25);
    let mut state = 42_u64;
    let mut random = || {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (state >> 33) as f64 / (1u64 << 31) as f64
    };
    let mut states = vec![committed(&core)];
    for edit in 0..30 {
        let tool = if edit < 6 || random() < 0.6 { Tool::Draw }
            else if random() < 0.5 { Tool::ErasePart } else { Tool::EraseStroke };
        core.set_tool(tool);
        loop {
            let start = [200.0 + random() * 600.0, 200.0 + random() * 400.0];
            let path: Vec<[f64; 2]> = (0..12).map(|i| [start[0] + i as f64 * 12.0, start[1] + (i as f64 * 0.7).sin() * 30.0]).collect();
            let pressure = (tool == Tool::Draw).then(|| 0.3 + random() as f32 * 0.7);
            let edits = core.history.undo.len();
            draw(&mut core, edit, &path, pressure);
            if core.history.undo.len() > edits { break; }
        }
        states.push(committed(&core));
        if edit % 7 == 3 { core.pan(15.0, -9.0); core.zoom_at(400.0, 300.0, 1.5); core.zoom_at(400.0, 300.0, 1.0 / 1.5); core.pan(-15.0, 9.0); }
    }
    assert_eq!(core.history.undo.len(), 30);
    for expected in states.iter().rev().skip(1) {
        core.undo();
        assert_eq!(&committed(&core), expected);
    }
    assert!(!core.can_undo());
    for expected in states.iter().skip(1) {
        core.redo();
        assert_eq!(&committed(&core), expected);
    }
    assert!(!core.can_redo());
}

#[test]
fn erasing_lands_on_the_drawn_ink_at_every_depth() {
    for zoom in [1.0, 1e50, 1e100] {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.zoom_at(500.0, 400.0, zoom);
        draw(&mut core, 1, &[[400.0, 400.0], [600.0, 400.0]], None);
        core.pan(13.0, 7.0);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 2, &[[400.0, 450.0], [450.0, 450.0]], None);
        assert_eq!(committed(&core).len(), 1, "{zoom}: a miss below the line");
        draw(&mut core, 3, &[[513.0, 380.0], [513.0, 420.0]], None);
        let pieces = committed(&core);
        assert_eq!(pieces.len(), 2, "{zoom}");
        let frame = core.frame(1000.0, 800.0, 16_667);
        let mut cache = HashMap::new();
        let triangles = drawn(&frame.tiles, &mut cache);
        assert!(!covered(&triangles, [513.0, 407.0]), "{zoom}: ink left under the eraser");
        assert!(covered(&triangles, [500.0, 407.0]) && covered(&triangles, [526.0, 407.0]), "{zoom}: ink missing beside the eraser");
        core.undo();
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(covered(&drawn(&frame.tiles, &mut cache), [513.0, 407.0]), "{zoom}: undo restores the ink");
    }
}

#[test]
fn ink_too_small_to_see_is_not_erased() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    draw(&mut core, 1, &[[500.0, 400.0], [510.0, 400.0]], None);
    core.zoom_at(500.0, 400.0, 1e-3);
    core.set_tool(Tool::EraseStroke);
    draw(&mut core, 2, &[[499.0, 400.0], [501.0, 400.0]], None);
    assert_eq!(committed(&core).len(), 1);
    assert!(core.history.undo.len() == 1);
}

#[test]
fn loading_a_scene_starts_a_blank_history() {
    let mut core = Canvas::default();
    crossing(&mut core);
    core.undo();
    core.load_scene(0, 0);
    let frame = core.frame(1000.0, 800.0, 16_667);
    assert!(frame.tiles.is_empty() && !core.can_undo() && !core.can_redo());
}

#[test]
fn a_saved_canvas_reopens_with_the_same_ink_order_and_view() {
    let id = [7_u8; 16];
    let mut core = Canvas::default();
    crossing(&mut core);
    core.set_tool(Tool::ErasePart);
    draw(&mut core, 4, &[[400.0, 380.0], [400.0, 420.0]], None);
    core.undo();
    core.redo();
    core.pan(-123.5, 77.25);
    core.zoom_at(500.0, 400.0, 1.5);
    let before = committed(&core);
    let camera = core.view.camera.clone();
    let bytes = core.save_document(&id).unwrap();
    let mut resumed = Canvas::default();
    assert_eq!(resumed.open_document(&bytes).unwrap(), id);
    resumed.frame(1000.0, 800.0, 16_667);
    assert_eq!(resumed.view.camera, camera);
    assert_eq!(committed(&resumed), before);
    assert!(!resumed.can_undo() && !resumed.can_redo());
    core.set_tool(Tool::Draw);
    draw(&mut core, 9, &[[300.0, 650.0], [310.0, 650.0]], None);
    draw(&mut resumed, 9, &[[300.0, 650.0], [310.0, 650.0]], None);
    assert_eq!(committed(&resumed), committed(&core), "the next stroke lands as without a restart");
}

#[test]
fn deep_zoom_and_distant_ink_round_trip_exactly() {
    let id = [1_u8; 16];
    for factor in [1e50, 1e100] {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.zoom_at(500.0, 400.0, factor);
        draw(&mut core, 1, &[[620.0, 310.0], [640.0, 330.0]], None);
        core.pan(20.0, -30.0);
        draw(&mut core, 2, &[[20_000.0, -40_000.0], [20_020.0, -40_020.0]], None);
        let before = committed(&core);
        let bytes = core.save_document(&id).unwrap();
        let mut resumed = Canvas::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        assert_eq!(committed(&resumed), before, "{factor}");
        let mut cache = HashMap::new();
        let original = drawn(&core.frame(1000.0, 800.0, 16_667).tiles, &mut cache);
        let reopened = drawn(&resumed.frame(1000.0, 800.0, 16_667).tiles, &mut cache);
        assert_eq!(reopened, original, "{factor}");
    }
}

#[test]
fn pen_and_highlighter_styles_reach_live_and_saved_ink() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.set_pen_style(0x00D9_3025, 8.0);
    core.set_highlighter_style(0xFF38_BDF8, 500.0);
    core.set_tool(Tool::Highlight);
    core.pointer_down(1, 100.0, 100.0, Some(0.2), 0);
    core.pointer_move(1, 300.0, 100.0, Some(0.2), 10_000);
    let live = core.frame(1000.0, 800.0, 16_667).active_style.unwrap();
    assert_eq!((live.color, live.is_highlighter), (0xFF38_BDF8, true));
    assert!((live.bounds[3] - live.bounds[1] - 96.0).abs() < 0.01, "{:?}", live.bounds);
    core.pointer_up(1, 20_000);
    assert!(core.frame(1000.0, 800.0, 16_667).active_style.is_none());
    core.set_tool(Tool::Draw);
    draw(&mut core, 2, &[[100.0, 300.0], [300.0, 300.0]], Some(0.5));
    let ink = committed(&core);
    assert_eq!(ink.iter().map(|s| s.3).collect::<Vec<_>>(), [
        StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Highlight, color: 0xFF38_BDF8 },
        StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFFD9_3025 },
    ]);
    assert!(ink[0].2.iter().all(|p| p.width == 96.0), "highlighter ignores pressure");
    assert!(ink[1].2.iter().all(|p| p.width == 4.0), "pen follows pressure");

    let mut reopened = Canvas::default();
    reopened.set_pen_style(0xFF1E_64E8, 3.0);
    reopened.open_document(&core.save_document(&[4_u8; 16]).unwrap()).unwrap();
    assert_eq!(committed(&reopened), ink);
    assert_eq!(reopened.tools.pen, (0xFF1E_64E8, 3.0), "opening a canvas keeps the chosen pen");
    reopened.undo();
    assert_eq!(committed(&reopened), ink, "a reopened canvas has no history");

    core.undo();
    assert_eq!(committed(&core), ink[..1]);
    core.redo();
    assert_eq!(committed(&core), ink);
    core.set_pen_style(0xFF00_0000, f32::NAN);
    assert_eq!(core.tools.pen, (0xFFD9_3025, 8.0));
    core.set_pen_style(0xFF00_0000, 0.1);
    assert_eq!(core.tools.pen, (0xFF00_0000, 1.0));
}

#[test]
fn a_full_tile_round_trips_and_keeps_filling_the_next_tile() {
    let id = [2_u8; 16];
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    for index in 0..513 {
        let x = 100.0 + index as f64 * 0.1;
        draw(&mut core, index + 1, &[[x, 300.0], [x + 1.0, 300.0]], None);
    }
    let before = committed(&core);
    assert_eq!(before.iter().filter(|(tile, ..)| *tile == 0).count(), 512);
    assert_eq!(before.last().unwrap().0, 1);
    let bytes = core.save_document(&id).unwrap();
    let mut resumed = Canvas::default();
    resumed.open_document(&bytes).unwrap();
    resumed.frame(1000.0, 800.0, 16_667);
    assert_eq!(committed(&resumed), before);
    draw(&mut core, 600, &[[110.0, 320.0], [111.0, 320.0]], None);
    draw(&mut resumed, 600, &[[110.0, 320.0], [111.0, 320.0]], None);
    assert_eq!(committed(&resumed).last().unwrap().0, 1);
    assert_eq!(committed(&resumed), committed(&core));
}

#[test]
fn a_hundred_thousand_stroke_canvas_round_trips() {
    let id = [3_u8; 16];
    let mut core = Canvas::default();
    core.load_scene(42, 100_000);
    core.pan(17.5, -21.25);
    let camera = core.view.camera.clone();
    let bytes = core.save_document(&id).unwrap();
    assert!(bytes.len() > 1_000_000, "{}", bytes.len());
    let mut resumed = Canvas::default();
    assert_eq!(resumed.open_document(&bytes).unwrap(), id);
    assert_eq!(resumed.view.camera, camera);
    assert_eq!(committed(&resumed), committed(&core));
}

#[test]
fn a_save_during_a_held_or_cancelled_erase_restores_the_pre_gesture_ink() {
    let id = [4_u8; 16];
    for cancelled in [false, true] {
        let mut core = Canvas::default();
        crossing(&mut core);
        let before = committed(&core);
        core.set_tool(Tool::ErasePart);
        core.pointer_down(4, 400.0, 380.0, None, 0);
        for i in 0..20 {
            core.pointer_move(4, 400.0 + i as f64 * 16.0, 420.0, None, i * 100);
        }
        assert!(!core.interaction.eraser.changes().is_empty(), "the live gesture has erased ink");
        let bytes = core.save_document(&id).unwrap();
        if cancelled {
            core.cancel_stroke();
            assert_eq!(committed(&core), before, "the cancel restores the ink");
        }
        let mut resumed = Canvas::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(committed(&resumed), before,
            "the file saved mid-gesture reopens with the pre-gesture ink");
    }
}

#[test]
fn a_save_after_a_completed_erase_persists_the_erased_ink() {
    let id = [8_u8; 16];
    let mut core = Canvas::default();
    crossing(&mut core);
    core.set_tool(Tool::EraseStroke);
    core.pointer_down(4, 500.0, 350.0, None, 0);
    core.pointer_move(4, 500.0, 360.0, None, 10_000);
    core.pointer_up(4, 20_000);
    assert!(!core.interaction.eraser.is_erasing() && core.can_undo());
    let erased = committed(&core);
    let bytes = core.save_document(&id).unwrap();
    core.cancel_stroke();
    let mut resumed = Canvas::default();
    resumed.open_document(&bytes).unwrap();
    resumed.frame(1000.0, 800.0, 16_667);
    assert_eq!(committed(&resumed), erased, "the completed erase is in the reopened canvas");
    assert!(!resumed.can_undo() && !resumed.can_redo(), "history starts blank after a reopen");
}

#[test]
fn an_unreadable_file_is_rejected_and_leaves_the_canvas_untouched() {
    let mut core = Canvas::default();
    crossing(&mut core);
    let before = committed(&core);
    let camera = core.view.camera.clone();
    for bytes in [&b""[..], b"CNVL", b"XXXX00000000000000000000000"] {
        assert!(core.open_document(bytes).is_err(), "{bytes:?}");
    }
    assert_eq!(committed(&core), before);
    assert_eq!(core.view.camera, camera);
    assert!(core.can_undo());
}

#[test]
fn home_returns_from_ten_views_without_touching_history() {
    let mut core = Canvas::default();
    let [w, h] = [1000.0, 800.0];
    core.frame(w, h, 16_667);
    core.pointer_down(1, 450.0, 400.0, None, 0);
    core.pointer_move(1, 550.0, 400.0, None, 1000);
    core.pointer_up(1, 2000);
    core.pointer_down(2, 500.0, 350.0, None, 3000);
    core.pointer_move(2, 500.0, 450.0, None, 4000);
    core.pointer_up(2, 5000);
    core.undo();
    assert!(core.can_undo() && core.can_redo());
    let before_ink = committed(&core);
    let origin = canvas_model::coords::CanvasPos::default();

    let views: [(f64, f64, f64); 10] = [
        (0.0, 0.0, 1.0),
        (1e9, -5e8, 1.0),
        (-1e9, 1e9, 1e-10),
        (250.0, -400.0, 1e10),
        (-1e6 * w, 1e6 * h, 1e100),
        (1e6 * w, -1e6 * h, 1e-10),
        (123.5, 456.25, 999.96),
        (-88.0, 77.0, 1.0 / 1200.0),
        (0.0, 1e8, 1e50),
        (5e8, -5e8, 1e100),
    ];
    for (idx, (dx, dy, zoom)) in views.into_iter().enumerate() {
        core.pan(dx, dy);
        core.zoom_at(w / 2.0, h / 2.0, zoom);
        core.home();
        assert_eq!(core.view.camera, Camera::default(), "view {idx}");
        assert_eq!(core.zoom_readout(), "1×");
        let center = core.view.camera.canvas_to_screen(&origin, w, h);
        assert!((center[0] - w / 2.0).hypot(center[1] - h / 2.0) == 0.0, "view {idx}");
        assert!(core.can_undo() && core.can_redo());
        assert_eq!(committed(&core), before_ink);
    }

    core.new_canvas();
    assert!(committed(&core).is_empty());
    assert!(!core.can_undo() && !core.can_redo());
}

#[test]
fn single_byte_corrupted_documents_never_panic_on_open_or_draw() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    draw(&mut core, 1, &[[100.0, 100.0], [200.0, 200.0]], None);
    let bytes = core.save_document(&[7_u8; 16]).unwrap();

    for idx in 0..bytes.len() {
        for value in [0x00_u8, 0x01, 0x02, 0x7F, 0x80, 0xFF] {
            let mut mutated = bytes.clone();
            mutated[idx] = value;
            let mut reader_core = Canvas::default();
            if reader_core.open_document(&mutated).is_ok() {
                reader_core.frame(1000.0, 800.0, 16_667);
                reader_core.pointer_down(1, 200.0, 200.0, None, 0);
                reader_core.pointer_move(1, 260.0, 220.0, None, 1000);
                reader_core.pointer_up(1, 2000);
            }
        }
    }
}

#[test]
fn duplicate_endpoint_before_pointer_up_does_not_shift_smoothed_stroke() {
    let mut core = Canvas::default();
    core.frame(1000.0, 800.0, 16_667);
    core.set_smoothing(0.5);
    let input = noisy_line(5);
    core.pointer_down(1, input[0][0], input[0][1], None, 0);
    for (i, p) in input.iter().enumerate().skip(1) {
        core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000);
    }
    let live_points = core.interaction.pen.stroke().unwrap().1.points().to_vec();
    let live_indices = core.frame(1000.0, 800.0, 16_667).active_mesh.indices.len();

    let last = *input.last().unwrap();
    core.pointer_move(1, last[0], last[1], None, input.len() as u64 * 4_000);
    core.pointer_up(1, input.len() as u64 * 4_000);

    let committed_indices: usize = core.frame(1000.0, 800.0, 16_667).tiles.iter()
        .filter_map(|tile| tile.changed_mesh.as_ref())
        .map(|mesh| mesh.indices.len())
        .sum();
    assert_eq!(committed(&core)[0].2, live_points);
    assert_eq!(committed_indices, live_indices);
}

#[test]
fn solid_pens_preserve_loaded_ink_and_commit_the_live_points() {
    use canvas_model::stroke::PenKind;
    let mut old = Canvas::default();
    old.frame(1000.0, 800.0, 0);
    draw(&mut old, 1, &[[200.0, 300.0], [400.0, 300.0]], Some(0.5));
    let original = committed(&old);
    assert!(original[0].2.iter().all(|p| p.width == 1.5));
    let bytes = old.save_document(&[4; 16]).unwrap();
    let mut core = Canvas::default();
    core.open_document(&bytes).unwrap();
    core.frame(1000.0, 800.0, 0);
    core.set_smoothing(0.5);
    for kind in [PenKind::Fountain, PenKind::Ballpoint] {
        core.tools.pen_kind = kind;
        assert_eq!(committed(&core)[0], original[0]);
        core.pointer_down(2, 200.0, 400.0, Some(0.0), 0);
        core.pointer_move(2, 202.0, 401.0, Some(0.5), 10_000);
        core.pointer_move(2, 302.0, 400.0, Some(1.0), 11_000);
        core.pointer_move(2, 303.0, 402.0, None, 80_000);
        let live = core.interaction.pen.stroke().unwrap().1.points().to_vec();
        if kind == PenKind::Ballpoint {
            assert!(live.iter().all(|p| p.width == 3.0));
        } else {
            assert!(live.len() > 4);
            assert!(live.iter().all(|p| p.width >= 0.96));
            assert!(live.iter().any(|p| p.width > 0.96));
        }
        core.pointer_up(2, 90_000);
        assert_eq!(committed(&core).last().unwrap().2, live);
    }
    let mut reopened = Canvas::default();
    reopened.open_document(&core.save_document(&[4; 16]).unwrap()).unwrap();
    assert_eq!(committed(&reopened), committed(&core));
}

#[test]
fn typed_page_bridge_round_trips_and_converts_text() {
    let mut core = Canvas::default();
    core.frame(1280.0, 800.0, 0);
    let id = core.add_typed_page("Notes", "# Hello".into(), vec![], None, [100.0, 80.0, 400.0, 220.0]).unwrap();
    assert_eq!(core.typed_page(id).unwrap().text, "# Hello");
    assert_eq!(core.typed_page_place(id), Some([100.0, 80.0, 1.0]));
    let frame = core.frame(1280.0, 800.0, 0);
    assert_eq!(frame.pinned_embeds[0].kind, EmbedKind::Page);
    assert_eq!(frame.pinned_embeds[0].text_stamp, core.typed_page(id).unwrap().stamp);
    let saved = core.save_document(&[20; 16]).unwrap();
    assert_eq!(u16::from_le_bytes([saved[4], saved[5]]), 20);
    let mut reopened = Canvas::default();
    reopened.open_document(&saved).unwrap();
    assert_eq!(reopened.typed_page(id).unwrap().text, "# Hello");

    assert!(core.start_text(200.0, 400.0));
    let tid = core.add_text(TextEmbed::new("Convert me".into(), 0xFF1B_2340, 20.0, 400.0), 140.0, 40.0).unwrap();
    assert_eq!(core.convert_text_to_page(tid, 340.0, 200.0), Some(true));
    assert_eq!(core.typed_page(tid).unwrap().text, "Convert me");
}

#[test]
fn sound_length_after_reopening_uses_the_file() {
    let (key, name) = new_sound_name();
    assert_eq!(name, canvas_format::sound_name(key));
    let path = std::env::temp_dir().join(name);
    let mut recording = canvas_audio::Writer::create(&path).unwrap();
    recording.push(&[0; 48001]).unwrap();
    recording.finish().unwrap();
    let file = path.to_str().unwrap().to_owned();
    assert_eq!(sound_samples(file.clone()).unwrap(), 48001);
    std::fs::remove_file(path).unwrap();
    assert!(sound_samples(file).is_err());
}

#[test]
fn timed_highlight_bridge_rejects_the_previous_replay_layout() {
    assert_ne!(crate::frb_generated::FLUTTER_RUST_BRIDGE_CODEGEN_CONTENT_HASH, 963348400);
    assert_ne!(crate::frb_generated::FLUTTER_RUST_BRIDGE_CODEGEN_CONTENT_HASH, -1133009506);
    assert_ne!(crate::frb_generated::FLUTTER_RUST_BRIDGE_CODEGEN_CONTENT_HASH, 1574676191);
}
