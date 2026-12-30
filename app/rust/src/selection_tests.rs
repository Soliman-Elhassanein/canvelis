use super::*;
use std::collections::HashSet;
use canvas_editor::navigation::MAX_VIEW_HISTORY;
use canvas_editor::{Selecting, ROTATE_HANDLE_PX};
use canvas_model::coords::Camera;
use canvas_model::stroke::{BrushKind, StrokeStyle};
use crate::frames::Canvas;

pub(super) const W: f64 = 1000.0;
pub(super) const H: f64 = 800.0;

pub(super) fn gesture(core: &mut Canvas, points: &[[f64; 2]]) {
    core.pointer_down(9, points[0][0], points[0][1], None, 0);
    for (i, p) in points.iter().enumerate().skip(1) { core.pointer_move(9, p[0], p[1], None, i as u64 * 4_000); }
    core.pointer_up(9, points.len() as u64 * 4_000);
}

fn three_lines() -> Canvas {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    for y in [300.0, 400.0, 500.0] { gesture(&mut core, &[[400.0, y], [500.0, y], [600.0, y]]); }
    core.set_tool(Tool::Select);
    core
}

pub(super) fn lasso(core: &mut Canvas, l: f64, t: f64, r: f64, b: f64) {
    gesture(core, &[[l, t], [r, t], [r, b], [l, b], [l, t + 1.0]]);
}

fn bounds(core: &Canvas) -> [f64; 4] {
    core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, core.interaction.select.strokes())
}

fn near(a: [f64; 4], b: [f64; 4]) {
    assert!(a.iter().zip(b).all(|(a, b)| (a - b).abs() < 0.01), "{a:?} != {b:?}");
}

#[test]
fn a_frame_says_where_dragged_ink_came_to_rest_until_the_ink_changes() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    let rested = |core: &mut Canvas| core.frame(W, H, 0).rested.map(|r| {
        assert_eq!([r.xx, r.xy, r.yx, r.yy], [1.0, 0.0, 0.0, 1.0]);
        (r.x, r.y)
    });
    let grab = |core: &mut Canvas, id: u64, at: [f64; 2], to: [f64; 2]| {
        core.pointer_down(id, at[0], at[1], None, 0);
        core.pointer_move(id, to[0], to[1], None, 0);
    };
    assert_eq!(rested(&mut core), None);
    let [left, top, right, bottom] = bounds(&core);
    let home = ((left + right) / 2.0, (top + bottom) / 2.0);

    grab(&mut core, 50, [500.0, 400.0], [530.0, 440.0]);
    assert_eq!(rested(&mut core), None, "nothing rests while it moves");
    core.cancel_stroke();
    assert_eq!(rested(&mut core), Some(home), "a cancelled drag rests where it began");

    grab(&mut core, 51, [500.0, 400.0], [530.0, 440.0]);
    let carried = Some((home.0 + 30.0, home.1 + 40.0));
    assert_eq!(rested(&mut core), carried, "the same ink grabbed again carries its old image along");
    core.pointer_up(51, 0);
    let dropped = Some((home.0 + 30.0, home.1 + 40.0));
    assert_eq!(rested(&mut core), dropped);
    assert_eq!(rested(&mut core), dropped, "it holds for every frame until the ink changes");
    core.undo();
    assert_eq!(rested(&mut core), None, "undo puts the ink elsewhere");

    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    gesture(&mut core, &[[500.0, 400.0], [500.0, 400.0]]);
    assert_eq!(rested(&mut core), Some(home), "a click on the selection moves nothing");
    core.nudge_selection(5.0, 0.0);
    assert_eq!(rested(&mut core), None, "a later edit ends it");

    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    gesture(&mut core, &[[500.0, 400.0], [500.0, 400.0]]);
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    assert!(rested(&mut core).is_some(), "picking ink moves nothing");
    grab(&mut core, 52, [500.0, 400.0], [530.0, 440.0]);
    assert_eq!(rested(&mut core), None, "a new selection has no image yet");
}

#[test]
fn a_frame_sent_to_the_painter_has_outlines_and_only_the_triangles_it_needs() {
    let mut core = three_lines();
    core.frames.invalidate_tiles(&FrameRead::for_frame(&mut core.session, W, H));
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    core.pointer_down(60, 500.0, 400.0, None, 0);
    let mut frame = core.frame(W, H, 0);
    let outlines = |frame: &FrameOut| {
        let floating = frame.selection.as_ref().unwrap().mesh.as_ref().unwrap();
        let tile = frame.tiles[0].changed_mesh.as_ref().unwrap();
        [floating, tile].map(|mesh| (mesh.outline_points.clone(), mesh.outline_counts.clone()))
    };
    let before = outlines(&frame);
    assert!(before.iter().all(|(points, counts)| !points.is_empty() && !counts.is_empty()));

    let mut painted = three_lines();
    painted.frames = Frames::for_painter();
    lasso(&mut painted, 380.0, 380.0, 620.0, 420.0);
    painted.pointer_down(60, 500.0, 400.0, None, 0);
    let painted = painted.frame(W, H, 0);
    assert_eq!(outlines(&painted), before);
    assert!(painted.tiles[0].changed_mesh.as_ref().unwrap().vertices.is_empty(), "no triangles are built for the painter");
    assert!(painted.selection.unwrap().mesh.unwrap().vertices.is_empty());

    frame.keep_outlines_only();
    assert_eq!(outlines(&frame), before);
    assert!(frame.tiles[0].changed_mesh.as_ref().unwrap().indices.is_empty());
    assert!(frame.selection.unwrap().mesh.unwrap().vertices.is_empty());

    let mut core = three_lines();
    core.frames.invalidate_tiles(&FrameRead::for_frame(&mut core.session, W, H));
    let mut bare = core.frame(W, H, 0);
    bare.tiles[0].changed_styles.as_mut().unwrap()[0].outline_count = 0;
    bare.keep_outlines_only();
    assert!(!bare.tiles[0].changed_mesh.as_ref().unwrap().indices.is_empty(), "ink without outlines keeps its triangles");
}

#[test]
fn the_view_revision_changes_only_with_the_camera_or_the_viewport() {
    let mut core = three_lines();
    let first = core.frame(W, H, 0).view_revision;
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    gesture(&mut core, &[[500.0, 400.0], [500.0, 500.0]]);
    assert_eq!(core.frame(W, H, 0).view_revision, first);
    core.pan(10.0, 0.0);
    let panned = core.frame(W, H, 0).view_revision;
    assert_ne!(panned, first);
    assert_ne!(core.frame(W + 1.0, H, 0).view_revision, panned);
}

#[test]
fn lasso_picks_one_line_and_a_drag_moves_it_as_one_undo_step() {
    let mut core = three_lines();
    let before = crate::scene::ink(core.infinite_scene());
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    assert_eq!(core.selection_count(), 1);
    let old = bounds(&core);
    gesture(&mut core, &[[500.0, 400.0], [500.0, 500.0], [500.0, 600.0]]);
    near(bounds(&core), [old[0], old[1] + 200.0, old[2], old[3] + 200.0]);
    let moved = crate::scene::ink(core.infinite_scene());
    assert_eq!(core.history.undo.len(), 4, "three lines and one move");
    core.undo();
    assert_eq!(core.selection_count(), 0, "undo clears the selection");
    assert_eq!(crate::scene::ink(core.infinite_scene()), before);
    core.redo();
    assert_eq!(crate::scene::ink(core.infinite_scene()), moved);
    let bytes = core.save_document(&[1; 16]).unwrap();
    let mut reopened = Canvas::default();
    reopened.open_document(&bytes).unwrap();
    assert_eq!(crate::scene::ink(reopened.infinite_scene()), moved);
}

#[test]
fn saving_mid_drag_writes_the_document_as_it_was_before_the_drag() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    let [(tile, _)] = core.interaction.select.strokes()[..] else { panic!("one line is selected") };
    let drawn = |frame: &FrameOut| frame.tiles.iter().find(|t| t.id == tile as u64)
        .map(|t| t.changed_mesh.as_ref().map(|mesh| mesh.indices.len()));
    let full = drawn(&core.frame(W, H, 0)).flatten().expect("the tile is sent");
    let before = core.save_document(&[1; 16]).unwrap();
    core.pointer_down(9, 500.0, 400.0, None, 0);
    core.pointer_move(9, 540.0, 450.0, None, 4_000);
    let frame = core.frame(W, H, 0);
    assert!(frame.selection.as_ref().unwrap().mesh.is_some(), "the dragged line follows the pointer");
    assert!(drawn(&frame).is_none_or(|sent| sent.is_some_and(|shown| shown < full)),
        "the tile is drawn again without the dragged line");
    assert_eq!(core.save_document(&[1; 16]).unwrap(), before, "a save mid-drag writes the document before the drag");
    core.pointer_up(9, 8_000);
    assert_ne!(core.save_document(&[1; 16]).unwrap(), before, "the drop is the edit");
}

#[test]
fn rectangle_tap_and_delete() {
    let mut core = three_lines();
    core.set_select_mode(SelectMode::Rectangle);
    gesture(&mut core, &[[380.0, 280.0], [500.0, 350.0], [620.0, 420.0]]);
    assert_eq!(core.selection_count(), 2);
    let before = crate::scene::ink(core.infinite_scene());
    core.delete_selection();
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1);
    assert_eq!(core.selection_count(), 0);
    core.undo();
    assert_eq!(crate::scene::ink(core.infinite_scene()), before);
    gesture(&mut core, &[[450.0, 502.0]]);
    assert_eq!(core.selection_count(), 1);
    near(bounds(&core), [398.5, 498.5, 601.5, 501.5]);
    gesture(&mut core, &[[450.0, 700.0]]);
    assert_eq!(core.selection_count(), 0, "a tap on empty canvas clears");
    lasso(&mut core, 700.0, 100.0, 900.0, 200.0);
    assert_eq!(core.selection_count(), 0);
    assert_eq!(core.history.undo.len(), 3, "selecting adds no undo step");
}

#[test]
fn a_save_during_a_drag_keeps_the_ink_where_it_was() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    let before = crate::scene::ink(core.infinite_scene());
    core.pointer_down(9, 500.0, 400.0, None, 0);
    core.pointer_move(9, 500.0, 650.0, None, 4_000);
    let frame = core.frame(W, H, 0);
    let selection = frame.selection.unwrap();
    assert!(selection.mesh.is_some_and(|m| !m.indices.is_empty()), "the first drag frame sends the strokes");
    assert_eq!(selection.moved, [0.0, 250.0]);
    assert!(core.frame(W, H, 0).selection.unwrap().mesh.is_none(), "and only once");
    let bytes = core.save_document(&[1; 16]).unwrap();
    let mut saved = Canvas::default();
    saved.open_document(&bytes).unwrap();
    assert_eq!(crate::scene::ink(saved.infinite_scene()), before);
    core.cancel_stroke();
    assert_eq!(crate::scene::ink(core.infinite_scene()), before);
    assert_eq!(core.infinite_scene().tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 3);
}

#[test]
fn strokes_from_far_apart_zoom_levels_move_together() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
    core.zoom_at(500.0, 500.0, 1e6);
    gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
    core.zoom_at(500.0, 500.0, 1e-6);
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 380.0, 620.0, 520.0);
    assert_eq!(core.selection_count(), 2, "the stroke too small to see is still selected");
    let tiny = vec![*core.interaction.select.strokes().iter().max().unwrap()];
    let before = core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, &tiny);
    gesture(&mut core, &[[500.0, 400.0], [600.0, 400.0]]);
    let after = core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, &tiny);
    near(after, [before[0] + 100.0, before[1], before[2] + 100.0, before[3]]);
}

#[test]
fn the_size_corner_doubles_size_and_width_and_the_rotate_handle_turns_it() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
    let old = bounds(&core);
    pull(&mut core, Corner::Size, [old[0] - old[2], old[3] - old[1]]);
    let new = bounds(&core);
    near(new, [2.0 * old[0] - old[2], old[1], old[2], 2.0 * old[3] - old[1]]);
    core.undo();
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
    let (b, _) = core.selection_box().unwrap();
    let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    let r = b[1] - ROTATE_HANDLE_PX;
    gesture(&mut core, &[[c[0], r], [c[0] + (c[1] - r), c[1]]]);
    let turned = bounds(&core);
    near(turned, [c[0] - 1.5, c[1] - 101.5, c[0] + 1.5, c[1] + 101.5]);
}

pub(crate) fn pull(core: &mut Canvas, corner: Corner, by: [f64; 2]) {
    hold(core, corner, by);
    core.pointer_up(77, 0);
}

fn hold(core: &mut Canvas, corner: Corner, by: [f64; 2]) {
    let (b, _) = core.selection_box().unwrap();
    let at = [if corner == Corner::Shape { b[2] - 17.0 } else { b[0] + 11.0 }, b[3] - 9.0];
    core.start_pull(77, at, corner);
    core.pointer_move(77, at[0] + by[0] / 2.0, at[1] + by[1] / 2.0, None, 0);
    core.frame(W, H, 0);
    core.pointer_move(77, at[0] + by[0], at[1] + by[1], None, 0);
}

fn hook(tool: Tool) -> Canvas {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    core.set_tool(tool);
    gesture(&mut core, &[[400.0, 300.0], [400.0, 340.0], [400.0, 380.0], [460.0, 380.0], [520.0, 380.0]]);
    gesture(&mut core, &[[430.0, 310.0], [500.0, 340.0]]);
    core.set_tool(Tool::Select);
    lasso(&mut core, 340.0, 240.0, 580.0, 440.0);
    assert_eq!(core.selection_count(), 2);
    core
}

fn first_point(core: &Canvas) -> [f64; 2] {
    let selection = core.interaction.select.strokes();
    let start = core.infinite_scene().screen_strokes(&core.view.camera, [W, H], &selection[..1], [0.0; 2])[0].points[0];
    [f64::from(start.x), f64::from(start.y)]
}

#[test]
fn the_shape_corner_sets_width_and_height_apart_and_flips_past_the_far_edges() {
    for tool in [Tool::Draw, Tool::Highlight] {
        for by in [[60.0, -30.0], [-40.0, 90.0], [-300.0, 0.0], [0.0, -250.0], [-300.0, -250.0]] {
            let mut core = hook(tool);
            let before = crate::scene::ink(core.infinite_scene());
            let old = bounds(&core);
            let steps = core.history.undo.len();
            pull(&mut core, Corner::Shape, by);
            let far = [old[2] + by[0], old[3] + by[1]];
            near(bounds(&core), [old[0].min(far[0]), old[1].min(far[1]), old[0].max(far[0]), old[1].max(far[1])]);
            let start = first_point(&core);
            let [left, top, right, bottom] = bounds(&core);
            assert_eq!(start[0] < (left + right) / 2.0, far[0] > old[0], "{by:?} mirrors left and right: {start:?}");
            assert_eq!(start[1] < (top + bottom) / 2.0, far[1] > old[1], "{by:?} mirrors up and down: {start:?}");
            assert_eq!(core.history.undo.len(), steps + 1);
            let after = crate::scene::ink(core.infinite_scene());
            core.undo();
            assert_eq!(crate::scene::ink(core.infinite_scene()), before);
            core.redo();
            assert_eq!(crate::scene::ink(core.infinite_scene()), after);
        }
    }
}

#[test]
fn the_shape_corner_never_makes_ink_vanish_and_keeps_the_side_the_pointer_is_on() {
    for (past, left_of_the_edge) in [(1.0, false), (-1.0, true)] {
        let mut core = hook(Tool::Draw);
        let old = bounds(&core);
        pull(&mut core, Corner::Shape, [old[0] - old[2] + past, old[1] - old[3] + past]);
        let new = bounds(&core);
        for axis in [0, 1] {
            assert!((new[axis + 2] - new[axis] - 7.0).abs() < 0.1, "a pen of 3 and 4 more: {new:?}");
            let edge = if left_of_the_edge { new[axis + 2] } else { new[axis] };
            assert!((edge - old[axis]).abs() < 0.1, "{new:?} from {old:?}");
        }
    }
}

#[test]
fn a_straight_line_only_grows_along_itself() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    let old = bounds(&core);
    pull(&mut core, Corner::Shape, [100.0, 300.0]);
    near(bounds(&core), [old[0], old[1], old[2] + 100.0, old[3]]);
    pull(&mut core, Corner::Shape, [-900.0, -900.0]);
    near(bounds(&core), [old[0] - 597.0, old[1], old[0], old[3]]);
}

#[test]
fn a_press_or_a_shake_on_a_corner_changes_nothing() {
    for corner in [Corner::Shape, Corner::Size] {
        for by in [[0.0, 0.0], [1.0, -1.0]] {
            let mut core = hook(Tool::Draw);
            let steps = core.history.undo.len();
            let before = crate::scene::ink(core.infinite_scene());
            pull(&mut core, corner, by);
            assert_eq!((core.history.undo.len(), crate::scene::ink(core.infinite_scene())), (steps, before));
        }
    }
}

#[test]
fn a_second_pull_works_from_the_box_as_it_stands_after_a_turn_or_a_flip() {
    let mut core = hook(Tool::Draw);
    let (b, _) = core.selection_box().unwrap();
    let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    gesture(&mut core, &[[c[0], b[1] - ROTATE_HANDLE_PX], [c[0] + 80.0, c[1] - 60.0]]);
    for by in [[50.0, 20.0], [-400.0, 0.0], [30.0, -10.0]] {
        let old = bounds(&core);
        pull(&mut core, Corner::Shape, by);
        let right = old[2] + by[0];
        near(bounds(&core), [old[0].min(right), old[1], old[0].max(right), old[3] + by[1]]);
    }
    let old = bounds(&core);
    pull(&mut core, Corner::Size, [-20.0, 0.0]);
    let new = bounds(&core);
    assert!(new[0] < old[0] && (new[2] - old[2]).abs() < 0.1 && (new[1] - old[1]).abs() < 0.1, "{new:?} from {old:?}");
}

#[test]
fn the_size_corner_keeps_the_shape_and_never_flips() {
    let mut core = hook(Tool::Draw);
    let old = bounds(&core);
    pull(&mut core, Corner::Size, [900.0, -900.0]);
    let new = bounds(&core);
    near(new, [old[2] - 4.0, old[1], old[2], old[1] + 4.0 * (old[3] - old[1]) / (old[2] - old[0])]);
    assert!(first_point(&core)[0] < (new[0] + new[2]) / 2.0);
}

#[test]
fn only_the_two_lower_corners_resize() {
    let mut core = hook(Tool::Draw);
    let (b, _) = core.selection_box().unwrap();
    for (x, out) in [(b[0], -1.0), (b[2], 1.0)] {
        for y in [b[1], b[3]] {
            let below = if y == b[1] { -1.0 } else { 1.0 };
            core.pointer_down(9, x + 6.0 * out, y + 6.0 * below, None, 0);
            assert!(matches!(core.interaction.select.gesture(), Some(Selecting::Lasso { .. })));
            core.cancel_stroke();
            core.pointer_down(9, x - 6.0 * out, y - 6.0 * below, None, 0);
            core.pointer_move(9, x + 40.0 * out, y + 40.0 * below, None, 0);
            let drag = core.interaction().drag.unwrap();
            assert_eq!((drag.scale, drag.angle, drag.stretch), (1.0, 0.0, None), "a press inside the box moves it");
            core.cancel_stroke();
        }
    }
}

fn same_box(now: &[f32], held: &[f32]) {
    assert!(now.iter().zip(held).all(|(a, b)| (a - b).abs() < 0.01), "the box moved from {held:?} to {now:?} when let go");
}

#[test]
fn the_box_of_a_fast_stroke_stays_where_it_was_let_go() {
    for by in [[900.0, 0.0], [0.0, 500.0], [-700.0, 300.0], [-500.0, -600.0]] {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        core.set_tool(Tool::Draw);
        gesture(&mut core, &[[400.0, 300.0], [450.0, 360.0], [510.0, 280.0], [530.0, 390.0], [580.0, 350.0]]);
        core.set_tool(Tool::Select);
        lasso(&mut core, 340.0, 240.0, 640.0, 440.0);
        assert_eq!(core.selection_count(), 1);
        let first = core.frame(W, H, 0).selection.unwrap().bounds;
        hold(&mut core, Corner::Shape, by);
        let held = core.frame(W, H, 0).selection.unwrap().bounds;
        for axis in 0..2 {
            let side = if by[axis] < f64::from(first[axis] - first[axis + 2]) { axis + 2 } else { axis };
            assert!((held[side] - first[axis]).abs() < 0.01, "the upper left corner stays put");
        }
        core.pointer_up(77, 0);
        same_box(&core.frame(W, H, 0).selection.unwrap().bounds, &held);
    }
}

#[test]
fn a_pulled_picture_is_the_ink_it_becomes() {
    for tool in [Tool::Draw, Tool::Highlight] {
        for by in [[120.0, -30.0], [-420.0, -200.0]] {
            let mut core = hook(tool);
            core.frame(W, H, 0);
            hold(&mut core, Corner::Shape, by);
            let held = core.frame(W, H, 0).selection.unwrap();
            let floating = held.mesh.unwrap();
            let at = [0, 1].map(|i| held.pivot[i] + held.moved[i]);
            assert_eq!((held.scale, held.angle), (1.0, 0.0));
            assert!(core.frame(W, H, 0).selection.unwrap().mesh.is_none(), "a picture that did not change is sent once");
            core.pointer_up(77, 0);
            let frame = core.frame(W, H, 0);
            same_box(&frame.selection.unwrap().bounds, &held.bounds);
            let tile = frame.tiles.iter().find(|tile| tile.changed_mesh.is_some()).unwrap();
            let rest = tile.changed_mesh.as_ref().unwrap();
            let (t, shown) = (tile.transform, &floating.outline_points);
            assert_eq!(shown.len(), rest.outline_points.len());
            for (i, (a, b)) in shown.iter().zip(&rest.outline_points).enumerate() {
                let b = b * t.scale + [t.translate_x, t.translate_y][i % 2];
                assert!((a + at[i % 2] - b).abs() < 0.02, "{tool:?} {by:?} point {i}: {} and {b}", a + at[i % 2]);
            }
        }
    }
}

#[test]
fn flipped_ink_is_ink_like_any_other() {
    let mut core = hook(Tool::Draw);
    pull(&mut core, Corner::Shape, [-300.0, -30.0]);
    let ink = crate::scene::ink(core.infinite_scene());
    let shown = bounds(&core);
    let mut opened = Canvas::default();
    opened.open_document(&core.save_document(&[1; 16]).unwrap()).unwrap();
    opened.frame(W, H, 0);
    assert_eq!(crate::scene::ink(opened.infinite_scene()), ink);
    opened.set_tool(Tool::Select);
    let start = first_point(&core);
    gesture(&mut opened, &[start]);
    assert_eq!(opened.selection_count(), 1, "a tap on flipped ink picks it");

    assert!(core.copy_selection());
    core.paste(shown[0] + 300.0, shown[1]);
    near(bounds(&core), [shown[0] + 300.0, shown[1], shown[2] + 300.0, shown[3]]);

    opened.set_tool(Tool::ErasePart);
    gesture(&mut opened, &[[shown[0] + 60.0, shown[1] - 20.0], [shown[0] + 60.0, shown[3] + 20.0]]);
    assert_eq!(crate::scene::ink(opened.infinite_scene()).len(), 4, "a rub across splits both strokes");
    opened.undo();
    opened.set_tool(Tool::EraseStroke);
    gesture(&mut opened, &[[shown[0] + 60.0, shown[1] - 20.0], [shown[0] + 60.0, shown[3] + 20.0]]);
    assert!(crate::scene::ink(opened.infinite_scene()).is_empty());
}

#[test]
fn pasted_strokes_never_share_a_tile_with_earlier_ink() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
    core.copy_selection();
    let last = crate::scene::ink(core.infinite_scene()).last().unwrap().0;
    core.paste(400.0, 498.5);
    let pasted: HashSet<usize> = core.interaction.select.strokes().iter().map(|&(tile, _)| tile).collect();
    assert!(!pasted.contains(&last), "pasted onto the last stroke's spot, still a tile of its own");
    let after = crate::scene::ink(core.infinite_scene());
    assert!(after.iter().filter(|s| pasted.contains(&s.0)).count() == core.interaction.select.strokes().len());
    core.set_tool(Tool::Draw);
    gesture(&mut core, &[[400.0, 520.0], [600.0, 520.0]]);
    assert!(!pasted.contains(&crate::scene::ink(core.infinite_scene()).last().unwrap().0), "nor with later ink");
}

#[test]
fn dragging_a_fresh_clone_lifts_its_sent_tiles_instead_of_a_new_mesh() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 280.0, 620.0, 420.0);
    core.clone_selection();
    let shown = core.frame(W, H, 0).tiles;
    let cloned: HashSet<u64> = core.interaction.select.strokes().iter().map(|&(tile, _)| tile as u64).collect();
    assert!(!cloned.contains(&0), "the clone starts its own tile");
    let before = crate::scene::ink(core.infinite_scene());
    let (b, _) = core.selection_box().unwrap();
    let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    core.pointer_down(9, c[0], c[1], None, 0);
    core.pointer_move(9, c[0], c[1] + 50.0, None, 4_000);
    let frame = core.frame(W, H, 0);
    let selection = frame.selection.unwrap();
    assert!(selection.mesh.is_none(), "no new mesh for strokes already sent");
    let lifted = selection.lifted.unwrap();
    assert_eq!(lifted.iter().map(|tile| tile.id).collect::<HashSet<_>>(), cloned);
    for tile in &lifted {
        let sent = shown.iter().find(|s| s.id == tile.id).unwrap();
        assert_eq!((tile.transform, &tile.bounds), (sent.transform, &sent.bounds));
    }
    assert!(frame.tiles.iter().all(|tile| !cloned.contains(&tile.id)), "lifted tiles leave the committed ink");
    assert!(core.frame(W, H, 0).selection.unwrap().lifted.is_none(), "and are sent once");
    core.cancel_stroke();
    let back = core.frame(W, H, 0);
    assert!(cloned.iter().all(|id| back.tiles.iter().any(|t| t.id == *id && t.changed_mesh.is_some())),
        "a cancelled drag resends what it lifted");
    assert_eq!(crate::scene::ink(core.infinite_scene()), before);

    core.pointer_down(9, c[0], c[1], None, 0);
    core.pointer_move(9, c[0], c[1] + 50.0, None, 4_000);
    assert!(core.frame(W, H, 0).selection.unwrap().lifted.is_some());
    core.pointer_up(9, 8_000);
    let dropped = core.frame(W, H, 0);
    for id in &cloned {
        let tile = dropped.tiles.iter().find(|t| t.id == *id).unwrap();
        let old = shown.iter().find(|s| s.id == *id).unwrap();
        assert!(tile.changed_mesh.is_some(), "a drop resends the moved tile");
        assert!((tile.bounds[1] - old.bounds[1] - 50.0).abs() < 0.01, "{:?} moved from {:?}", tile.bounds, old.bounds);
    }

    let clone_tile = *cloned.iter().next().unwrap() as usize;
    assert_eq!(cloned.len(), 1);
    assert_eq!(crate::scene::ink(core.infinite_scene()).iter().filter(|s| s.0 == clone_tile).count(), 2, "both clones share their tile");
    lasso(&mut core, 380.0, 360.0, 620.0, 390.0);
    assert_eq!(core.interaction.select.strokes().len(), 1);
    assert_eq!(core.interaction.select.strokes()[0].0, clone_tile);
    core.frame(W, H, 0);
    let (b, _) = core.selection_box().unwrap();
    let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    core.pointer_down(9, c[0], c[1], None, 0);
    core.pointer_move(9, c[0], c[1] + 50.0, None, 4_000);
    let selection = core.frame(W, H, 0).selection.unwrap();
    assert!(selection.lifted.is_none() && selection.mesh.is_some(), "part of a tile is sent as a mesh");
}

#[test]
fn clone_cut_and_paste_make_independent_strokes() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    let original = bounds(&core);
    core.clone_selection();
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 4);
    near(bounds(&core), original.map(|v| v + 24.0));
    assert!(!core.can_paste(), "clone leaves the clipboard alone");
    core.set_tool(Tool::EraseStroke);
    gesture(&mut core, &[[550.0, 424.0]]);
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 3, "erasing the clone");
    core.set_tool(Tool::Select);
    assert!(core.infinite_scene().pick_at(&core.view.camera, core.view.viewport, [550.0, 400.0], 8.0).is_some(), "the original stays");

    lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
    core.cut_selection();
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 2);
    assert!(core.can_paste());
    let bytes = core.save_document(&[1; 16]).unwrap();
    core.open_document(&bytes).unwrap();
    core.set_tool(Tool::Select);
    core.paste(100.0, 100.0);
    core.paste(100.0, 600.0);
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 4, "the clipboard survives opening a canvas and pastes twice");
    near(bounds(&core), [100.0, 600.0, 100.0 + original[2] - original[0], 600.0 + original[3] - original[1]]);
}

#[test]
fn clones_and_pastes_share_points_and_land_where_copies_did() {
    use std::sync::Arc;
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    for y in [300.0, 400.0] {
        let line: Vec<[f64; 2]> = (0..40).map(|i| [400.0 + 5.0 * f64::from(i), y + f64::from(i % 2) * 3.0]).collect();
        gesture(&mut core, &line);
    }
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 280.0, 620.0, 420.0);
    let view = |core: &Canvas| (core.view.camera.clone(), core.view.viewport);
    let screen = |core: &Canvas| {
        let (camera, viewport) = view(core);
        core.infinite_scene().screen_strokes(&camera, viewport, core.interaction.select.strokes(), [0.0; 2])
    };
    let points = |core: &Canvas| -> Vec<Arc<[canvas_model::stroke::Point]>> {
        let tiles = core.infinite_scene().tiles();
        core.interaction.select.strokes().iter().map(|&(t, i)| tiles[t].strokes[i].shared_points().root().clone()).collect()
    };
    let (source, source_points) = (screen(&core), points(&core));
    let close = |a: &[canvas_model::scene::ScreenStroke], b: &[canvas_model::scene::ScreenStroke], shift: f32| {
        assert_eq!(a.len(), b.len());
        for (a, b) in a.iter().zip(b) {
            assert_eq!(a.points.len(), b.points.len());
            for (p, q) in a.points.iter().zip(&b.points) {
                assert!((p.x + shift - q.x).abs() < 1e-3 && (p.y + shift - q.y).abs() < 1e-3 && (p.width - q.width).abs() < 1e-4,
                    "{p:?} + {shift} != {q:?}");
            }
        }
    };

    core.clone_selection();
    close(&source, &screen(&core), 24.0);
    assert!(points(&core).iter().zip(&source_points).all(|(a, b)| Arc::ptr_eq(a, b)), "a clone shares its points");

    core.copy_selection();
    core.paste(380.0 + 50.0, 280.0);
    let pasted = points(&core);
    assert!(pasted.iter().zip(&source_points).all(|(a, b)| Arc::ptr_eq(a, b)), "a paste at the copied zoom shares them");

    core.zoom_at(W / 2.0, H / 2.0, 2.0);
    core.paste(100.0, 100.0);
    assert!(points(&core).iter().zip(&source_points).all(|(a, b)| Arc::ptr_eq(a, b)), "a paste at another zoom shares them too");
    let scaled = screen(&core);
    assert_eq!(scaled.len(), source.len());
    for (a, b) in source.iter().zip(&scaled) {
        let [dx, dy] = [b.points[0].x - a.points[0].x, b.points[0].y - a.points[0].y];
        for (p, q) in a.points.iter().zip(&b.points) {
            assert!((p.x + dx - q.x).abs() < 1e-2 && (p.y + dy - q.y).abs() < 1e-2, "{p:?} moved unevenly to {q:?}");
        }
    }
    core.zoom_at(W / 2.0, H / 2.0, 0.5);

    core.set_tool(Tool::EraseStroke);
    gesture(&mut core, &[[source[0].points[1].x as f64 + 24.0, source[0].points[1].y as f64 + 24.0]]);
    assert!(source_points.iter().all(|p| Arc::strong_count(p) > 1), "erasing a clone leaves shared points alone");
}

#[test]
fn review_fixes_thin_resize_cut_and_merge_and_zoom() {
    let mut core = three_lines();
    lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
    let before = crate::scene::ink(core.infinite_scene());
    let (b, _) = core.selection_box().unwrap();
    for corner in [Corner::Size, Corner::Shape] {
        pull(&mut core, corner, [0.0; 2]);
        assert_eq!(crate::scene::ink(core.infinite_scene()), before, "pressing a corner of a thin line without moving changes nothing");
    }
    let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    pull(&mut core, Corner::Size, [50.0, 0.0]);
    let shrunk = bounds(&core);
    assert!((shrunk[2] - shrunk[0] - 153.0).abs() < 0.1, "a thin line can shrink: {shrunk:?}");

    core.pan(20.0, 0.0);
    core.pointer_down(9, c[0] + 20.0, c[1], None, 0);
    core.pointer_move(9, c[0] + 70.0, c[1], None, 1);
    let camera = core.view.camera.clone();
    core.zoom_at(500.0, 400.0, 2.0);
    core.pan(10.0, 0.0);
    core.home();
    assert_eq!(core.view.camera, camera, "no zoom, pan or home during a drag");
    core.pointer_up(9, 2);
    core.home();

    core.restyle_selection(false, Some(0xD93025), None, false);
    core.clear_selection();
    lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
    let steps = core.history.undo.len();
    core.restyle_selection(false, Some(0x1E64E8), None, true);
    assert_eq!(core.history.undo.len(), steps + 1, "a new selection never merges into an old restyle");
}

#[test]
fn cut_keeps_strokes_too_small_to_copy() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
    core.zoom_at(500.0, 500.0, 1e6);
    gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
    core.zoom_at(500.0, 500.0, 1e-6);
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 380.0, 620.0, 520.0);
    assert_eq!(core.selection_count(), 2);
    core.cut_selection();
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1, "the tiny stroke that could not be copied stays");
    assert_eq!(core.clipboard.len(), 1);
}

#[test]
fn merged_pen_colors_invalidate_each_frame_and_round_trip_exactly() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    for y in [400.0, 420.0, 440.0] {
        gesture(&mut core, &[[400.0, y], [600.0, y]]);
    }
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 380.0, 620.0, 480.0);
    assert_eq!(core.selection_count(), 3);
    core.frame(W, H, 0);
    let before = core.save_document(&[1; 16]).unwrap();
    let steps = core.history.undo.len();
    for (color, merge) in [(0xFFD93025, false), (0xFF188038, true)] {
        core.restyle_selection(false, Some(color), None, merge);
        let frame = core.frame(W, H, 0);
        assert!(!frame.changed.unwrap().only_added);
        assert!(frame.tiles.iter().any(|t| t.changed_mesh.is_some()));
        assert!(crate::scene::ink(core.infinite_scene()).iter().all(|s| s.3.color == color));
    }
    let after = core.save_document(&[1; 16]).unwrap();
    assert_eq!(core.history.undo.len(), steps + 1);
    core.undo();
    assert!(!core.frame(W, H, 0).changed.unwrap().only_added);
    assert_eq!(core.save_document(&[1; 16]).unwrap(), before);
    core.redo();
    assert!(!core.frame(W, H, 0).changed.unwrap().only_added);
    assert_eq!(core.save_document(&[1; 16]).unwrap(), after);
}

#[test]
fn restyle_changes_one_kind_and_not_the_tool() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    core.set_pen_style(0x1E64E8, 3.0);
    gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
    core.set_tool(Tool::Highlight);
    gesture(&mut core, &[[400.0, 450.0], [600.0, 450.0]]);
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 380.0, 620.0, 480.0);
    assert_eq!(core.selection_count(), 2);
    let before = crate::scene::ink(core.infinite_scene());
    core.restyle_selection(false, Some(0xD93025), Some(6.0), false);
    let after = crate::scene::ink(core.infinite_scene());
    assert_eq!(after[0].3, StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFFD9_3025 });
    assert!(after[0].2.iter().all(|p| (p.width - 6.0).abs() < 1e-4));
    assert_eq!(after[1], before[1], "the highlighter is untouched");
    core.restyle_selection(true, Some(0x34C759), None, false);
    assert_eq!(crate::scene::ink(core.infinite_scene())[1].3.color, 0xFF34_C759);
    core.restyle_selection(false, None, Some(6.0), false);
    assert_eq!(core.history.undo.len(), 4, "a no-op restyle adds no undo step");
    assert_eq!(core.tools.pen, (0xFF1E_64E8, 3.0), "the pen keeps its own color and width");
    core.undo();
    core.undo();
    assert_eq!(crate::scene::ink(core.infinite_scene()), before);
    core.set_tool(Tool::Select);
    lasso(&mut core, 380.0, 380.0, 620.0, 480.0);
    for (i, width) in [4.0, 5.0, 6.0].into_iter().enumerate() {
        core.restyle_selection(false, None, Some(width), i > 0);
    }
    assert_eq!(core.history.undo.len(), 3, "a slider drag is one undo step");
    core.undo();
    assert_eq!(crate::scene::ink(core.infinite_scene()), before);
}

#[test]
fn fit_all_view_history_and_navigation_keep_ink_undo_intact() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    core.pan(400.0, 300.0);
    assert!(!core.can_view_back());
    core.fit_all();
    assert_eq!(core.view.camera, Camera::default(), "empty canvas fits to Home");
    assert!(core.can_view_back());
    assert!(core.view_back());
    assert!(!core.can_view_back());
    core.home();
    assert_eq!(core.view.view_history.len(), 1);
    core.home();
    assert_eq!(core.view.view_history.len(), 1, "no-op home from Home pushes no view history");
    core.load_scene(0, 0);
    core.frame(W, H, 0);
    core.home();
    assert!(!core.can_view_back(), "home from initial Home pushes no view history");

    core.home();
    core.set_pen_style(0x1E64E8, 4.0);
    gesture(&mut core, &[[100.0, 120.0], [220.0, 120.0]]);
    let rev_before_restyle = core.navigation_revision();
    core.set_tool(Tool::Select);
    core.pointer_down(99, 160.0, 120.0, None, 10_000);
    core.pointer_up(99, 12_000);
    core.restyle_selection(false, Some(0x188038), None, false);
    core.restyle_selection(false, Some(0xD93025), None, true);
    assert!(core.navigation_revision() > rev_before_restyle);
    assert!(
        core.minimap_update(168.0 / 120.0, 0).snapshot.unwrap().strokes.iter().any(|s| s.color == 0xFFD9_3025),
        "merged restyle invalidates minimap cache cleanly",
    );
    core.undo();
    core.clear_selection();
    core.set_tool(Tool::Draw);
    core.pan(-1200.0, -900.0);
    core.set_pen_style(0xD93025, 4.0);
    gesture(&mut core, &[[700.0, 620.0], [880.0, 620.0]]);
    let ink_undo = core.history.undo.len();
    assert_eq!(ink_undo, 2);

    for i in 0..25 {
        core.pan(50.0 + i as f64, 10.0);
        core.fit_all();
    }
    assert_eq!(core.view.view_history.len(), MAX_VIEW_HISTORY, "view history caps cleanly at 20");
    assert_eq!(core.history.undo.len(), ink_undo, "navigation never changes drawing undo");
    let snapshot = core.minimap_update(168.0 / 120.0, 0).snapshot.unwrap();
    assert!(snapshot.has_ink);
    assert!(snapshot.can_view_back);
    assert!(snapshot.strokes.iter().any(|s| s.color == 0xFF1E_64E8));
    assert!(snapshot.strokes.iter().any(|s| s.color == 0xFFD9_3025));

    core.fit_all();
    assert_eq!(core.history.undo.len(), ink_undo);
    let far_camera = core.view.camera.clone();
    core.minimap_begin_navigation(168.0 / 120.0);
    let frozen = core.view.minimap_frozen.clone().unwrap();
    core.minimap_jump_normalized(0.02, 0.02);
    assert_eq!(core.view.minimap_frozen, Some(frozen), "drag extent stays frozen across moves");
    core.minimap_jump_normalized(0.8, 0.8);
    core.minimap_end_navigation();
    assert!(core.view.minimap_frozen.is_none());
    assert!(core.view_back());
    assert_eq!(core.view.camera, far_camera, "one slide gesture records a single back step");
}

#[test]
fn bookmarks_persist_validate_and_center_across_screen_sizes() {
    let mut core = Canvas::default();
    core.frame(1440.0, 900.0, 0);
    core.set_pen_style(0x188038, 3.0);
    gesture(&mut core, &[[620.0, 400.0], [820.0, 400.0]]);
    core.zoom_at(720.0, 450.0, 4.0);
    core.pan(-140.0, 85.0);
    let target_pos = core.view.camera.pos.clone();
    let target_level = core.view.camera.view_level;
    let target_zoom = core.view.camera.zoom;

    assert!(core.save_bookmark("   ".to_string()).is_some());
    assert!(core.save_bookmark("  Lecture 1  ".to_string()).is_none());
    assert!(core.save_bookmark("lecture 1".to_string()).is_some());
    assert_eq!(core.bookmarks()[0].name, "Lecture 1");
    assert!(core.rename_bookmark(0, "Formulas".to_string()).is_none());
    let id = [17_u8; 16];
    let bytes = core.save_document(&id).unwrap();

    let mut reopened = Canvas::default();
    assert_eq!(reopened.open_document(&bytes).unwrap(), id);
    assert!(!reopened.can_view_back());
    reopened.frame(375.0, 740.0, 0);
    reopened.home();
    assert!(reopened.jump_to_bookmark(0));
    assert_eq!(reopened.view.camera.pos, target_pos);
    assert_eq!(reopened.view.camera.view_level, target_level);
    assert_eq!(reopened.view.camera.zoom, target_zoom);
    let screen = reopened.view.camera.canvas_to_screen(&target_pos, 375.0, 740.0);
    near([screen[0], screen[1], 0.0, 0.0], [187.5, 370.0, 0.0, 0.0]);

    let snap = reopened.minimap_update(140.0 / 100.0, 0).snapshot.unwrap();
    assert_eq!(snap.pins.len(), 1);
    assert_eq!(snap.pins[0].name, "Formulas");
    reopened.fit_all();
    assert!(
        reopened.minimap_update(140.0 / 100.0, 0).snapshot.unwrap().pins.iter().any(|p| p.name == "Formulas"),
        "bookmark pin stays within minimap extent even after Fit all frames ink elsewhere",
    );
    assert!(reopened.delete_bookmark(0));
    assert!(reopened.bookmarks().is_empty());
    assert!(!reopened.delete_bookmark(0));
}

#[test]
fn minimap_is_continuous_across_level_boundary_and_draws_real_curves() {
    let mut core = Canvas::default();
    core.frame(1440.0, 900.0, 0);
    core.set_pen_style(0xD93025, 4.0);
    gesture(&mut core, &[[400.0, 300.0], [700.0, 300.0], [700.0, 500.0]]);

    let above = core.minimap_update(1.4, 0).snapshot.unwrap();
    assert_eq!(above.strokes.len(), 1);
    assert_eq!(above.strokes[0].points.len(), 6, "L-shape polyline keeps all 3 vertices");
    let w_above = above.vp_right - above.vp_left;

    core.zoom_at(720.0, 450.0, 1.0 / 1.02);
    let below_tiny = core.minimap_update(1.4, 0).snapshot.unwrap();
    assert_eq!(core.view.camera.view_level, -1);
    let w_below_tiny = below_tiny.vp_right - below_tiny.vp_left;
    assert!(
        (w_below_tiny - w_above).abs() < 0.03,
        "viewport rect must not jump across 1.0x boundary: above={w_above}, below={w_below_tiny}",
    );
    assert_eq!(below_tiny.strokes[0].points.len(), 6);

    core.home();
    core.zoom_at(720.0, 450.0, 1.0 / 1.5);
    assert_eq!(core.view.camera.view_level, -1);
    let out_1_5x = core.minimap_update(1.4, 0).snapshot.unwrap();
    let stroke_span_x = out_1_5x.strokes[0].points[2] - out_1_5x.strokes[0].points[0];
    assert!(stroke_span_x > 0.12, "stroke must stay full-scale at -1.5x, got span {stroke_span_x}");
    let vp_w = out_1_5x.vp_right - out_1_5x.vp_left;
    assert!(vp_w > 0.7, "viewport rect covers wide fraction at -1.5x, got {vp_w}");

    let before = core.view.camera.pos.clone();
    core.minimap_begin_navigation(1.4);
    core.minimap_jump_normalized(0.15, 0.25);
    core.minimap_end_navigation();
    let moved = core.view.camera.pos.relative_to(&before, core.view.camera.view_level, core.view.camera.zoom);
    assert!(moved[0].hypot(moved[1]) > 50.0, "minimap navigation works smoothly at -1.5x: {moved:?}");

    gesture(&mut core, &[[200.0, 200.0], [500.0, 200.0]]);
    core.fit_all();
    assert!(core.zoom_readout() != "1/1.5×" || core.view.camera.pos != before);
}

#[test]
fn minimap_keeps_drawings_visible_across_deep_zoom_levels() {
    let mut core = Canvas::default();
    core.frame(1440.0, 900.0, 0);
    core.zoom_at(720.0, 450.0, 1.0 / 1.5);
    core.set_pen_style(0xD93025, 4.0);
    gesture(&mut core, &[[400.0, 300.0], [700.0, 300.0], [700.0, 500.0]]);

    core.home();
    core.set_pen_style(0x1E64E8, 3.0);
    gesture(&mut core, &[[710.0, 440.0], [712.0, 440.0]]);

    for (view_level, zoom) in [(1, 6560.0), (2, 2328.0), (6, 100.0), (104, 10.0)] {
        core.view.camera.view_level = view_level;
        core.view.camera.zoom = zoom;
        core.bump_nav();
        let snap = core.minimap_update(1.4, 0).snapshot.unwrap();
        assert!(snap.has_ink);
        assert_eq!(
            snap.strokes.len(),
            2,
            "drawings from level -1 and 0 must both stay visible at view_level={view_level}",
        );
        assert_eq!(snap.strokes[0].points.len(), 6);
        assert!(snap.strokes[0].points.iter().all(|v| v.is_finite()));
        assert!(snap.vp_left.is_finite() && snap.vp_right.is_finite());
    }

    core.view.camera.view_level = 2;
    core.view.camera.zoom = 2328.0;
    core.bump_nav();
    let pre_jump = core.view.camera.pos.clone();
    core.minimap_begin_navigation(1.4);
    core.minimap_jump_normalized(0.2, 0.2);
    core.minimap_end_navigation();
    assert_ne!(core.view.camera.pos, pre_jump);
}

#[test]
fn dashed_ink_keeps_its_runs_through_zoom_reload_and_clipboard_edits() {
    let mut core = Canvas::default();
    core.frame(W, H, 0);
    core.tools.pen_kind = canvas_model::stroke::PenKind::Dashed;
    core.set_smoothing(0.5);
    core.pointer_down(1, 400.0, 400.0, Some(0.1), 0);
    for i in 1..=60 {
        core.pointer_move(1, 400.0 + 3.0 * i as f64, 400.0 + 10.0 * (0.1 * i as f64).sin(), Some(0.8), i * 4000);
    }
    let mut live = canvas_model::shape::Mesh::default();
    core.interaction.pen.stroke().unwrap().1.mesh(&mut live, None);
    assert!(live.outline_counts.len() >= 10);
    core.pointer_up(1, 244000);
    let verify = |core: &Canvas| {
        let strokes = crate::scene::ink(core.infinite_scene());
        assert_eq!(strokes.len(), 1);
        let mut mesh = canvas_model::shape::Mesh::default();
        mesh.append_ink(&strokes[0].2, [0.; 2], strokes[0].3.dash, false);
        assert_eq!(mesh, live);
    };
    verify(&core);
    core.zoom_at(500., 400., 4.);
    core.frame(W, H, 0);
    verify(&core);
    core.zoom_at(500., 400., 0.25);
    let bytes = core.save_document(&[4; 16]).unwrap();
    let mut reopened = Canvas::default();
    reopened.open_document(&bytes).unwrap();
    reopened.frame(W, H, 0);
    verify(&reopened);
    reopened.set_tool(Tool::Select);
    lasso(&mut reopened, 380., 370., 620., 430.);
    assert_eq!(reopened.selection_count(), 1);
    reopened.restyle_selection(false, Some(0x1E64E8), None, false);
    reopened.nudge_selection(50., 20.);
    assert!(reopened.copy_selection());
    reopened.clone_selection();
    reopened.paste(300., 300.);
    let copies = crate::scene::ink(reopened.infinite_scene());
    assert_eq!(copies.len(), 3);
    assert!(copies.iter().all(|s| s.3.dash.is_some() && s.3.color == 0xFF1E64E8));
    reopened.undo();
    reopened.undo();
    reopened.undo();
    reopened.undo();
    verify(&reopened);
}

#[test]
fn old_placed_bookmark_reopens_at_the_chosen_point() {
    let mut core = Canvas::default();
    core.frame(1440.0, 900.0, 0);
    core.zoom_at(720.0, 450.0, 4.0);
    let zoom = core.zoom_readout();
    let target = core.view.camera.screen_to_canvas(400.0, 330.0, 1440.0, 900.0);
    let mut reopened = Canvas::default();
    reopened.open_document(include_bytes!("../../test/fixtures/placed_bookmark.cnvl")).unwrap();
    reopened.frame(375.0, 740.0, 0);
    assert!(reopened.jump_to_bookmark(0));
    assert_eq!(reopened.view.camera.pos, target);
    assert_eq!(reopened.zoom_readout(), zoom);
    assert_eq!(reopened.bookmarks()[0].name, "A");
}

#[test]
fn bookmark_keeps_deep_coordinates_and_legacy_jumps() {
    let mut core = Canvas::default();
    core.open_document(include_bytes!("../../test/fixtures/corpus/infinite_ink_bookmarks.cnvl")).unwrap();
    core.frame(1000.0, 800.0, 0);
    assert!(core.jump_to_bookmark(1));
    let legacy = core.view.camera.clone();
    assert!(core.set_infinite_zoom(true).is_none());
    assert!(core.set_zoom_log10(40.0, false));
    let target = core.view.camera.pos.clone();
    assert!(core.save_bookmark("Deep".into()).is_none());
    assert!(core.jump_to_bookmark(1));
    assert_eq!(core.view.camera, legacy);
    assert!(core.jump_to_bookmark(2));
    assert_eq!(core.view.camera.pos, target);
    assert!((core.magnification_log10() - 40.0).abs() < 1e-4);
}
