use canvelis_core::api::*;

const RECT: (f64, f64, f64, f64) = (400., 200., 320., 420.);

fn shown() -> FrameOut {
    frame(1200., 800., 0, None, None)
}

#[test]
fn pin_commands_require_the_same_document_and_view_even_before_the_next_frame() {
    new_canvas();
    let start = shown().assistant_revision.unwrap();
    assert_eq!(shown().assistant_revision, Some(start));
    new_canvas();
    assert!(!set_assistant_pin(start, RECT, 320.));
    let absent = shown().assistant_revision.unwrap();
    pointer_down(1, 200., 100., None, 1);
    assert!(!set_assistant_pin(absent, RECT, 320.));
    pointer_up(1, 2);
    let prior = shown().assistant_revision.unwrap();
    frame(800., 600., 0, None, None);
    let ready = shown().assistant_revision.unwrap();
    assert_ne!(prior, ready);
    assert!(!set_assistant_pin(prior, RECT, 320.));
    assert!(!set_assistant_pin(ready, RECT, f64::NAN));
    assert_eq!(shown().assistant_revision, Some(ready));
    assert!(set_assistant_pin(ready, RECT, 320.));
    assert!(!clear_assistant_pin(ready));
    let visible = shown();
    assert_eq!(visible.assistant_pin.unwrap().rect, Some(RECT));
    let pinned = visible.assistant_revision.unwrap();
    pan(3000., 0., None);
    assert!(!move_assistant_pin(pinned, (100., 200., 320., 420.), 320.));
    assert!(!reveal_assistant_pin(pinned));
    let away = shown();
    assert!(away.assistant_pin.unwrap().rect.is_none());
    assert!(reveal_assistant_pin(away.assistant_revision.unwrap()));
    let restored = shown();
    assert!(restored.assistant_pin.unwrap().rect.is_some());
    undo();
    assert!(!set_assistant_pin(restored.assistant_revision.unwrap(), RECT, 320.));
    assert!(shown().assistant_pin.is_none());
    redo();
    let again = shown().assistant_revision.unwrap();
    assert!(!clear_assistant_pin(restored.assistant_revision.unwrap()));
    assert!(move_assistant_pin(again, (50., 50., 320., 420.), 320.));
    let moved = shown();
    let (x, y, w, h) = moved.assistant_pin.unwrap().rect.unwrap();
    assert!((x - 50.).abs() < 1e-6 && (y - 50.).abs() < 1e-6);
    assert_eq!((w, h), (320., 420.));
    assert!(resize_assistant_pin(moved.assistant_revision.unwrap(), (50., 50., 360., 480.), 360.));
    let resized = shown();
    assert_eq!(resized.assistant_pin.unwrap().logical_width, 360.);
    assert!(clear_assistant_pin(resized.assistant_revision.unwrap()));
    assert!(shown().assistant_pin.is_none());
    new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages, page_width_mm: 210., page_height_mm: 297.,
        infinite_zoom: false, default_paper: Default::default(), assets: vec![], cover: CoverSpecOut::none(),
    });
    let first = shown().assistant_revision.unwrap();
    assert!(set_assistant_pin(first, RECT, 320.));
    let page = shown();
    assert!(page.assistant_pin.unwrap().rect.is_some());
    add_page(true);
    assert!(!resize_assistant_pin(page.assistant_revision.unwrap(), (400., 200., 360., 480.), 360.));
}
