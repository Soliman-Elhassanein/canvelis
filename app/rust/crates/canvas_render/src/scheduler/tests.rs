use canvas_editor::pages::{CanvasConfig, CoverRequest};
use canvas_editor::Session;
use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::scene::{Scene, StrokeEdit, TileStroke};
use canvas_model::stroke::Stroke;

use super::*;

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
    let acks = HashMap::new();
    *output = plan_tiles(
        &mut Strokes,
        cache,
        &acks,
        &NOTHING_HIDDEN,
        PlanView { scene, camera, viewport: [width, height], prefix: 0 },
    );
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
        TileStroke::new(s.style, s.group, s.points().clone(), [s.offset[0] + 1.0, s.offset[1]], s.drawn_zoom)));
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

#[test]
fn full_tile_fast_path_reuses_cached_tiles_and_rebuilds_when_small_strokes_disappear() {
    let (w, h) = (1000.0, 800.0);
    let mut session = Session::default();
    session.set_viewport(w, h);
    session.pointer_down(1, 300.0, 300.0, None, 0);
    session.pointer_move(1, 400.0, 300.0, None, 8_000);
    session.pointer_up(1, 16_000);
    session.pointer_down(2, 320.0, 320.0, None, 20_000);
    session.pointer_move(2, 323.0, 320.0, None, 28_000);
    session.pointer_up(2, 36_000);

    let mut scheduler = Scheduler::new(Strokes);
    let mut run = |session: &mut Session| {
        let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
        scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction })
    };

    let first = run(&mut session);
    assert_eq!(first.scenes[0].tiles.len(), 1);
    assert_eq!(first.scenes[0].tiles[0].content, Some(vec![0, 1]));

    session.pan(20.0, 10.0);
    let panned = run(&mut session);
    assert_eq!(panned.scenes[0].tiles.len(), 1);
    assert!(panned.scenes[0].tiles[0].content.is_none(), "fully-inside cached tile reuses content on pan");

    session.zoom_at(w / 2.0, h / 2.0, 0.1);
    let zoomed_out = run(&mut session);
    assert_eq!(zoomed_out.scenes[0].tiles.len(), 1);
    assert_eq!(
        zoomed_out.scenes[0].tiles[0].content,
        Some(vec![0]),
        "fast path must fall through and rebuild when a small stroke drops below large_enough"
    );
}

#[test]
fn retained_handoff_handles_cancel_after_cache_loss_reload_and_exact_zoom() {
    let (w, h) = (1000.0, 800.0);
    let mut session = Session::default();
    session.set_viewport(w, h);
    for i in 0..70 {
        let y = 100.0 + (i as f64) * 3.0;
        session.pointer_down(i + 1, 200.0, y, None, i * 20_000);
        session.pointer_move(i + 1, 300.0, y, None, i * 20_000 + 8_000);
        session.pointer_up(i + 1, i * 20_000 + 16_000);
    }

    let mut scheduler = Scheduler::new(Strokes);
    let run = |scheduler: &mut Scheduler<Strokes>, session: &mut Session| {
        let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
        scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction })
    };

    let first = run(&mut scheduler, &mut session);
    assert!(!first.scenes[0].tiles.is_empty());
    let acks1: Vec<(u64, u64)> = first.scenes[0].tiles.iter().map(|t| (t.id, t.content_generation)).collect();
    assert!(acks1.iter().all(|&(_, g)| g != 0));

    session.set_tool(canvas_editor::Tool::Select);
    session.set_select_mode(canvas_editor::SelectMode::Rectangle);
    session.pointer_down(100, 180.0, 80.0, None, 2_000_000);
    session.pointer_move(100, 320.0, 350.0, None, 2_010_000);
    session.pointer_up(100, 2_020_000);
    assert_eq!(session.selection_count(), 70);

    let (b, _) = session.selection_box().expect("selection box");
    let c = [(b[0] + b[2]) * 0.5, (b[1] + b[3]) * 0.5];

    scheduler.acknowledge_retained_tiles(&acks1);
    session.pointer_down(101, c[0], c[1], None, 2_030_000);
    session.pointer_move(101, c[0] + 30.0, c[1] + 15.0, None, 2_040_000);
    let during_drag = run(&mut scheduler, &mut session);
    assert!(during_drag.scenes[0].tiles.is_empty());

    scheduler.acknowledge_retained_tiles(&[]);
    session.cancel_stroke();
    let after_cancel_loss = run(&mut scheduler, &mut session);
    assert_eq!(after_cancel_loss.scenes[0].tiles.len(), acks1.len());
    assert!(after_cancel_loss.scenes[0].tiles.iter().all(|t| t.content.is_some()));
    let acks2: Vec<(u64, u64)> = after_cancel_loss.scenes[0].tiles.iter().map(|t| (t.id, t.content_generation)).collect();
    assert!(acks2.iter().zip(&acks1).all(|(a, b)| a.1 != 0 && a.1 != b.1));

    scheduler.acknowledge_retained_tiles(&acks2);
    scheduler.clear();
    let after_clear = run(&mut scheduler, &mut session);
    assert_eq!(after_clear.scenes[0].tiles.len(), acks2.len());
    assert!(after_clear.scenes[0].tiles.iter().all(|t| t.content.is_some()));
    let acks3: Vec<(u64, u64)> = after_clear.scenes[0].tiles.iter().map(|t| (t.id, t.content_generation)).collect();
    assert!(acks3.iter().zip(&acks2).all(|(a, b)| a.1 != 0 && a.1 != b.1));

    scheduler.acknowledge_retained_tiles(&acks3);
    session.zoom_at(c[0], c[1], 1e6);
    let deep_zoom = run(&mut scheduler, &mut session);
    for tile in &deep_zoom.scenes[0].tiles {
        assert_eq!(tile.content_generation, 0);
        assert!(tile.content.is_some());
    }
}

#[test]
fn whole_tile_clone_aliases_acked_source_while_legacy_and_edited_tiles_produce_fresh() {
    let mut session = Session::default();
    session.set_viewport(800.0, 600.0);
    for i in 0..70u64 {
        let x = 200.0 + (i % 10) as f64 * 12.0;
        let y = 200.0 + (i / 10) as f64 * 12.0;
        session.pointer_down(i + 1, x, y, None, 1_000_000 + i * 100);
        session.pointer_move(i + 1, x + 8.0, y + 6.0, None, 1_000_050 + i * 100);
        session.pointer_up(i + 1, 1_000_090 + i * 100);
    }

    session.set_tool(canvas_editor::Tool::Select);
    session.set_select_mode(canvas_editor::SelectMode::Rectangle);
    session.pointer_down(500, 180.0, 180.0, None, 2_000_000);
    session.pointer_move(500, 360.0, 360.0, None, 2_010_000);
    session.pointer_up(500, 2_020_000);
    assert_eq!(session.selection_count(), 70);

    let run = |scheduler: &mut Scheduler<Strokes>, session: &mut Session| {
        let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
        scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction })
    };

    let mut opt_in = Scheduler::new(Strokes);
    let mut legacy = Scheduler::new(Strokes);
    let first_opt = run(&mut opt_in, &mut session);
    let _first_leg = run(&mut legacy, &mut session);
    let acks: Vec<(u64, u64)> = first_opt.scenes[0].tiles.iter().map(|t| (t.id, t.content_generation)).collect();
    assert_eq!(acks.len(), 1);
    opt_in.acknowledge_retained_tiles(&acks);

    session.clone_selection();

    let cloned_opt = run(&mut opt_in, &mut session);
    let cloned_leg = run(&mut legacy, &mut session);
    assert_eq!(cloned_opt.scenes[0].tiles.len(), 2);
    assert_eq!(cloned_opt.scenes[0].tiles[1].cloned_from, Some(acks[0].0));
    assert!(cloned_opt.scenes[0].tiles[1].content.is_none());
    assert_ne!(cloned_opt.scenes[0].tiles[1].content_generation, 0);

    assert_eq!(cloned_leg.scenes[0].tiles.len(), 2);
    assert_eq!(cloned_leg.scenes[0].tiles[1].cloned_from, None);
    assert!(cloned_leg.scenes[0].tiles[1].content.is_some());

    let acks_after: Vec<(u64, u64)> = cloned_opt.scenes[0].tiles.iter().map(|t| (t.id, t.content_generation)).collect();
    opt_in.acknowledge_retained_tiles(&acks_after);
    session.restyle_selection(false, Some(0xFFCC_2222), None, false);
    let after_edit = run(&mut opt_in, &mut session);
    assert!(after_edit.scenes[0].tiles[1].content.is_some());
    assert_eq!(after_edit.scenes[0].tiles[1].cloned_from, None);
}

#[test]
fn offscreen_revisit_preserves_content_generation_unless_edited_or_invalidated() {
    let mut session = Session::default();
    session.set_viewport(800.0, 600.0);
    session.pointer_down(1, 200.0, 200.0, None, 1_000_000);
    session.pointer_move(1, 260.0, 240.0, None, 1_001_000);
    session.pointer_up(1, 1_002_000);

    let run = |scheduler: &mut Scheduler<Strokes>, session: &mut Session| {
        let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
        scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction })
    };

    let mut scheduler = Scheduler::new(Strokes);
    let initial = run(&mut scheduler, &mut session);
    assert_eq!(initial.scenes[0].tiles.len(), 1);
    let gen0 = initial.scenes[0].tiles[0].content_generation;
    assert_ne!(gen0, 0);

    session.pan(5000.0, 5000.0);
    let offscreen = run(&mut scheduler, &mut session);
    assert!(offscreen.scenes[0].tiles.is_empty());

    session.pan(-5000.0, -5000.0);
    let revisit = run(&mut scheduler, &mut session);
    assert_eq!(revisit.scenes[0].tiles.len(), 1);
    assert_eq!(revisit.scenes[0].tiles[0].content_generation, gen0);

    session.pan(5000.0, 5000.0);
    let _ = run(&mut scheduler, &mut session);
    let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
    scheduler.invalidate(&FrameInput { document: &document, view: &view, interaction: &interaction });
    session.pan(-5000.0, -5000.0);
    let after_invalidate = run(&mut scheduler, &mut session);
    let gen1 = after_invalidate.scenes[0].tiles[0].content_generation;
    assert_ne!(gen1, 0);
    assert_ne!(gen1, gen0);

    session.pointer_down(2, 210.0, 210.0, None, 2_000_000);
    session.pointer_move(2, 250.0, 250.0, None, 2_001_000);
    session.pointer_up(2, 2_002_000);
    let after_edit = run(&mut scheduler, &mut session);
    let gen2 = after_edit.scenes[0].tiles[0].content_generation;
    assert_ne!(gen2, 0);
    assert_ne!(gen2, gen1);
}

#[test]
fn a_plan_names_the_strokes_added_since_the_last_one_and_keeps_the_base_of_a_tile_that_only_grew() {
    let mut scheduler = Scheduler::new(Strokes);
    let mut session = Session::default();
    session.set_viewport(1000.0, 800.0);
    let mut plan = |session: &mut Session, stepped: bool| {
        if stepped {
            scheduler.history_stepped();
        }
        let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
        let scenes = scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction }).scenes;
        scenes.into_iter().flat_map(|scene| scene.tiles).map(|tile| (tile.id, tile.base, tile.added)).collect::<Vec<_>>()
    };
    let write = |session: &mut Session, x: f64| {
        session.pointer_down(1, x, 400.0, None, 0);
        session.pointer_move(1, x + 60.0, 400.0, None, 10_000);
        session.pointer_up(1, 20_000);
    };
    assert_eq!(plan(&mut session, false), []);
    write(&mut session, 300.0);
    let [(0, base, Some(added))] = &plan(&mut session, false)[..] else { panic!("a new tile is all new ink") };
    assert_eq!(added, &[0]);
    assert_eq!(plan(&mut session, false), [(0, *base, None)]);
    write(&mut session, 320.0);
    write(&mut session, 340.0);
    assert_eq!(plan(&mut session, false), [(0, *base, Some(vec![1, 2]))]);
    session.pan(50.0, 0.0);
    session.zoom_at(500.0, 400.0, 0.5);
    assert_eq!(plan(&mut session, false), [(0, *base, None)]);
    session.zoom_at(500.0, 400.0, 2.0);
    session.pan(-50.0, 0.0);
    session.undo();
    let [(0, undone, None)] = plan(&mut session, true)[..] else { panic!("undo adds nothing") };
    assert_ne!(undone, *base);
    session.redo();
    let [(0, redone, None)] = plan(&mut session, true)[..] else { panic!("the old picture may still hold what redo brings back") };
    assert_ne!(redone, undone);
    write(&mut session, 360.0);
    assert_eq!(plan(&mut session, false), [(0, redone, Some(vec![3]))]);
    write(&mut session, 380.0);
    session.pan(5_000.0, 0.0);
    assert_eq!(plan(&mut session, false), []);
    session.pan(-5_000.0, 0.0);
    let [(0, unseen, None)] = plan(&mut session, false)[..] else { panic!("this ink was never sent as added") };
    assert_ne!(unseen, redone);
}

#[test]
fn undone_ink_gets_back_the_content_number_it_had_and_added_ink_says_what_came_before_it() {
    let mut scheduler = Scheduler::new(Strokes);
    let mut session = Session::default();
    session.set_viewport(1000.0, 800.0);
    let mut plan = |session: &mut Session| {
        let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
        let mut scenes = scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction }).scenes;
        let tile = scenes[0].tiles.remove(0);
        (tile.content_generation, tile.added_after)
    };
    let write = |session: &mut Session, x: f64| {
        session.pointer_down(1, x, 400.0, None, 0);
        session.pointer_move(1, x + 60.0, 400.0, None, 10_000);
        session.pointer_up(1, 20_000);
    };
    write(&mut session, 300.0);
    let (one, _) = plan(&mut session);
    write(&mut session, 320.0);
    let (two, after) = plan(&mut session);
    assert_eq!(after, Some(1));
    session.undo();
    assert_eq!(plan(&mut session).0, one);
    session.redo();
    assert_eq!(plan(&mut session).0, two);
    session.undo();
    write(&mut session, 340.0);
    assert!(![one, two].contains(&plan(&mut session).0));
}

#[test]
fn a_content_number_never_stands_for_other_ink_after_erases_called_off_or_undone() {
    for undo in [false, true] {
        let mut scheduler = Scheduler::new(Strokes);
        let mut session = Session::default();
        session.set_viewport(1000.0, 800.0);
        session.set_tool(canvas_editor::Tool::Shape);
        session.pointer_down(1, 200.0, 200.0, None, 0);
        session.pointer_move(1, 700.0, 600.0, None, 10_000);
        session.pointer_up(1, 20_000);
        session.set_tool(canvas_editor::Tool::ErasePart);
        let mut numbers = HashMap::new();
        let mut look = |session: &Session| {
            let (document, view, interaction) = (session.live_snapshot(), session.view(), session.interaction());
            let scenes = scheduler.plan(&FrameInput { document: &document, view: &view, interaction: &interaction }).scenes;
            for tile in scenes.into_iter().flat_map(|scene| scene.tiles) {
                let ink: Vec<Vec<_>> = document.scene.tiles()[tile.id as usize].strokes.iter()
                    .map(|s| s.iter_points().map(|p| [p.x, p.y, p.width].map(f32::to_bits)).collect()).collect();
                let known = numbers.entry((tile.id, tile.content_generation)).or_insert_with(|| ink.clone());
                assert!(*known == ink, "number {} stands for other ink, undo {undo}", tile.content_generation);
            }
        };
        look(&session);
        for n in 0..10u64 {
            let (id, at) = (10 + n, (10 + n) * 100_000);
            session.pointer_down(id, 200.0, 200.0, None, at);
            session.pointer_move(id, 260.0 + n as f64 * 40.0, 200.0, None, at + 10_000);
            if undo {
                session.pointer_up(id, at + 20_000);
            }
            look(&session);
            if undo {
                session.undo();
            } else {
                session.cancel_stroke();
            }
            look(&session);
        }
    }
}

#[test]
fn ink_gone_back_to_again_and_again_keeps_its_content_number() {
    let mut cache = TileCache::default();
    let mut output = Vec::new();
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    let mut number = |scene: &Scene| {
        frame(scene, &mut cache, &Camera::default(), 1000.0, 800.0, &mut output);
        output[0].content_generation
    };
    let first = number(&scene);
    for length in 0..=MAX_BUILT_IDENTITIES {
        let mut other = scene.clone();
        other.add(line(CanvasPos::default(), 30.0 + length as f32, 2.0));
        assert_ne!(number(&other), first);
        assert_eq!(number(&scene), first, "after {length} others");
    }
}

#[test]
fn too_many_added_strokes_and_changed_strokes_start_a_new_base() {
    let mut cache = TileCache::default();
    let mut scene = Scene::default();
    let camera = Camera::default();
    let mut output = Vec::new();
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].added.is_none(), "the first plan can't know what is new");
    let first = output[0].base;
    for _ in 0..MAX_ADDED_STROKES {
        scene.add(line(CanvasPos::default(), 20.0, 2.0));
    }
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut output);
    assert_eq!((output[0].base, output[0].added.as_ref().map(Vec::len)), (first, Some(MAX_ADDED_STROKES)));
    for _ in 0..=MAX_ADDED_STROKES {
        scene.add(line(CanvasPos::default(), 20.0, 2.0));
    }
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut output);
    let many = output[0].base;
    assert!(many != first && output[0].added.is_none());
    scene.edit(&camera, [1000.0, 800.0], &[(0, 0)], [0.0; 2], |s, _, _| StrokeEdit::Replace(
        TileStroke::new(s.style, s.group, s.points().clone(), [s.offset[0] + 1.0, s.offset[1]], s.drawn_zoom)));
    scene.add(line(CanvasPos::default(), 20.0, 2.0));
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].base != many && output[0].added.is_none());
}

#[test]
fn highlights_moved_or_inserted_below_other_ink_are_never_added_pieces() {
    use canvas_model::order::OrderKey;
    use canvas_model::scene::Change;
    use canvas_model::stroke::{BrushKind, StrokeStyle};

    let mut scene = Scene::default();
    let mut cache = TileCache::default();
    let mut output = Vec::new();
    let camera = Camera::default();
    let highlight = line(CanvasPos::default(), 30.0, 6.0).styled(StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Highlight, color: 0xffffff00 });
    scene.add(highlight);
    scene.start_fresh_tile();
    scene.add(line(CanvasPos::default(), 40.0, 3.0));
    scene.settle_order().unwrap();
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut output);
    let inserted = vec![scene.tiles()[0].strokes[0].clone()];
    scene.apply(&Change::Splice { tile: 0, index: 1, removed: vec![], inserted }, true);
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut output);
    assert!(output[0].added_after.is_none() && output[0].added.is_none());
    scene.move_ink(&[(OrderKey::from_bytes(&[0x90]).unwrap(), vec![(0, 1)])]);
    frame(&scene, &mut cache, &camera, 1000.0, 800.0, &mut output);
    assert_eq!(output.len(), 3);
    assert!(output.iter().all(|t| t.added_after.is_none() && t.added.is_none()));
}

#[test]
fn recolor_replaces_acknowledged_paint_and_undo_restores_generation() {
    let mut scene = Scene::default();
    scene.add(line(CanvasPos::default(), 40.0, 2.0));
    let camera = Camera::default();
    let viewport = [800.0, 600.0];
    let mut cache = TileCache::default();
    let mut plan = |scene: &Scene, generation| {
        let acks = HashMap::from([(0, generation)]);
        let view = PlanView { scene, camera: &camera, viewport, prefix: 0 };
        let tile = plan_tiles(&mut Strokes, &mut cache, &acks, &NOTHING_HIDDEN, view).pop().unwrap();
        assert_eq!(tile.content, Some(vec![0]));
        assert!(tile.added_after.is_none() && tile.cloned_from.is_none());
        tile.content_generation
    };
    let before = plan(&scene, 0);
    let edits = scene.edit(&camera, viewport, &[(0, 0)], [0.0; 2], |s, _, _| {
        let mut style = s.style;
        style.color ^= 0x8000_0000;
        StrokeEdit::Replace(s.restyled(style))
    });
    let after = plan(&scene, before);
    assert_ne!(after, before);
    scene.apply_all(&edits, false);
    assert_eq!(plan(&scene, after), before);
}
