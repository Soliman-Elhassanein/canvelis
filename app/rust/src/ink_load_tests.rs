use super::*;
use canvas_model::stroke::Stroke;
use crate::frames::Canvas;

const W: f64 = 1920.0;
const H: f64 = 1080.0;

fn rebuilt(frame: &FrameOut) -> usize {
    frame.tiles.iter().filter(|tile| tile.changed_mesh.is_some()).count()
}

fn gesture(core: &mut Canvas, id: u64, points: &[[f64; 2]], each: &mut dyn FnMut(&mut Canvas, usize)) {
    core.pointer_down(id, points[0][0], points[0][1], None, 0);
    for (i, p) in points.iter().enumerate().skip(1) {
        core.pointer_move(id, p[0], p[1], None, i as u64 * 8_000);
        each(core, i);
    }
    core.pointer_up(id, points.len() as u64 * 8_000);
}

fn loaded(count: usize, zoom: f64) -> Canvas {
    let mut core = Canvas::default();
    core.frame(W, H, 8_333);
    core.zoom_at(W / 2.0, H / 2.0, zoom);
    let columns = (count as f64 * W / H).sqrt().ceil() as usize;
    let step = [(W - 80.0) / columns as f64, (H - 80.0) / (count / columns + 1) as f64];
    for i in 0..count {
        let at = [40.0 + step[0] * (i % columns) as f64, 40.0 + step[1] * (i / columns) as f64];
        let anchor = core.view.camera.screen_to_canvas(at[0], at[1], W, H).at_level(core.view.camera.view_level);
        let unit = 1.0 / core.view.camera.zoom;
        let mut stroke = Stroke::new(anchor, (1.5 * unit) as f32, core.view.camera.zoom);
        stroke.push(0.0, 0.0, None, 0);
        stroke.push((step[0] * 0.8 * unit) as f32, (step[1] * 0.5 * unit) as f32, None, 10);
        core.infinite_scene_mut().add(stroke);
    }
    core.publish();
    core
}

fn writes_without_rebuilding_settled_ink(core: &mut Canvas, label: &str) {
    core.set_tool(Tool::Draw);
    let line: Vec<[f64; 2]> = (0..40).map(|i| [600.0 + 12.0 * f64::from(i), 500.0 + 4.0 * f64::from(i)]).collect();
    gesture(core, 3, &line, &mut |core, i| {
        let frame = core.frame(W, H, 8_333);
        assert_eq!(rebuilt(&frame), 0, "{label}: pen frame {i} rebuilt settled tiles");
        assert!(!frame.active_mesh.indices.is_empty(), "{label}: pen frame {i} lost the live stroke");
    });
    let landed = rebuilt(&core.frame(W, H, 8_333));
    assert!((1..=2).contains(&landed), "{label}: lifting the pen rebuilt {landed} tiles");
    assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: the frame after the pen kept rebuilding");
}

fn duplicates_and_writes(count: usize, zoom: f64) {
    let label = format!("{count} strokes at {zoom}x");
    let mut core = loaded(count, zoom);
    let tiles = core.frame(W, H, 8_333).tiles.len();
    assert!(tiles >= count / 512, "{label}: only {tiles} tiles on screen");
    for pan in [[0.0, 0.0], [3.0, 2.0], [-7.5, 4.25]] {
        core.pan(pan[0], pan[1]);
        assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: panning by {pan:?} rebuilt tiles");
    }
    writes_without_rebuilding_settled_ink(&mut core, &label);

    core.set_tool(Tool::Select);
    gesture(&mut core, 9, &[[2.0, 2.0], [W - 2.0, 2.0], [W - 2.0, H - 2.0], [2.0, H - 2.0], [2.0, 3.0]], &mut |_, _| {});
    let selected = core.selection_count() as usize;
    assert!(selected > count, "{label}: lasso picked {selected}");
    core.clone_selection();
    assert_eq!(core.selection_count() as usize, selected, "{label}: the clone is selected");
    assert_eq!(crate::scene::ink(core.infinite_scene()).len(), count + 1 + selected, "{label}: clone count");
    core.frame(W, H, 8_333);
    assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: the frame after cloning kept rebuilding");

    let (b, _) = core.selection_box().unwrap();
    let grip = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    let path: Vec<[f64; 2]> = (0..12).map(|i| [grip[0] + 9.0 * f64::from(i), grip[1] + 5.0 * f64::from(i)]).collect();
    gesture(&mut core, 4, &path, &mut |core, i| {
        let frame = core.frame(W, H, 8_333);
        let selection = frame.selection.as_ref().expect("dragging keeps the selection");
        if i > 1 {
            assert_eq!(rebuilt(&frame), 0, "{label}: drag frame {i} rebuilt tiles");
            assert!(selection.mesh.is_none(), "{label}: drag frame {i} resent the dragged mesh");
        }
    });
    core.frame(W, H, 8_333);
    assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: the frame after dragging kept rebuilding");

    core.clear_selection();
    writes_without_rebuilding_settled_ink(&mut core, &format!("{label} after cloning"));
}

#[test]
fn ten_thousand_strokes_duplicate_and_write_at_fractional_zoom() {
    duplicates_and_writes(10_000, 0.45158);
}

#[test]
fn ten_thousand_strokes_duplicate_and_write_at_normal_zoom() {
    duplicates_and_writes(10_000, 1.0);
}

#[test]
fn hundred_thousand_strokes_duplicate_and_write_at_fractional_zoom() {
    duplicates_and_writes(100_000, 0.45158);
}

#[test]
fn hundred_thousand_strokes_duplicate_and_write_at_normal_zoom() {
    duplicates_and_writes(100_000, 1.0);
}
