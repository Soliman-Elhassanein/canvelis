use super::*;
use canvas_model::scene::InkTime;
use std::sync::Arc;

fn setup() -> (Session, u32, Arc<Recording>) {
    let mut s = Session::default();
    s.set_viewport(800.0, 600.0);
    let id = s.add_recorder().unwrap();
    assert!(s.set_sound(id, 17, 0));
    let clock = Arc::new(Recording::new(17));
    s.recording = Some(clock.clone());
    (s, id, clock)
}

fn times(s: &Session) -> Vec<Option<InkTime>> {
    s.infinite_scene().tiles().iter().flat_map(|t| t.strokes.iter().map(|s| s.time)).collect()
}

fn drag(s: &mut Session, tool: Tool, a: [f64; 2], b: [f64; 2]) {
    s.set_tool(tool);
    s.pointer_down(1, a[0], a[1], None, 1);
    s.pointer_move(1, b[0], b[1], None, 2);
    s.pointer_up(1, 3);
}

#[test]
fn ink_times_use_capture_at_both_ends_and_freeze_at_stop() {
    for tool in [Tool::Draw, Tool::Highlight, Tool::Shape] {
        let (mut s, id, clock) = setup();
        s.set_tool(tool);
        s.pointer_down(1, 100., 100., None, 1);
        s.cancel_stroke();
        assert!(times(&s).is_empty());
        clock.update(720);
        s.pointer_down(2, 100., 100., None, 2);
        s.pointer_move(2, 200., 180., None, 3);
        clock.stop(1200);
        s.pointer_up(2, 4);
        let t = Some(InkTime { key: 17, start: 720, end: 1200 });
        assert_eq!(times(&s), [t]);
        assert!(s.finish_sound(17, 1200));
        assert!(s.set_sound(id, 18, 0));
        assert_eq!(s.sound(id), Some((18, 0)));
        s.undo();
        assert_eq!(s.sound(id), Some((17, 1200)));
        drag(&mut s, tool, [100., 130.], [200., 190.]);
        assert_eq!(times(&s), [t, None]);
    }
}

#[test]
fn ink_times_survive_edits_and_follow_the_recorder_to_another_canvas() {
    for include in [false, true] {
        let (mut s, _, clock) = setup();
        clock.update(10);
        drag(&mut s, Tool::Draw, [100., 100.], [240., 100.]);
        clock.stop(20);
        s.finish_sound(17, 20);
        let t = Some(InkTime { key: 17, start: 10, end: 10 });
        drag(&mut s, Tool::ErasePart, [170., 60.], [170., 140.]);
        assert_eq!(times(&s), [t, t]);
        s.set_select_mode(SelectMode::Rectangle);
        drag(&mut s, Tool::Select, [40., 40.], [260., 160.]);
        s.nudge_selection(4., 8.);
        s.resize_selection_step(8.);
        s.restyle_selection(false, Some(0xff112233), Some(3.), false);
        s.clone_selection();
        assert_eq!(times(&s), [t; 4]);
        s.cut_selection();
        s.paste(170., 130.);
        assert_eq!(times(&s), [t; 4]);
        s.undo();
        assert_eq!(times(&s), [t; 2]);
        s.redo();
        s.clear_selection();
        drag(&mut s, Tool::Select, [20., 20.], if include { [700., 450.] } else { [250., 220.] });
        assert!(s.copy_selection());
        s.load_scene(0, 0);
        s.paste(400., 300.);
        let pasted = times(&s);
        assert!(!pasted.is_empty());
        assert!(pasted.iter().all(|v| *v == if include { t } else { None }));
    }
}

#[test]
fn recovered_length_clips_ink_on_both_sides_of_a_layer_change() {
    let (mut s, _, clock) = setup();
    clock.update(20);
    drag(&mut s, Tool::Draw, [100., 100.], [240., 100.]);
    clock.update(40);
    drag(&mut s, Tool::Highlight, [170., 70.], [170., 150.]);
    clock.stop(50);
    s.set_select_mode(SelectMode::Rectangle);
    drag(&mut s, Tool::Select, [155., 45.], [185., 175.]);
    assert_eq!(s.selection_count(), 1);
    assert!(s.reorder_selection(crate::embeds::LayerStep::Bottom));
    let t = Some(InkTime { key: 17, start: 30, end: 30 });
    s.finish_sound(17, 30);
    assert_eq!(s.infinite_scene().drawing_tiles().flat_map(|tile| &tile.strokes).next().unwrap().time, t);
    s.undo();
    s.redo();
    assert_eq!(s.infinite_scene().drawing_tiles().flat_map(|tile| &tile.strokes).next().unwrap().time, t);
}

#[test]
fn laser_uses_capture_clock_and_saves_without_ink_or_history() {
    let (mut s, _, clock) = setup();
    let published = s.snapshot();
    let undo = s.history.undo.len();
    clock.update(720);
    s.record_laser(0, 410., 320.);
    let saved = s.snapshot_to_save();
    clock.update(900);
    s.record_laser(1, 420., 340.);
    clock.update(1200);
    s.record_laser(2, 0., 0.);
    clock.stop(1200);
    s.record_laser(0, 0., 0.);
    assert!(Arc::ptr_eq(&published, &s.snapshot()));
    assert_eq!(saved.laser.len(), 1);
    assert_eq!(s.document_now().laser.len(), 3);
    assert!(s.finish_sound(17, 1200));
    assert_eq!(s.snapshot().laser.len(), 3);
    assert_eq!(s.history.undo.len(), undo);
    assert!(times(&s).is_empty());
    let mut loaded = Session::default();
    loaded.set_viewport(1000., 800.);
    loaded.load(s.view.camera.clone(), (*s.snapshot()).clone());
    loaded.view.camera.zoom = 2.;
    loaded.view.camera.pan(10., -10.);
    let replay = loaded.laser_replay(17, 1200);
    assert_eq!(replay, [(0, 720, 530., 430.), (1, 900, 550., 470.), (2, 1200, 550., 470.)]);
    assert_eq!(loaded.laser_replay(17, 1200), replay);
    assert!(loaded.laser_replay(17, 1200 + 15360).is_empty());
    assert_eq!(loaded.laser_replay(17, 899), replay[..1]);
    assert!(loaded.laser_replay(17, 719).is_empty());
    loaded.load_scene(0, 0);
    assert!(loaded.laser_replay(17, 900).is_empty());
    assert!(loaded.snapshot_to_save().laser.is_empty());
}

#[test]
fn laser_seek_keeps_only_the_latest_trail_and_stationary_head() {
    let (mut s, _, clock) = setup();
    s.record_laser(0, 10., 10.);
    clock.update(1);
    s.record_laser(1, 20., 20.);
    clock.update(20000);
    s.record_laser(1, 30., 30.);
    assert_eq!(s.laser_replay(17, 20000), [(0, 1, 20., 20.), (1, 20000, 30., 30.)]);
    assert_eq!(s.laser_replay(17, 40000), [(0, 20000, 30., 30.)]);
    clock.update(40000);
    s.record_laser(2, 0., 0.);
    assert_eq!(s.laser_replay(17, 40001), [(0, 20000, 30., 30.), (2, 40000, 30., 30.)]);
    s.record_laser(0, 40., 40.);
    assert_eq!(s.laser_replay(17, 40000), [(0, 40000, 40., 40.)]);
    clock.update(40001);
    s.record_laser(3, 0., 0.);
    assert!(s.laser_replay(17, 40001).is_empty());
    s.recording = Some(Arc::new(Recording::new(5)));
    s.record_laser(1, 60., 60.);
    assert!(s.laser_replay(5, 0).is_empty());
    s.record_laser(0, 50., 50.);
    assert_eq!(s.laser_replay(5, 0), [(0, 0, 50., 50.)]);
    assert_eq!(s.laser_replay(17, 40000), [(0, 40000, 40., 40.)]);
    assert!(s.finish_sound(5, 0));
    assert_eq!(s.snapshot().laser, s.document_now().laser);
}

#[test]
fn laser_clear_ends_release_fade_and_recovery_clips_to_audio_length() {
    let (mut s, _, clock) = setup();
    s.record_laser(0, 400., 300.);
    clock.update(100);
    s.record_laser(2, 0., 0.);
    clock.update(200);
    s.record_laser(3, 0., 0.);
    clock.stop(200);
    assert_eq!(s.laser_replay(17, 199).len(), 2);
    assert!(s.laser_replay(17, 200).is_empty());
    assert!(s.finish_sound(17, 150));
    let saved = s.snapshot();
    assert_eq!(saved.laser[2].at, 150);
    assert_eq!(saved.laser[2].pos, saved.laser[0].pos);
    assert!(s.laser_replay(17, 150).is_empty());
}

#[test]
fn laser_replay_bounds_a_burst_at_a_single_clock_tick() {
    let (mut s, _, _) = setup();
    s.record_laser(0, 400., 300.);
    for i in 0..16000 {
        s.record_laser(1, f64::from(i), 300.);
    }
    let replay = s.laser_replay(17, 0);
    assert!(replay.len() <= 15362);
    assert_eq!(replay[0].0, 0);
    assert_eq!(replay.last(), Some(&(1, 0, 15999., 300.)));
}

#[test]
fn red_trail_keeps_a_stationary_shape_and_independent_releases_across_seeks() {
    let (mut s, _, clock) = setup();
    let undo = s.history.undo.len();
    for (at, phase, x) in [(100, 8, 100.), (400, 9, 200.), (96000, 10, 0.),
        (99000, 8, 300.), (110000, 10, 0.), (111000, 8, 400.), (112000, 11, 0.)] {
        clock.update(at);
        s.record_laser(phase, x, 150.);
    }
    clock.stop(200000);
    assert!(s.finish_sound(17, 200000));
    assert_eq!(s.history.undo.len(), undo);
    assert!(times(&s).is_empty());
    let mut loaded = Session::default();
    loaded.set_viewport(800., 600.);
    loaded.load(s.view.camera.clone(), (*s.snapshot()).clone());
    let phases = |at| loaded.laser_replay(17, at).into_iter().map(|e| e.0).collect::<Vec<_>>();
    assert_eq!(phases(112000), [8, 9, 10, 8, 10]);
    assert_eq!(phases(144000), [8, 10]);
    assert!(phases(158000).is_empty());
    assert_eq!(loaded.laser_replay(17, 95000), [(8, 100, 100., 150.), (9, 400, 200., 150.)]);
    assert_eq!(phases(399), [8]);
    assert!(phases(99).is_empty());
}

#[test]
fn partial_highlight_cuts_keep_the_sample_that_revealed_each_segment() {
    let (mut s, _, clock) = setup();
    s.set_smoothing(0.);
    s.set_tool(Tool::Highlight);
    clock.update(100);
    s.pointer_down(1, 100., 100., None, 1);
    for (x, at) in [(150., 200), (250., 50000), (300., 51000)] {
        clock.update(at);
        s.pointer_move(1, x, 100., None, at);
    }
    clock.stop(52000);
    s.pointer_up(1, 52000);
    let camera = s.view.camera.clone();
    s.infinite_scene_mut().erase(&camera, [800., 600.], [[200., 100.]; 2], 5.,
        canvas_model::scene::EraseMode::Part, &mut Vec::new());
    let pieces: Vec<_> = s.infinite_scene().drawing_tiles().flat_map(|tile| &tile.strokes).collect();
    assert_eq!(pieces.len(), 2);
    let samples = |piece: &canvas_model::scene::TileStroke| {
        let time = piece.time.unwrap();
        let offsets = piece.sample_offsets.as_ref().unwrap();
        assert_eq!(offsets.len(), piece.point_count());
        assert_eq!(offsets[0], 0);
        offsets.iter().map(|&v| time.start + u64::from(v)).collect::<Vec<_>>()
    };
    assert_eq!(samples(pieces[0]), [100, 200, 50000]);
    assert_eq!(samples(pieces[1]), [50000, 50000, 51000]);
}
