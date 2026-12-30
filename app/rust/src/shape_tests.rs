use std::f64::consts::{FRAC_PI_4, TAU};

use canvas_editor::{Corner, ERASER_RADIUS_PX, ROTATE_HANDLE_PX};
use canvas_model::figure::ShapeKind;
use canvas_model::paper::{PaperPattern, SpaceKind};
use canvas_model::stroke::Point;

use crate::api::{CoverSpecOut, NewCanvasConfig, PaperSpecOut, Tool};
use crate::export::*;
use crate::frames::Canvas;
use crate::stroke::Mesh;

const VIEW: [f64; 2] = [1000.0, 800.0];
const KINDS: [ShapeKind; 4] = [ShapeKind::Line, ShapeKind::Arrow, ShapeKind::Rectangle, ShapeKind::Ellipse];

type Spot = [f64; 2];

fn canvas(kind: ShapeKind) -> Canvas {
    let mut core = Canvas::default();
    core.frame(VIEW[0], VIEW[1], 16_667);
    core.set_shape_kind(kind);
    core.set_tool(Tool::Shape);
    core
}

fn pages(kind: ShapeKind) -> Canvas {
    let mut core = canvas(kind);
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages, page_width_mm: 210.0, page_height_mm: 297.0, infinite_zoom: false,
        default_paper: PaperSpecOut { pattern: PaperPattern::Blank, ..PaperSpecOut::default() },
        cover: CoverSpecOut::none(), assets: Vec::new(),
    });
    core.frame(VIEW[0], VIEW[1], 16_667);
    core
}

fn press(core: &mut Canvas, points: &[Spot]) {
    core.pointer_down(1, points[0][0], points[0][1], Some(0.3), 0);
    for (i, p) in points.iter().enumerate().skip(1) { core.pointer_move(1, p[0], p[1], Some(0.8), i as u64 * 4_000); }
}

fn drag(core: &mut Canvas, points: &[Spot]) {
    press(core, points);
    core.pointer_up(1, 1_000_000);
}

fn ink(core: &Canvas) -> Vec<Vec<Point>> {
    let snapshot = core.snapshot();
    std::iter::once(&snapshot.scene).chain(snapshot.pages.iter().map(|page| &page.scene))
        .flat_map(crate::scene::ink).map(|(_, _, points, _)| points).collect()
}

fn block([left, top]: Spot, [right, bottom]: Spot) -> Vec<Spot> {
    vec![[left, top], [right, top], [right, bottom], [left, bottom], [left, top]]
}

fn oval(center: Spot, [rx, ry]: [f64; 2]) -> Vec<Spot> {
    (0..=2_000).map(|i| (TAU * f64::from(i) / 2_000.0).sin_cos()).map(|(y, x)| [center[0] + rx * x, center[1] + ry * y]).collect()
}

fn triangles(mesh: &Mesh, place: impl Fn(Spot) -> Spot) -> Vec<[Spot; 3]> {
    let at = |i: u32| place([0, 1].map(|axis| f64::from(mesh.vertices[i as usize * 2 + axis])));
    mesh.indices.as_chunks::<3>().0.iter().map(|triangle| triangle.map(at)).collect()
}

fn on_screen(core: &mut Canvas) -> Vec<[Spot; 3]> {
    core.invalidate_tiles();
    let frame = core.frame(VIEW[0], VIEW[1], 16_667);
    frame.tiles.iter().chain(frame.pages.iter().flat_map(|page| &page.tiles)).flat_map(|tile| {
        let t = tile.transform;
        let [scale, x, y] = [t.scale, t.translate_x, t.translate_y].map(f64::from);
        triangles(tile.changed_mesh.as_ref().unwrap(), |p| [p[0] * scale + x, p[1] * scale + y])
    }).collect()
}

fn off_line(p: Spot, line: &[Spot]) -> f64 {
    line.windows(2).map(|pair| {
        let ([ax, ay], [bx, by]) = (pair[0], pair[1]);
        let [dx, dy] = [bx - ax, by - ay];
        let t = (((p[0] - ax) * dx + (p[1] - ay) * dy) / (dx * dx + dy * dy)).clamp(0.0, 1.0);
        (p[0] - ax - t * dx).hypot(p[1] - ay - t * dy)
    }).fold(f64::INFINITY, f64::min)
}

fn covers(drawn: &[[Spot; 3]], p: Spot) -> bool {
    drawn.iter().any(|v| {
        let cross = |a: Spot, b: Spot| (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
        let sides = [cross(v[0], v[1]), cross(v[1], v[2]), cross(v[2], v[0])];
        sides.iter().all(|&x| x >= 0.0) || sides.iter().all(|&x| x <= 0.0)
    })
}

fn assert_drawn(drawn: &[[Spot; 3]], line: &[Spot], width: f64, slack: f64, what: &str) {
    let seen = |p: &Spot| (0.0..=VIEW[0]).contains(&p[0]) && (0.0..=VIEW[1]).contains(&p[1]);
    let furthest = drawn.iter().flatten().filter(|p| seen(p)).map(|&p| off_line(p, line)).fold(0.0, f64::max);
    assert!(furthest <= width / 2.0 + slack, "{what}: ink {furthest} px off a line {width} px wide");
    let mut checked = 0;
    for pair in line.windows(2) {
        let ([ax, ay], [bx, by]) = (pair[0], pair[1]);
        let length = (bx - ax).hypot(by - ay);
        let side = (width / 2.0 - slack).max(0.0) / length;
        let steps = (length / 25.0).ceil().max(1.0) as usize;
        for t in (0..steps).map(|i| (i as f64 + 0.5) / steps as f64) {
            for side in [-side, side] {
                let p = [ax + (bx - ax) * t - (by - ay) * side, ay + (by - ay) * t + (bx - ax) * side];
                if !seen(&p) { continue; }
                checked += 1;
                assert!(covers(drawn, p), "{what}: a hole at {p:?}");
            }
        }
    }
    assert!(checked > 0, "{what}: nothing of the line is in view");
}

#[test]
fn a_dragged_shape_shows_at_once_and_stays_as_one_even_stroke() {
    for make in [canvas, pages] {
        for kind in KINDS {
            let mut core = make(kind);
            press(&mut core, &[[400.0, 300.0], [450.0, 320.0], [600.0, 420.0]]);
            let frame = core.frame(VIEW[0], VIEW[1], 16_667);
            assert!(frame.pages.iter().map(|page| &page.active_mesh).chain([&frame.active_mesh]).any(|mesh| !mesh.indices.is_empty()),
                "{kind:?} shows while it is dragged");
            assert!(ink(&core).is_empty());
            let live = core.interaction.pen.stroke().unwrap().1.points().to_vec();
            core.pointer_up(1, 1_000_000);
            assert_eq!(ink(&core), std::slice::from_ref(&live));
            assert!(live.iter().all(|p| p.width == live[0].width), "{kind:?} ignores pressure");
            core.undo();
            assert!(ink(&core).is_empty() && !core.can_undo(), "{kind:?} is one step");
        }
    }
}

fn assert_preview_survives_history_and_reopen(core: &mut Canvas, rough: Option<Vec<Vec<Point>>>) {
    let live = &core.interaction.pen.stroke().unwrap().1;
    let preview = live.points().to_vec();
    let style = live.style;
    let check = |canvas: &Canvas| {
        let strokes = crate::scene::ink(&canvas.snapshot().scene);
        assert_eq!(strokes.len(), 1);
        assert_eq!(strokes[0].2, preview);
        assert_eq!(strokes[0].3, style);
    };
    core.pointer_up(1, 1_000_000);
    check(core);
    core.undo();
    if let Some(original) = &rough {
        assert_eq!(&ink(core), original);
        core.undo();
    }
    assert!(ink(core).is_empty() && !core.can_undo());
    core.redo();
    if let Some(original) = rough {
        assert_eq!(ink(core), original);
        core.redo();
    }
    check(core);
    let mut reopened = Canvas::default();
    reopened.open_document(&core.save_document(&[1; 16]).unwrap()).unwrap();
    check(&reopened);
}

#[test]
fn styled_shape_outlines_keep_their_preview() {
    for kind in KINDS {
        for dashed in [false, true] {
            let mut core = canvas(kind);
            core.set_pen_style(0xFF1F7A3D, 8.0);
            core.tools.shape_dashed = dashed;
            press(&mut core, &[[400.0, 300.0], [600.0, 420.0]]);
            let live = &core.interaction.pen.stroke().unwrap().1;
            assert_eq!(live.style.color, 0xFF1F7A3D);
            assert_eq!(live.style.dash.is_some(), dashed);
            assert!(!live.points().is_empty() && live.points().iter().all(|p| p.width == 8.0));
            assert_preview_survives_history_and_reopen(&mut core, None);
        }
    }
}

#[test]
fn fill_opacity_survives_preview_thumbnail_export_and_history() {
    for (opacity, alpha) in [(0, 0u32), (25, 64), (50, 128), (100, 255)] {
        for kind in KINDS {
            let mut core = canvas(kind);
            core.tools.shape_fill = opacity;
            core.tools.shape_dashed = true;
            core.set_pen_style(0xff123456, 4.0);
            press(&mut core, &[[400., 300.], [600., 440.]]);
            let filled = opacity > 0 && matches!(kind, ShapeKind::Rectangle | ShapeKind::Ellipse);
            let color = (alpha << 24) | 0x123456;
            let frame = core.frame(VIEW[0], VIEW[1], 16_667);
            assert_eq!(frame.active_fill.map(|run| run.color), filled.then_some(color));
            assert_eq!(frame.active_style.unwrap().color, 0xff123456);
            assert_preview_survives_history_and_reopen(&mut core, None);
            let bytes = core.save_document(&[1; 16]).unwrap();
            assert_eq!(bytes[4] == 22, filled);
            core.invalidate_tiles();
            let committed = core.frame(VIEW[0], VIEW[1], 16_667);
            let runs = committed.tiles[0].changed_styles.as_ref().unwrap();
            assert_eq!(runs[0].color, if filled { color } else { 0xff123456 });
            assert_eq!(runs.last().unwrap().color, 0xff123456);
            let map = core.snapshot().scene.minimap_strokes(&Default::default(), 0, 1., [-500., -400., 1000., 800.], 4096);
            assert_eq!(map.iter().find(|s| s.is_fill).map(|s| s.color), filled.then_some(color));
            let preview = crate::preview::preview_strokes(&bytes, 10000);
            assert_eq!(preview.strokes.iter().find(|s| s.is_fill).map(|s| s.color), filled.then_some(color));
            let out = export_geometry_of(&core.export_snapshot(VIEW[0], VIEW[1]), ExportRange::Screen, None, None, ExportUnit::Px);
            assert_eq!(out.pages[0].strokes[0].color, if filled { color } else { 0xff123456 });
            assert_eq!(out.pages[0].strokes.last().unwrap().color, 0xff123456);
        }
    }
}

#[test]
fn a_flat_shape_needs_no_fill_until_it_has_an_interior() {
    for kind in [ShapeKind::Rectangle, ShapeKind::Ellipse] {
        let mut core = canvas(kind);
        core.tools.shape_fill = 25;
        press(&mut core, &[[400., 300.], [600., 300.]]);
        core.set_shape_exact(true);
        assert!(core.frame(VIEW[0], VIEW[1], 16_667).active_fill.is_some());
        core.set_shape_exact(false);
        core.pointer_up(1, 1_000_000);
        assert!(core.save_document(&[1; 16]).unwrap()[4] < 22);
    }
}

#[test]
fn filled_page_preview_and_reopened_ink_keep_the_same_color() {
    let mut core = pages(ShapeKind::Ellipse);
    core.tools.shape_fill = 50;
    core.set_pen_style(0xff123456, 4.);
    press(&mut core, &[[400., 300.], [600., 440.]]);
    let frame = core.frame(VIEW[0], VIEW[1], 16_667);
    assert_eq!(frame.pages.iter().find_map(|p| p.active_fill.as_ref()).unwrap().color, 0x80123456);
    core.pointer_up(1, 1_000_000);
    let bytes = core.save_document(&[1; 16]).unwrap();
    assert_eq!(bytes[4], 22);
    let mut reopened = Canvas::default();
    reopened.open_document(&bytes).unwrap();
    let saved = crate::scene::ink(&reopened.snapshot().pages[0].scene);
    assert_eq!(saved[0].3.fill_color(), Some(0x80123456));
    assert_eq!(saved[0].3.color, 0xff123456);
}

#[test]
fn a_recorded_highlight_keeps_its_sample_clock_when_straightened_and_undone() {
    let mut core = canvas(ShapeKind::Line);
    core.set_tool(Tool::Highlight);
    let clock = std::sync::Arc::new(canvas_editor::Recording::new(17));
    core.recording = Some(clock.clone());
    clock.update(100);
    core.pointer_down(1, 400., 300., None, 0);
    clock.update(125);
    core.pointer_move(1, 450., 320., None, 4000);
    clock.update(800);
    core.pointer_move(1, 600., 300., None, 4000);
    assert!(core.straighten_stroke());
    clock.update(900);
    core.pointer_up(1, 8000);
    let check = |core: &Canvas, straight| {
        let snapshot = core.snapshot();
        let stroke = &snapshot.scene.tiles()[0].strokes[0];
        let time = stroke.time.unwrap();
        assert_eq!((time.start, time.end), (100, 900));
        assert_eq!(stroke.sample_offsets.as_deref().unwrap(), [0, 25, 700]);
        assert_eq!(stroke.points()[1].y == stroke.points()[0].y, straight);
    };
    check(&core, true);
    core.undo();
    check(&core, false);
    core.redo();
    check(&core, true);
}

#[test]
fn a_short_highlight_remains_freehand() {
    let mut core = canvas(ShapeKind::Line);
    core.set_tool(Tool::Highlight);
    press(&mut core, &[[400., 300.], [403., 301.], [405., 300.]]);
    assert!(!core.straighten_stroke());
}

#[test]
fn fill_covers_only_closed_shapes_from_drag_through_export() {
    let inside = [477.0, 392.0];
    for kind in KINDS {
        for dashed in [false, true] {
            let mut core = canvas(kind);
            core.tools.shape_fill = 25;
            core.tools.shape_dashed = dashed;
            press(&mut core, &[[400.0, 300.0], [600.0, 440.0]]);
            let closed = matches!(kind, ShapeKind::Rectangle | ShapeKind::Ellipse);
            let frame = core.frame(VIEW[0], VIEW[1], 16_667);
            let t = frame.active_transform.unwrap();
            let live = triangles(&frame.active_mesh, |[x, y]| [
                x * f64::from(t.scale) + f64::from(t.translate_x),
                y * f64::from(t.scale) + f64::from(t.translate_y),
            ]);
            assert_eq!(covers(&live, inside), closed, "{kind:?} preview");
            assert_preview_survives_history_and_reopen(&mut core, None);
            assert_eq!(covers(&on_screen(&mut core), inside), closed, "{kind:?} after redo");
            let mut reopened = Canvas::default();
            reopened.open_document(&core.save_document(&[1; 16]).unwrap()).unwrap();
            assert_eq!(covers(&on_screen(&mut reopened), inside), closed, "{kind:?} reopened");
            let out = export_geometry_of(&reopened.export_snapshot(VIEW[0], VIEW[1]), ExportRange::Screen, None, None, ExportUnit::Px);
            let exported = triangles(&out.pages[0].mesh, |p| p.map(|v| v / out.unit_per_px));
            assert_eq!(covers(&exported, inside), closed, "{kind:?} exported");
        }
    }
}

#[test]
fn straightening_a_highlight_preserves_its_style_and_undo_restores_freehand() {
    let path: Vec<Spot> = (0..=60).map(|i| {
        let t = f64::from(i) / 60.0;
        [400.0 + 240.0 * t, 300.0 + 3.0 * (TAU * t).sin()]
    }).collect();
    let highlight = || {
        let mut core = canvas(ShapeKind::Line);
        core.set_tool(Tool::Highlight);
        core.set_highlighter_style(0xFF00CCBB, 16.0);
        core
    };
    let mut plain = highlight();
    drag(&mut plain, &path);
    let mut core = highlight();
    press(&mut core, &path);
    assert!(core.straighten_stroke());
    let live = &core.interaction.pen.stroke().unwrap().1;
    assert_eq!(live.style.kind, canvas_model::stroke::BrushKind::Highlight);
    assert_eq!(live.style.color, 0xFF00CCBB);
    assert!(live.points().len() >= 2);
    assert!(live.points().iter().all(|p| p.width == 16.0 && (p.y - live.points()[0].y).abs() < 0.01));
    assert_preview_survives_history_and_reopen(&mut core, Some(ink(&plain)));
}

#[test]
fn a_press_without_a_drag_or_a_dropped_shape_leaves_nothing() {
    for kind in KINDS {
        let mut core = canvas(kind);
        for still in [&[[400.0, 300.0]][..], &[[400.0, 300.0], [402.0, 301.0]], &[[400.0, 300.0], [600.0, 500.0], [401.0, 300.0]]] {
            drag(&mut core, still);
            assert!(core.frame(VIEW[0], VIEW[1], 16_667).active_mesh.indices.is_empty());
        }
        press(&mut core, &[[400.0, 300.0], [600.0, 500.0]]);
        core.cancel_stroke();
        core.pointer_up(1, 1_000_000);
        assert!(ink(&core).is_empty() && !core.can_undo(), "{kind:?}");
    }
}

#[test]
fn shift_pressed_or_let_go_changes_the_shape_in_progress_without_a_move() {
    let mut core = canvas(ShapeKind::Rectangle);
    press(&mut core, &[[300.0, 300.0], [500.0, 380.0]]);
    let sides = |core: &Canvas| {
        let points = core.interaction.pen.stroke().unwrap().1.points();
        [points.iter().map(|p| p.x).fold(0.0, f32::max), points.iter().map(|p| p.y).fold(0.0, f32::max)]
    };
    assert_eq!(sides(&core), [200.0, 80.0]);
    core.set_shape_exact(true);
    assert_eq!(sides(&core), [200.0, 200.0]);
    core.set_shape_exact(false);
    assert_eq!(sides(&core), [200.0, 80.0]);
}

#[test]
fn shapes_look_right_at_a_hundred_times_their_zoom_and_at_every_depth() {
    let [from, to] = [[410.0, 330.0], [630.0, 470.0]];
    let edge = [520.0 + 110.0 * FRAC_PI_4.cos(), 400.0 + 70.0 * FRAC_PI_4.sin()];
    for depth in [0.0, 2.8, 3.0, 4.7, 9.5, 40.0, 300.0] {
        for (kind, line, focus) in [
            (ShapeKind::Line, vec![from, to], [520.0, 400.0]),
            (ShapeKind::Rectangle, block(from, to), to),
            (ShapeKind::Ellipse, oval([520.0, 400.0], [110.0, 70.0]), edge),
        ] {
            let mut core = canvas(kind);
            for _ in 0..(depth / 4.0) as usize { core.zoom_at(500.0, 400.0, 1e4); }
            core.pan(-201.7, 133.3);
            core.zoom_at(500.0, 400.0, 10_f64.powf(depth % 4.0));
            drag(&mut core, &[from, [500.0, 460.0], to]);
            assert_drawn(&on_screen(&mut core), &line, 3.0, 0.3, &format!("{kind:?} at 1e{depth}"));
            core.zoom_at(focus[0], focus[1], 100.0);
            let near: Vec<Spot> = line.iter().map(|p| [0, 1].map(|axis| focus[axis] + (p[axis] - focus[axis]) * 100.0)).collect();
            assert_drawn(&on_screen(&mut core), &near, 300.0, 1.0, &format!("{kind:?} drawn at 1e{depth} and seen at 100 times that"));
        }
    }
}

fn wobbly_block(left: f64, top: f64, right: f64, bottom: f64) -> Vec<Spot> {
    let corners = block([left, top], [right, bottom]);
    let mut rough: Vec<Spot> = corners.windows(2).flat_map(|pair| (0..40).map(move |i| {
        let t = f64::from(i) / 40.0;
        [0, 1].map(|axis| pair[0][axis] + (pair[1][axis] - pair[0][axis]) * t + 3.0 * (t * 20.0 + axis as f64).sin())
    })).collect();
    rough.extend((0..30).map(|i| [left + f64::from(i % 3), top - f64::from(i % 2)]));
    rough
}

#[test]
fn a_straightened_stroke_goes_back_to_the_rough_one_and_then_away() {
    for make in [canvas, pages] {
        let rough = wobbly_block(400.0, 300.0, 620.0, 450.0);
        let mut plain = make(ShapeKind::Line);
        plain.set_tool(Tool::Draw);
        drag(&mut plain, &rough);

        let mut core = make(ShapeKind::Line);
        core.set_tool(Tool::Draw);
        press(&mut core, &rough);
        assert!(core.straighten_stroke());
        let clean = core.interaction.pen.stroke().unwrap().1.points().to_vec();
        assert!(!core.straighten_stroke(), "a clean stroke is not straightened again");
        core.pointer_move(1, 700.0, 700.0, Some(0.5), 900_000);
        core.pointer_up(1, 1_000_000);
        assert_eq!(ink(&core), std::slice::from_ref(&clean), "the clean shape stays as it is until the pen lifts");
        assert!(clean.iter().all(|p| p.width == clean[0].width));
        assert_drawn(&on_screen(&mut core), &block([400.0, 300.0], [620.0, 450.0]), f64::from(clean[0].width), 4.0, "a clean rectangle");

        core.undo();
        assert_eq!(ink(&core), ink(&plain), "the rough stroke comes back");
        core.undo();
        assert!(ink(&core).is_empty() && !core.can_undo());
        core.redo();
        assert_eq!(ink(&core), ink(&plain));
        core.redo();
        assert_eq!(ink(&core), [clean]);
    }
}

#[test]
fn a_clean_triangle_with_a_wide_corner_keeps_straight_sides() {
    let sides = [[300.0, 400.0], [700.0, 400.0], [500.0, 290.0], [300.0, 400.0]];
    let rough: Vec<Spot> = sides.windows(2)
        .flat_map(|pair| (0..40).map(move |i| [0, 1].map(|axis| pair[0][axis] + (pair[1][axis] - pair[0][axis]) * f64::from(i) / 40.0)))
        .chain([sides[0]]).collect();
    let mut core = canvas(ShapeKind::Line);
    core.set_tool(Tool::Draw);
    press(&mut core, &rough);
    assert!(core.straighten_stroke());
    core.pointer_up(1, 1_000_000);
    let width = f64::from(ink(&core)[0][0].width);
    assert_drawn(&on_screen(&mut core), &sides, width, 1.0, "a wide triangle");
}

#[test]
fn unrecognized_pen_closed_highlight_and_finished_shape_stay_unchanged() {
    let mut core = canvas(ShapeKind::Rectangle);
    assert!(!core.straighten_stroke(), "nothing is being drawn");
    let zigzag = [[300.0, 300.0], [340.0, 420.0], [380.0, 300.0], [420.0, 420.0], [460.0, 300.0]];
    for (tool, points) in [(Tool::Draw, &zigzag[..]), (Tool::Highlight, &wobbly_block(400.0, 300.0, 620.0, 450.0)), (Tool::Shape, &zigzag[..2])] {
        core.set_tool(tool);
        press(&mut core, points);
        let before = core.interaction.pen.stroke().unwrap().1.points().to_vec();
        assert!(!core.straighten_stroke(), "{tool:?}");
        assert_eq!(core.interaction.pen.stroke().unwrap().1.points(), before);
        core.pointer_up(1, 1_000_000);
    }
    core.set_tool(Tool::Draw);
    press(&mut core, &wobbly_block(400.0, 300.0, 620.0, 450.0));
    assert!(core.straighten_stroke());
    core.cancel_stroke();
    assert_eq!(ink(&core).len(), 3, "a cancelled stroke leaves neither the clean nor the rough one");
}

fn rectangle() -> Canvas {
    let mut core = canvas(ShapeKind::Rectangle);
    drag(&mut core, &[[400.0, 300.0], [600.0, 440.0]]);
    core
}

fn select_all(core: &mut Canvas) {
    core.set_tool(Tool::Select);
    drag(core, &[[300.0, 200.0], [750.0, 200.0], [750.0, 600.0], [300.0, 600.0]]);
    assert_eq!(core.selection_count(), 1);
}

#[test]
fn erasing_part_of_a_rectangle_leaves_the_rest_straight_and_in_place() {
    let mut core = rectangle();
    core.set_tool(Tool::ErasePart);
    drag(&mut core, &[[500.0, 280.0], [500.0, 320.0]]);
    let gap = ERASER_RADIUS_PX + 1.5;
    let left = [[500.0 - gap, 300.0], [400.0, 300.0], [400.0, 440.0], [600.0, 440.0], [600.0, 300.0], [500.0 + gap, 300.0]];
    let drawn = on_screen(&mut core);
    assert_drawn(&drawn, &left, 3.0, 0.1, "a rectangle with a gap");
    assert!(!covers(&drawn, [500.0, 300.0]));
}

#[test]
fn a_rectangle_keeps_straight_sides_and_sharp_corners_when_moved_turned_resized_and_copied() {
    let mut core = rectangle();
    select_all(&mut core);
    drag(&mut core, &[[500.0, 370.0], [520.0, 390.0], [530.0, 400.0]]);
    assert_drawn(&on_screen(&mut core), &block([430.0, 330.0], [630.0, 470.0]), 3.0, 0.1, "moved");

    let (b, _) = core.selection_box().unwrap();
    let center = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    drag(&mut core, &[[center[0], b[1] - ROTATE_HANDLE_PX], [center[0] + 100.0, center[1] - 100.0]]);
    let turned: Vec<Spot> = block([-100.0, -70.0], [100.0, 70.0]).iter()
        .map(|[x, y]| [center[0] + (x - y) * FRAC_PI_4.cos(), center[1] + (x + y) * FRAC_PI_4.sin()]).collect();
    assert_drawn(&on_screen(&mut core), &turned, 3.0, 0.1, "turned");

    for (corner, by) in [(Corner::Shape, [90.0, -60.0]), (Corner::Size, [80.0, 80.0])] {
        let mut core = rectangle();
        select_all(&mut core);
        let (b, _) = core.selection_box().unwrap();
        core.start_pull(1, [b[2], b[3]], corner);
        core.pointer_move(1, b[2] + by[0], b[3] + by[1], None, 0);
        core.pointer_up(1, 0);
        let points = &core.infinite_scene().screen_strokes(&core.view.camera, VIEW, &[(0, 0)], [0.0; 2])[0].points;
        let reach = |side: fn(f64, f64) -> f64| [0, 1].map(|axis| points.iter().map(|p| f64::from([p.x, p.y][axis])).reduce(side).unwrap());
        let (width, sides) = (f64::from(points[0].width), block(reach(f64::min), reach(f64::max)));
        assert!(off_line([400.0, 300.0], &sides) > 10.0 || off_line([600.0, 440.0], &sides) > 10.0, "{corner:?} resized it to {sides:?}");
        assert_drawn(&on_screen(&mut core), &sides, width, 0.1, "resized");
    }

    let mut core = rectangle();
    select_all(&mut core);
    assert!(core.copy_selection());
    core.paste(500.0, 600.0);
    core.set_tool(Tool::EraseStroke);
    drag(&mut core, &[[400.0, 340.0]]);
    assert_eq!(ink(&core).len(), 1);
    assert_drawn(&on_screen(&mut core), &block([501.5, 601.5], [701.5, 741.5]), 3.0, 0.1, "pasted");
}

#[test]
fn shapes_are_saved_reopened_and_exported_as_they_are_seen() {
    for (kind, line) in [
        (ShapeKind::Line, vec![[400.0, 300.0], [600.0, 440.0]]),
        (ShapeKind::Rectangle, block([400.0, 300.0], [600.0, 440.0])),
        (ShapeKind::Ellipse, oval([500.0, 370.0], [100.0, 70.0])),
    ] {
        let mut core = canvas(kind);
        drag(&mut core, &[[400.0, 300.0], [600.0, 440.0]]);
        let mut reopened = Canvas::default();
        reopened.open_document(&core.save_document(&[1; 16]).unwrap()).unwrap();
        assert_eq!(ink(&reopened), ink(&core));
        assert_drawn(&on_screen(&mut reopened), &line, 3.0, 0.1, "reopened");
        for unit in [ExportUnit::Px, ExportUnit::Pt] {
            let out = export_geometry_of(&core.export_snapshot(VIEW[0], VIEW[1]), ExportRange::Screen, None, None, unit);
            let drawn = triangles(&out.pages[0].mesh, |p| p.map(|v| v / out.unit_per_px));
            assert_drawn(&drawn, &line, 3.0, 0.1, &format!("{kind:?} exported in {unit:?}"));
        }
    }
}

#[test]
fn an_arrow_has_a_head_of_the_same_size_on_screen_at_every_zoom_and_never_flips() {
    for zoom in [1.0, 37.0, 2e5] {
        for (width, length) in [(3.0, 200.0), (24.0, 300.0), (64.0, 400.0), (64.0, 30.0), (64.0, 6.0), (1.0, 5.0)] {
            let mut core = canvas(ShapeKind::Arrow);
            core.zoom_at(500.0, 400.0, zoom);
            core.set_pen_style(0, width);
            drag(&mut core, &[[400.0, 400.0], [400.0 + length, 400.0]]);
            let head = 20.0_f64.max(4.0 * f64::from(width)).min(0.4 * length);
            let wing = [head * 0.5_f64.cos(), head * 0.5_f64.sin()];
            let tip = 400.0 + length;
            let line = [[400.0, 400.0], [tip, 400.0], [tip - wing[0], 400.0 - wing[1]], [tip, 400.0], [tip - wing[0], 400.0 + wing[1]]];
            assert_drawn(&on_screen(&mut core), &line, f64::from(width), 0.3, &format!("a pen of {width} over {length} px at {zoom}"));
        }
    }
}

fn layered_shape(kind: ShapeKind, opacity: u8, dashed: bool, y: f64) -> Canvas {
    let mut core = canvas(kind);
    core.set_tool(Tool::Draw);
    drag(&mut core, &[[300., y], [700., y]]);
    core.set_tool(Tool::Shape);
    core.tools.shape_fill = opacity;
    core.tools.shape_dashed = dashed;
    drag(&mut core, &[[400., 300.], [600., 500.]]);
    core
}

#[test]
fn filled_interiors_take_the_tap_and_stroke_eraser_without_erasing_covered_ink() {
    for kind in [ShapeKind::Rectangle, ShapeKind::Ellipse] {
        for tool in [Tool::Select, Tool::EraseStroke] {
            for opacity in [0, 25, 100] {
                let mut core = layered_shape(kind, opacity, false, 400.);
                let before = ink(&core);
                core.set_tool(tool);
                drag(&mut core, &[[500., 400.]]);
                if tool == Tool::Select {
                    assert_eq!(core.selection_count(), 1);
                    core.delete_selection();
                }
                let survivor = usize::from(opacity == 0);
                assert_eq!(ink(&core), [before[survivor].clone()], "{tool:?} {kind:?} {opacity}");
                core.undo();
                assert_eq!(ink(&core), before);
                core.redo();
                assert_eq!(ink(&core), [before[survivor].clone()]);
            }
        }
    }
}

#[test]
fn dashed_fill_shields_the_same_gesture_but_not_a_new_one() {
    let mut core = layered_shape(ShapeKind::Ellipse, 100, true, 400.);
    let before = ink(&core);
    core.set_tool(Tool::EraseStroke);
    drag(&mut core, &[[500., 400.], [510., 400.], [490., 400.]]);
    assert_eq!(ink(&core), [before[0].clone()]);
    drag(&mut core, &[[500., 400.]]);
    assert!(ink(&core).is_empty());
    core.undo();
    core.undo();
    assert_eq!(ink(&core), before);
}

#[test]
fn empty_ellipse_corners_and_ink_above_a_fill_remain_reachable() {
    for tool in [Tool::Select, Tool::EraseStroke] {
        let mut core = layered_shape(ShapeKind::Ellipse, 100, false, 315.);
        let before = ink(&core);
        core.set_tool(tool);
        drag(&mut core, &[[415., 315.]]);
        if tool == Tool::Select { core.delete_selection(); }
        assert_eq!(ink(&core), [before[1].clone()]);
    }
    for tool in [Tool::Select, Tool::EraseStroke] {
        let mut core = layered_shape(ShapeKind::Rectangle, 100, false, 400.);
        let before = ink(&core);
        core.set_tool(Tool::Draw);
        drag(&mut core, &[[500., 250.], [500., 400.], [500., 550.]]);
        let all = ink(&core);
        core.set_tool(tool);
        drag(&mut core, &[[500., 400.]]);
        if tool == Tool::Select { core.delete_selection(); }
        assert_eq!(ink(&core), before);
        core.undo();
        assert_eq!(ink(&core), all);
    }
}

#[test]
fn partial_eraser_does_not_cut_through_an_opaque_interior() {
    let mut core = layered_shape(ShapeKind::Rectangle, 100, false, 400.);
    let before = ink(&core);
    core.set_tool(Tool::ErasePart);
    drag(&mut core, &[[500., 400.], [510., 400.]]);
    assert_eq!(ink(&core), before);
}

#[test]
fn lasso_skips_ink_fully_hidden_by_an_opaque_fill() {
    let mut core = canvas(ShapeKind::Ellipse);
    core.set_tool(Tool::Draw);
    drag(&mut core, &[[470., 400.], [530., 400.]]);
    core.set_tool(Tool::Shape);
    core.tools.shape_fill = 100;
    drag(&mut core, &[[400., 300.], [600., 500.]]);
    let before = ink(&core);
    select_all(&mut core);
    core.delete_selection();
    assert_eq!(ink(&core), [before[0].clone()]);
    core.undo();
    assert_eq!(ink(&core), before);
}

fn paint_panel(core: &mut Canvas, left: f64, right: f64, opacity: u8) {
    core.set_tool(Tool::Shape);
    core.tools.shape_fill = opacity;
    drag(core, &[[left, 300.], [right, 500.]]);
}

#[test]
fn stroke_sweep_reaches_visible_sides_even_when_the_middle_is_covered() {
    for kind in [ShapeKind::Rectangle, ShapeKind::Ellipse] {
        for make in [canvas, pages] {
            for pen in [true, false] {
                let mut core = make(kind);
                core.set_shape_kind(kind);
                paint_panel(&mut core, 400., 600., 100);
                if pen {
                    core.set_tool(Tool::Draw);
                    drag(&mut core, &[[500., 250.], [500., 550.]]);
                } else {
                    paint_panel(&mut core, 460., 540., 100);
                }
                let before = ink(&core);
                core.set_tool(Tool::EraseStroke);
                drag(&mut core, &[[350., 400.], [650., 400.]]);
                assert!(ink(&core).is_empty(), "{kind:?} pen={pen}");
                let after = ink(&core);
                core.undo();
                assert_eq!(ink(&core), before);
                core.redo();
                assert_eq!(ink(&core), after);
            }
        }
    }
}

#[test]
fn lasso_preserves_ink_behind_two_fills_but_reaches_gaps_and_translucent_ink() {
    for kind in [ShapeKind::Rectangle, ShapeKind::Ellipse] {
        for (overlap, opacity) in [(10., 100), (-10., 100), (10., 25), (10., 99), (10., 0)] {
            let mut core = canvas(kind);
            core.set_tool(Tool::Draw);
            drag(&mut core, &[[430., 400.], [570., 400.]]);
            paint_panel(&mut core, 400., 500. + overlap, opacity);
            paint_panel(&mut core, 500. - overlap, 600., opacity);
            let before = ink(&core);
            core.set_tool(Tool::Select);
            drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
            let keep = usize::from(overlap > 0. && opacity == 100);
            assert_eq!(core.selection_count() as usize, 3 - keep);
            core.delete_selection();
            assert_eq!(ink(&core), before[..keep]);
            let after = ink(&core);
            core.undo();
            assert_eq!(ink(&core), before);
            core.redo();
            assert_eq!(ink(&core), after);
        }
    }
}

#[test]
fn solid_outline_protects_a_hidden_pen_but_not_an_exposed_one() {
    for x in [398., 393., 402.] {
        let mut core = canvas(ShapeKind::Rectangle);
        core.set_tool(Tool::Draw);
        core.set_pen_style(0, 2.);
        drag(&mut core, &[[x, 350.], [x, 450.]]);
        core.set_pen_style(0, 10.);
        paint_panel(&mut core, 400., 600., 100);
        let before = ink(&core);
        core.set_tool(Tool::EraseStroke);
        drag(&mut core, &[[400., 400.]]);
        assert_eq!(ink(&core), before[..usize::from(x != 393.)]);
        let after = ink(&core);
        core.undo();
        assert_eq!(ink(&core), before);
        core.redo();
        assert_eq!(ink(&core), after);
    }
}

#[test]
fn one_tap_only_removes_the_front_of_a_dense_stack() {
    let mut core = canvas(ShapeKind::Ellipse);
    for _ in 0..512 { paint_panel(&mut core, 400., 600., 100); }
    let before = ink(&core);
    assert_eq!(before.len(), 512);
    core.set_tool(Tool::EraseStroke);
    drag(&mut core, &[[500., 400.]]);
    assert_eq!(ink(&core), before[..511]);
    core.undo();
    assert_eq!(ink(&core), before);
    core.redo();
    assert_eq!(ink(&core), before[..511]);
}

#[test]
fn lasso_keeps_a_filled_panel_only_when_the_union_covers_its_entire_area() {
    for (end, start, opacity) in [(510., 490., 100), (480., 520., 100), (510., 490., 99), (600., 490., 100)] {
        let mut core = canvas(ShapeKind::Rectangle);
        core.tools.shape_fill = 100;
        drag(&mut core, &[[430., 350.], [570., 450.]]);
        paint_panel(&mut core, 400., end, opacity);
        paint_panel(&mut core, start, 600., opacity);
        let before = ink(&core);
        core.set_tool(Tool::Select);
        drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
        core.delete_selection();
        let expected = &before[..usize::from(end >= start && opacity == 100)];
        assert_eq!(ink(&core), expected);
        core.undo();
        assert_eq!(ink(&core), before);
        core.redo();
        assert_eq!(ink(&core), expected);
    }
}

#[test]
fn lasso_reaches_a_visible_center_even_when_the_outline_is_hidden() {
    let mut core = canvas(ShapeKind::Rectangle);
    core.tools.shape_fill = 100;
    drag(&mut core, &[[430., 350.], [570., 450.]]);
    paint_panel(&mut core, 400., 470., 100);
    paint_panel(&mut core, 530., 600., 100);
    drag(&mut core, &[[415., 320.], [585., 370.]]);
    drag(&mut core, &[[415., 430.], [585., 480.]]);
    let before = ink(&core);
    core.set_tool(Tool::Select);
    drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
    core.delete_selection();
    assert!(ink(&core).is_empty());
    core.undo();
    assert_eq!(ink(&core), before);
    core.redo();
    assert!(ink(&core).is_empty());
}

#[test]
fn a_corner_tangent_erases_a_solid_outline_in_one_move_or_two() {
    for (offset, split, opacity) in [(0., false, 100), (0., true, 100), (1., false, 100), (-1., false, 100), (0., false, 0)] {
        let mut core = canvas(ShapeKind::Rectangle);
        paint_panel(&mut core, 400., 600., opacity);
        let before = ink(&core);
        core.set_tool(Tool::EraseStroke);
        let mut path = vec![[350., 350. + offset], [450., 250. + offset]];
        if split { path.insert(1, [400., 300.]); }
        drag(&mut core, &path);
        assert!(ink(&core).is_empty());
        core.undo();
        assert_eq!(ink(&core), before);
        core.redo();
        assert!(ink(&core).is_empty());
    }
}

#[test]
fn a_tap_just_outside_stacked_outlines_removes_only_the_front_shape() {
    let mut core = canvas(ShapeKind::Rectangle);
    for _ in 0..512 { paint_panel(&mut core, 400., 600., 100); }
    let before = ink(&core);
    core.set_tool(Tool::EraseStroke);
    for x in [399., 401., 420.] {
        drag(&mut core, &[[x, 400.]]);
        assert_eq!(ink(&core), before[..511]);
        core.undo();
        assert_eq!(ink(&core), before);
        core.redo();
        assert_eq!(ink(&core), before[..511]);
        core.undo();
    }
}

#[test]
fn the_exposed_gap_between_newer_pens_does_not_depend_on_move_frequency() {
    for spacing in [20., 28.] {
        for split in [false, true] {
            let mut core = canvas(ShapeKind::Rectangle);
            paint_panel(&mut core, 400., 432., 100);
            core.set_tool(Tool::Draw);
            core.set_pen_style(0, 2.);
            for x in [416. - spacing / 2., 416. + spacing / 2.] {
                drag(&mut core, &[[x, 250.], [x, 550.]]);
            }
            let before = ink(&core);
            core.set_tool(Tool::EraseStroke);
            if split {
                drag(&mut core, &[[350., 400.], [414., 400.], [418., 400.], [650., 400.]]);
            } else {
                drag(&mut core, &[[350., 400.], [650., 400.]]);
            }
            assert!(ink(&core).is_empty());
            core.undo();
            assert_eq!(ink(&core), before);
            core.redo();
            assert!(ink(&core).is_empty());
        }
    }
}

#[test]
fn a_dense_row_of_newer_pens_leaves_a_narrow_erasable_gap() {
    for split in [false, true] {
        let mut core = canvas(ShapeKind::Rectangle);
        paint_panel(&mut core, 400., 600., 100);
        core.set_tool(Tool::Draw);
        core.set_pen_style(0, 2.);
        for x in std::iter::once(406.).chain((0..12).map(|i| 426. + 16. * f64::from(i))) {
            drag(&mut core, &[[x, 250.], [x, 550.]]);
        }
        let before = ink(&core);
        core.set_tool(Tool::EraseStroke);
        if split {
            drag(&mut core, &[[350., 400.], [416., 400.], [650., 400.]]);
        } else {
            drag(&mut core, &[[350., 400.], [650., 400.]]);
        }
        assert!(ink(&core).is_empty());
        core.undo();
        assert_eq!(ink(&core), before);
        core.redo();
        assert!(ink(&core).is_empty());
    }
}

#[test]
fn a_dashed_line_blocks_the_panel_on_ink_but_not_in_the_gap() {
    for tool in [Tool::EraseStroke, Tool::Select] {
        for (dashed, x, survivor) in [(true, 470., 0), (true, 500., 1), (true, 530., 0), (false, 500., 0)] {
            let mut core = canvas(ShapeKind::Rectangle);
            paint_panel(&mut core, 400., 600., 100);
            core.set_shape_kind(ShapeKind::Line);
            core.set_pen_style(0xffab1234, 10.);
            core.tools.shape_dashed = dashed;
            drag(&mut core, &[[455., 400.], [600., 400.]]);
            let before = crate::scene::ink(&core.snapshot().scene);
            core.set_tool(tool);
            drag(&mut core, &[[x, 400.]]);
            if tool == Tool::Select { core.delete_selection(); }
            let expected = &before[survivor..=survivor];
            assert_eq!(crate::scene::ink(&core.snapshot().scene), expected, "{tool:?} x={x} dashed={dashed}");
            core.undo();
            assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
            core.redo();
            assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
        }
    }
}

#[test]
fn coincident_dash_hits_and_ellipse_lassos_remove_only_the_visible_layer() {
    for (kind, dashed, count) in [
        (ShapeKind::Rectangle, true, 2),
        (ShapeKind::Rectangle, true, 512),
        (ShapeKind::Rectangle, false, 2),
        (ShapeKind::Ellipse, false, 512),
        (ShapeKind::Ellipse, true, 2),
    ] {
        let mut core = canvas(kind);
        core.tools.shape_dashed = dashed;
        for i in 0..count {
            core.set_pen_style(0xff000000 + i as u32, 10.);
            paint_panel(&mut core, 400., 600., 100);
        }
        let before = crate::scene::ink(&core.snapshot().scene);
        assert_eq!(before.len(), count);
        if kind == ShapeKind::Rectangle {
            core.set_tool(Tool::EraseStroke);
            drag(&mut core, &[[415., 299.]]);
        } else {
            select_all(&mut core);
            core.delete_selection();
        }
        assert_eq!(crate::scene::ink(&core.snapshot().scene), before[..count - 1]);
        core.undo();
        assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
        core.redo();
        assert_eq!(crate::scene::ink(&core.snapshot().scene), before[..count - 1]);
    }
}

#[test]
fn the_first_dash_and_gap_agree_with_the_rendered_mesh() {
    for (kind, from, to, y, first) in [
        (ShapeKind::Line, [455., 400.], [600., 400.], 400., 470.),
        (ShapeKind::Rectangle, [400., 300.], [600., 500.], 299., 415.),
    ] {
        let mut core = canvas(kind);
        core.tools.shape_fill = 100;
        core.tools.shape_dashed = true;
        core.set_pen_style(0xffab1234, 10.);
        drag(&mut core, &[from, to]);
        let mesh = on_screen(&mut core);
        assert!(covers(&mesh, [first, y]));
        assert!(!covers(&mesh, [first + 30., y]));
        assert!(covers(&mesh, [first + 60., y]));
    }
}

fn shift_last_dash(core: &mut Canvas, phase: f64) {
    if phase != 0. {
        let mut doc = (*core.snapshot()).clone();
        let camera = core.view.camera.clone();
        let tile = doc.scene.drawing_ids().next_back().unwrap();
        let index = doc.scene.tiles()[tile].strokes.len() - 1;
        doc.scene.edit(&camera, VIEW, &[(tile, index)], [0.; 2], |stroke, _, _| {
            let mut style = stroke.style;
            style.dash.as_mut().unwrap().phase = phase;
            canvas_model::scene::StrokeEdit::Replace(stroke.restyled(style))
        });
        core.load(camera, doc);
        core.frame(VIEW[0], VIEW[1], 16_667);
    }
}

#[test]
fn a_painted_dash_shields_the_pen_below_but_a_gap_exposes_it() {
    for (phase, x, hidden) in [(0., 415., true), (0., 445., false), (3., 415., false), (3., 445., true)] {
        for tool in [Tool::Select, Tool::EraseStroke] {
            let mut core = canvas(ShapeKind::Rectangle);
            core.set_tool(Tool::Draw);
            core.set_pen_style(0xffdc2030, 2.);
            drag(&mut core, &[[x - 5., 298.], [x + 5., 298.]]);
            core.set_pen_style(0xff5020dc, 10.);
            core.tools.shape_dashed = true;
            paint_panel(&mut core, 400., 600., 100);
            shift_last_dash(&mut core, phase);
            let before = crate::scene::ink(&core.snapshot().scene);
            assert_eq!(before[1].3.dash.unwrap().phase, phase);
            core.set_tool(tool);
            if tool == Tool::Select {
                drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
                core.delete_selection();
            } else {
                drag(&mut core, &[[x, 299.]]);
            }
            let expected = if hidden { &before[..1] } else if tool == Tool::Select { &before[..0] } else { &before[1..] };
            assert_eq!(crate::scene::ink(&core.snapshot().scene), expected, "{tool:?} phase={phase} x={x}");
            core.undo();
            assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
            core.redo();
            assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
        }
    }
}

#[test]
fn a_pen_crossing_two_dashes_is_reachable_only_through_its_exposed_span() {
    for (tool, x) in [(Tool::EraseStroke, 415.), (Tool::EraseStroke, 445.), (Tool::Select, 445.)] {
        let mut core = canvas(ShapeKind::Rectangle);
        core.set_tool(Tool::Draw);
        core.set_pen_style(0xffdc2030, 2.);
        drag(&mut core, &[[410., 298.], [480., 298.]]);
        core.set_pen_style(0xff5020dc, 10.);
        core.tools.shape_dashed = true;
        paint_panel(&mut core, 400., 600., 100);
        let before = crate::scene::ink(&core.snapshot().scene);
        core.set_tool(tool);
        let expected = if tool == Tool::Select {
            drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
            core.delete_selection();
            &before[..0]
        } else {
            drag(&mut core, &[[x, 299.]]);
            if x == 415. { &before[..1] } else { &before[1..] }
        };
        assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
        core.undo();
        assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
        core.redo();
        assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
    }
}

#[test]
fn a_filled_target_under_a_dash_stays_hidden_for_the_whole_gesture() {
    for (phase, x, hidden) in [(0., 415., true), (0., 445., false), (3., 415., false), (3., 445., true)] {
        let mut solo = canvas(ShapeKind::Rectangle);
        solo.set_pen_style(0xff2359bc, 10.);
        solo.tools.shape_dashed = true;
        paint_panel(&mut solo, 400., 600., 100);
        shift_last_dash(&mut solo, phase);
        let mesh = on_screen(&mut solo);
        let mut small = canvas(ShapeKind::Rectangle);
        small.tools.shape_fill = 100;
        small.set_pen_style(0xffbc5023, 2.);
        drag(&mut small, &[[x - 5., 297.], [x + 5., 299.]]);
        let lower = on_screen(&mut small);
        assert!(covers(&lower, [x, 298.]));
        assert_eq!(covers(&mesh, [x, 298.]), hidden);
        assert_eq!(lower.iter().flatten().all(|&p| covers(&mesh, p)), hidden);
        for (tool, moved) in [(Tool::EraseStroke, false), (Tool::EraseStroke, true), (Tool::Select, true)] {
            let mut core = canvas(ShapeKind::Rectangle);
            core.tools.shape_fill = 100;
            core.set_pen_style(0xffbc5023, 2.);
            drag(&mut core, &[[x - 5., 297.], [x + 5., 299.]]);
            core.set_pen_style(0xff2359bc, 10.);
            core.tools.shape_dashed = true;
            paint_panel(&mut core, 400., 600., 100);
            shift_last_dash(&mut core, phase);
            let before = crate::scene::ink(&core.snapshot().scene);
            assert_eq!(before.len(), 2);
            assert_eq!(before[1].3.dash.unwrap().phase, phase);
            assert_eq!(before[0].3.fill_opacity, 100);
            core.set_tool(tool);
            if tool == Tool::Select {
                drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
                core.delete_selection();
            } else {
                let sweep = [[x - 1., 298.], [x + 1., 298.]];
                drag(&mut core, if moved { &sweep } else { &sweep[..1] });
            }
            let expected = if hidden { &before[..1] } else if tool == Tool::Select { &before[..0] } else { &before[1..] };
            assert_eq!(crate::scene::ink(&core.snapshot().scene), expected, "{tool:?} x={x} moved={moved}");
            core.undo();
            assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
            core.redo();
            assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
            let mut reopened = Canvas::default();
            reopened.open_document(&core.save_document(&[5; 16]).unwrap()).unwrap();
            assert_eq!(crate::scene::ink(&reopened.snapshot().scene), expected);
        }
    }
}

#[test]
fn a_solid_border_protects_a_filled_target_only_where_painted() {
    let mut solo = canvas(ShapeKind::Rectangle);
    solo.set_pen_style(0xff2359bc, 10.);
    paint_panel(&mut solo, 400., 600., 100);
    let upper = on_screen(&mut solo);
    for x in [415., 445.] {
        for y in [298., 294., 284.] {
            let lower = || {
                let mut core = canvas(ShapeKind::Rectangle);
                core.tools.shape_fill = 100;
                core.set_pen_style(0xffbc5023, 2.);
                drag(&mut core, &[[x - 5., y - 1.], [x + 5., y + 1.]]);
                core
            };
            let mesh = on_screen(&mut lower());
            assert!(covers(&mesh, [x, y]));
            assert_eq!(mesh.iter().flatten().all(|&p| covers(&upper, p)), y == 298.);
            assert_eq!(mesh.iter().flatten().any(|&p| covers(&upper, p)), y != 284.);
            for (tool, moved) in [(Tool::Select, true), (Tool::EraseStroke, false), (Tool::EraseStroke, true)] {
                let mut core = lower();
                core.set_pen_style(0xff2359bc, 10.);
                paint_panel(&mut core, 400., 600., 100);
                let before = crate::scene::ink(&core.snapshot().scene);
                assert_eq!(before.len(), 2);
                core.set_tool(tool);
                if tool == Tool::Select {
                    drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
                    core.delete_selection();
                } else {
                    let sweep = [[x - 1., y], [x + 1., y]];
                    drag(&mut core, if moved { &sweep } else { &sweep[..1] });
                }
                let expected = if y == 298. || (y == 294. && tool == Tool::EraseStroke && !moved) {
                    &before[..1]
                } else if y == 284. && tool == Tool::EraseStroke {
                    &before[1..]
                } else {
                    &before[..0]
                };
                assert_eq!(crate::scene::ink(&core.snapshot().scene), expected, "{tool:?} x={x} y={y} moved={moved}");
                core.undo();
                assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
                core.redo();
                assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
                let mut reopened = Canvas::default();
                reopened.open_document(&core.save_document(&[5; 16]).unwrap()).unwrap();
                assert_eq!(crate::scene::ink(&reopened.snapshot().scene), expected);
            }
        }
    }
}

#[test]
fn lasso_keeps_the_exposed_corner_of_a_filled_target_reachable() {
    let mut solo = canvas(ShapeKind::Rectangle);
    solo.set_pen_style(0xff2359bc, 10.);
    paint_panel(&mut solo, 400., 600., 100);
    let upper = on_screen(&mut solo);
    assert!(!covers(&upper, [396., 296.]));
    for (x, width, hidden) in [(396., 2., false), (396., 4., false), (397., 4., false), (398., 4., true)] {
        let y = x - 100.;
        let mut core = canvas(ShapeKind::Rectangle);
        core.tools.shape_fill = 100;
        core.set_pen_style(0xffbc5023, width);
        drag(&mut core, &[[x, y], [x + 10., y + 2.]]);
        let lower = on_screen(&mut core);
        assert_eq!(covers(&lower, [396., 296.]), !hidden);
        assert_eq!(lower.iter().flatten().all(|&p| covers(&upper, p)), hidden);
        if x == 397. {
            for corner in [[x, y], [x + 10., y], [x + 10., y + 2.], [x, y + 2.]] {
                assert!(covers(&upper, corner));
            }
        }
        core.set_pen_style(0xff2359bc, 10.);
        paint_panel(&mut core, 400., 600., 100);
        let before = crate::scene::ink(&core.snapshot().scene);
        core.set_tool(Tool::Select);
        drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
        assert_eq!(core.selection_count(), if hidden { 1 } else { 2 }, "x={x} width={width}");
        core.delete_selection();
        let expected = &before[..usize::from(hidden)];
        assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
        core.undo();
        assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
        core.redo();
        assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
        let mut reopened = Canvas::default();
        reopened.open_document(&core.save_document(&[5; 16]).unwrap()).unwrap();
        assert_eq!(crate::scene::ink(&reopened.snapshot().scene), expected);
    }
}

#[test]
fn a_line_flush_with_a_solid_border_stays_hidden_across_outline_joins() {
    let panel = |core: &mut Canvas| {
        core.set_shape_kind(ShapeKind::Rectangle);
        core.set_pen_style(0xff2359bc, 10.);
        paint_panel(core, 400., 600., 100);
    };
    let mut solo = canvas(ShapeKind::Rectangle);
    panel(&mut solo);
    let upper = on_screen(&mut solo);
    for x in [401., 402.] {
        for y in [296., 297., 295.] {
            let hidden = y >= 296.;
            for tool in [Tool::Select, Tool::EraseStroke] {
                let mut core = canvas(ShapeKind::Line);
                core.set_pen_style(0xff21cd89, 2.);
                drag(&mut core, &[[x, y], [420., y]]);
                let lower = on_screen(&mut core);
                assert!(covers(&lower, [415., y]));
                assert_eq!(lower.iter().flatten().all(|&p| covers(&upper, p)), hidden);
                panel(&mut core);
                let before = crate::scene::ink(&core.snapshot().scene);
                assert_eq!(before.len(), 2);
                core.set_tool(tool);
                if tool == Tool::Select {
                    drag(&mut core, &[[300., 200.], [750., 200.], [750., 600.], [300., 600.]]);
                    core.delete_selection();
                } else {
                    drag(&mut core, &[[415., 296.]]);
                }
                let expected = &before[..usize::from(hidden)];
                assert_eq!(crate::scene::ink(&core.snapshot().scene), expected, "{tool:?} x={x} y={y}");
                core.undo();
                assert_eq!(crate::scene::ink(&core.snapshot().scene), before);
                core.redo();
                assert_eq!(crate::scene::ink(&core.snapshot().scene), expected);
                let mut reopened = Canvas::default();
                reopened.open_document(&core.save_document(&[5; 16]).unwrap()).unwrap();
                assert_eq!(crate::scene::ink(&reopened.snapshot().scene), expected);
            }
        }
    }
}
