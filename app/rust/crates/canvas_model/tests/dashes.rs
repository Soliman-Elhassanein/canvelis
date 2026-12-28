use canvas_model::coords::Camera;
use canvas_model::dash::{Dash, LiveDashes};
use canvas_model::figure::Figure;
use canvas_model::scene::{AffineMap, EraseMode, Scene};
use canvas_model::shape::Mesh;
use canvas_model::stroke::{PenKind, Point, Stroke, MAX_SMOOTHING};

fn pen() -> Stroke {
    Stroke::new(Default::default(), 3.0, 1.0).with_pen(PenKind::Dashed)
}

fn runs(dash: Dash, points: &[Point]) -> Vec<Vec<Point>> {
    let mut all = Vec::new();
    dash.runs(points, |line| all.push(line.to_vec()));
    all
}

fn length(line: &[Point]) -> f64 {
    line.windows(2).map(|p| f64::from((p[0].x - p[1].x).hypot(p[0].y - p[1].y))).sum()
}

#[test]
fn completed_runs_follow_the_shared_curve_and_stay_outside_the_mutable_tail() {
    for samples in [4, MAX_SMOOTHING] {
        let mut stroke = pen().smoothed(samples);
        let mut settled = Vec::new();
        let mut longest = 0.0_f64;
        for i in 0..240 {
            let angle = i as f32 * 0.06;
            stroke.push(50.0 * angle.sin(), 50.0 * angle.cos(), Some(angle.sin()), i * 4167);
            let dash = stroke.style.dash.unwrap();
            let line = dash.line(stroke.points());
            let all = runs(dash, stroke.points());
            assert!(all.starts_with(&settled));
            if i > 20 {
                let boundary = stroke.points()[stroke.points().len() - samples - 3];
                let from = line.iter().rposition(|&p| p == boundary).unwrap();
                let tail = length(&line[from..]);
                longest = longest.max(tail);
                let fixed = length(&line[..=from]);
                settled = all.into_iter().enumerate().take_while(|(n, _)| *n as f64 * 18.0 + 9.0 < fixed)
                    .map(|(_, run)| run).collect();
            }
        }
        println!("smoothing {samples}, longest tail {longest} px");
        assert!(longest <= (samples + 2) as f64 * 3.1);
        assert!(settled.len() > 30);
        for run in settled {
            assert!((length(&run) - 9.0).abs() < 0.0001);
            assert!(run.iter().all(|p| p.width == 3.0));
        }
        let mut live = Mesh::default();
        stroke.mesh(&mut live, None);
        stroke.finish();
        let mut lifted = Mesh::default();
        stroke.mesh(&mut lifted, None);
        assert_eq!(lifted, live);
    }
}

#[test]
fn live_ink_matches_a_full_rebuild_through_smoothing_prediction_lift_and_new_strokes() {
    let mut live = LiveDashes::default();
    for smoothing in [0, 1, 4, MAX_SMOOTHING, MAX_SMOOTHING + 5] {
        for kind in [PenKind::Dashed, PenKind::Pressure, PenKind::Fountain, PenKind::Dashed] {
            let mut stroke = Stroke::new(Default::default(), 3.0, 1.0).smoothed(smoothing).with_pen(kind);
            let check = |live: &mut LiveDashes, stroke: &Stroke| {
                for prediction in [Some(16_667), None, Some(8_333)] {
                    let mut full = Mesh::default();
                    stroke.mesh_ink(&mut full, prediction, true);
                    assert_eq!(live.draw(stroke, prediction), &full, "{smoothing}, {kind:?}, {}", stroke.points().len());
                }
            };
            check(&mut live, &stroke);
            for i in 0..200_u64 {
                let t = (i - u64::from(i % 19 == 3)) as f32;
                let corner = (t * 0.05).fract() * 60.0;
                stroke.push(t * 1.7 + corner, 40.0 * (t * 0.11).sin() - corner, Some((t * 0.2).sin().abs()), i * 4167);
                if i % 3 == 0 { check(&mut live, &stroke); }
            }
            stroke.finish();
            check(&mut live, &stroke);
            for figure in [Figure::Line([0.0; 2], [105.0, 0.0]), Figure::Arrow([0.0; 2], [105.0, 40.0])] {
                stroke.redraw(Some(&figure));
                check(&mut live, &stroke);
            }
            stroke.redraw(None);
            check(&mut live, &stroke);
        }
    }
}

#[test]
fn dot_and_short_line_are_solid_and_an_arrow_keeps_both_wings() {
    let mut stroke = pen();
    for x in [0.0, 6.0] {
        stroke.push(x, 0.0, Some(0.0), 0);
        let mut mesh = Mesh::default();
        stroke.mesh(&mut mesh, None);
        let mut solid = Mesh::default();
        solid.append_points(stroke.points(), [0.0; 2]);
        assert_eq!(mesh, solid);
    }
    stroke.redraw(Some(&Figure::Arrow([0.0; 2], [105.0, 0.0])));
    let ink = runs(stroke.style.dash.unwrap(), stroke.points());
    assert_eq!(ink.len(), 7);
    let head = ink.last().unwrap();
    assert_eq!(head[0].x, 105.0);
    assert!((length(head) - 60.0).abs() < 0.001);
}

#[test]
fn erase_keeps_phase_and_scaling_moves_every_run_together() {
    let mut stroke = pen();
    stroke.redraw(Some(&Figure::Line([0.0; 2], [115.0, 0.0])));
    let mut scene = Scene::default();
    scene.add(stroke).unwrap();
    let cam = Camera::default();
    let viewport = [400.0; 2];
    let mut changes = Vec::new();
    scene.erase(&cam, viewport, [[240.0, 200.0]; 2], 5.0, EraseMode::Part, &mut changes);
    assert_eq!(changes.len(), 1);
    let starts = |scene: &Scene| scene.tiles()[0].strokes.iter().flat_map(|s| {
        runs(s.style.dash.unwrap(), s.points()).into_iter().map(|r| r[0].x)
    }).collect::<Vec<_>>();
    assert_eq!(starts(&scene), [0., 18., 54., 72., 90., 108.]);
    scene.apply_all(&changes, false);
    assert_eq!(starts(&scene), [0., 18., 36., 54., 72., 90., 108.]);
    scene.apply_all(&changes, true);
    let scale = AffineMap { linear: [2.0, 0.0, 0.0, 2.0], translate: [0.0; 2], width_scale: 2.0 };
    scene.transform_affine(&cam, viewport, &[(0, 0), (0, 1)], [200.; 2], scale);
    assert_eq!(starts(&scene), [0., 36., 108., 144., 180., 216.]);
}

#[test]
fn cutting_a_curve_skips_clear_paper_and_does_not_refit_the_rest() {
    let mut stroke = pen();
    for i in 0..=16 {
        stroke.push(i as f32 * 15., (i as f32 * 0.5).sin() * 22., None, i * 4000);
    }
    let dash = stroke.style.dash.unwrap();
    let original = runs(dash, stroke.points());
    let mut scene = Scene::default();
    scene.add(stroke).unwrap();
    let mut changes = Vec::new();
    let point = |p: Point| [200. + f64::from(p.x), 200. + f64::from(p.y)];
    let gap = [0, 1].map(|i| (point(*original[0].last().unwrap())[i] + point(original[1][0])[i]) / 2.);
    scene.erase(&Camera::default(), [400.; 2], [gap; 2], 1., EraseMode::Part, &mut changes);
    assert!(changes.is_empty());
    let hit = point(original[4][0]);
    scene.erase(&Camera::default(), [400.; 2], [hit; 2], 3., EraseMode::Part, &mut changes);
    let pieces = &scene.tiles()[0].strokes;
    assert_eq!(pieces.len(), 2);
    let last = &pieces[1];
    let rest = runs(last.style.dash.unwrap(), last.points());
    for (a, b) in original.iter().rev().take(6).zip(rest.iter().rev()) {
        assert_eq!(a.len(), b.len());
        for (p, q) in a.iter().zip(b) {
            assert!((p.x - q.x).hypot(p.y - q.y) < 0.0001);
        }
    }
    assert!(rest.len() >= 6);
}

#[test]
fn overlong_strokes_stay_solid_across_a_cut() {
    let mut stroke = pen();
    stroke.redraw(Some(&Figure::Line([0.; 2], [700_000., 0.])));
    let mut mesh = Mesh::default();
    stroke.mesh(&mut mesh, None);
    let mut solid = Mesh::default();
    solid.append_points(stroke.points(), [0.; 2]);
    assert_eq!(mesh.outline_counts.len(), 1);
    assert_eq!(mesh, solid);
    let mut scene = Scene::default();
    scene.add(stroke).unwrap();
    let mut changes = Vec::new();
    scene.erase(&Camera::default(), [400.; 2], [[350_200., 200.]; 2], 3., EraseMode::Part, &mut changes);
    let pieces = &scene.tiles()[0].strokes;
    assert_eq!(pieces.len(), 2);
    assert!(pieces.iter().all(|p| p.style.dash.is_none()));
}
