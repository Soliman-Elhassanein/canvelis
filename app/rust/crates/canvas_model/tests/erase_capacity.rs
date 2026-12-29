use std::sync::Arc;
use std::time::Instant;

use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::embed::{Embed, EmbedContent, EmbedPlace};
use canvas_model::scene::{Change, EraseMode, Scene};
use canvas_model::stroke::{Point, StrokeStyle};

fn fixture(edge: bool, hits: usize) -> (Scene, Camera) {
    let camera = Camera {
        pos: CanvasPos::default().shifted([if edge { 0.0 } else { 128.0 }, 0.0]),
        ..Camera::default()
    };
    let mut scene = Scene::default();
    let first = (512 - hits) / 2;
    for i in 0..512 {
        let anchor = camera.pos.shifted([i as f64 * 0.5 - 127.75, 0.0]);
        let top = if (first..first + hits).contains(&i) { -32.0 } else { 32.0 };
        let points = [top, top + 64.0].map(|y| Point { x: 0.0, y, width: 2.0 });
        scene.insert(&anchor, StrokeStyle::DEFAULT_PEN, i as u32 + 1, 1.0, points.into());
    }
    if edge {
        scene.place_embed(Embed {
            id: 1,
            name: String::from("Shield"),
            content: EmbedContent::Image { asset_id: 1 },
            place: EmbedPlace::Pinned {
                origin: camera.pos.shifted([-144.0, -48.0]),
                size: [288.0, 48.0],
                window: 340.0,
            },
            order: scene.order_on_top().unwrap(),
            damaged: false,
        });
    }
    let tiles = if edge { 2 } else { 1 };
    assert_eq!(scene.tiles().len(), tiles);
    for tile in scene.tiles() {
        assert_eq!(tile.strokes.len(), 512 / tiles);
    }
    (scene, camera)
}

fn assert_same_ink(actual: &Scene, expected: &Scene) {
    assert_eq!(actual.embeds, expected.embeds);
    assert_eq!(actual.tiles().len(), expected.tiles().len());
    for (a, b) in actual.tiles().iter().zip(expected.tiles()) {
        assert_eq!(a.origin, b.origin);
        assert_eq!(a.order, b.order);
        assert_eq!(a.bounds, b.bounds);
        assert_eq!(a.zoom_range, b.zoom_range);
        assert_eq!(a.non_empty_strokes, b.non_empty_strokes);
        assert_eq!(a.strokes.len(), b.strokes.len());
        for (s, t) in a.strokes.iter().zip(&b.strokes) {
            assert_eq!(s.points(), t.points());
            assert_eq!(s.bounds, t.bounds);
            assert_eq!(s.offset, t.offset);
            assert_eq!(s.drawn_zoom, t.drawn_zoom);
            assert_eq!(s.group, t.group);
            assert_eq!(s.time, t.time);
            assert_eq!(s.style, t.style);
        }
    }
}

fn check_changes(changes: &[Change], hits: usize, mode: EraseMode, edge: bool) {
    assert_eq!(changes.len(), hits);
    for (i, change) in changes.iter().enumerate() {
        let Change::Splice { removed, inserted, .. } = change else {
            panic!("erase must only splice ink");
        };
        assert_eq!(removed.len(), 1);
        assert_eq!(removed[0].group as usize, (512 - hits) / 2 + i + 1);
        match mode {
            EraseMode::Stroke => assert!(inserted.is_empty()),
            EraseMode::Part => {
                assert_eq!(inserted.len(), 2);
                let end = if edge { -1.0 } else { -9.0 };
                assert_eq!(inserted[0].points()[1].y, end);
                assert_eq!(inserted[1].points()[0].y, 9.0);
            }
        }
    }
}

fn run_case(edge: bool, hits: usize, mode: EraseMode, measure: bool) {
    let (original, camera) = fixture(edge, hits);
    let sweep = || {
        let mut scene = original.clone();
        let mut changes = Vec::new();
        let start = Instant::now();
        scene.erase(&camera, [400.0, 300.0], [[64.0, 150.0], [336.0, 150.0]], 8.0, mode, &mut changes);
        let elapsed = start.elapsed().as_nanos();
        (scene, changes, elapsed)
    };

    let (mut scene, changes, first_ns) = sweep();
    check_changes(&changes, hits, mode, edge);
    let copied_tiles = original.tiles().iter().zip(scene.tiles())
        .filter(|(before, after)| !Arc::ptr_eq(before, after))
        .count();
    assert_eq!(copied_tiles, if hits == 0 { 0 } else if edge && hits > 1 { 2 } else { 1 });
    let erased = scene.clone();
    scene.apply_all(&changes, false);
    assert_same_ink(&scene, &original);
    scene.apply_all(&changes, true);
    assert_same_ink(&scene, &erased);

    if measure {
        let sample = || {
            let (_, changes, ns) = sweep();
            assert_eq!(changes.len(), hits);
            ns
        };
        for _ in 0..10 {
            sample();
        }
        let mut warm: Vec<_> = (0..100).map(|_| sample()).collect();
        warm.sort_unstable();
        let layout = if edge { "shielded_edge" } else { "dense" };
        println!(
            "erase layout={layout} hits={hits} mode={mode:?} copied_tiles={copied_tiles} first_ns={first_ns} warmup=10 n={} p50_ns={} p95_ns={}",
            warm.len(), warm[49], warm[94]
        );
    }
}

#[test]
fn erase_capacity() {
    let measure = std::env::var("CANVELIS_ERASE_BENCH").as_deref() == Ok("1");
    assert!(!measure || !cfg!(debug_assertions), "run erase timings with --release");
    for edge in [false, true] {
        for hits in [0, 1, 32, 512] {
            for mode in [EraseMode::Part, EraseMode::Stroke] {
                run_case(edge, hits, mode, measure);
            }
        }
    }
}
