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
fn only_a_pen_stroke_that_is_a_shape_is_straightened() {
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
