use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use canvas_model::coords::{cell_scale, BigInt, Camera, CanvasPos};
use canvas_model::document::{DocumentRevision, DocumentSnapshot};
use canvas_model::exact::covered;
use canvas_model::interaction::{DragState, InteractionSnapshot};
use canvas_model::paper::{CoverKind, PaperSpec, SpaceKind};
use canvas_model::scene::{EraseMode, Scene};
use canvas_model::shape::Mesh;
use canvas_model::stroke::{BrushKind, Point, Stroke, StrokeStyle};
use canvas_model::view::ViewState;
use canvas_render::{FrameInput, PlacedStroke, PlannedTile, Scheduler, TileJob, TileProducer, Transform};

use super::*;

const MAGNIFIED: f64 = 1024.0;

#[derive(Default)]
struct Counting {
    meshes: MeshProducer,
    produced: usize,
}

impl TileProducer for Counting {
    type Content = MeshTile;

    fn produce(&mut self, job: &TileJob<'_>) -> MeshTile {
        self.produced += 1;
        self.meshes.produce(job)
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], pivot: [f64; 2]) -> MeshTile {
        self.meshes.floating(strokes, pivot)
    }

    fn is_blank(&self, content: &MeshTile) -> bool {
        self.meshes.is_blank(content)
    }
}

#[derive(Default)]
struct Meshes(Scheduler<Counting>);

impl Meshes {
    fn produced(&self) -> usize {
        self.0.producer().produced
    }

    fn defer(&mut self, tiles: impl IntoIterator<Item = u64>) {
        let (document, view, interaction) = parts(&Scene::default(), &Camera::default(), 1.0, 1.0, &[]);
        self.0.defer(&FrameInput { document: &document, view: &view, interaction: &interaction }, tiles.into_iter().collect());
    }
}

type Tile = PlannedTile<MeshTile>;

trait Sent {
    fn changed_mesh(&self) -> Option<&Mesh>;
    fn changed_styles(&self) -> Option<&Vec<StyleRun>>;
}

impl Sent for Tile {
    fn changed_mesh(&self) -> Option<&Mesh> {
        self.content.as_ref().map(|content| &content.mesh)
    }

    fn changed_styles(&self) -> Option<&Vec<StyleRun>> {
        self.content.as_ref().map(|content| &content.runs)
    }
}

fn parts(scene: &Scene, camera: &Camera, width: f64, height: f64, hidden: &[(usize, usize)])
    -> (DocumentSnapshot, ViewState, InteractionSnapshot) {
    let document = DocumentSnapshot {
        revision: DocumentRevision::next(),
        space_kind: SpaceKind::Infinite,
        infinite_zoom: true,
        scene: scene.clone(),
        default_paper: PaperSpec::default(),
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        cover: CoverKind::None,
        pages: Vec::new(),
        floating_embeds: Vec::new(),
        assets: Vec::new(),
        bookmarks: Vec::new(),
        laser: Default::default(),
    };
    let view = ViewState {
        camera: camera.clone(),
        viewport: [width, height],
        nav_rev: 0,
        space_kind: SpaceKind::Infinite,
        infinite_zoom: true,
        active_page: 0,
    };
    let hidden: Arc<[(usize, usize)]> = hidden.into();
    let interaction = InteractionSnapshot {
        drag: (!hidden.is_empty()).then_some(DragState { id: 1, pivot: [0.0; 2], scale: 1.0, angle: 0.0, moved: [0.0; 2], stretch: None }),
        selection: Arc::clone(&hidden),
        hidden,
        ..InteractionSnapshot::default()
    };
    (document, view, interaction)
}

fn frame(scene: &Scene, meshes: &mut Meshes, hidden: &[(usize, usize)], camera: &Camera, width: f64, height: f64,
    output: &mut Vec<Tile>) {
    let (document, view, interaction) = parts(scene, camera, width, height, hidden);
    let plan = meshes.0.plan(&FrameInput { document: &document, view: &view, interaction: &interaction });
    *output = plan.scenes.into_iter().next().unwrap().tiles;
}

fn drawn(tiles: &[Tile], cache: &mut HashMap<u64, Mesh>) -> Vec<[[f64; 2]; 3]> {
    for tile in tiles {
        if let Some(mesh) = tile.changed_mesh() { cache.insert(tile.id, mesh.clone()); }
    }
    tiles.iter().flat_map(|tile| triangles(&cache[&tile.id], tile.transform).collect::<Vec<_>>()).collect()
}

fn ink(scene: &Scene) -> Vec<(usize, [f32; 2], Vec<Point>, StrokeStyle)> {
    scene.tiles().iter().enumerate().flat_map(|(id, tile)| tile.strokes.iter()
        .map(move |stroke| (id, stroke.offset, stroke.points().to_vec(), stroke.style))).collect()
}

fn line(anchor: CanvasPos, length: f32, width: f32) -> Stroke {
    let mut stroke = Stroke::new(anchor, width, 1.0);
    stroke.push(0.0, 0.0, None, 0);
    stroke.push(length, 0.0, None, 10);
    stroke
}

const SCREEN: [f64; 2] = [1920.0, 1080.0];

fn view(factor: f64) -> Camera {
    let mut camera = Camera::default();
    camera.zoom_at(SCREEN[0] / 2.0, SCREEN[1] / 2.0, factor, SCREEN[0], SCREEN[1]);
    camera
}

fn drawn_on_screen(camera: &Camera, at: [f64; 2], length_px: f64) -> Stroke {
    let anchor = camera.screen_to_canvas(at[0], at[1], SCREEN[0], SCREEN[1]).at_level(camera.view_level);
    let mut stroke = Stroke::new(anchor, (2.0 / camera.zoom) as f32, camera.zoom);
    stroke.push(0.0, 0.0, None, 0);
    stroke.push((length_px / camera.zoom) as f32, (length_px / 3.0 / camera.zoom) as f32, None, 10);
    stroke
}

fn assert_strokes_drawn(scene: &Scene, camera: &Camera, triangles: &[[[f64; 2]; 3]], step: usize) {
    for tile in scene.tiles() {
        for stroke in &tile.strokes {
            let (first, last) = (stroke.points()[0], stroke.points()[stroke.points().len() - 1]);
            let middle = [0, 1].map(|axis| f64::from(stroke.offset[axis]) + f64::from([first.x + last.x, first.y + last.y][axis]) / 2.0);
            let [x, y] = camera.canvas_to_screen(&tile.origin.shifted_from_level(middle, tile.origin.level), SCREEN[0], SCREEN[1]);
            if x < 1.0 || y < 1.0 || x > SCREEN[0] - 1.0 || y > SCREEN[1] - 1.0 { continue; }
            assert!(covered(triangles, [x, y]), "step {step}: stroke at {x}, {y} is not drawn");
        }
    }
}

const RED: StrokeStyle = StrokeStyle { dash: None, kind: BrushKind::Pen, color: 0xFFD9_3025 };
const BLUE: StrokeStyle = StrokeStyle { dash: None, kind: BrushKind::Pen, color: 0xFF1E_64E8 };
const MARKER: StrokeStyle = StrokeStyle { dash: None, kind: BrushKind::Highlight, color: 0xFFF5_C518 };

fn kinds(runs: &[StyleRun]) -> Vec<(u32, bool)> {
    runs.iter().map(|run| (run.color, run.is_highlighter)).collect()
}

fn on_screen_rect(bounds: &[f32], t: Transform) -> [f32; 4] {
    std::array::from_fn(|i| bounds[i] * t.scale + if i % 2 == 0 { t.translate_x } else { t.translate_y })
}

const VIEW: [f64; 2] = [1000.0, 800.0];

fn three_lines() -> Scene {
    let mut scene = Scene::default();
    for y in [0.0, 50.0, 100.0] { scene.add(line(CanvasPos::default().shifted([0.0, y]), 100.0, 4.0)); }
    scene
}

#[test]
fn unchanged_tile_reuses_buffers_and_pan_only_changes_transform() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    let mut camera = Camera::default();
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_some());
    let built = meshes.produced();
    let before = output[0].transform;
    camera.pan(10.0, 20.0);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_none());
    assert_eq!(meshes.produced(), built, "the pan built no content");
    assert_eq!(output[0].transform, Transform {
        translate_x: before.translate_x + 10.0, translate_y: before.translate_y + 20.0, ..before
    });
    scene.add(line(CanvasPos::default(), 40.0, 2.0));
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output[0].changed_mesh().unwrap().indices.len(), 120);
}

#[test]
fn returning_to_an_older_block_keeps_global_stroke_order() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    let first = CanvasPos::default().shifted([250.0, 0.0]);
    let second = CanvasPos::default().shifted([260.0, 0.0]);
    scene.add(line(first.clone(), 40.0, 2.0));
    scene.add(line(second, 30.0, 4.0));
    let mut camera = Camera::default();
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output.len(), 2);
    scene.add(line(first, 20.0, 6.0));
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output.iter().map(|tile| tile.id).collect::<Vec<_>>(), [0, 1, 2]);
    assert!(output[..2].iter().all(|tile| tile.changed_mesh().is_none()));
    let newest = output[2].changed_mesh().unwrap();
    assert_eq!(newest.indices.len(), 60);
    assert_eq!(newest.vertices[1].abs(), 3.0);
    camera.pan(2000.0, 0.0);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output.is_empty());
    camera.pan(-2000.0, 0.0);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output.iter().map(|tile| tile.id).collect::<Vec<_>>(), [0, 1, 2]);
    assert!(output.iter().all(|tile| tile.changed_mesh().is_some()));
}

#[test]
fn offscreen_and_subpixel_strokes_produce_no_meshes() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default().shifted([10_000.0, 0.0]), 20.0, 2.0));
    scene.add(line(CanvasPos::default(), 0.1, 0.1));
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &Camera::default(), 1000.0, 800.0, &mut output);
    assert!(output.is_empty());
    assert_eq!(meshes.produced(), 0);
}

#[test]
fn growing_hidden_deep_scene_does_zero_drawing_work() {
    let mut meshes = Meshes::default();
    let mut anchor = CanvasPos::default();
    anchor.refine(21);
    let mut scene = Scene::default();
    let mut output = Vec::new();
    for count in [1, 100, 10_000] {
        for _ in 0..count { scene.add(line(anchor.clone(), 20.0, 2.0)); }
        frame(&scene, &mut meshes, &[], &Camera::default(), 1000.0, 800.0, &mut output);
        assert!(output.is_empty());
        assert_eq!(meshes.produced(), 0);
    }
}

#[test]
fn mixed_tile_rebuilds_when_small_stroke_disappears_and_when_revisited() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    scene.add(line(CanvasPos::default(), 0.1, 0.1));
    let mut camera = Camera::default();
    camera.zoom_at(0.0, 0.0, 20.0, 0.0, 0.0);
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output[0].changed_mesh().unwrap().indices.len(), 120);
    camera.zoom_at(0.0, 0.0, 0.05, 0.0, 0.0);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output[0].changed_mesh().unwrap().indices.len(), 60);
    camera.pan(10_000.0, 0.0);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output.is_empty());
    camera.pan(-10_000.0, 0.0);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_some());
}

#[test]
fn ten_thousand_strokes_use_at_most_sixty_four_cached_tiles() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    scene.load_scene(42, 10_000);
    let camera = Camera::default();
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &camera, 1280.0, 720.0, &mut output);
    assert!(!output.is_empty() && output.len() <= 64, "{} visible tiles", output.len());
    assert_eq!(output.iter().map(|tile| tile.changed_mesh().unwrap().indices.len()).sum::<usize>(), 600_000);
    let tile_count = output.len();
    frame(&scene, &mut meshes, &[], &camera, 1280.0, 720.0, &mut output);
    assert_eq!(output.len(), tile_count);
    assert!(output.iter().all(|tile| tile.changed_mesh().is_none()));
}

#[test]
fn distant_strokes_in_one_block_keep_their_screen_positions() {
    let mut meshes = Meshes::default();
    for block in [BigInt::from(0), BigInt::from(-256), BigInt::from(1) << 256usize] {
        let origin = CanvasPos { cell: [block.clone(), block], ..CanvasPos::default() };
        let camera = Camera { pos: origin.clone(), ..Camera::default() };
        let anchors = [[240.75, 250.125], [1.25, 2.5]].map(|delta| origin.shifted(delta));
        let mut scene = Scene::default();
        for anchor in &anchors { scene.add(line(anchor.clone(), 10.0, 2.0)); }
        let mut output = Vec::new();
        frame(&scene, &mut meshes, &[], &camera, 1280.0, 720.0, &mut output);
        assert_eq!(output.len(), 1);
        let tile = &output[0];
        let mesh = tile.changed_mesh().unwrap();
        assert_eq!(mesh.indices.len(), 120);
        for (vertices, anchor) in mesh.vertices.as_chunks::<52>().0.iter().zip(&anchors) {
            for (endpoint, delta) in [[0.0, 0.0], [10.0, 0.0]].into_iter().enumerate() {
                let expected = camera.canvas_to_screen(&anchor.shifted(delta), 1280.0, 720.0);
                let start = endpoint * 4;
                let actual = [
                    (vertices[start] + vertices[start + 2]) / 2.0 * tile.transform.scale + tile.transform.translate_x,
                    (vertices[start + 1] + vertices[start + 3]) / 2.0 * tile.transform.scale + tile.transform.translate_y,
                ];
                let error = (actual[0] as f64 - expected[0]).hypot(actual[1] as f64 - expected[1]);
                assert!(error <= 0.5, "{actual:?} != {expected:?}: {error} px");
            }
        }
    }
}

#[test]
fn edge_of_an_old_stroke_stays_put_down_to_extreme_depth() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    let edge = CanvasPos::default().shifted([10.0, -1.0]);
    let mut camera = Camera::default();
    let mut output = Vec::new();
    let mut cache = HashMap::new();
    for step in 0..=60 {
        let [_, y] = camera.canvas_to_screen(&edge, 1000.0, 800.0);
        if step > 0 { camera.zoom_at(510.0, y, 1e5, 1000.0, 800.0); }
        let [_, y] = camera.canvas_to_screen(&edge, 1000.0, 800.0);
        assert!((y - 399.0).abs() < 50.0, "edge left the screen at 1e{}: {y}", step * 5);
        frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
        let triangles = drawn(&output, &mut cache);
        let x = if step == 0 { 505.0 } else { 100.0 };
        for x in [x, 510.0] {
            assert!(covered(&triangles, [x, y + 0.5]), "ink missing below the edge at 1e{}", step * 5);
            assert!(!covered(&triangles, [x, y - 0.5]), "ink above the edge at 1e{}", step * 5);
        }
        if step > 2 {
            assert!(triangles.iter().flatten().all(|p| p[0].abs() < 1100.0 && p[1].abs() < 1100.0));
        }
    }
}

#[test]
fn zoomed_out_and_magnified_ink_keeps_its_meshes_between_frames() {
    let mut meshes = Meshes::default();
    for factor in [0.45158, 0.99, 1.0, 4.0, 3000.0] {
        let camera = view(factor);
        let mut scene = Scene::default();
        for i in 0..40 {
            scene.add(drawn_on_screen(&camera, [100.0 + 43.0 * f64::from(i), 200.0 + 17.0 * f64::from(i)], 120.0));
        }
        let mut output = Vec::new();
        frame(&scene, &mut meshes, &[], &camera, SCREEN[0], SCREEN[1], &mut output);
        assert!(!output.is_empty() && output.iter().all(|t| t.changed_mesh().is_some()), "{factor}x");
        let mut moved = camera.clone();
        for step in 0..4 {
            frame(&scene, &mut meshes, &[], &moved, SCREEN[0], SCREEN[1], &mut output);
            assert!(!output.is_empty(), "{factor}x step {step} lost its ink");
            assert!(output.iter().all(|t| t.changed_mesh().is_none()), "{factor}x step {step} rebuilt a mesh");
            moved.pan(13.0, -7.0);
            moved.zoom_at(900.0, 500.0, 1.01, SCREEN[0], SCREEN[1]);
        }
    }
}

#[test]
fn panning_and_zooming_in_reuse_meshes_that_still_hold_every_stroke_in_view() {
    let mut meshes = Meshes::default();
    let camera = view(0.45158);
    let mut scene = Scene::default();
    for row in 0..30 {
        for column in 0..120 {
            scene.add(drawn_on_screen(&camera, [40.0 + 31.0 * f64::from(column), 30.0 + 34.0 * f64::from(row)], 14.0));
        }
    }
    let mut output = Vec::new();
    let mut cache = HashMap::new();
    frame(&scene, &mut meshes, &[], &camera, SCREEN[0], SCREEN[1], &mut output);
    assert_strokes_drawn(&scene, &camera, &drawn(&output, &mut cache), 999);
    let mut moved = camera.clone();
    for step in 0..30 {
        match step {
            0..10 => moved.pan(9.0, -7.0),
            10..20 => moved.pan(-9.0, 7.0),
            _ => moved.zoom_at(700.0, 400.0, 1.08, SCREEN[0], SCREEN[1]),
        }
        let before: HashSet<u64> = output.iter().map(|tile| tile.id).collect();
        frame(&scene, &mut meshes, &[], &moved, SCREEN[0], SCREEN[1], &mut output);
        let rebuilt: Vec<_> = output.iter().filter(|tile| tile.changed_mesh().is_some() && before.contains(&tile.id)).map(|tile| tile.id).collect();
        assert!(rebuilt.is_empty(), "step {step}: tiles still on screen rebuilt {rebuilt:?}");
        assert_strokes_drawn(&scene, &moved, &drawn(&output, &mut cache), step);
    }
    let tiles = output.len();
    let mut long = moved.clone();
    let mut frames = 0;
    for step in 0..120 {
        if step < 40 { long.pan(-60.0, -10.0) } else { long.pan(60.0, 10.0) }
        frame(&scene, &mut meshes, &[], &long, SCREEN[0], SCREEN[1], &mut output);
        frames += output.iter().filter(|tile| tile.changed_mesh().is_some()).count();
        assert_strokes_drawn(&scene, &long, &drawn(&output, &mut cache), 30 + step);
    }
    assert!(frames <= tiles * 12, "a long pan rebuilt {frames} meshes over {tiles} tiles");
}

#[test]
fn magnified_ink_reuses_meshes_and_lands_within_a_64th_of_a_pixel() {
    let mut meshes = Meshes::default();
    let mut paths = [0; 2];
    for (level, drawn_zoom) in [(0, 1.0), (0, 32_768.0), (-1, 29_594.83), (3, 50_000.0)] {
        let anchor = CanvasPos { level, cell: [5.into(), (-7).into()], offset: [0.987_654_3, 0.123_456_7] };
        let mut stroke = Stroke::new(anchor.clone(), (2.0 / drawn_zoom) as f32, drawn_zoom);
        stroke.push(0.0, 0.0, None, 0);
        stroke.push((300.0 / drawn_zoom) as f32, (100.0 / drawn_zoom) as f32, None, 10);
        let ends = [[0.0, 0.0], [300.0 / drawn_zoom, 100.0 / drawn_zoom]].map(|p| p.map(|v: f64| f64::from(v as f32)));
        let mut scene = Scene::default();
        scene.add(stroke);
        let mut sent = Mesh::default();
        for magnified in [1.0 / 16.0, 1.0, 16.0, 128.0, 4096.0, 1_048_576.0] {
            let log2 = (drawn_zoom * magnified).log2();
            let levels = (log2 / 16.0).floor();
            let camera = Camera {
                pos: anchor.shifted_from_level([ends[1][0] / 2.0, ends[1][1] / 2.0], level),
                view_level: level + levels as i64,
                zoom: (log2 - levels * 16.0).exp2(),
            };
            let scale = cell_scale(level, camera.view_level, camera.zoom);
            let mut output = Vec::new();
            frame(&scene, &mut meshes, &[], &camera, SCREEN[0], SCREEN[1], &mut output);
            let case = format!("drawn at {drawn_zoom} on level {level}, magnified {magnified}");
            assert_eq!(output.len(), 1, "{case}");
            let tile = &output[0];
            let exact = tile.transform == Transform { scale: 1.0, translate_x: 0.0, translate_y: 0.0 }
                && tile.bounds == [0.0, 0.0, SCREEN[0] as f32, SCREEN[1] as f32];
            assert_eq!(exact, scale > MAGNIFIED && magnified >= 4096.0, "{case}");
            paths[usize::from(exact)] += 1;
            if exact { continue; }
            if let Some(mesh) = tile.changed_mesh() { sent = mesh.clone(); }
            let mesh = &sent;
            let t = tile.transform;
            let screen = |i: usize| [
                f64::from(mesh.vertices[i * 2] * t.scale + t.translate_x),
                f64::from(mesh.vertices[i * 2 + 1] * t.scale + t.translate_y),
            ];
            for (end, along) in ends.into_iter().enumerate() {
                let expected = camera.canvas_to_screen(&anchor.shifted_from_level(along, level), SCREEN[0], SCREEN[1]);
                let [a, b] = [screen(end * 2), screen(end * 2 + 1)];
                let actual = [(a[0] + b[0]) / 2.0, (a[1] + b[1]) / 2.0];
                let error = (actual[0] - expected[0]).hypot(actual[1] - expected[1]);
                assert!(error <= 1.0 / 64.0, "{case}: {actual:?} != {expected:?} by {error} px");
            }
            frame(&scene, &mut meshes, &[], &camera, SCREEN[0], SCREEN[1], &mut output);
            assert!(output[0].changed_mesh().is_none(), "{case}: rebuilt an unchanged mesh");
        }
    }
    assert!(paths[0] > 0 && paths[1] > 0, "{paths:?}");
}

#[test]
fn deferred_tile_sends_no_mesh_until_released_or_edited() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    let camera = Camera::default();
    let mut output = Vec::new();
    meshes.defer([0]);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_none());
    assert!(output[0].bounds[0] < output[0].bounds[2]);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_none());
    meshes.defer([]);
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_some());

    meshes.defer([0]);
    scene.add(line(CanvasPos::default().shifted([5.0, 5.0]), 20.0, 2.0));
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_some(), "an edited tile must not stay deferred");
}

#[test]
fn style_runs_merge_neighboring_pens_of_one_color_and_isolate_highlighters() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    for (style, y) in [(RED, 0.0), (RED, 10.0), (BLUE, 20.0), (MARKER, 30.0), (MARKER, 40.0), (RED, 50.0)] {
        scene.add(line(CanvasPos::default().shifted([0.0, y]), 20.0, 2.0).styled(style));
    }
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &Camera::default(), 1000.0, 800.0, &mut output);
    let mesh = output[0].changed_mesh().unwrap();
    let runs = output[0].changed_styles().unwrap();
    assert_eq!(kinds(runs), [(RED.color, false), (BLUE.color, false), (MARKER.color, true),
        (MARKER.color, true), (RED.color, false)]);
    assert_eq!(runs.iter().map(|run| (run.index_start, run.index_count)).collect::<Vec<_>>(),
        [(0, 120), (120, 60), (180, 60), (240, 60), (300, 60)]);
    assert_eq!(mesh.indices.len(), 360);
    for (run, expected) in runs[2..4].iter().zip([[499.0, 429.0, 521.0, 431.0], [499.0, 439.0, 521.0, 441.0]]) {
        let shown = on_screen_rect(&run.bounds, output[0].transform);
        assert!(shown.iter().zip(expected).all(|(a, b)| (a - b).abs() < 0.05), "{shown:?}");
    }
    frame(&scene, &mut meshes, &[], &Camera::default(), 1000.0, 800.0, &mut output);
    assert!(output[0].changed_mesh().is_none() && output[0].changed_styles().is_none());
}

#[test]
fn one_color_tile_is_one_run() {
    let mut meshes = Meshes::default();
    let mut scene = Scene::default();
    scene.load_scene(7, 2_000);
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &Camera::default(), 1280.0, 720.0, &mut output);
    for tile in &output {
        let runs = tile.changed_styles().unwrap();
        assert_eq!(runs.len(), 1);
        assert_eq!(runs[0].index_count as usize, tile.changed_mesh().unwrap().indices.len());
    }
}

#[test]
fn deep_zoom_tiles_carry_their_style_runs() {
    let mut meshes = Meshes::default();
    for factor in [4000.0, 1e6] {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 20.0, 2.0).styled(BLUE));
        scene.add(line(CanvasPos::default().shifted([0.0, 0.2]), 20.0, 2.0).styled(MARKER));
        let mut camera = Camera::default();
        camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
        assert!(cell_scale(0, camera.view_level, camera.zoom) > MAGNIFIED);
        let mut output = Vec::new();
        frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
        let mesh = output[0].changed_mesh().unwrap();
        let runs = output[0].changed_styles().unwrap();
        assert_eq!(kinds(runs), [(BLUE.color, false), (MARKER.color, true)]);
        assert_eq!(runs[0].index_start, 0);
        assert_eq!(runs[1].index_start, runs[0].index_count);
        assert_eq!((runs[1].index_start + runs[1].index_count) as usize, mesh.indices.len());
        let b = on_screen_rect(&runs[1].bounds, output[0].transform);
        if output[0].transform.scale == 1.0 {
            assert!(b[0] >= -3.0 && b[1] >= -3.0 && b[2] <= 1003.0 && b[3] <= 803.0, "{factor}x: {b:?}");
        } else {
            let scale = cell_scale(0, camera.view_level, camera.zoom);
            let ink = scene.tiles()[0].strokes[1].bounds.map(|v| f64::from(v) * scale);
            let expected = [ink[0] + 500.0, ink[1] + 400.0, ink[2] + 500.0, ink[3] + 400.0];
            let b = b.map(f64::from);
            let inside = b[0] >= expected[0] - 0.5 && b[1] >= expected[1] - 0.5
                && b[2] <= expected[2] + 0.5 && b[3] <= expected[3] + 0.5;
            assert!(inside && b[0] <= 500.0 && b[2] >= 500.0 + 20.0 * scale, "{factor}x: {b:?} in {expected:?}");
        }
    }
}

#[test]
fn pieces_of_one_highlight_share_a_run_and_separate_strokes_do_not() {
    let mut meshes = Meshes::default();
    let camera = Camera::default();
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 100.0, 4.0).styled(MARKER));
    scene.add(line(CanvasPos::default().shifted([0.0, 20.0]), 100.0, 4.0).styled(MARKER));
    let mut changes = Vec::new();
    scene.erase(&camera, [1000.0, 800.0], [[550.0, 380.0], [550.0, 405.0]], 2.0, EraseMode::Part, &mut changes);
    assert_eq!(ink(&scene).len(), 3, "only the first stroke is cut");
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    let runs = output[0].changed_styles().unwrap();
    assert_eq!(runs.len(), 2, "two pieces in one run, then the second stroke: {runs:?}");
    let mesh = output[0].changed_mesh().unwrap();
    assert_eq!((runs[1].index_start + runs[1].index_count) as usize, mesh.indices.len());
    let spans = on_screen_rect(&runs[0].bounds, output[0].transform);
    assert!(spans[0] < 500.0 && spans[2] > 600.0, "the run spans both pieces: {spans:?}");

    let mut reopened = scene.reloaded();
    reopened.add(line(CanvasPos::default().shifted([0.0, 2.0]), 100.0, 4.0).styled(MARKER));
    frame(&reopened, &mut meshes, &[], &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output[0].changed_styles().unwrap().len(), 3, "saved groups stay apart from new strokes");
}

#[test]
fn hidden_strokes_draw_nothing_but_still_save() {
    let mut meshes = Meshes::default();
    let scene = three_lines();
    let camera = Camera::default();
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &[], &camera, VIEW[0], VIEW[1], &mut output);
    let full = output[0].changed_mesh().unwrap().indices.len();
    let saved = ink(&scene);
    let hidden = [(0, 1)];
    frame(&scene, &mut meshes, &hidden, &camera, VIEW[0], VIEW[1], &mut output);
    let fewer = output[0].changed_mesh().expect("hiding rebuilds the tile").indices.len();
    assert_eq!(fewer * 3, full * 2);
    assert_eq!(ink(&scene), saved, "hiding leaves the document as it was");
    frame(&scene, &mut meshes, &[], &camera, VIEW[0], VIEW[1], &mut output);
    assert_eq!(output[0].changed_mesh().unwrap().indices.len(), full);
}

#[test]
fn mesh_producer_cache_stays_within_byte_budgets_and_skips_oversized_strokes() {
    let mut producer = MeshProducer::default();
    let style = StrokeStyle { dash: None, kind: BrushKind::Pen, color: 0xFF00_0000 };
    let mut huge_points = Vec::with_capacity(8_000);
    for i in 0..8_000 {
        huge_points.push(Point { x: i as f32 * 2.0, y: ((i % 7) as f32) * 3.0, width: 3.0 });
    }
    let huge_shared = canvas_model::scene::SharedPoints::from(std::sync::Arc::<[Point]>::from(huge_points))
        .mapped(canvas_model::scene::PointMap::Paste { scale: 1.0, base: [10.0, 0.0], zoom: 1.0 });
    let mut scratch = Vec::new();
    let huge_stroke = canvas_model::scene::TileStroke::shared(style, 1, huge_shared, [0.0, 0.0], 1.0, &mut scratch);
    let mut scene = Scene::default();
    scene.insert_shared(&CanvasPos::default(), style, 1, 1.0, huge_stroke.shared_points().clone(), &mut scratch);
    let tile = &scene.tiles()[0];
    let job = TileJob {
        id: 0,
        revision: tile.revision,
        tile,
        placement: Placement::Centered { center: [0.0, 0.0] },
        scale: 1.0,
        strokes: &[0],
    };
    let produced = producer.produce(&job);
    assert!(!produced.mesh.indices.is_empty());
    let (stroke_bytes, tile_bytes) = producer.cached_mesh_bytes();
    assert_eq!(stroke_bytes, 0);
    assert!(tile_bytes <= MAX_CACHED_TILE_MESH_BYTES);
}

#[test]
fn tiles_built_together_match_tiles_built_one_by_one_in_order() {
    let mut scene = Scene::default();
    for at in 0..24 {
        for row in 0..40 {
            let from = CanvasPos::default().shifted([f64::from(at) * 9.0, f64::from(row) * 7.0]);
            let mut stroke = Stroke::new(from, 2.0 + at as f32 / 8.0, 1.0);
            (0..60).for_each(|i| stroke.push(i as f32 * 3.0, ((i * at) % 11) as f32, None, i as u64 * 4_000));
            scene.add(stroke);
        }
        scene.start_fresh_tile();
    }
    let pasted = scene.tiles()[5].strokes[0].shared_points()
        .mapped(canvas_model::scene::PointMap::Paste { scale: 1.5, base: [10.0, 0.0], zoom: 1.0 });
    scene.insert_shared(&CanvasPos::default(), BLUE, 9_999, 1.0, pasted, &mut Vec::new());
    let all: Vec<Vec<usize>> = scene.tiles().iter()
        .enumerate()
        .map(|(at, tile)| (at % 3..tile.strokes.len()).collect())
        .collect();
    let jobs: Vec<_> = scene.tiles().iter().zip(&all).enumerate().map(|(id, (tile, strokes))| TileJob {
        id: id as u64, revision: tile.revision, tile, placement: Placement::Centered { center: [1.0, 2.0] }, scale: 1.0, strokes,
    }).collect();
    assert!(jobs.len() >= 24 && jobs.iter().any(shares_stroke_meshes), "the scene mixes plain and pasted ink");
    let same = |a: &MeshTile, b: &MeshTile| a.mesh == b.mesh && a.runs == b.runs;
    let mut producer = MeshProducer::default();
    let together = producer.produce_all(&jobs);
    let mut one = MeshProducer::default();
    for (job, tile) in jobs.iter().zip(&together) {
        assert!(same(tile, &one.produce(job)), "tile {}", job.id);
    }
    assert_eq!(producer.cached_mesh_bytes(), one.cached_mesh_bytes());
    assert!(producer.produce_all(&jobs).iter().zip(&together).all(|(a, b)| same(a, b)));
    assert!(producer.produce_all(&[]).is_empty());

    let mut bare = MeshProducer::outlines_only();
    for (outline, tile) in bare.produce_all(&jobs).iter().zip(&together) {
        assert!(outline.mesh.vertices.is_empty() && outline.mesh.indices.is_empty() && !bare.is_blank(outline));
        assert_eq!(outline.mesh.outline_points, tile.mesh.outline_points);
        assert_eq!(outline.mesh.outline_counts, tile.mesh.outline_counts);
        let drawn = |tile: &MeshTile| {
            tile.runs.iter().map(|r| (r.color, r.outline_start, r.outline_count, r.outline_point_start)).collect::<Vec<_>>()
        };
        assert_eq!(drawn(outline), drawn(tile));
    }
}

#[test]
fn a_floating_selection_built_in_parts_matches_one_built_whole() {
    let points: Vec<Vec<Point>> = (0..700).map(|at| {
        (0..60).map(|i| Point { x: (at + i * 3) as f32, y: ((i * at) % 11) as f32, width: 2.0 }).collect()
    }).collect();
    let style = |at: usize| match at / 90 % 3 { 0 => StrokeStyle::DEFAULT_PEN, 1 => BLUE, _ => MARKER };
    let strokes: Vec<_> = points.iter().enumerate().map(|(at, points)| PlacedStroke {
        style: style(at), group: at as u32 / 40, points,
    }).collect();
    for mut producer in [MeshProducer::default(), MeshProducer::outlines_only()] {
        for count in [0, 1, 31, 33, 700] {
            let whole = floating_part(&strokes[..count], producer.outlines_only);
            let parts = producer.floating(&strokes[..count], [0.0; 2]);
            assert_eq!(parts.mesh, whole.mesh, "{count} strokes");
            assert_eq!(parts.runs, whole.runs, "{count} strokes");
        }
    }
}
