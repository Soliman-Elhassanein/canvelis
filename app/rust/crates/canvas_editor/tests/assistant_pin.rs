use canvas_editor::pages::{CanvasConfig, CoverRequest};
use canvas_editor::{project_assistant_pin, Session};
use canvas_model::paper::SpaceKind;

const PANEL: [f64; 4] = [400., 200., 320., 420.];

#[test]
fn assistant_pin_full_panel_tracks_exact_view_and_reveals_without_an_edit() {
    let mut session = Session::default();
    session.set_viewport(1200., 800.);
    session.view.camera.view_level = 90;
    session.view.camera.pos = session.view.camera.pos.shifted([900., -700.]).at_level(90);
    session.view.camera.zoom = 2.;
    let project = |s: &Session| project_assistant_pin(&s.snapshot(), &s.view());
    assert!(project(&session).is_none());
    assert!(session.set_assistant_pin(PANEL, 640.));
    assert!(!session.set_assistant_pin(PANEL, 640.));
    let pin = project(&session).unwrap();
    assert_eq!(pin.logical_width, 640.);
    assert_eq!(pin.rect, Some(PANEL));
    assert_eq!(session.snapshot().all_embeds().count(), 0);
    assert_eq!(session.selection_count(), 0);
    assert!(!session.copy_selection());
    session.clone_selection();
    assert_eq!(project(&session).unwrap().rect, Some(PANEL));
    session.zoom_at(400., 200., 2.);
    assert_eq!(project(&session).unwrap().rect, Some([400., 200., 640., 840.]));
    session.pan(3000., 0.);
    assert!(project(&session).unwrap().rect.is_none());
    let saved = session.snapshot_to_save();
    session.load(session.view.camera.clone(), (*saved).clone());
    let revision = session.snapshot().revision;
    assert!(session.reveal_assistant_pin());
    assert!(project(&session).unwrap().rect.is_some());
    assert_eq!(revision, session.snapshot().revision);
    session.new_canvas();
    assert!(project(&session).is_none());
}

#[test]
fn assistant_pin_history_is_one_step_per_commit() {
    let mut s = Session::default();
    s.set_viewport(1200., 800.);
    assert!(!s.move_assistant_pin(PANEL, 320.));
    for invalid in [0., -1., f64::INFINITY, f64::NAN] {
        assert!(!s.set_assistant_pin(PANEL, invalid));
        assert!(!s.set_assistant_pin([0., 0., invalid, 420.], 320.));
    }
    assert!(!s.can_undo());
    assert!(s.set_assistant_pin(PANEL, 320.));
    let first = s.document.assistant_pin.clone();
    assert!(s.move_assistant_pin([50., 50., 320., 420.], 320.));
    let moved = s.document.assistant_pin.clone();
    assert_ne!(first, moved);
    assert!(s.resize_assistant_pin([50., 50., 360., 480.], 360.));
    let resized = s.document.assistant_pin.clone();
    assert_ne!(resized, moved);
    assert!(s.clear_assistant_pin());
    assert!(!s.clear_assistant_pin());
    for expected in [resized, moved, first.clone(), None] {
        s.undo();
        assert_eq!(s.snapshot().assistant_pin, expected);
    }
    s.redo();
    assert_eq!(s.snapshot().assistant_pin, first);
}

#[test]
fn assistant_pin_follows_page_identity_without_copying() {
    let mut s = Session::default();
    s.set_viewport(1200., 800.);
    s.new_configured_canvas(CanvasConfig {
        space_kind: SpaceKind::Pages, page_width_mm: 210., page_height_mm: 297.,
        infinite_zoom: false, default_paper: Default::default(), assets: vec![],
        cover: CoverRequest { has_cover: false, built_in_design: None, show_title: false,
            image_asset_id: None, pdf_page_index: None },
    });
    assert!(s.set_assistant_pin(PANEL, 320.));
    let pin = s.document.assistant_pin.clone();
    assert_eq!(pin.as_ref().unwrap().page_id, s.list_pages()[0].page_id);
    assert!(s.duplicate_page(0));
    assert_eq!(s.snapshot().assistant_pin, pin);
    assert!(s.move_assistant_pin(PANEL, 320.));
    let second = s.list_pages()[1].page_id;
    assert_eq!(s.snapshot().assistant_pin.as_ref().unwrap().page_id, second);
    s.undo();
    assert_eq!(s.snapshot().assistant_pin, pin);
    assert!(s.resize_assistant_pin([400., 200., 480., 480.], 480.));
    assert_eq!(s.snapshot().assistant_pin.as_ref().unwrap().page_id, s.list_pages()[0].page_id);
    s.undo();
    assert!(s.move_page(0, 1));
    assert!(s.reveal_assistant_pin());
    assert_eq!(s.view().active_page, 1);
    assert!(project_assistant_pin(&s.snapshot(), &s.view()).unwrap().rect.is_some());
    assert!(s.delete_page(1).is_none());
    assert!(s.snapshot().assistant_pin.is_none());
    s.undo();
    assert_eq!(s.snapshot().assistant_pin, pin);
    s.redo();
    assert!(s.snapshot().assistant_pin.is_none());
}

#[test]
fn assistant_pin_rejects_commits_during_ink() {
    let mut s = Session::default();
    s.set_viewport(1200., 800.);
    assert!(s.set_assistant_pin(PANEL, 320.));
    let before = s.snapshot().revision;
    s.pointer_down(1, 50., 100., None, 0);
    assert!(!s.clear_assistant_pin());
    assert!(!s.move_assistant_pin([0., 0., 320., 420.], 320.));
    assert!(!s.resize_assistant_pin([0., 0., 380., 460.], 380.));
    assert!(!s.reveal_assistant_pin());
    assert_eq!(s.snapshot().revision, before);
    s.cancel_stroke();
    assert!(s.clear_assistant_pin());
}
