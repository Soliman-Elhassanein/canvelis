//! The render port contract: obligations P1 to P5 of every `TileProducer` and S1 to S8 of the
//! scheduler, run once for the production `MeshProducer` and once for `CoverageProducer`, a test
//! producer that only records what it was asked to draw.

use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use canvas_editor::{SceneEvent, Session, Tool};
use canvas_mesh::{MeshProducer, MeshTile};
use canvas_model::coords::{BigInt, Camera, CanvasPos};
use canvas_model::document::DocumentSnapshot;
use canvas_model::interaction::{DragState, InteractionSnapshot};
use canvas_model::scene::TileRevision;
use canvas_model::shape::Mesh;
use canvas_model::stroke::{Point, Stroke};
use canvas_model::view::ViewState;
use canvas_render::{
    Floating, FrameInput, PlacedStroke, Placement, PlannedTile, RenderPlan, Scheduler, TileId, TileJob, TileProducer,
};

const W: f64 = 1920.0;
const H: f64 = 1080.0;

/// A producer under contract, and how to read back what its content draws.
trait Subject: TileProducer<Content: Send> + Default + Send + 'static {
    /// Which of `candidates` (points and the shift they are drawn with) `content` draws, in its
    /// order; `None` when it draws anything else.
    fn draws(content: &Self::Content, candidates: &[(&[Point], [f32; 2])]) -> Option<Vec<usize>>;
    /// The largest coordinate in `content`.
    fn reach(content: &Self::Content) -> f32;
}

impl Subject for MeshProducer {
    fn draws(content: &MeshTile, candidates: &[(&[Point], [f32; 2])]) -> Option<Vec<usize>> {
        let alone: Vec<Vec<f32>> = candidates.iter().map(|(points, shift)| {
            let mut mesh = Mesh::default();
            mesh.append_points(points, *shift);
            mesh.vertices
        }).collect();
        let vertices = &content.mesh.vertices;
        let (mut at, mut order) = (0, Vec::new());
        while at < vertices.len() {
            let next = (0..alone.len()).find(|&i| {
                !order.contains(&i) && !alone[i].is_empty() && vertices.get(at..at + alone[i].len()) == Some(&alone[i][..])
            })?;
            at += alone[next].len();
            order.push(next);
        }
        Some(order)
    }

    fn reach(content: &MeshTile) -> f32 {
        content.mesh.vertices.iter().fold(0.0, |most, v| most.max(v.abs()))
    }
}

/// Content that is the strokes it was asked for: their points and the shift they would get, and
/// the scale it was built for. Unlike a mesh it is valid at that scale only, as a raster would be.
#[derive(Clone, Debug, PartialEq)]
struct Coverage(Vec<(Vec<Point>, [f32; 2])>, f64);

#[derive(Default)]
struct CoverageProducer;

impl TileProducer for CoverageProducer {
    type Content = Coverage;

    fn produce(&mut self, job: &TileJob<'_>) -> Coverage {
        Coverage(job.strokes.iter().map(|&i| {
            let stroke = &job.tile.strokes[i];
            let shift = match job.placement {
                Placement::Centered { center } => [0, 1].map(|axis| stroke.offset[axis] - center[axis]),
                Placement::Exact(_) => stroke.offset,
            };
            (stroke.points().to_vec(), shift)
        }).collect(), job.scale)
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], _pivot: [f64; 2]) -> Coverage {
        Coverage(strokes.iter().map(|stroke| (stroke.points.to_vec(), [0.0; 2])).collect(), 1.0)
    }

    fn is_blank(&self, content: &Coverage) -> bool {
        content.0.is_empty()
    }

    fn rebuilds_for_scale(&self, built: f64, now: f64) -> bool {
        built != now
    }
}

impl Subject for CoverageProducer {
    fn draws(content: &Coverage, candidates: &[(&[Point], [f32; 2])]) -> Option<Vec<usize>> {
        let mut order = Vec::new();
        for (points, shift) in &content.0 {
            let i = (0..candidates.len()).find(|&i| {
                !order.contains(&i) && candidates[i].0 == &points[..] && candidates[i].1 == *shift
            })?;
            order.push(i);
        }
        Some(order)
    }

    fn reach(content: &Coverage) -> f32 {
        content.0.iter().flat_map(|(points, shift)| points.iter().map(move |p| (p.x + shift[0]).abs().max((p.y + shift[1]).abs())))
            .fold(0.0, f32::max)
    }
}

/// The job a piece of content was built for.
#[derive(Clone, Debug)]
struct Job {
    revision: TileRevision,
    strokes: Vec<usize>,
    center: Option<[f32; 2]>,
    scale: f64,
}

/// Wraps a producer, tagging each content with its job and counting what it builds.
#[derive(Default)]
struct Recorder<P> {
    inner: P,
    built: usize,
}

impl<P: TileProducer> TileProducer for Recorder<P> {
    type Content = (Job, P::Content);

    fn produce(&mut self, job: &TileJob<'_>) -> Self::Content {
        self.built += 1;
        let center = match job.placement {
            Placement::Centered { center } => Some(center),
            Placement::Exact(_) => None,
        };
        let record = Job { revision: job.revision, strokes: job.strokes.to_vec(), center, scale: job.scale };
        (record, self.inner.produce(job))
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], pivot: [f64; 2]) -> Self::Content {
        let record = Job { revision: TileRevision::default(), strokes: (0..strokes.len()).collect(), center: None, scale: 1.0 };
        (record, self.inner.floating(strokes, pivot))
    }

    fn is_blank(&self, content: &Self::Content) -> bool {
        self.inner.is_blank(&content.1)
    }

    fn rebuilds_for_scale(&self, built: f64, now: f64) -> bool {
        self.inner.rebuilds_for_scale(built, now)
    }
}

type Content<P> = (Job, <P as TileProducer>::Content);

/// What the bridge reads from the session for one frame, under the session lock.
struct Read {
    events: Vec<SceneEvent>,
    document: Arc<DocumentSnapshot>,
    view: ViewState,
    interaction: InteractionSnapshot,
}

fn read(session: &mut Session) -> Read {
    session.set_viewport(W, H);
    session.track_active_page();
    Read {
        events: session.take_scene_events(),
        document: session.live_snapshot(),
        view: session.view(),
        interaction: session.interaction(),
    }
}

/// A session and a scheduler composed the way the bridge composes them.
struct Canvas<P: Subject> {
    session: Session,
    scheduler: Scheduler<Recorder<P>>,
}

impl<P: Subject> Canvas<P> {
    fn new() -> Self {
        let mut session = Session::default();
        session.set_viewport(W, H);
        Self { session, scheduler: Scheduler::default() }
    }

    fn plan_read(&mut self, read: &Read) -> RenderPlan<Content<P>> {
        apply(&mut self.scheduler, &read.events);
        self.scheduler.plan(&FrameInput { document: &read.document, view: &read.view, interaction: &read.interaction })
    }

    fn frame(&mut self) -> (Read, Vec<PlannedTile<Content<P>>>) {
        let read = read(&mut self.session);
        let plan = self.plan_read(&read);
        (read, plan.scenes.into_iter().flat_map(|scene| scene.tiles).collect())
    }

    fn built(&self) -> usize {
        self.scheduler.producer().built
    }

    fn gesture(&mut self, id: u64, points: &[[f64; 2]], each: &mut dyn FnMut(&mut Self, usize)) {
        self.session.pointer_down(id, points[0][0], points[0][1], None, 0);
        for (i, p) in points.iter().enumerate().skip(1) {
            self.session.pointer_move(id, p[0], p[1], None, i as u64 * 8_000);
            each(self, i);
        }
        self.session.pointer_up(id, points.len() as u64 * 8_000);
    }

    fn line(&mut self, id: u64, from: [f64; 2], to: [f64; 2]) {
        let points: Vec<[f64; 2]> = (0..=8).map(|i| {
            let t = f64::from(i) / 8.0;
            [from[0] + (to[0] - from[0]) * t, from[1] + (to[1] - from[1]) * t]
        }).collect();
        self.session.set_tool(Tool::Draw);
        self.gesture(id, &points, &mut |_, _| {});
    }

    fn lasso(&mut self, id: u64, [l, t, r, b]: [f64; 4]) {
        self.session.set_tool(Tool::Select);
        self.gesture(id, &[[l, t], [r, t], [r, b], [l, b], [l, t + 1.0]], &mut |_, _| {});
    }

    /// Adds a straight stroke from screen point `at`, `reach` pixels long, `width` pixels wide,
    /// straight to the infinite canvas: strokes within 256 pixels of each other share a tile.
    fn add(&mut self, at: [f64; 2], reach: [f64; 2], width: f32) {
        let camera = self.session.view.camera.clone();
        let anchor = camera.screen_to_canvas(at[0], at[1], W, H).at_level(camera.view_level);
        let mut stroke = Stroke::new(anchor, width, 1.0);
        stroke.push(0.0, 0.0, None, 0);
        stroke.push(reach[0] as f32, reach[1] as f32, None, 10);
        self.session.infinite_scene_mut().add(stroke);
        self.session.publish();
    }

    /// Strokes added straight to the infinite canvas in a grid, as a loaded canvas holds them.
    fn loaded(count: usize) -> Self {
        let mut canvas = Self::new();
        let columns = (count as f64 * W / H).sqrt().ceil() as usize;
        let step = [(W - 80.0) / columns as f64, (H - 80.0) / (count / columns + 1) as f64];
        let camera = canvas.session.view.camera.clone();
        for i in 0..count {
            let at = [40.0 + step[0] * (i % columns) as f64, 40.0 + step[1] * (i / columns) as f64];
            let anchor = camera.screen_to_canvas(at[0], at[1], W, H).at_level(camera.view_level);
            let mut stroke = Stroke::new(anchor, 1.5, 1.0);
            stroke.push(0.0, 0.0, None, 0);
            stroke.push((step[0] * 0.8) as f32, (step[1] * 0.5) as f32, None, 10);
            canvas.session.infinite_scene_mut().add(stroke);
        }
        canvas.session.publish();
        canvas
    }
}

fn apply<P: TileProducer>(scheduler: &mut Scheduler<P>, events: &[SceneEvent]) {
    for event in events {
        match *event {
            SceneEvent::Replaced => scheduler.clear(),
            SceneEvent::PageRemoved(id) => scheduler.forget(id),
            SceneEvent::PaperChanged(id) => scheduler.invalidate_page(id),
        }
    }
}

fn rebuilt<C>(tiles: &[PlannedTile<C>]) -> usize {
    tiles.iter().filter(|tile| tile.content.is_some()).count()
}

fn find<C>(tiles: &[PlannedTile<C>], id: TileId) -> Option<&PlannedTile<C>> {
    tiles.iter().find(|tile| tile.id == id)
}

/// The strokes of tile `id` as a centered job at `center` shifts them.
fn candidates(document: &DocumentSnapshot, id: usize, center: [f32; 2]) -> Vec<(&[Point], [f32; 2])> {
    document.scene.tiles()[id].strokes.iter()
        .map(|stroke| (&stroke.points()[..], [0, 1].map(|axis| stroke.offset[axis] - center[axis])))
        .collect()
}

/// Checks P1 and P2 for every new content of a plan of the infinite canvas.
fn assert_covers<P: Subject>(document: &DocumentSnapshot, tiles: &[PlannedTile<Content<P>>]) -> usize {
    let mut checked = 0;
    for tile in tiles {
        let Some((job, content)) = &tile.content else { continue };
        let data = &document.scene.tiles()[tile.id as usize];
        assert_eq!(job.revision, data.revision, "P2: content for tile {} is from another revision", tile.id);
        let Some(center) = job.center else { continue };
        let drawn = P::draws(content, &candidates(document, tile.id as usize, center));
        assert_eq!(drawn.as_ref(), Some(&job.strokes), "P1: tile {} draws other strokes than its job lists", tile.id);
        checked += 1;
    }
    checked
}

fn p1_content_covers_exactly_the_listed_strokes_in_order<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    for y in [560.0, 580.0, 600.0, 620.0] {
        canvas.add([980.0, y], [200.0, 30.0], 3.0);
    }
    canvas.add([300.0, 300.0], [300.0, 20.0], 3.0);
    let (read, tiles) = canvas.frame();
    assert_eq!(read.document.scene.tiles().len(), 2);
    assert_eq!(assert_covers::<P>(&read.document, &tiles), 2, "both tiles are built and checked");
    assert_eq!(tiles[0].content.as_ref().unwrap().0.strokes, [0, 1, 2, 3]);

    canvas.session.set_tool(Tool::EraseStroke);
    canvas.gesture(20, &[[1030.0, 530.0], [1030.0, 570.0]], &mut |_, _| {});
    let (read, tiles) = canvas.frame();
    assert_eq!(assert_covers::<P>(&read.document, &tiles), 1, "the erased tile is built again");

    canvas.session.zoom_at(1000.0, 590.0, 40.0);
    canvas.scheduler = Scheduler::default();
    let (read, tiles) = canvas.frame();
    assert_covers::<P>(&read.document, &tiles);
    let (job, _) = tiles[0].content.as_ref().unwrap();
    assert!(job.strokes.len() < read.document.scene.tiles()[0].strokes.len(),
        "zoomed in, a job lists only the strokes near the screen: {:?}", job.strokes);
}

fn p2_content_is_never_reused_across_revisions<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.line(1, [300.0, 300.0], [900.0, 340.0]);
    let (read, tiles) = canvas.frame();
    let first = read.document.scene.tiles()[0].revision;
    assert_eq!(tiles[0].content.as_ref().unwrap().0.revision, first);
    canvas.line(2, [300.0, 400.0], [900.0, 440.0]);
    let (read, tiles) = canvas.frame();
    let second = read.document.scene.tiles()[0].revision;
    assert_ne!(first, second);
    assert_eq!(tiles[0].content.as_ref().expect("a new revision gets new content").0.revision, second);
    canvas.session.undo();
    let (read, tiles) = canvas.frame();
    let undone = read.document.scene.tiles()[0].revision;
    assert!(undone != first && undone != second, "undo publishes a new revision");
    assert_eq!(tiles[0].content.as_ref().expect("undo gets new content").0.revision, undone);
    assert_covers::<P>(&read.document, &tiles);
}

fn p3_the_producer_keeps_nothing_of_the_snapshot<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.add([300.0, 300.0], [400.0, 40.0], 3.0);
    canvas.add([300.0, 700.0], [400.0, 40.0], 3.0);
    let read = read(&mut canvas.session);
    let tiles: Vec<_> = read.document.scene.tiles().to_vec();
    let refs = |read: &Read| (Arc::strong_count(&read.document), tiles.iter().map(Arc::strong_count).collect::<Vec<_>>());
    let before = refs(&read);
    let plan = canvas.plan_read(&read);
    assert_eq!(rebuilt(&plan.scenes[0].tiles), 2);
    assert_eq!(refs(&read), before, "P3: planning kept the snapshot or a tile");
    drop(plan);
    assert_eq!(refs(&read), before, "P3: content holds no part of the snapshot");
}

fn p4_content_is_tile_local_at_any_depth<P: Subject>() {
    for depth in [0usize, 332, 1000] {
        let mut canvas = Canvas::<P>::new();
        let far = BigInt::from(1) << depth;
        canvas.session.view.camera = Camera { pos: CanvasPos { cell: [far.clone(), -far], ..CanvasPos::default() }, ..Camera::default() };
        canvas.line(1, [300.0, 300.0], [900.0, 340.0]);
        canvas.line(2, [500.0, 600.0], [1300.0, 640.0]);
        let (read, tiles) = canvas.frame();
        assert!(!tiles.is_empty());
        for (_, content) in tiles.iter().filter_map(|t| t.content.as_ref()) {
            let reach = P::reach(content);
            assert!(reach.is_finite() && reach < 2048.0, "P4: content reaches {reach} at 2^{depth}");
        }
        assert_covers::<P>(&read.document, &tiles);
    }
}

fn p5_floating_covers_the_dragged_strokes_in_stacking_order<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    for y in [560.0, 580.0, 600.0, 620.0, 640.0] {
        canvas.add([980.0, y], [200.0, 30.0], 3.0);
    }
    let read_now = read(&mut canvas.session);
    canvas.plan_read(&read_now);
    let selection: Arc<[(usize, usize)]> = vec![(0, 3), (0, 1), (0, 2)].into();
    let pivot = [1080.0, 600.0];
    let interaction = InteractionSnapshot {
        selection: Arc::clone(&selection),
        hidden: Arc::clone(&selection),
        drag: Some(DragState { id: 7, pivot, scale: 1.0, angle: 0.0, moved: [0.0; 2] }),
        ..InteractionSnapshot::default()
    };
    let input = FrameInput { document: &read_now.document, view: &read_now.view, interaction: &interaction };
    let plan = canvas.scheduler.plan(&input);
    let Some(Floating::Content((_, content))) = canvas.scheduler.take_floating() else {
        panic!("part of a tile floats as content");
    };
    let placed = read_now.document.scene.screen_strokes(&read_now.view.camera, read_now.view.viewport, &selection, pivot);
    assert_eq!(placed.iter().map(|s| s.tile_index).collect::<Vec<_>>(), [(0, 1), (0, 2), (0, 3)]);
    let expected: Vec<(&[Point], [f32; 2])> = placed.iter().map(|s| (&s.points[..], [0.0; 2])).collect();
    assert_eq!(P::draws(&content, &expected), Some(vec![0, 1, 2]), "P5: floating content in stacking order");
    let (job, _) = plan.scenes[0].tiles[0].content.as_ref().expect("hiding rebuilds the tile");
    assert_eq!(job.strokes, [0, 4], "the dragged strokes leave the tile");
    assert!(canvas.scheduler.take_floating().is_none(), "floating content is sent once");
}

fn s1_s2_changed_tiles_get_content_and_unchanged_tiles_none<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.line(1, [300.0, 300.0], [900.0, 340.0]);
    canvas.session.infinite_scene_mut().start_fresh_tile();
    canvas.session.publish();
    canvas.line(2, [300.0, 600.0], [900.0, 640.0]);
    let (_, tiles) = canvas.frame();
    assert_eq!(rebuilt(&tiles), 2);
    canvas.session.pan(13.0, -7.0);
    let (_, tiles) = canvas.frame();
    assert_eq!((tiles.len(), rebuilt(&tiles)), (2, 0), "S2: a pan lists both tiles with no content");
    canvas.line(3, [300.0, 650.0], [900.0, 690.0]);
    let (_, tiles) = canvas.frame();
    assert!(find(&tiles, 0).unwrap().content.is_none(), "S2: the untouched tile");
    assert!(find(&tiles, 1).unwrap().content.is_some(), "S1: a new revision");

    let mut small = Canvas::<P>::new();
    small.add([980.0, 560.0], [150.0, 0.0], 3.0);
    small.add([1030.0, 570.0], [0.05, 0.0], 0.05);
    assert_eq!(small.session.infinite_scene().tiles().len(), 1);
    small.session.zoom_at(1030.0, 570.0, 40.0);
    let (_, tiles) = small.frame();
    assert_eq!(tiles[0].content.as_ref().unwrap().0.strokes, [0, 1], "both strokes drawn when magnified");
    small.session.zoom_at(1030.0, 570.0, 1.0 / 40.0);
    let (_, tiles) = small.frame();
    assert_eq!(tiles[0].content.as_ref().expect("S1: the visible stroke set changed").0.strokes, [0]);
}

fn s3_deferred_tiles_wait_for_release<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.line(1, [300.0, 300.0], [900.0, 340.0]);
    let read_now = read(&mut canvas.session);
    let input = FrameInput { document: &read_now.document, view: &read_now.view, interaction: &read_now.interaction };
    canvas.scheduler.defer(&input, vec![0]);
    for _ in 0..2 {
        let tiles = canvas.scheduler.plan(&input).scenes.remove(0).tiles;
        assert_eq!((tiles.len(), rebuilt(&tiles)), (1, 0), "S3: deferred tiles are listed without content");
    }
    canvas.scheduler.defer(&input, Vec::new());
    let tiles = canvas.scheduler.plan(&input).scenes.remove(0).tiles;
    assert_eq!(rebuilt(&tiles), 1, "S3: the first frame after release builds it");
}

fn s3_deferred_exact_tiles_wait_for_release_or_an_edit<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.add([W / 2.0 - 100.0, H / 2.0], [200.0, 0.0], 3.0);
    canvas.session.view.camera.zoom = 2048.0;
    let plan = |canvas: &mut Canvas<P>, deferred: Option<Vec<u64>>| {
        let read_now = read(&mut canvas.session);
        let input = FrameInput { document: &read_now.document, view: &read_now.view, interaction: &read_now.interaction };
        if let Some(tiles) = deferred {
            canvas.scheduler.defer(&input, tiles);
        }
        canvas.scheduler.plan(&input).scenes.remove(0).tiles
    };
    for deferred in [Some(vec![0]), None] {
        let tiles = plan(&mut canvas, deferred);
        assert_eq!((tiles.len(), rebuilt(&tiles)), (1, 0), "S3: deferred exact tiles are listed without content");
        assert!(tiles[0].content.is_none());
    }
    canvas.session.view.camera.zoom = 1.0;
    canvas.add([W / 2.0 - 100.0, H / 2.0 + 10.0], [200.0, 0.0], 3.0);
    canvas.session.view.camera.zoom = 2048.0;
    let tiles = plan(&mut canvas, None);
    assert_eq!((tiles.len(), rebuilt(&tiles)), (1, 1), "S3: an exact tile edited after deferral is built");
    let tiles = plan(&mut canvas, Some(Vec::new()));
    assert_eq!(rebuilt(&tiles), 1, "S3: the first frame after release builds it");
}

fn s4_off_screen_tiles_leave_the_plan_and_their_cache<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.line(1, [300.0, 300.0], [900.0, 340.0]);
    canvas.frame();
    let built = canvas.built();
    canvas.session.pan(5_000.0, 0.0);
    let (_, tiles) = canvas.frame();
    assert!(tiles.is_empty(), "S4: off screen tiles are dropped from the plan");
    canvas.session.pan(-5_000.0, 0.0);
    let (_, tiles) = canvas.frame();
    assert_eq!(rebuilt(&tiles), 1, "S4: a returning tile gets content again");
    assert_eq!(canvas.built(), built + 1);
}

fn s4_a_page_left_and_returned_to_gets_content_again<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.session.new_configured_canvas(page_config());
    for _ in 0..5 {
        canvas.session.add_page(false);
    }
    canvas.session.jump_to_page(0, 0);
    canvas.frame();
    canvas.line(1, [W / 2.0 - 100.0, H / 2.0], [W / 2.0 + 100.0, H / 2.0 + 20.0]);
    let (now, tiles) = canvas.frame();
    let first = now.document.pages[0].id;
    let id = (first & 0xFFFF_FFFF) << 32;
    assert!(find(&tiles, id).expect("the ink on the first page").content.is_some());
    assert_eq!(rebuilt(&canvas.frame().1), 0, "the warm page is reused");
    let camera = canvas.session.view.camera.clone();

    canvas.session.jump_to_page(5, 0);
    let read_far = read(&mut canvas.session);
    let plan = canvas.plan_read(&read_far);
    assert!(plan.scenes.iter().all(|scene| scene.page != first), "S4: the first page is wholly off screen");

    canvas.session.view.camera = camera;
    let (_, tiles) = canvas.frame();
    assert!(find(&tiles, id).expect("S4: the first page is back").content.is_some(),
        "S4: the renderer dropped the page's content, so it is sent again");
    let (_, tiles) = canvas.frame();
    assert!(find(&tiles, id).unwrap().content.is_none(), "S2: then it is reused");
}

fn s1_scale_only_zoom_follows_the_producer<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.add([980.0, 560.0], [150.0, 20.0], 3.0);
    let (_, tiles) = canvas.frame();
    let (job, _) = tiles[0].content.as_ref().unwrap();
    assert_eq!(job.scale as f32, tiles[0].transform.scale, "the job carries the placement scale");
    let producer = P::default();
    for factor in [1.25, 1.0 / 1.25, 1.6] {
        let before = canvas.frame().1[0].transform.scale;
        canvas.session.zoom_at(1000.0, 570.0, factor);
        let (_, tiles) = canvas.frame();
        let tile = &tiles[0];
        assert_ne!(tile.transform.scale, before, "the zoom changed only the scale");
        let rebuild = producer.rebuilds_for_scale(f64::from(before), f64::from(tile.transform.scale));
        match &tile.content {
            Some((job, _)) => {
                assert!(rebuild, "S1: content valid at any scale was rebuilt by a zoom of {factor}");
                assert_eq!(job.strokes, [0], "the same strokes at the new scale");
                assert_eq!(job.scale as f32, tile.transform.scale);
            }
            None => assert!(!rebuild, "S1: scale-specific content was kept across a zoom of {factor}"),
        }
        assert_eq!(rebuilt(&canvas.frame().1), 0, "S2: the next frame at the same scale reuses it");
    }
}

fn s5_whole_tile_drags_lift_and_others_float<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.line(1, [300.0, 300.0], [900.0, 340.0]);
    canvas.line(2, [300.0, 360.0], [900.0, 400.0]);
    canvas.session.infinite_scene_mut().start_fresh_tile();
    canvas.session.publish();
    canvas.line(3, [300.0, 700.0], [900.0, 740.0]);
    canvas.frame();
    canvas.lasso(10, [250.0, 250.0, 950.0, 450.0]);
    assert_eq!(canvas.session.selection_count(), 2);
    let (b, _) = canvas.session.selection_box().unwrap();
    let grip = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    canvas.session.pointer_down(11, grip[0], grip[1], None, 0);
    canvas.session.pointer_move(11, grip[0] + 30.0, grip[1] + 20.0, None, 8_000);
    let (_, tiles) = canvas.frame();
    let Some(Floating::Lifted(lifted)) = canvas.scheduler.take_floating() else { panic!("S5: whole sent tiles lift") };
    assert_eq!(lifted.iter().map(|t| t.id).collect::<Vec<_>>(), [0]);
    assert!(find(&tiles, 0).is_none(), "S5: lifted tiles leave the plan");
    canvas.session.pointer_move(11, grip[0] + 60.0, grip[1] + 40.0, None, 16_000);
    let (_, tiles) = canvas.frame();
    assert!(find(&tiles, 0).is_none() && canvas.scheduler.take_floating().is_none(), "S5: while the drag lasts");
    canvas.session.pointer_up(11, 24_000);
    let (_, tiles) = canvas.frame();
    assert!(find(&tiles, 0).expect("S5: back after the drag").content.is_some(), "S5: with new content");

    canvas.lasso(12, [250.0, 320.0, 1000.0, 392.0]);
    assert_eq!(canvas.session.selection_count(), 1, "one of the two strokes of the moved tile");
    let (b, _) = canvas.session.selection_box().unwrap();
    let grip = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    canvas.session.pointer_down(14, grip[0], grip[1], None, 0);
    canvas.session.pointer_move(14, grip[0] + 10.0, grip[1], None, 8_000);
    let (_, tiles) = canvas.frame();
    assert!(matches!(canvas.scheduler.take_floating(), Some(Floating::Content(_))), "S5: part of a tile floats as content");
    assert!(find(&tiles, 0).is_some(), "the rest of the tile stays in the plan");
    canvas.session.cancel_stroke();
}

fn s6_page_drags_always_float<P: Subject>() {
    let mut canvas = Canvas::<P>::new();
    canvas.session.new_configured_canvas(page_config());
    canvas.frame();
    canvas.line(1, [W / 2.0 - 100.0, H / 2.0], [W / 2.0 + 100.0, H / 2.0 + 20.0]);
    let (_, tiles) = canvas.frame();
    assert!(tiles.iter().all(|t| t.id >> 32 != 0), "page tiles go out under composite ids");
    canvas.lasso(2, [W / 2.0 - 150.0, H / 2.0 - 50.0, W / 2.0 + 150.0, H / 2.0 + 70.0]);
    assert_eq!(canvas.session.selection_count(), 1);
    let (b, _) = canvas.session.selection_box().unwrap();
    let grip = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    canvas.session.pointer_down(3, grip[0], grip[1], None, 0);
    canvas.session.pointer_move(3, grip[0] + 20.0, grip[1], None, 8_000);
    canvas.frame();
    assert!(matches!(canvas.scheduler.take_floating(), Some(Floating::Content(_))), "S6: a page drag floats content");
}

fn page_config() -> canvas_editor::pages::CanvasConfig {
    canvas_editor::pages::CanvasConfig {
        space_kind: canvas_model::paper::SpaceKind::Pages,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: Default::default(),
        cover: canvas_editor::pages::CoverRequest {
            has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None,
        },
        assets: Vec::new(),
    }
}

/// Blocks in its first `produce` until the test lets it go.
struct Blocking<P> {
    inner: P,
    entered: Option<mpsc::Sender<()>>,
    go: Option<mpsc::Receiver<()>>,
}

impl<P: TileProducer> TileProducer for Blocking<P> {
    type Content = P::Content;

    fn produce(&mut self, job: &TileJob<'_>) -> P::Content {
        if let (Some(entered), Some(go)) = (self.entered.take(), self.go.take()) {
            entered.send(()).unwrap();
            go.recv_timeout(Duration::from_secs(5)).unwrap();
        }
        self.inner.produce(job)
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], pivot: [f64; 2]) -> P::Content {
        self.inner.floating(strokes, pivot)
    }

    fn rebuilds_for_scale(&self, built: f64, now: f64) -> bool {
        self.inner.rebuilds_for_scale(built, now)
    }
}

fn s7_producing_never_holds_the_session<P: Subject>() {
    let mut first = Session::default();
    first.set_viewport(W, H);
    let session = Arc::new(Mutex::new(first));
    {
        let mut s = session.lock().unwrap();
        s.pointer_down(1, 300.0, 300.0, None, 0);
        s.pointer_move(1, 900.0, 340.0, None, 8_000);
        s.pointer_up(1, 16_000);
    }
    let (entered_tx, entered) = mpsc::channel();
    let (go, go_rx) = mpsc::channel();
    let producer = Blocking { inner: P::default(), entered: Some(entered_tx), go: Some(go_rx) };
    let shared = Arc::clone(&session);
    let framer = std::thread::spawn(move || {
        let mut scheduler = Scheduler::new(producer);
        let read = read(&mut shared.lock().unwrap());
        let plan = scheduler.plan(&FrameInput { document: &read.document, view: &read.view, interaction: &read.interaction });
        rebuilt(&plan.scenes[0].tiles)
    });
    entered.recv_timeout(Duration::from_secs(5)).expect("the producer runs");
    let (done_tx, done) = mpsc::channel();
    let editor = Arc::clone(&session);
    std::thread::spawn(move || {
        let mut s = editor.lock().unwrap();
        s.pointer_down(2, 300.0, 500.0, None, 0);
        s.pointer_move(2, 900.0, 540.0, None, 8_000);
        s.pointer_up(2, 16_000);
        done_tx.send(()).unwrap();
    });
    let edited = done.recv_timeout(Duration::from_secs(2));
    go.send(()).unwrap();
    assert!(edited.is_ok(), "S7: an edit waited for a producer");
    assert_eq!(framer.join().unwrap(), 1);
}

fn s8_load_counts_match_the_mesh_path<P: Subject>() {
    let mut canvas = Canvas::<P>::loaded(2_000);
    let (_, tiles) = canvas.frame();
    assert!(tiles.len() >= 2_000 / 512, "only {} tiles", tiles.len());
    for pan in [[3.0, 2.0], [-7.5, 4.25]] {
        canvas.session.pan(pan[0], pan[1]);
        assert_eq!(rebuilt(&canvas.frame().1), 0, "S8: a pan rebuilt tiles");
    }
    let line: Vec<[f64; 2]> = (0..30).map(|i| [600.0 + 12.0 * f64::from(i), 500.0 + 4.0 * f64::from(i)]).collect();
    canvas.session.set_tool(Tool::Draw);
    canvas.gesture(3, &line, &mut |canvas, i| {
        assert_eq!(rebuilt(&canvas.frame().1), 0, "S8: writing frame {i} rebuilt tiles");
    });
    let landed = rebuilt(&canvas.frame().1);
    assert!((1..=2).contains(&landed), "S8: pen up rebuilt {landed}");
    assert_eq!(rebuilt(&canvas.frame().1), 0);

    canvas.lasso(9, [2.0, 2.0, W - 2.0, H - 2.0]);
    canvas.session.clone_selection();
    canvas.frame();
    assert_eq!(rebuilt(&canvas.frame().1), 0, "S8: the frame after cloning kept rebuilding");
    let (b, _) = canvas.session.selection_box().unwrap();
    let grip = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
    let path: Vec<[f64; 2]> = (0..10).map(|i| [grip[0] + 9.0 * f64::from(i), grip[1] + 5.0 * f64::from(i)]).collect();
    canvas.gesture(4, &path, &mut |canvas, i| {
        let tiles = canvas.frame().1;
        let floating = canvas.scheduler.take_floating();
        if i > 1 {
            assert_eq!(rebuilt(&tiles), 0, "S8: drag frame {i} rebuilt tiles");
            assert!(floating.is_none(), "S8: drag frame {i} resent the floating content");
        }
    });
    canvas.frame();
    assert_eq!(rebuilt(&canvas.frame().1), 0, "S8: the frame after dragging kept rebuilding");
}

macro_rules! contract {
    ($($name:ident),* $(,)?) => {
        mod mesh_producer {
            $(#[test] fn $name() { super::$name::<super::MeshProducer>(); })*
        }
        mod coverage_producer {
            $(#[test] fn $name() { super::$name::<super::CoverageProducer>(); })*
        }
    };
}

contract!(
    p1_content_covers_exactly_the_listed_strokes_in_order,
    p2_content_is_never_reused_across_revisions,
    p3_the_producer_keeps_nothing_of_the_snapshot,
    p4_content_is_tile_local_at_any_depth,
    p5_floating_covers_the_dragged_strokes_in_stacking_order,
    s1_s2_changed_tiles_get_content_and_unchanged_tiles_none,
    s3_deferred_tiles_wait_for_release,
    s3_deferred_exact_tiles_wait_for_release_or_an_edit,
    s4_off_screen_tiles_leave_the_plan_and_their_cache,
    s4_a_page_left_and_returned_to_gets_content_again,
    s1_scale_only_zoom_follows_the_producer,
    s5_whole_tile_drags_lift_and_others_float,
    s6_page_drags_always_float,
    s7_producing_never_holds_the_session,
    s8_load_counts_match_the_mesh_path,
);
