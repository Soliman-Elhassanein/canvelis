use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::Arc;

use canvas_editor::pages::{CanvasConfig, CoverRequest};
use canvas_editor::{SceneEvent, Session, Tool};
use canvas_model::coords::{cell_scale, Camera};
use canvas_model::document::DocumentSnapshot;
use canvas_model::interaction::InteractionSnapshot;
use canvas_model::order::OrderKey;
use canvas_model::paper::{page_camera_for, page_rects, SpaceKind};
use canvas_model::scene::{Change, Scene};
use canvas_model::shape::Mesh;
use canvas_model::view::ViewState;
use canvas_render::{ChangedArea, FrameInput, PlacedStroke, Scheduler, TileJob, TileProducer};

const W: f64 = 1000.0;
const H: f64 = 800.0;
const CELL: f64 = 4.0;
const SLACK: f64 = 2.0;

struct Nothing;

impl TileProducer for Nothing {
    type Content = ();
    fn produce(&mut self, _job: &TileJob<'_>) {}
    fn floating(&mut self, _strokes: &[PlacedStroke<'_>], _pivot: [f64; 2]) {}
}

struct Shown {
    document: Arc<DocumentSnapshot>,
    interaction: InteractionSnapshot,
}

type Cells = HashMap<(i64, i64), u64>;

struct Canvas {
    session: Session,
    scheduler: Scheduler<Nothing>,
    shown: Option<Shown>,
    touch: u64,
}

fn hash_of(value: impl Hash) -> u64 {
    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

fn draw(cells: &mut Cells, scene: &Scene, camera: &Camera, hidden: &[(usize, usize)], pages: &[[f64; 4]], own: usize) {
    for id in scene.drawing_ids() {
        let tile = &scene.tiles()[id];
        let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
        let at = camera.canvas_to_screen(&tile.origin, W, H);
        for (index, stroke) in tile.strokes.iter().enumerate() {
            if hidden.contains(&(id, index)) {
                continue;
            }
            let mut mesh = Mesh::default();
            mesh.append_points(stroke.points(), stroke.offset);
            let points: Vec<[f64; 2]> = mesh.vertices.chunks(2)
                .map(|v| [f64::from(v[0]) * scale + at[0], f64::from(v[1]) * scale + at[1]])
                .collect();
            let look = hash_of((stroke.style.color, format!("{:?}", stroke.style.kind)));
            let mut covered: HashMap<(i64, i64), u64> = HashMap::new();
            for triangle in mesh.indices.chunks(3) {
                let corners = [0, 1, 2].map(|i| points[triangle[i] as usize]);
                let shape = hash_of(corners.map(|p| p.map(|v| (v * 16.0).round() as i64)));
                let span = |axis: usize, size: f64| {
                    let low = corners.iter().map(|p| p[axis]).fold(f64::INFINITY, f64::min).max(-200.0);
                    let high = corners.iter().map(|p| p[axis]).fold(f64::NEG_INFINITY, f64::max).min(size + 200.0);
                    (low / CELL).floor() as i64..=(high / CELL).floor() as i64
                };
                for x in span(0, W) {
                    for y in span(1, H) {
                        let cell = covered.entry((x, y)).or_insert(look);
                        *cell = hash_of((*cell, shape));
                    }
                }
            }
            for ((x, y), shape) in covered {
                let middle = [x, y].map(|v| (v as f64 + 0.5) * CELL);
                let on = pages.iter().position(|r| {
                    middle[0] >= r[0] && middle[0] <= r[2] && middle[1] >= r[1] && middle[1] <= r[3]
                });
                if on.is_some_and(|page| page != own) {
                    continue;
                }
                let cell = cells.entry((x, y)).or_default();
                *cell = hash_of((*cell, shape, on.is_some()));
            }
        }
    }
}

fn drawing(shown: &Shown, camera: &Camera) -> Cells {
    let Shown { document, interaction } = shown;
    let mut cells = Cells::new();
    if document.space_kind == SpaceKind::Infinite {
        draw(&mut cells, &document.scene, camera, &interaction.hidden, &[], 0);
        return cells;
    }
    let rects = page_rects(document.pages.iter().map(|page| (page.width_mm, page.height_mm)));
    let places: Vec<[f64; 4]> = rects.iter().map(|rect| {
        let own = page_camera_for(camera, *rect);
        let start = own.canvas_to_screen(&Default::default(), W, H);
        let scale = cell_scale(0, own.view_level, own.zoom);
        [start[0], start[1], start[0] + (rect[2] - rect[0]) * scale, start[1] + (rect[3] - rect[1]) * scale]
    }).collect();
    for (index, (page, rect)) in document.pages.iter().zip(rects).enumerate() {
        let hidden = if interaction.selection_page == page.id { &interaction.hidden[..] } else { &[] };
        draw(&mut cells, &page.scene, &page_camera_for(camera, rect), hidden, &places, index);
    }
    cells
}

fn everything(area: Option<ChangedArea>) -> bool {
    area.is_some_and(|area| area.bounds.iter().all(|v| v.is_infinite()))
}

impl Canvas {
    fn endless() -> Self {
        let mut session = Session::default();
        session.set_viewport(W, H);
        Self { session, scheduler: Scheduler::new(Nothing), shown: None, touch: 0 }
    }

    fn pages(count: usize) -> Self {
        let mut canvas = Self::endless();
        canvas.session.new_configured_canvas(CanvasConfig {
            space_kind: SpaceKind::Pages, page_width_mm: 120.0, page_height_mm: 60.0, infinite_zoom: false,
            default_paper: Default::default(),
            cover: CoverRequest {
                has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None,
            },
            assets: Vec::new(),
        });
        for _ in 1..count {
            canvas.session.add_page(false);
        }
        canvas.session.jump_to_page(0, 0);
        canvas
    }

    fn frame(&mut self) -> Option<ChangedArea> {
        self.session.set_viewport(W, H);
        self.session.track_active_page();
        for event in self.session.take_scene_events() {
            match event {
                SceneEvent::Replaced => self.scheduler.clear(),
                SceneEvent::PageRemoved(id) => self.scheduler.forget(id),
                SceneEvent::PaperChanged(id) => self.scheduler.invalidate_page(id),
            }
        }
        let view: ViewState = self.session.view();
        let now = Shown { document: self.session.live_snapshot(), interaction: self.session.interaction() };
        let input = FrameInput { document: &now.document, view: &view, interaction: &now.interaction };
        let area = self.scheduler.plan(&input).changed;
        if let Some(before) = self.shown.replace(now) {
            let now = self.shown.as_ref().unwrap();
            if before.document.revision == now.document.revision && before.interaction.hidden == now.interaction.hidden {
                assert!(area.is_none() || everything(area), "an unchanged frame has no area");
                return area;
            }
            let (old, new) = (drawing(&before, &view.camera), drawing(now, &view.camera));
            for cell in old.keys().chain(new.keys()).filter(|cell| old.get(cell) != new.get(cell)) {
                let [x, y] = [cell.0, cell.1].map(|v| v as f64 * CELL);
                let covered = area.is_some_and(|ChangedArea { bounds: [l, t, r, b], .. }| {
                    x + CELL >= l - SLACK && y + CELL >= t - SLACK && x <= r + SLACK && y <= b + SLACK
                });
                assert!(covered, "the drawing differs at {x}, {y}, outside {area:?}");
            }
        }
        area
    }

    fn undo(&mut self) {
        self.session.undo();
        self.scheduler.history_stepped();
    }

    fn redo(&mut self) {
        self.session.redo();
        self.scheduler.history_stepped();
    }

    fn touch(&mut self, tool: Tool, points: &[[f64; 2]]) {
        self.touch += 1;
        self.session.set_tool(tool);
        self.session.pointer_down(self.touch, points[0][0], points[0][1], None, 0);
        for (i, p) in points.iter().enumerate().skip(1) {
            self.session.pointer_move(self.touch, p[0], p[1], None, i as u64 * 8_000);
        }
        self.session.pointer_up(self.touch, points.len() as u64 * 8_000);
    }

    fn line(&mut self, [x, y]: [f64; 2], tool: Tool) {
        self.touch(tool, &[[x, y], [x + 20.0, y + 5.0], [x + 40.0, y + 20.0]]);
    }

    fn lasso(&mut self, [l, t, r, b]: [f64; 4]) {
        self.touch(Tool::Select, &[[l, t], [r, t], [r, b], [l, b], [l, t + 1.0]]);
    }

    fn three_lines() -> Self {
        let mut canvas = Self::endless();
        for x in [100.0, 400.0, 700.0] {
            canvas.line([x, 100.0], Tool::Draw);
        }
        assert!(everything(canvas.frame()), "nothing is known before the first frame");
        assert_eq!(canvas.frame(), None);
        canvas
    }
}

fn assert_near(area: Option<ChangedArea>, wanted: [f64; 4], only_added: bool) {
    let area = area.expect("an area");
    assert!(area.bounds.iter().zip(wanted).all(|(a, b)| (a - b).abs() < 6.0), "{area:?} is not near {wanted:?}");
    assert_eq!(area.only_added, only_added);
}

const MIDDLE: [f64; 4] = [400.0, 100.0, 440.0, 120.0];

#[test]
fn each_edit_gives_the_place_of_the_ink_it_touched() {
    let mut canvas = Canvas::three_lines();
    canvas.line([400.0, 500.0], Tool::Draw);
    assert_near(canvas.frame(), [400.0, 500.0, 440.0, 520.0], true);
    canvas.undo();
    assert_near(canvas.frame(), [400.0, 500.0, 440.0, 520.0], false);
    assert_eq!(canvas.frame(), None);

    canvas.touch(Tool::EraseStroke, &[[420.0, 90.0], [420.0, 130.0]]);
    assert_near(canvas.frame(), MIDDLE, false);
    canvas.undo();
    assert_near(canvas.frame(), MIDDLE, false);

    canvas.lasso([380.0, 80.0, 460.0, 140.0]);
    assert_eq!(canvas.frame(), None, "a selection changes no ink");
    canvas.session.restyle_selection(false, Some(0xFF12_3456), None, false);
    assert_near(canvas.frame(), MIDDLE, false);
    canvas.session.nudge_selection(0.0, 200.0);
    assert_near(canvas.frame(), [400.0, 100.0, 440.0, 320.0], false);

    canvas.session.view.camera.pan(50.0, 0.0);
    assert_eq!(canvas.frame(), None, "moving the view changes no ink");
    canvas.undo();
    assert_near(canvas.frame(), [450.0, 100.0, 490.0, 320.0], false);
}

#[test]
fn a_new_tile_and_ink_out_of_view_give_their_places() {
    let mut canvas = Canvas::three_lines();
    let tiles = |canvas: &Canvas| canvas.session.live_snapshot().scene.tiles().len();
    let before = tiles(&canvas);
    canvas.lasso([380.0, 80.0, 460.0, 140.0]);
    canvas.session.copy_selection();
    canvas.session.paste(600.0, 600.0);
    assert!(tiles(&canvas) > before);
    let area = canvas.frame().expect("an area");
    assert!(area.only_added && area.bounds[0] > 550.0 && area.bounds[2] < 650.0, "{area:?}");
    canvas.session.view.camera.pan(5_000.0, 0.0);
    canvas.frame();
    canvas.undo();
    let area = canvas.frame().expect("an area");
    assert!(!area.only_added && area.bounds[0] > 5_550.0 && area.bounds[2] < 5_650.0, "{area:?}");
}

fn raise_tile(canvas: &mut Canvas) {
    let snapshot = canvas.session.live_snapshot();
    let tile = &snapshot.scene.tiles()[0];
    let raised = OrderKey::from_bytes(&[0x81]).unwrap();
    *canvas.session.infinite_scene_mut() = Scene::from_tiles(
        [(tile.origin.clone(), raised, tile.strokes.clone())], Vec::new(),
    );
    canvas.session.publish();
}

#[test]
fn tile_order_changes_the_fingerprint() {
    let mut canvas = Canvas::endless();
    canvas.line([520.0, 500.0], Tool::Draw);
    let before = canvas.session.live_snapshot().scene.tiles()[0].fingerprint(1);
    raise_tile(&mut canvas);
    assert_ne!(before, canvas.session.live_snapshot().scene.tiles()[0].fingerprint(1));
}

#[test]
fn tile_order_changes_the_whole_tile() {
    let mut canvas = Canvas::endless();
    canvas.line([520.0, 500.0], Tool::Draw);
    canvas.line([680.0, 500.0], Tool::Draw);
    canvas.frame();
    raise_tile(&mut canvas);
    assert_near(canvas.frame(), [520.0, 500.0, 720.0, 520.0], false);
}

#[test]
fn strokes_that_trade_places_in_a_tile_give_the_place_of_both() {
    let mut canvas = Canvas::endless();
    for x in [520.0, 600.0, 680.0] {
        canvas.line([x, 500.0], Tool::Draw);
    }
    canvas.frame();
    let strokes = canvas.session.live_snapshot().scene.tiles()[0].strokes.clone();
    assert_eq!(strokes.len(), 3);
    let inserted = [1, 0, 2].map(|i| strokes[i].clone()).to_vec();
    canvas.session.infinite_scene_mut().apply(&Change::Splice { tile: 0, index: 0, removed: strokes, inserted }, true);
    canvas.session.publish();
    let [left, _, right, _] = canvas.frame().expect("an area").bounds;
    assert!(left < 521.0 && right > 639.0);
}

#[test]
fn ink_that_a_drag_lifts_leaves_its_place() {
    let mut canvas = Canvas::three_lines();
    canvas.lasso([380.0, 80.0, 460.0, 140.0]);
    canvas.frame();
    canvas.session.pointer_down(90, 420.0, 110.0, None, 0);
    canvas.session.pointer_move(90, 420.0, 200.0, None, 8_000);
    assert_near(canvas.frame(), MIDDLE, false);
    canvas.session.pointer_move(90, 420.0, 310.0, None, 16_000);
    assert_eq!(canvas.frame(), None);
    canvas.session.pointer_up(90, 24_000);
    assert_near(canvas.frame(), [400.0, 300.0, 440.0, 320.0], false);
}

#[test]
fn pages_give_a_place_for_ink_and_everything_when_they_move() {
    let mut canvas = Canvas::pages(3);
    canvas.frame();
    canvas.line([W / 2.0, H / 2.0], Tool::Draw);
    let place = [W / 2.0, H / 2.0, W / 2.0 + 40.0, H / 2.0 + 20.0];
    assert_near(canvas.frame(), place, true);
    canvas.undo();
    assert_near(canvas.frame(), place, false);
    canvas.redo();
    assert_near(canvas.frame(), place, false);
    let steps: [fn(&mut Session); 4] = [
        |session| { session.add_page(false); },
        |session| { session.move_page(0, 1); },
        |session| { session.duplicate_page(1); },
        |session| { session.delete_page(0); },
    ];
    for step in steps {
        step(&mut canvas.session);
        assert!(everything(canvas.frame()));
        assert_eq!(canvas.frame(), None);
    }
    canvas.undo();
    assert!(everything(canvas.frame()), "the deleted page is back");
}

#[test]
fn ink_far_larger_than_the_view_covers_it_and_ink_drawn_there_has_its_place() {
    let mut canvas = Canvas::endless();
    canvas.line([400.0, 400.0], Tool::Draw);
    canvas.frame();
    let on = [420.0, 405.0];
    for factor in [1e5, 1e4] {
        canvas.session.view.camera.zoom_at(on[0], on[1], factor, W, H);
        assert_eq!(canvas.frame(), None);
        canvas.touch(Tool::EraseStroke, &[on, [on[0] + 1.0, on[1]]]);
        let [l, t, r, b] = canvas.frame().expect("an area").bounds;
        assert!(l <= 0.0 && t <= 0.0 && r >= W && b >= H, "{:?}", [l, t, r, b]);
        canvas.undo();
        canvas.frame();
        canvas.line([400.0, 100.0], Tool::Draw);
        assert_near(canvas.frame(), MIDDLE, true);
        canvas.undo();
        assert_near(canvas.frame(), MIDDLE, false);
    }
}

fn random_edits(mut canvas: Canvas, seed: u64) -> (usize, usize) {
    let mut state = seed;
    let mut below = |limit: u64| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        (state >> 11) % limit
    };
    let (mut places, mut whole) = (0, 0);
    canvas.frame();
    for _ in 0..120 {
        let at = [below(900) as f64, below(700) as f64];
        match below(20) {
            0..=4 => for _ in 0..=below(5) {
                let near = at.map(|v| v + below(80) as f64);
                canvas.line(near, if below(4) == 0 { Tool::Highlight } else { Tool::Draw });
            },
            5 => canvas.touch(Tool::EraseStroke, &[at, [at[0] + 150.0, at[1] + 60.0]]),
            6 => canvas.touch(Tool::ErasePart, &[at, [at[0] + 150.0, at[1] + 60.0]]),
            7..=9 => canvas.undo(),
            10 => canvas.redo(),
            11 | 12 => canvas.lasso([at[0], at[1], at[0] + 400.0, at[1] + 300.0]),
            13 => canvas.session.restyle_selection(false, Some(below(0xFF_FFFF) as u32), None, false),
            14 => canvas.session.nudge_selection(below(200) as f64 - 100.0, below(200) as f64 - 100.0),
            15 => canvas.session.clone_selection(),
            16 => canvas.session.delete_selection(),
            17 => if let Some((b, _)) = canvas.session.selection_box() {
                let grip = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
                canvas.session.pointer_down(9_000, grip[0], grip[1], None, 0);
                canvas.session.pointer_move(9_000, at[0], at[1], None, 8_000);
                canvas.frame();
                canvas.session.pointer_up(9_000, 16_000);
            },
            18 => {
                let factor = [0.5, 0.8, 1.25, 2.0][below(4) as usize];
                canvas.session.view.camera.zoom_at(at[0], at[1], factor, W, H);
                canvas.session.view.camera.pan(below(100) as f64 - 50.0, below(100) as f64 - 50.0);
            }
            _ => {
                let count = canvas.session.live_snapshot().pages.len() as u64;
                if count > 0 {
                    match below(4) {
                        0 => { canvas.session.add_page(true); }
                        1 => { canvas.session.move_page(below(count) as u32, below(count) as u32); }
                        2 => { canvas.session.duplicate_page(below(count) as u32); }
                        _ => { canvas.session.delete_page(below(count) as u32); }
                    }
                }
            }
        }
        let area = canvas.frame();
        places += usize::from(area.is_some() && !everything(area));
        whole += usize::from(everything(area));
    }
    (places, whole)
}

#[test]
fn random_edits_never_differ_outside_the_area() {
    for seed in 1..=5 {
        let (places, whole) = random_edits(Canvas::endless(), seed * 7_919);
        assert!(places > 20 && whole == 0, "{seed}: {places} places, {whole} whole");
    }
}

#[test]
fn random_edits_on_pages_never_differ_outside_the_area() {
    for seed in 1..=5 {
        let (places, whole) = random_edits(Canvas::pages(3), seed * 104_729);
        assert!(places > 0 && whole > 0, "{seed}: {places} places, {whole} whole");
    }
}
