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
