use super::*;
use canvas_model::exact::ExactView;
use canvas_model::scene::{PointMap, SharedPoints};
use std::time::Instant;

fn edge_scene() -> (Scene, Camera) {
    let origin = CanvasPos {
        level: 37,
        cell: [BigInt::from(1) << 180usize, BigInt::from(-1) << 201usize],
        offset: [0.125, 0.75],
    };
    let mut scene = Scene::default();
    for style in [BLUE, RED, MARKER] {
        scene.add(line(origin.clone(), 100.0, 2.0).styled(style));
    }
    (scene, Camera { pos: origin, view_level: 37, zoom: 4096.375 })
}

fn clipped(producer: &mut MeshProducer, tile: &TileData, camera: &Camera, size: [f64; 2], strokes: &[usize]) -> MeshTile {
    let view = ExactView::new(camera, &tile.origin, size[0], size[1]);
    producer.produce(&TileJob {
        placement: Placement::Exact(&view),
        scale: cell_scale(tile.origin.level, camera.view_level, camera.zoom),
        ..tile_job(0, tile, [0.0; 2], strokes)
    })
}

#[test]
fn fractional_exact_edges_match_full_clipping() {
    let (scene, camera) = edge_scene();
    let mut tile = scene.tiles()[0].as_ref().clone();
    tile.strokes[1].style.dash = Some(Dash::default());
    for (level, factor) in [(37, 4096.375), (37, 32768.125), (109, 1.375)] {
        for edge in [[0.0, 0.0], [1.0, 1.0], [1.0, -1.0], [100.0, 0.0]] {
            let mut moved = camera.clone();
            moved.zoom = factor;
            moved.view_level = level;
            moved.pos = camera.pos.shifted(edge);
            for strokes in [&[0usize][..], &[1], &[2], &[0, 2]] {
                let mut expected = clipped(&mut MeshProducer::default(), &tile, &moved, SCREEN, strokes);
                let actual = clipped(&mut MeshProducer::outlines_only(), &tile, &moved, SCREEN, strokes);
                if strokes == [0] {
                    assert!(!expected.mesh.outline_counts.is_empty());
                }
                if !strokes.contains(&2) && !expected.mesh.outline_counts.is_empty() {
                    expected.mesh.vertices.clear();
                    expected.mesh.indices.clear();
                    for run in &mut expected.runs {
                        run.index_count = 0;
                        run.index_start = 0;
                    }
                }
                assert_mesh_tile_bits_eq(&actual, &expected, "fractional edge");
            }
        }
    }
}

#[test]
fn stationary_exact_frames_still_deliver_content_across_visibility_changes() {
    let (scene, camera) = edge_scene();
    let mut meshes = Meshes::default();
    let mut output = Vec::new();
    for (hidden, builds) in [(&[][..], 1), (&[], 1), (&[(0, 1)], 2), (&[], 3)] {
        frame(&scene, &mut meshes, hidden, &camera, SCREEN[0], SCREEN[1], &mut output);
        assert_eq!(output.len(), 1);
        assert_eq!(output[0].content_generation, 0);
        assert_eq!(output[0].transform, Transform::IDENTITY);
        assert_eq!(output[0].changed_styles().unwrap().len(), 3 - hidden.len());
        assert_eq!(meshes.0.producer().meshes.rebuilds, builds);
    }
}

#[test]
fn exact_hits_require_the_same_projection_geometry_and_visible_sequence() {
    let (scene, mut camera) = edge_scene();
    let mut tile = scene.tiles()[0].as_ref().clone();
    let mut producer = MeshProducer::default();
    let mut size = SCREEN;
    for step in 0..8 {
        match step {
            1 => camera.pan(0.125, -0.25),
            2 => size[0] += 0.125,
            3 => size[1] += 0.25,
            4 => camera.zoom += 0.125,
            5 => tile.strokes[0].offset[0] += 0.001,
            6 => tile.strokes[0].style.color ^= 1,
            _ => {}
        }
        let strokes = if step == 7 { [1, 0] } else { [0, 1] };
        let fresh = clipped(&mut MeshProducer::default(), &tile, &camera, size, &strokes);
        for _ in 0..2 {
            let result = clipped(&mut producer, &tile, &camera, size, &strokes);
            assert_mesh_tile_bits_eq(&result, &fresh, "exact placement");
            assert_eq!(producer.rebuilds, step + 1);
        }
    }
    let centered = tile_job(0, &tile, [0.0; 2], &[0, 1]);
    assert_mesh_tile_bits_eq(&producer.produce(&centered), &fresh_centered(false, &centered), "centered");
    clipped(&mut producer, &tile, &camera, size, &[0]);
    assert_eq!(producer.rebuilds, 10);
    producer.clear();
    assert_eq!(producer.cached_mesh_bytes(), (0, 0));
    clipped(&mut producer, &tile, &camera, size, &[0]);
    assert_eq!(producer.rebuilds, 11);
}

fn shared_line(n: usize) -> TileStroke {
    let points = (0..n).map(|i| Point { x: i as f32, y: (i % 3) as f32, width: 2.0 }).collect::<Vec<_>>();
    let shared = SharedPoints::from(Arc::<[Point]>::from(points))
        .mapped(PointMap::Paste { scale: 1.0, base: [2.0; 2], zoom: 1.0 });
    TileStroke::shared(BLUE, 1, shared, [0.0; 2], 1.0, &mut Vec::new())
}

fn shared_hit(producer: &mut MeshProducer, stroke: &TileStroke) -> bool {
    let root = stroke.shared_points().root();
    let key = (Arc::as_ptr(root) as *const Point as usize, root.len(), None);
    let hit = producer.shared_meshes.contains_key(&key);
    producer.append_stroke_centered(&mut Mesh::default(), stroke, [0.0; 2], None);
    hit
}

#[test]
fn tile_limit_preserves_recent_hits_on_reversal() {
    let mut producer = MeshProducer::default();
    let scene = three_lines();
    let job = |id| tile_job(id, &scene.tiles()[0], [0.0; 2], &[0]);
    let limit = MAX_CACHED_MESH_TILES as u64;
    for id in 0..limit {
        producer.produce(&job(id));
    }
    producer.produce(&job(0));
    producer.produce(&job(limit));
    assert_eq!(producer.tile_meshes.len(), MAX_CACHED_MESH_TILES);
    assert!(producer.tile_meshes.contains_key(&0));
    assert!(!producer.tile_meshes.contains_key(&1));
    assert_eq!(producer.tile_mesh_bytes, producer.tile_meshes.values().map(|tile| tile.bytes).sum::<usize>());
    let before = producer.rebuilds;
    for id in (2..=limit).rev() {
        producer.produce(&job(id));
    }
    assert_eq!(producer.rebuilds, before);
}

#[test]
fn tile_byte_pressure_only_evicts_enough_to_fit() {
    let mut producer = MeshProducer::default();
    let scene = three_lines();
    let mut tile = scene.tiles()[0].as_ref().clone();
    tile.strokes.resize(1024, tile.strokes[0].clone());
    let all: Vec<_> = (0..tile.strokes.len()).collect();
    for id in 0..MAX_CACHED_MESH_TILES as u64 {
        producer.produce(&tile_job(id, &tile, [0.0; 2], &all));
        assert!(producer.tile_mesh_bytes <= MAX_CACHED_TILE_MESH_BYTES);
        if !producer.tile_meshes.contains_key(&0) {
            assert!(producer.tile_meshes.contains_key(&1));
            assert!(producer.tile_meshes.contains_key(&id));
            assert_eq!(producer.tile_meshes.len(), id as usize);
            return;
        }
    }
    panic!("expected tile byte pressure before the count limit");
}

#[test]
fn shared_count_limit_preserves_recent_strokes() {
    let mut producer = MeshProducer::outlines_only();
    let strokes: Vec<_> = (0..=MAX_CACHED_STROKE_MESHES).map(|_| shared_line(2)).collect();
    for stroke in &strokes {
        assert!(!shared_hit(&mut producer, stroke));
        assert!(producer.shared_meshes.len() <= MAX_CACHED_STROKE_MESHES);
    }
    assert_eq!(producer.shared_meshes.len(), MAX_CACHED_STROKE_MESHES);
    assert!(shared_hit(&mut producer, &strokes[1]));
    assert!(!shared_hit(&mut producer, &strokes[0]));
}

#[test]
fn shared_byte_pressure_preserves_recent_entries_and_releases_bytes() {
    let mut producer = MeshProducer::default();
    let mut strokes = Vec::new();
    loop {
        strokes.push(shared_line(64));
        let last = strokes.last().unwrap();
        assert!(!shared_hit(&mut producer, last));
        assert!(producer.shared_mesh_bytes <= MAX_SHARED_STROKE_MESH_BYTES);
        if producer.shared_meshes.len() < strokes.len() {
            break;
        }
        assert!(shared_hit(&mut producer, &strokes[0]));
        assert!(strokes.len() <= MAX_CACHED_STROKE_MESHES);
    }
    assert!(shared_hit(&mut producer, &strokes[0]));
    assert!(shared_hit(&mut producer, &strokes[strokes.len() - 2]));
    producer.clear();
    assert_eq!(producer.cached_mesh_bytes(), (0, 0));
    assert!(!shared_hit(&mut producer, &strokes[0]));
}

fn sample(label: &str, count: usize, producer: &mut MeshProducer, mut frame: impl FnMut(&mut MeshProducer, usize) -> bool) {
    let mut elapsed = Vec::with_capacity(count);
    let mut builds = 0;
    let mut peak = (0, 0);
    for i in 0..count {
        let start = Instant::now();
        builds += usize::from(frame(producer, i));
        elapsed.push(start.elapsed().as_nanos());
        let bytes = producer.cached_mesh_bytes();
        peak = (peak.0.max(bytes.0), peak.1.max(bytes.1));
    }
    elapsed.sort_unstable();
    println!("{label} n={count} builds={builds} peak_bytes={peak:?} p50_ns={} p95_ns={} total_ns={}",
        elapsed[count / 2], elapsed[(95 * count).div_ceil(100) - 1], elapsed.iter().sum::<u128>());
}

#[test]
#[ignore = "release profiling"]
fn zoom_mesh_probe() {
    let (scene, mut camera) = edge_scene();
    let tile = &scene.tiles()[0];
    for mut producer in [MeshProducer::default(), MeshProducer::outlines_only()] {
        println!("outlines={}", producer.outlines_only);
        for (phase, count) in [("cold", 1), ("stationary", 256), ("tiny_pan", 256)] {
            sample(phase, count, &mut producer, |p, i| {
                if phase == "tiny_pan" {
                    camera.pan(if i % 2 == 0 { 0.125 } else { -0.125 }, 0.0);
                }
                let before = p.rebuilds;
                std::hint::black_box(clipped(p, tile, &camera, SCREEN, &[0, 1]));
                p.rebuilds != before
            });
        }
    }
    let mut producer = MeshProducer::default();
    let count = MAX_CACHED_MESH_TILES * 3 / 2;
    for phase in ["forward", "reverse", "return"] {
        sample(phase, count, &mut producer, |p, i| {
            let id = if phase == "reverse" { count - i - 1 } else { i };
            let before = p.rebuilds;
            std::hint::black_box(p.produce(&tile_job(id as u64, tile, [0.0; 2], &[0, 1])));
            p.rebuilds != before
        });
    }
    producer.clear();
    let strokes: Vec<_> = (0..MAX_CACHED_STROKE_MESHES + 512).map(|_| shared_line(2)).collect();
    for phase in ["shared_forward", "shared_reverse", "shared_return"] {
        sample(phase, strokes.len(), &mut producer, |p, i| {
            let id = if phase == "shared_reverse" { strokes.len() - i - 1 } else { i };
            !shared_hit(p, &strokes[id])
        });
    }
}
