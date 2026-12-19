use canvas_editor::pages::{CanvasConfig, CoverRequest};
use canvas_editor::Session;
use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::scene::{Scene, StrokeEdit, TileStroke};
use canvas_model::stroke::Stroke;

use super::*;

/// Content that records only the strokes it was asked for.
struct Strokes;

impl TileProducer for Strokes {
    type Content = Vec<usize>;

    fn produce(&mut self, job: &TileJob<'_>) -> Vec<usize> {
        job.strokes.to_vec()
    }

    fn floating(&mut self, strokes: &[PlacedStroke<'_>], _pivot: [f64; 2]) -> Vec<usize> {
        (0..strokes.len()).collect()
    }
}

fn line(anchor: CanvasPos, length: f32, width: f32) -> Stroke {
    let mut stroke = Stroke::new(anchor, width, 1.0);
    stroke.push(0.0, 0.0, None, 0);
    stroke.push(length, 0.0, None, 10);
    stroke
}

fn frame(scene: &Scene, cache: &mut TileCache, camera: &Camera, width: f64, height: f64,
    output: &mut Vec<PlannedTile<Vec<usize>>>) {
    *output = plan_tiles(&mut Strokes, cache, &NOTHING_HIDDEN, scene, camera, [width, height], 0);
}

#[test]
fn whole_tiles_are_lifted_only_when_every_stroke_is_selected_and_in_the_sent_mesh() {
    let mut meshes = TileCache::default();
    let mut scene = Scene::default();
    let view = [1000.0, 800.0];
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    scene.start_fresh_tile();
    scene.add(line(CanvasPos::default(), 30.0, 2.0));
    scene.add(line(CanvasPos::default(), 40.0, 2.0));
    assert_eq!(scene.tiles().len(), 2, "ending the block starts a tile");
    let camera = Camera::default();
    let both = [(1, 1), (1, 0)];
    assert!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &both).is_none(), "nothing sent yet");
    let mut output = Vec::new();
    frame(&scene, &mut meshes, &camera, view[0], view[1], &mut output);
    let lifted = sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &both).unwrap();
    assert_eq!(lifted.len(), 1);
    assert_eq!((lifted[0].id, lifted[0].transform, &lifted[0].bounds), (1, output[1].transform, &output[1].bounds));
    assert!(lifted[0].content.is_none());
    assert!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &[(1, 0)]).is_none(), "part of a tile");
    assert!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &[(0, 0), (1, 0)]).is_none(),
        "one partial tile is enough to refuse");
    assert_eq!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &[(0, 0), (1, 0), (1, 1)]).unwrap().len(), 2);
    scene.edit(&camera, view, &[(1, 0)], [0.0; 2], |s, _, _| StrokeEdit::Replace(
        TileStroke::new(s.style, s.group, s.points.clone(), [s.offset[0] + 1.0, s.offset[1]], s.drawn_zoom)));
    assert!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &both).is_none(), "a mesh not sent since the edit");
    frame(&scene, &mut meshes, &camera, view[0], view[1], &mut output);
    assert!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &both).is_some());
    scene.add(line(CanvasPos::default(), 50.0, 2.0));
    assert!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &[(1, 0), (1, 1), (1, 2)]).is_none(),
        "nor since a new stroke");

    let far = CanvasPos { offset: [5_000.0, 0.0], ..CanvasPos::default() };
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    scene.add(line(far, 20.0, 2.0));
    frame(&scene, &mut meshes, &camera, view[0], view[1], &mut output);
    assert!(sent_whole_tiles(&Strokes, &scene, &meshes, &camera, view, &[(0, 0), (0, 1)]).is_none(),
        "a stroke left out of the sent mesh");
}

#[test]
fn tiles_that_leave_the_screen_release_what_was_kept_for_them() {
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    let mut cache = TileCache::default();
    let mut tiles = Vec::new();
    let mut camera = Camera::default();
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut tiles);
    assert_eq!((cache.tiles[0].visible.as_slice(), cache.tiles[0].cached), (&[0][..], true));
    for (pan, zoom) in [([10_000.0, 0.0], 1.0), ([0.0, 0.0], 1e-9)] {
        camera.pan(pan[0], pan[1]);
        camera.zoom = zoom;
        frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut tiles);
        assert!(tiles.is_empty());
        assert!(!cache.tiles[0].cached && cache.tiles[0].visible.capacity() == 0, "nothing is kept for a tile off screen");
        camera = Camera::default();
        frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut tiles);
        assert_eq!(tiles[0].content.as_deref(), Some(&[0][..]), "a returning tile is built again");
    }
}

#[test]
fn a_page_off_screen_keeps_only_its_deferral() {
    let (w, h) = (1000.0, 800.0);
    let mut session = Session::default();
    session.set_viewport(w, h);
    session.new_configured_canvas(CanvasConfig {
        space_kind: SpaceKind::Pages, page_width_mm: 210.0, page_height_mm: 297.0, infinite_zoom: false,
        default_paper: Default::default(),
        cover: CoverRequest { has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None },
        assets: Vec::new(),
    });
    for _ in 0..5 {
        session.add_page(false);
    }
    session.jump_to_page(0, 0);
    session.pointer_down(1, w / 2.0 - 100.0, h / 2.0, None, 0);
    session.pointer_move(1, w / 2.0 + 100.0, h / 2.0, None, 8_000);
    session.pointer_up(1, 16_000);
    let mut scheduler = Scheduler::new(Strokes);
    let mut plan = |session: &mut Session, deferred: Option<Vec<u64>>| {
        session.set_viewport(w, h);
        session.track_active_page();
        let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
        let input = FrameInput { document: &document, view: &view, interaction: &interaction };
        if let Some(tiles) = deferred {
            scheduler.defer(&input, tiles);
        }
        let plan = scheduler.plan(&input);
        let first = document.pages[0].id;
        let cache = &scheduler.caches()[&first];
        let kept = (cache.tiles.capacity() > 0, cache.deferred.contains(&0));
        let tile = plan.scenes.iter().find(|scene| scene.page == first).map(|scene| scene.tiles[0].content.is_some());
        (kept, tile)
    };
    assert_eq!(plan(&mut session, None), ((true, false), Some(true)));
    let camera = session.view.camera.clone();
    let deferred = vec![(session.live_snapshot().pages[0].id & 0xFFFF_FFFF) << 32];
    session.jump_to_page(5, 0);
    assert_eq!(plan(&mut session, Some(deferred)), ((false, true), None), "an off screen page keeps no tiles, only its deferral");
    assert_eq!(plan(&mut session, None), ((false, true), None));
    session.view.camera = camera;
    assert_eq!(plan(&mut session, None), ((true, true), Some(false)), "the returning page waits for release");
    assert_eq!(plan(&mut session, Some(Vec::new())), ((true, false), Some(true)));
}
