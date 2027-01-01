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
        assistant_pin: None,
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

const RED: StrokeStyle = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFFD9_3025 };
const BLUE: StrokeStyle = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF1E_64E8 };
const MARKER: StrokeStyle = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Highlight, color: 0xFFF5_C518 };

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
    let style = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Pen, color: 0xFF00_0000 };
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
    let jobs = [tile_job(1, tile, [0.0; 2], &[0]), tile_job(2, tile, [0.0; 2], &[0])];
    for copy in producer.produce_all(&jobs) {
        assert_mesh_tile_bits_eq(&copy, &produced, "oversized batch base");
    }
    assert_eq!(producer.prepared_bases, 1);
    assert_eq!(producer.cached_mesh_bytes().0, 0);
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

fn assert_mesh_tile_bits_eq(actual: &MeshTile, expected: &MeshTile, label: &str) {
    assert_eq!(actual.mesh.vertices.len(), expected.mesh.vertices.len(), "{label}: vertex count");
    assert!(
        actual.mesh.vertices.iter().zip(&expected.mesh.vertices).all(|(a, b)| a.to_bits() == b.to_bits()),
        "{label}: vertex bits differ"
    );
    assert_eq!(actual.mesh.indices, expected.mesh.indices, "{label}: indices");
    assert_eq!(actual.mesh.outline_points.len(), expected.mesh.outline_points.len(), "{label}: outline point count");
    assert!(
        actual.mesh.outline_points.iter().zip(&expected.mesh.outline_points).all(|(a, b)| a.to_bits() == b.to_bits()),
        "{label}: outline point bits differ"
    );
    assert_eq!(actual.mesh.outline_counts, expected.mesh.outline_counts, "{label}: outline counts");
    assert_eq!(actual.runs.len(), expected.runs.len(), "{label}: run count");
    for (i, (a, e)) in actual.runs.iter().zip(&expected.runs).enumerate() {
        assert_eq!(a.color, e.color, "{label}: run {i} color");
        assert_eq!(a.is_highlighter, e.is_highlighter, "{label}: run {i} highlighter");
        assert_eq!(a.index_start, e.index_start, "{label}: run {i} index_start");
        assert_eq!(a.index_count, e.index_count, "{label}: run {i} index_count");
        assert_eq!(a.outline_start, e.outline_start, "{label}: run {i} outline_start");
        assert_eq!(a.outline_count, e.outline_count, "{label}: run {i} outline_count");
        assert_eq!(a.outline_point_start, e.outline_point_start, "{label}: run {i} outline_point_start");
        assert_eq!(a.bounds.len(), e.bounds.len(), "{label}: run {i} bounds len");
        assert!(
            a.bounds.iter().zip(&e.bounds).all(|(x, y)| x.to_bits() == y.to_bits()),
            "{label}: run {i} bounds bits differ"
        );
    }
}

fn fresh_centered(outlines_only: bool, job: &TileJob<'_>) -> MeshTile {
    let mut fresh = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
    fresh.produce(job)
}

fn curve_stroke(origin: CanvasPos, x0: f32, y0: f32, style: StrokeStyle) -> Stroke {
    let mut stroke = Stroke::new(origin, 2.0, 1.0).styled(style);
    for i in 0..6u64 {
        let t = i as f32;
        let y_off = if i.is_multiple_of(2) { 0.0 } else { 4.5 };
        stroke.push(x0 + t * 7.0, y0 + y_off, Some(0.2 + t * 0.12), i * 8_000);
    }
    stroke
}

fn framing_scene() -> (Scene, [f32; 2]) {
    let mut scene = Scene::default();
    let mut frame_stroke = Stroke::new(CanvasPos::default(), 4.0, 1.0).styled(RED);
    frame_stroke.push(0.0, 0.0, Some(1.0), 0);
    frame_stroke.push(200.0, 0.0, Some(1.0), 8_000);
    frame_stroke.push(200.0, 120.0, Some(1.0), 16_000);
    frame_stroke.push(0.0, 120.0, Some(1.0), 24_000);
    scene.add(frame_stroke);
    let b = scene.tiles()[0].bounds;
    let center = std::array::from_fn(|axis| ((f64::from(b[axis]) + f64::from(b[axis + 2])) / 2.0) as f32);
    (scene, center)
}

fn tile_job<'a>(id: u64, tile: &'a canvas_model::scene::TileData, center: [f32; 2], strokes: &'a [usize]) -> TileJob<'a> {
    TileJob {
        id,
        revision: tile.revision,
        tile,
        placement: Placement::Centered { center },
        scale: 1.0,
        strokes,
    }
}

#[test]
fn filled_dashed_shapes_keep_two_paints_in_tiles_and_while_moving() {
    let style = StrokeStyle { fill_opacity: 50, dash: Some(Default::default()), ..RED };
    let mut stroke = Stroke::new(CanvasPos::default(), 3., 1.).styled(style);
    stroke.redraw(Some(&canvas_model::figure::ShapeKind::Rectangle.between([80., 0.], [0., 50.], false)));
    let mut scene = Scene::default();
    scene.add(stroke);
    let job = tile_job(1, &scene.tiles()[0], [0.; 2], &[0]);
    let placed = PlacedStroke { style, group: 1, points: job.tile.strokes[0].points() };
    for outlines_only in [true, false] {
        for tile in [fresh_centered(outlines_only, &job), floating_part(std::slice::from_ref(&placed), outlines_only)] {
            assert_eq!(kinds(&tile.runs), [(0x80D9_3025, false), (RED.color, false)]);
            assert_eq!(tile.runs[0].outline_count, 1);
            assert_eq!(tile.runs[1].outline_start, 1);
            assert!(tile.runs[1].outline_count > 1);
            assert_eq!(tile.mesh.indices.is_empty(), outlines_only);
        }
    }
}

#[test]
fn appending_strokes_inside_a_retained_tile_reuses_prefix_and_matches_fresh_build() {
    use canvas_model::dash::Dash;
    use canvas_model::scene::{AffineMap, PointMap, SharedPoints};

    let dashed_red = StrokeStyle {
        fill_opacity: 0,
        dash: Some(Dash { phase: 1.25, solid_from: None, fitted: false }),
        kind: BrushKind::Pen,
        color: RED.color,
    };
    for outlines_only in [false, true] {
        for batch in [false, true] {
            let (mut scene, center) = framing_scene();
            let mut producer = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
            let initial_strokes = [0usize];
            let initial_job = tile_job(0, &scene.tiles()[0], center, &initial_strokes);
            let initial = if batch {
                producer.produce_all(&[initial_job])[0].clone()
            } else {
                producer.produce(&initial_job)
            };
            let check_initial = tile_job(0, &scene.tiles()[0], center, &initial_strokes);
            assert_mesh_tile_bits_eq(&initial, &fresh_centered(outlines_only, &check_initial), "initial");
            assert_eq!((producer.rebuilds, producer.exact_hits, producer.append_hits), (1, 0, 0));
            let repeat_job = tile_job(0, &scene.tiles()[0], center, &initial_strokes);
            let repeated = if batch {
                producer.produce_all(&[repeat_job])[0].clone()
            } else {
                producer.produce(&repeat_job)
            };
            assert_mesh_tile_bits_eq(&repeated, &initial, "initial exact hit");
            assert_eq!((producer.rebuilds, producer.exact_hits, producer.append_hits), (1, 1, 0));

            let mut prev_len = scene.tiles()[0].strokes.len();
            let g1 = scene.new_group();
            let g2 = scene.new_group();
            let g3 = scene.new_group();
            let mut scratch = Vec::new();
            for step in 0..11usize {
                match step {
                    0 => { scene.add(curve_stroke(CanvasPos::default(), 20.0, 20.0, RED)); }
                    1 => { scene.add(curve_stroke(CanvasPos::default(), 20.0, 40.0, dashed_red)); }
                    2 => { scene.add(curve_stroke(CanvasPos::default(), 20.0, 60.0, BLUE)); }
                    3 => {
                        let s = curve_stroke(CanvasPos::default(), 20.0, 80.0, MARKER);
                        scene.insert(&CanvasPos::default(), MARKER, g1, 1.0, s.into_points());
                    }
                    4 => {
                        let s = curve_stroke(CanvasPos::default(), 70.0, 80.0, MARKER);
                        scene.insert(&CanvasPos::default(), MARKER, g1, 1.0, s.into_points());
                    }
                    5 => {
                        let s = curve_stroke(CanvasPos::default(), 120.0, 80.0, MARKER);
                        scene.insert(&CanvasPos::default(), MARKER, g2, 1.0, s.into_points());
                    }
                    6 => {
                        scene.insert(&CanvasPos::default(), MARKER, g3, 1.0, Arc::from([]));
                    }
                    7 => {
                        let s = curve_stroke(CanvasPos::default(), 90.0, 60.0, MARKER);
                        scene.insert(&CanvasPos::default(), MARKER, g3, 1.0, s.into_points());
                    }
                    8 => {
                        let g4 = scene.new_group();
                        scene.insert(&CanvasPos::default(), MARKER, g4, 1.0, Arc::from([]));
                        let s = curve_stroke(CanvasPos::default(), 100.0, 30.0, MARKER);
                        scene.insert(&CanvasPos::default(), MARKER, g4, 1.0, s.into_points());
                    }
                    9 => {
                        let pasted = SharedPoints::from(Arc::<[Point]>::from(vec![
                            Point { x: 20.0, y: 20.0, width: 2.0 },
                            Point { x: 40.0, y: 30.0, width: 2.6 },
                            Point { x: 60.0, y: 22.0, width: 2.2 },
                        ]))
                        .mapped(PointMap::Paste { scale: 1.25, base: [20.0, 20.0], zoom: 1.0 });
                        let g = scene.new_group();
                        scene.insert_shared(&CanvasPos::default(), BLUE, g, 1.0, pasted, &mut scratch);
                    }
                    _ => {
                        let mirrored = SharedPoints::from(Arc::<[Point]>::from(vec![
                            Point { x: 10.0, y: 10.0, width: 2.0 },
                            Point { x: 30.0, y: 25.0, width: 2.4 },
                            Point { x: 50.0, y: 15.0, width: 1.8 },
                        ]))
                        .mapped(PointMap::Affine(Box::new(AffineMap {
                            linear: [-1.0, 0.0, 0.0, 1.0],
                            translate: [120.0, 30.0],
                            width_scale: 1.0,
                        })));
                        let g = scene.new_group();
                        scene.insert_shared(&CanvasPos::default(), RED, g, 1.0, mirrored, &mut scratch);
                    }
                }
                let tile = &scene.tiles()[0];
                let new_center = std::array::from_fn(|axis| ((f64::from(tile.bounds[axis]) + f64::from(tile.bounds[axis + 2])) / 2.0) as f32);
                assert_eq!(new_center.map(f32::to_bits), center.map(f32::to_bits), "step {step} kept center");
                let all: Vec<usize> = (0..tile.strokes.len()).collect();
                let before_append_hits = producer.append_hits;
                let before_added_hits = producer.added_hits;
                let job = tile_job(0, tile, center, &all);
                let got = if batch {
                    producer.produce_all(&[job])[0].clone()
                } else {
                    producer.produce(&job)
                };
                let label = format!("outlines={outlines_only} batch={batch} step={step}");
                let fresh_job = tile_job(0, tile, center, &all);
                assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines_only, &fresh_job), &label);
                assert_eq!(producer.append_hits, before_append_hits + 1, "{label}: append_hits");
                assert_eq!(producer.rebuilds, 1, "{label}: rebuilds stayed 1");

                let suffix: Vec<usize> = (prev_len..tile.strokes.len()).collect();
                let added_job = tile_job(0, tile, center, &suffix);
                let added_got = producer.produce(&added_job);
                let fresh_added = tile_job(0, tile, center, &suffix);
                assert_mesh_tile_bits_eq(&added_got, &fresh_centered(outlines_only, &fresh_added), &format!("{label} added"));
                assert_eq!(producer.added_hits, before_added_hits + 1, "{label}: added_hits");
                assert!(producer.cached_mesh_bytes().1 <= MAX_CACHED_TILE_MESH_BYTES, "{label}: budget");
                prev_len = tile.strokes.len();
            }
        }
    }
}

#[test]
fn prefix_edits_style_reorder_center_shift_undo_delete_and_eviction_rebuild_exact() {
    use canvas_model::dash::Dash;
    use canvas_model::scene::{AffineMap, Change, PointMap, SharedPoints, StrokeEdit, TileStroke};

    let dash_a = Dash { phase: 0.5, solid_from: None, fitted: false };
    let dash_b = Dash { phase: 2.0, solid_from: None, fitted: true };
    let camera = Camera::default();
    for outlines_only in [false, true] {
        let (mut scene, center) = framing_scene();
        scene.add(curve_stroke(CanvasPos::default(), 20.0, 20.0, RED));
        scene.add(curve_stroke(CanvasPos::default(), 20.0, 45.0, StrokeStyle { dash: Some(dash_a), ..BLUE }));
        scene.add(curve_stroke(CanvasPos::default(), 20.0, 70.0, MARKER));
        scene.add(curve_stroke(CanvasPos::default(), 90.0, 30.0, RED));
        let mut producer = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
        let check_rebuild = |producer: &mut MeshProducer, scene: &Scene, c: [f32; 2], label: &str| {
            let tile = &scene.tiles()[0];
            let all: Vec<usize> = (0..tile.strokes.len()).collect();
            let before = producer.rebuilds;
            let got = producer.produce(&tile_job(0, tile, c, &all));
            assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines_only, &tile_job(0, tile, c, &all)), label);
            assert_eq!(producer.rebuilds, before + 1, "{label}: must rebuild");
        };

        check_rebuild(&mut producer, &scene, center, "seed");

        scene.edit(&camera, VIEW, &[(0, 1)], [0.0; 2], |s, _, _| {
            let pts: Arc<[Point]> = s.points().iter().map(|p| Point { width: p.width + 0.75, ..*p }).collect();
            StrokeEdit::Replace(TileStroke::new(s.style, s.group, pts, s.offset, s.drawn_zoom))
        });
        check_rebuild(&mut producer, &scene, center, "prefix pressure edit");

        scene.edit(&camera, VIEW, &[(0, 1)], [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(TileStroke::new(s.style, s.group, s.points().clone(), [s.offset[0] + 3.0, s.offset[1]], s.drawn_zoom))
        });
        check_rebuild(&mut producer, &scene, center, "prefix offset shift");

        scene.edit(&camera, VIEW, &[(0, 1)], [0.0; 2], |s, _, _| StrokeEdit::Replace(s.restyled(BLUE)));
        let tile = &scene.tiles()[0];
        let all: Vec<_> = (0..tile.strokes.len()).collect();
        let job = tile_job(0, tile, center, &all);
        let before = producer.rebuilds;
        assert_mesh_tile_bits_eq(&producer.produce(&job), &fresh_centered(outlines_only, &job), "prefix color change");
        assert_eq!(producer.rebuilds, before);

        scene.edit(&camera, VIEW, &[(0, 1)], [0.0; 2], |s, _, _| StrokeEdit::Replace(s.restyled(MARKER)));
        check_rebuild(&mut producer, &scene, center, "prefix kind change");

        scene.edit(&camera, VIEW, &[(0, 2)], [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(s.restyled(StrokeStyle { dash: Some(dash_b), ..s.style }))
        });
        check_rebuild(&mut producer, &scene, center, "prefix dash change");

        let s1 = scene.tiles()[0].strokes[1].clone();
        let s2 = scene.tiles()[0].strokes[2].clone();
        scene.apply(&Change::Splice { tile: 0, index: 1, removed: vec![s1.clone(), s2.clone()], inserted: vec![s2, s1] }, true);
        check_rebuild(&mut producer, &scene, center, "stroke reorder");

        let expanded = curve_stroke(CanvasPos::default(), 200.0, 40.0, RED);
        scene.add(expanded);
        let shifted_center = [center[0] + 10.0, center[1]];
        check_rebuild(&mut producer, &scene, shifted_center, "center shift");

        let added_change = scene.add(curve_stroke(CanvasPos::default(), 40.0, 55.0, BLUE)).unwrap();
        let tile = &scene.tiles()[0];
        let all: Vec<usize> = (0..tile.strokes.len()).collect();
        let before_append = producer.append_hits;
        let got = producer.produce(&tile_job(0, tile, shifted_center, &all));
        assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines_only, &tile_job(0, tile, shifted_center, &all)), "append at new center");
        assert_eq!(producer.append_hits, before_append + 1);

        scene.apply(&added_change, false);
        check_rebuild(&mut producer, &scene, shifted_center, "undo");
        scene.apply(&added_change, true);
        let tile = &scene.tiles()[0];
        let all: Vec<usize> = (0..tile.strokes.len()).collect();
        let got = producer.produce(&tile_job(0, tile, shifted_center, &all));
        assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines_only, &tile_job(0, tile, shifted_center, &all)), "redo");

        scene.edit(&camera, VIEW, &[(0, 1)], [0.0; 2], |_, _, _| StrokeEdit::Delete);
        check_rebuild(&mut producer, &scene, shifted_center, "middle delete");

        let mut scratch = Vec::new();
        let non_conformal = SharedPoints::from(Arc::<[Point]>::from(vec![
            Point { x: 15.0, y: 20.0, width: 2.0 },
            Point { x: 35.0, y: 26.0, width: 3.0 },
            Point { x: 55.0, y: 18.0, width: 2.5 },
        ]))
        .mapped(PointMap::Affine(Box::new(AffineMap {
            linear: [2.0, 0.0, 0.0, 0.5],
            translate: [0.0, 0.0],
            width_scale: 1.0,
        })));
        let non_conformal_stroke = TileStroke::shared(RED, 99, non_conformal, [0.0, 0.0], 1.0, &mut scratch);
        scene.edit(&camera, VIEW, &[(0, 1)], [0.0; 2], |_, _, _| StrokeEdit::Replace(non_conformal_stroke.clone()));
        check_rebuild(&mut producer, &scene, shifted_center, "non-conformal prefix");

        scene.add(curve_stroke(CanvasPos::default(), 60.0, 45.0, RED));
        check_rebuild(&mut producer, &scene, shifted_center, "append after non-conformal prefix");

        producer.clear();
        assert_eq!(producer.cached_mesh_bytes(), (0, 0));
        check_rebuild(&mut producer, &scene, shifted_center, "after clear");

        let mut other = Scene::default();
        other.add(line(CanvasPos::default(), 20.0, 2.0));
        let other_indices = [0usize];
        let mut grow_producer = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
        grow_producer.produce(&tile_job(1, &other.tiles()[0], [10.0, 0.0], &other_indices));
        let (mut grow_scene, grow_center) = framing_scene();
        grow_producer.produce(&tile_job(0, &grow_scene.tiles()[0], grow_center, &[0]));
        for k in 0..70u32 {
            grow_scene.add(line(CanvasPos::default().shifted([10.0, 10.0 + (k % 80) as f64]), 30.0, 2.0));
            let t = &grow_scene.tiles()[0];
            let all: Vec<usize> = (0..t.strokes.len()).collect();
            let got = grow_producer.produce(&tile_job(0, t, grow_center, &all));
            assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines_only, &tile_job(0, t, grow_center, &all)), "stale revision check");
        }
        assert_eq!(grow_producer.tile_meshes.len(), 2);
        assert!(grow_producer.tile_meshes.contains_key(&0));
        assert!(grow_producer.tile_meshes.contains_key(&1));

        let mut many_producer = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
        let mut many_scenes = Vec::new();
        for id in 0..65u64 {
            let mut s = Scene::default();
            s.add(line(CanvasPos::default(), 20.0 + id as f32, 2.0));
            let all = [0usize];
            many_producer.produce(&tile_job(id, &s.tiles()[0], [10.0, 0.0], &all));
            many_scenes.push(s);
            assert!(many_producer.tile_meshes.len() <= MAX_CACHED_MESH_TILES);
            assert!(many_producer.cached_mesh_bytes().1 <= MAX_CACHED_TILE_MESH_BYTES);
        }
        let before_revisit = many_producer.rebuilds;
        let revisit = many_producer.produce(&tile_job(0, &many_scenes[0].tiles()[0], [10.0, 0.0], &[0]));
        assert_mesh_tile_bits_eq(&revisit, &fresh_centered(outlines_only, &tile_job(0, &many_scenes[0].tiles()[0], [10.0, 0.0], &[0])), "evicted tile revisit");
        assert_eq!(many_producer.rebuilds, before_revisit + 1);

        let (mut huge_scene, huge_center) = framing_scene();
        let mut huge_producer = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
        huge_producer.produce(&tile_job(0, &huge_scene.tiles()[0], huge_center, &[0]));
        for k in 0..40u64 {
            let mut zig = Stroke::new(CanvasPos::default(), 2.0, 1.0).styled(RED);
            for i in 0..300u64 {
                let x = 10.0 + (i % 40) as f32 * 4.0;
                let y = 10.0 + (k % 20) as f32 * 4.0 + if i.is_multiple_of(2) { 0.0 } else { 10.0 };
                zig.push(x, y, Some(0.5 + (i % 5) as f32 * 0.1), i * 1_000);
            }
            huge_scene.add(zig);
            let t = &huge_scene.tiles()[0];
            let all: Vec<usize> = (0..t.strokes.len()).collect();
            let got = huge_producer.produce(&tile_job(0, t, huge_center, &all));
            assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines_only, &tile_job(0, t, huge_center, &all)), "oversized grow");
            assert!(huge_producer.cached_mesh_bytes().1 <= MAX_CACHED_TILE_MESH_BYTES);
            if tile_mesh_bytes(&got) > MAX_SINGLE_TILE_MESH_BYTES {
                assert!(!huge_producer.tile_meshes.contains_key(&0));
                break;
            }
        }
    }
}

#[test]
fn scheduler_append_and_edits_match_fresh_producer_and_keep_no_snapshot_refs() {
    use canvas_model::dash::Dash;

    let camera = Camera::default();
    let dashed_blue = StrokeStyle {
        fill_opacity: 0,
        dash: Some(Dash { phase: 0.75, solid_from: None, fitted: false }),
        kind: BrushKind::Pen,
        color: BLUE.color,
    };
    for outlines_only in [false, true] {
        let producer = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
        let mut scheduler = Scheduler::new(producer);
        let (mut scene, center) = framing_scene();
        let mut check_frame = |scene: &Scene, stepped: bool, label: &str| {
            if stepped {
                scheduler.history_stepped();
            }
            let (document, view, interaction) = parts(scene, &camera, VIEW[0], VIEW[1], &[]);
            let refs: Vec<usize> = document.scene.tiles().iter().map(Arc::strong_count).collect();
            let plan = scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction });
            assert_eq!(document.scene.tiles().iter().map(Arc::strong_count).collect::<Vec<_>>(), refs, "{label}: snapshot refs");
            let tile_data = &document.scene.tiles()[0];
            let planned = &plan.scenes[0].tiles[0];
            let c = std::array::from_fn(|axis| ((f64::from(tile_data.bounds[axis]) + f64::from(tile_data.bounds[axis + 2])) / 2.0) as f32);
            if let Some(content) = &planned.content {
                let all: Vec<usize> = (0..tile_data.strokes.len()).collect();
                assert_mesh_tile_bits_eq(content, &fresh_centered(outlines_only, &tile_job(planned.id, tile_data, c, &all)), label);
            }
            if let Some(added) = &planned.added {
                let from = planned.added_after.unwrap();
                let suffix: Vec<usize> = (from..tile_data.strokes.len()).collect();
                assert_mesh_tile_bits_eq(added, &fresh_centered(outlines_only, &tile_job(planned.id, tile_data, c, &suffix)), &format!("{label} added"));
            }
        };

        check_frame(&scene, false, "initial");
        scene.add(curve_stroke(CanvasPos::default(), 20.0, 20.0, RED));
        check_frame(&scene, false, "append solid");
        scene.add(curve_stroke(CanvasPos::default(), 20.0, 45.0, dashed_blue));
        check_frame(&scene, false, "append dashed");
        let last_change = scene.add(curve_stroke(CanvasPos::default(), 20.0, 70.0, MARKER)).unwrap();
        check_frame(&scene, false, "append highlighter");
        assert_eq!(center.map(f32::to_bits), std::array::from_fn(|axis| ((f64::from(scene.tiles()[0].bounds[axis]) + f64::from(scene.tiles()[0].bounds[axis + 2])) / 2.0) as f32).map(f32::to_bits));

        let restyle = scene.edit(&camera, VIEW, &[(0, 1)], [0.0; 2], |s, _, _| {
            canvas_model::scene::StrokeEdit::Replace(s.restyled(BLUE))
        });
        check_frame(&scene, false, "restyle edit");
        scene.apply_all(&restyle, false);
        check_frame(&scene, true, "undo restyle");

        let mut erased = Vec::new();
        scene.erase(&camera, VIEW, [[535.0, 410.0], [535.0, 435.0]], 3.0, EraseMode::Part, &mut erased);
        assert!(!erased.is_empty());
        check_frame(&scene, false, "part erase");
        scene.apply_all(&erased, false);
        check_frame(&scene, true, "undo erase");

        scene.apply(&last_change, false);
        check_frame(&scene, true, "undo last append");
        scene.apply(&last_change, true);
        check_frame(&scene, true, "redo last append");
    }
}

#[test]
fn shared_batches_prepare_each_root_and_dash_once_and_release_on_clear() {
    use canvas_model::scene::{PointMap, SharedPoints};
    for outlines in [false, true] {
        let points: Arc<[Point]> = (0..256).map(|i| Point {
            x: i as f32, y: (i % 7) as f32, width: 2.0,
        }).collect();
        let weak = Arc::downgrade(&points);
        let mut scene = Scene::default();
        let shared = SharedPoints::from(points)
            .mapped(PointMap::Paste { scale: 1.25, base: [0.25, -1.5], zoom: 1.0 });
        scene.insert_shared(&CanvasPos::default(), RED, 1, 1.0, shared, &mut Vec::new());
        let plain = &scene.tiles()[0];
        let mut dashed = plain.as_ref().clone();
        dashed.strokes[0].style.dash = Some(Dash::default());
        let mut producer = if outlines { MeshProducer::outlines_only() } else { MeshProducer::default() };
        for round in 0..2 {
            let jobs: Vec<_> = (0..36).map(|i| tile_job(
                i + round * 36, if i % 2 == 0 { plain } else { &dashed }, [i as f32 + 0.125, -0.25], &[0],
            )).collect();
            for (job, got) in jobs.iter().zip(producer.produce_all(&jobs)) {
                assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines, job), "parallel shared bases");
            }
            assert_eq!(producer.prepared_bases, 2);
            assert_eq!(producer.shared_meshes.len(), 2);
        }
        drop(dashed);
        drop(scene);
        assert!(weak.upgrade().is_none());
        producer.clear();
        assert_eq!(producer.cached_mesh_bytes(), (0, 0));
        assert!(producer.shared_meshes.is_empty());
    }
}

#[test]
fn shared_mesh_rebuilds_when_only_the_dash_changes() {
    use canvas_model::scene::{PointMap, SharedPoints};
    let shared = SharedPoints::from(Arc::<[Point]>::from([
        Point { x: 0.0, y: 0.0, width: 2.0 },
        Point { x: 100.0, y: 0.0, width: 2.0 },
    ])).mapped(PointMap::Paste { scale: 1.0, base: [0.0; 2], zoom: 1.0 });
    let mut scene = Scene::default();
    scene.insert_shared(&CanvasPos::default(), RED, 1, 1.0, shared, &mut Vec::new());
    let mut producer = MeshProducer::outlines_only();
    let mut tile = scene.tiles()[0].as_ref().clone();
    let mut previous = None;
    for dash in [None, Some(Dash::default()), Some(Dash { phase: 0.75, ..Dash::default() })] {
        tile.strokes[0].style.dash = dash;
        let job = tile_job(0, &tile, [0.0; 2], &[0]);
        let actual = producer.produce(&job);
        assert_mesh_tile_bits_eq(&actual, &fresh_centered(true, &job), "same points with a new dash");
        assert_ne!(previous, tile.fingerprint(1));
        previous = tile.fingerprint(1);
    }
}

#[test]
fn recoloring_rotated_and_appended_strokes_reuses_geometry_and_matches_fresh_runs() {
    use canvas_model::scene::{AffineMap, StrokeEdit};

    let camera = Camera::default();
    for outlines_only in [false, true] {
        let (mut scene, center) = framing_scene();
        let mut producer = if outlines_only { MeshProducer::outlines_only() } else { MeshProducer::default() };
        for y in [20.0, 40.0, 60.0] {
            scene.add(curve_stroke(CanvasPos::default(), 20.0, y, RED));
        }
        scene.transform_affine(&camera, VIEW, &[(0, 1), (0, 2), (0, 3)], [500.0, 400.0], AffineMap {
            linear: [0.0, -1.0, 1.0, 0.0], translate: [100.0, 0.0], width_scale: 1.0,
        });
        let check = |producer: &mut MeshProducer, scene: &Scene, label: &str| {
            let tile = &scene.tiles()[0];
            let all: Vec<_> = (0..tile.strokes.len()).collect();
            let job = tile_job(0, tile, center, &all);
            let got = producer.produce_all(&[job]).pop().unwrap();
            assert_mesh_tile_bits_eq(&got, &fresh_centered(outlines_only, &tile_job(0, tile, center, &all)), label);
            assert_eq!(producer.rebuilds, 1, "{label}");
            let entry = &producer.tile_meshes[&0];
            let bytes = cached_tile_bytes(&entry.tile, entry.stamps.as_ref().unwrap().capacity());
            assert_eq!(producer.cached_mesh_bytes().1, bytes + producer.last_added.as_ref().map_or(0, |a| a.bytes));
            assert!(bytes <= MAX_SINGLE_TILE_MESH_BYTES);
        };
        check(&mut producer, &scene, "rotated");
        scene.add(curve_stroke(CanvasPos::default(), 80.0, 75.0, MARKER));
        check(&mut producer, &scene, "append");
        let edits = scene.edit(&camera, VIEW, &[(0, 2), (0, 4)], [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(s.restyled(StrokeStyle { color: 0x7012_3456, ..s.style }))
        });
        check(&mut producer, &scene, "split pen and recolor highlight");
        scene.apply_all(&edits, false);
        check(&mut producer, &scene, "merge on undo");
        scene.apply_all(&edits, true);
        check(&mut producer, &scene, "redo");
        scene.add(curve_stroke(CanvasPos::default(), 90.0, 90.0, BLUE));
        check(&mut producer, &scene, "append after recolor");
        assert_eq!(producer.append_hits, 2);
    }
}

mod zoom;
