use canvelis_core::api::*;

#[test]
fn source_identity_survives_unrelated_work_but_never_returns_with_undo_or_reload() {
    new_canvas();
    frame(1200., 800., 0, None, None);
    let rect = vec![10., 20., 400., 300.];
    let id = add_visual("Pulse".into(), "original".into(), rect.clone()).unwrap();
    let other = add_visual("Pulse".into(), "original".into(), rect).unwrap();
    let revision = || source_revision(id).unwrap();
    let first = revision();
    assert!(set_visual_code(other, "different".into()).unwrap());
    pan(20., 0., None);
    set_tool(Tool::Draw);
    pointer_down(1, 600., 400., None, 100);
    pointer_move(1, 700., 400., None, 200);
    pointer_up(1, 300);
    undo();
    assert_eq!(revision(), first);
    assert!(set_visual_code(id, "changed".into()).unwrap());
    undo();
    assert_eq!(visual(id).unwrap().0, "original");
    let restored = revision();
    assert!(restored > first);
    redo();
    let edited = revision();
    assert!(edited > restored);
    assert!(rename_embed(id, "Renamed".into()));
    undo();
    let named = revision();
    assert!(named > edited);
    assert!(delete_embed(id));
    assert_eq!(source_revision(id), None);
    undo();
    let recovered = revision();
    assert!(recovered > named);
    let bytes = save_document(vec![0x42; 16]).unwrap();
    open_document(bytes).unwrap();
    let opened = revision();
    assert!(opened > recovered);

    assert!(start_text(60., 70.));
    let text = add_styled_text("One".into(), 0xff000000, 16., 0., 200., 50., None).unwrap();
    let page = add_typed_page("Page".into(), "One".into(), vec![], None, None, vec![40., 50., 400., 500.]).unwrap();
    let before_text = source_revision(text).unwrap();
    let before_page = source_revision(page).unwrap();
    assert_eq!(change_text(text, "Two".into(), 0xff000000, 16., 0., 200., 50.), Some(true));
    undo();
    assert!(source_revision(text).unwrap() > before_text);
    assert_eq!(source_revision(page), Some(before_page));
    assert_eq!(change_typed_page(page, "Two".into(), vec![], 400., 500.), Some(true));
    undo();
    assert!(source_revision(page).unwrap() > before_page);
    assert_eq!(revision(), opened);
}
