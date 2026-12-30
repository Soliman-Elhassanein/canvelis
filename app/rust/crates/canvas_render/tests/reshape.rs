use std::sync::Arc;
use std::time::Instant;

use canvas_editor::Session;
use canvas_mesh::MeshProducer;
use canvas_model::document::DocumentSnapshot;
use canvas_model::interaction::{DragState, InteractionSnapshot};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};
use canvas_model::view::ViewState;
use canvas_render::{Floating, FrameInput, PlacedStroke, Scheduler, TileJob, TileProducer};

#[derive(Default)]
struct Lines;

impl TileProducer for Lines {
    type Content = Vec<(StrokeStyle, u32, Vec<Point>)>;

    fn produce(&mut self, _: &TileJob<'_>) -> Self::Content {
        unreachable!()
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], _: [f64; 2]) -> Self::Content {
        strokes.iter().map(|s| (s.style, s.group, s.points.to_vec())).collect()
    }
}

fn scene(count: usize, color: u32, shift: f32) -> (Arc<DocumentSnapshot>, ViewState) {
    let mut session = Session::default();
    session.set_viewport(1920.0, 1080.0);
    let origin = session.view.camera.pos.clone();
    let scene = session.infinite_scene_mut();
    for i in 0..count {
        let anchor = origin.shifted([(i % 400) as f64 * 4.0 - 800.0, (i / 400) as f64 * 3.0 - 400.0]);
        let kind = if i % 3 == 0 { BrushKind::Highlight } else { BrushKind::Pen };
        let style = StrokeStyle { fill_opacity: 0, kind, color, dash: None };
        let points = (0..2 + i % 7).map(|j| Point {
            x: j as f32 * 1.25 + shift,
            y: (j % 3) as f32 * 2.75,
            width: 1.5 + j as f32 * 0.25,
        }).collect();
        scene.insert(&anchor, style, i as u32 + 1, 1.0, points);
    }
    session.publish();
    (session.snapshot(), session.view())
}

fn reshape(document: &DocumentSnapshot, count: usize) -> InteractionSnapshot {
    let selection: Arc<[_]> = document.scene.tiles().iter().enumerate()
        .flat_map(|(id, tile)| (0..tile.strokes.len()).map(move |i| (id, i)))
        .take(count).collect::<Vec<_>>().into_iter().rev().collect();
    assert_eq!(selection.len(), count);
    InteractionSnapshot {
        hidden: Arc::clone(&selection),
        selection,
        drag: Some(DragState { stretch: Some([1.0; 2]), ..DragState::at_home(1, [12.375, 73.125]) }),
        ..InteractionSnapshot::default()
    }
}

fn check(scheduler: &mut Scheduler<Lines>, document: &DocumentSnapshot, view: &ViewState, interaction: &InteractionSnapshot) {
    let input = FrameInput { document, view, interaction };
    scheduler.sync(&input);
    let Some(Floating::Content(lines)) = scheduler.take_floating() else { panic!("missing preview") };
    let drag = interaction.drag.as_ref().unwrap();
    let [sx, sy] = drag.stretch.unwrap();
    let originals = document.scene.screen_strokes(&view.camera, view.viewport, &interaction.selection, drag.pivot);
    assert_eq!(lines.len(), originals.len());
    for ((style, group, points), original) in lines.into_iter().zip(originals) {
        assert_eq!((style, group), (original.style, original.group));
        assert_eq!(points.len(), original.points.len());
        for (p, source) in points.iter().zip(original.points) {
            assert_eq!(p.x.to_bits(), ((f64::from(source.x) * sx) as f32).to_bits());
            assert_eq!(p.y.to_bits(), ((f64::from(source.y) * sy) as f32).to_bits());
            assert_eq!(p.width.to_bits(), source.width.to_bits());
        }
    }
    scheduler.sync(&input);
    assert!(scheduler.take_floating().is_none());
}

#[test]
fn reshape_refreshes_membership_document_and_view_even_at_the_same_stretch() {
    let (document, mut view) = scene(10, 0xff123456, 0.0);
    let mut scheduler = Scheduler::default();
    let mut interaction = reshape(&document, 5);
    check(&mut scheduler, &document, &view, &interaction);
    interaction = reshape(&document, 3);
    check(&mut scheduler, &document, &view, &interaction);
    let (restyled, _) = scene(10, 0xff654321, 0.0);
    check(&mut scheduler, &restyled, &view, &interaction);
    let (moved, _) = scene(10, 0xff654321, 3.75);
    check(&mut scheduler, &moved, &view, &interaction);
    view.camera.zoom = 1.125;
    check(&mut scheduler, &moved, &view, &interaction);
    view.viewport[0] += 50.0;
    check(&mut scheduler, &moved, &view, &interaction);
    scheduler.clear();
    check(&mut scheduler, &moved, &view, &interaction);
}

#[test]
fn reshape_from_originals() {
    let measure = std::env::var("CANVELIS_RESHAPE_BENCH").as_deref() == Ok("1");
    assert!(!measure || !cfg!(debug_assertions), "run reshape timings with --release");
    let (document, view) = scene(if measure { 100_000 } else { 10_419 }, 0xff123456, 0.0);
    let mut interaction = reshape(&document, 10_419);
    if measure {
        let mut scheduler = Scheduler::<MeshProducer>::default();
        let mut times = Vec::new();
        for i in 0..61 {
            interaction.drag.as_mut().unwrap().stretch = Some([1.0 + i as f64 * 0.013, 1.0 - i as f64 * 0.007]);
            let start = Instant::now();
            scheduler.sync(&FrameInput { document: &document, view: &view, interaction: &interaction });
            let content = scheduler.take_floating().unwrap();
            times.push(start.elapsed().as_nanos());
            std::hint::black_box(content);
        }
        println!("reshape sync mesh ns={times:?}");
        let first = times.remove(0);
        times.sort_unstable();
        println!("first_ns={first} warm_median_ns={} warm_worst_ns={}", (times[29] + times[30]) / 2, times[59]);
    }
    let mut scheduler = Scheduler::default();
    for stretch in [[1.0, 1.0], [1.137, 0.003], [-0.47, 3.19], [1.0, 1.0]] {
        interaction.drag.as_mut().unwrap().stretch = Some(stretch);
        check(&mut scheduler, &document, &view, &interaction);
    }
    interaction.drag.as_mut().unwrap().id += 1;
    check(&mut scheduler, &document, &view, &interaction);
    scheduler.sync(&FrameInput { document: &document, view: &view, interaction: &InteractionSnapshot::default() });
    check(&mut scheduler, &document, &view, &interaction);
}
