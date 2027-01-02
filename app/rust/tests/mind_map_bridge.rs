use canvelis_core::api::*;

fn shown() -> FrameOut {
    frame(1200., 800., 0, None, None)
}

fn revision() -> u64 {
    shown().assistant_revision.unwrap()
}

fn heading() -> MapEditIn {
    MapEditIn {
        kind: MapEditKind::Heading, topic: Some(1), text: Some("Plan".into()),
        parent: None, index: None, side: None, at: None, size: None, collapsed: None,
        layout: None, item: None, content: None,
    }
}

#[test]
fn turns_bind_the_visible_map_to_one_atomic_change() {
    new_canvas();
    let absent = revision();
    let id = add_mind_map(absent, "Map".into(), None, None).unwrap();
    assert_eq!(add_mind_map(absent, "Again".into(), None, None), None);
    let first = revision();
    assert!(mind_map(id, absent).is_none());
    assert_eq!(mind_map_hit(absent, 600., 400.), None);
    assert_eq!(mind_map_hit(first, 600., 400.), Some((id, 1)));
    assert_eq!(mind_map_hit(first, 1., 1.), Some((0, 0)));
    for (x, y) in [(-1., 40.), (0., -1.), (1200., 40.), (0., 800.), (f64::NAN, 0.)] {
        assert_eq!(mind_map_hit(first, x, y), None);
    }
    assert_eq!(mind_map_hit(first, 0., 0.), Some((0, 0)));
    let key = || shown().pinned_embeds[0].map_revision.unwrap();
    let blank = key();
    let cancelled = begin_mind_map_edit(id, first).unwrap();
    cancel_mind_map_edit(&cancelled);
    assert_eq!(edit_mind_map(&cancelled, vec![heading()], vec![]), None);
    let replaced = begin_mind_map_edit(id, first).unwrap();
    let bad = begin_mind_map_edit(id, first).unwrap();
    assert_eq!(edit_mind_map(&replaced, vec![heading()], vec![]), None);
    cancel_mind_map_edit(&replaced);
    assert_eq!(edit_mind_map(&bad, vec![heading(), MapEditIn {item: Some(1), ..heading()}], vec![]), None);
    assert_eq!(edit_mind_map(&bad, vec![heading()], vec![]), None);
    assert_eq!(revision(), first);
    let turn = begin_mind_map_edit(id, first).unwrap();
    assert!(rename_embed(id, "Temporary".into()));
    undo();
    assert_eq!(edit_mind_map(&turn, vec![heading()], vec![]), None);
    assert_eq!(key(), blank);
    let turn = begin_mind_map_edit(id, revision()).unwrap();
    pan(20., 0., None);
    assert_eq!(edit_mind_map(&turn, vec![heading()], vec![]), None);
    assert_eq!(key(), blank);
    let turn = begin_mind_map_edit(id, revision()).unwrap();
    let moved = MapEditIn {kind: MapEditKind::MoveHeading, at: Some((20.,30.)), text: None, ..heading()};
    assert_eq!(edit_mind_map(&turn, vec![heading(), moved], vec![]), Some(1));
    assert_ne!(key(), blank);
    let map = mind_map(id, revision()).unwrap();
    assert_eq!(map.topics[0].heading, "Plan");
    assert_eq!(map.topics[0].heading_at, (20.,30.));
    undo();
    let map = mind_map(id, revision()).unwrap();
    assert_eq!(map.topics[0].heading, "");
    assert_eq!(map.topics[0].heading_at, (12.,12.));
    set_tool(Tool::Draw);
    set_pen_style(0xffff0000, 4.);
    set_smoothing(0.);
    let interrupted = |change: fn()| {
        let turn = begin_mind_map_edit(id, revision()).unwrap();
        change();
        assert_eq!(ink_mind_map(&turn, 1, 1., vec![(20.,60.,None,1),(90.,60.,None,10000)]), None);
    };
    interrupted(|| set_pen_style(0xff0000ff, 4.));
    interrupted(|| set_pen_style(0xff0000ff, 6.));
    interrupted(|| set_pen_kind(true, false));
    interrupted(|| set_smoothing(1.));
    interrupted(|| {
        set_tool(Tool::Highlight);
        set_tool(Tool::Draw);
    });
    set_tool(Tool::Highlight);
    set_highlighter_style(0xffffff00, 12.);
    interrupted(|| set_highlighter_style(0xffff0000, 12.));
    set_tool(Tool::Draw);
    set_pen_kind(false, false);
    set_smoothing(0.);
    let draw = begin_mind_map_edit(id, revision()).unwrap();
    assert_eq!(ink_mind_map(&draw, 1, 1., vec![(20.,60.,None,1),(90.,60.,Some(0.5),10000)]), Some(1));
    assert!(mind_map(id,revision()).unwrap().topics[0].items[0].content.ink.is_some());
    set_tool(Tool::EraseStroke);
    let erase = begin_mind_map_edit(id, revision()).unwrap();
    assert_eq!(erase_mind_map(&erase, 1, 1., vec![(50.,50.),(50.,70.)]), Some(1));
    assert!(mind_map(id,revision()).unwrap().topics[0].items.is_empty());
    let bytes = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
    let intake = intake_bytes(bytes.to_vec(), page_image_budget(), None).unwrap().item.unwrap();
    let photo = || MapEditIn {
        kind: MapEditKind::Add, text: None,
        content: Some(MapContentData {
            photo: Some(MapPhotoData { asset_id: 0, rect: (10., 10., 64., 48.) }),
            text: None, ink: None,
        }),
        ..heading()
    };
    let before = revision();
    let rejected = begin_mind_map_edit(id, before).unwrap();
    let invalid = MapEditIn { topic: Some(99), ..heading() };
    assert_eq!(edit_mind_map(&rejected, vec![photo(), invalid], vec![intake.clone()]), None);
    assert_eq!(revision(), before);
    assert_eq!(image_asset_info(1), None);
    let accepted = begin_mind_map_edit(id, before).unwrap();
    assert_eq!(edit_mind_map(&accepted, vec![photo(), heading()], vec![intake]), Some(1));
    let mixed = mind_map(id, revision()).unwrap();
    assert_eq!(mixed.topics[0].items[0].content.photo.as_ref().unwrap().asset_id, 1);
    assert_eq!(mixed.topics[0].heading, "Plan");
    undo();
    let cleared = mind_map(id, revision()).unwrap();
    assert!(cleared.topics[0].items.is_empty());
    assert_eq!(cleared.topics[0].heading, "");
    let old = begin_mind_map_edit(id, revision()).unwrap();
    new_canvas();
    assert_eq!(add_mind_map(revision(), "Replacement".into(), None, None), Some(id));
    assert_eq!(edit_mind_map(&old, vec![heading()], vec![]), None);

    new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages, page_width_mm: 210., page_height_mm: 297.,
        infinite_zoom: false, default_paper: Default::default(), assets: vec![], cover: CoverSpecOut::none(),
    });
    let id = add_mind_map(revision(), "Paged".into(), None, None).unwrap();
    let page = shown();
    let card = &page.pages[0].pinned_embeds[0];
    assert!(card.map_revision.is_some() && card.see_through);
    assert_eq!(card.page_width, 246.);
    let turn = begin_mind_map_edit(id, page.assistant_revision.unwrap()).unwrap();
    let insert = MapEditIn {
        kind: MapEditKind::Insert, parent: Some(1), side: Some(BranchSide::Left), index: Some(0),
        topic: None, text: None, ..heading()
    };
    assert_eq!(edit_mind_map(&turn, vec![insert], vec![]), Some(2));
    let expanded = mind_map(id, revision()).unwrap();
    assert!(expanded.bounds.0 < 0.);
    assert!(expanded.topics.iter().any(|t| t.connector_endpoints.is_some()));
    let topic = |id: u32| expanded.topics.iter().find(|t| t.id == id).unwrap();
    assert_eq!((topic(1).heading_size, topic(1).centered), (23., true));
    assert_eq!((topic(2).heading_size, topic(2).side), (18., BranchSide::Left));
    let turn = begin_mind_map_edit(id, revision()).unwrap();
    let dragged = MapEditIn {
        kind: MapEditKind::Insert, parent: Some(2), side: Some(BranchSide::Left), index: Some(0),
        at: Some((-500., 120.)), topic: None, text: None, ..heading()
    };
    assert_eq!(edit_mind_map(&turn, vec![dragged], vec![]), Some(3));
    let placed = mind_map(id, revision()).unwrap();
    assert_eq!(placed.topics.iter().find(|t| t.id == 3).unwrap().rect, (-500., 120., 129., 46.));
    undo();
    let turn = begin_mind_map_edit(id, revision()).unwrap();
    let collapse = MapEditIn {kind: MapEditKind::Collapse, collapsed: Some(true), text: None, ..heading()};
    assert_eq!(edit_mind_map(&turn, vec![collapse], vec![]), Some(1));
    let hidden = mind_map(id, revision()).unwrap();
    assert_eq!(hidden.topics.len(), 1);
    assert_eq!(hidden.topics[0].child_count, 1);
    assert!(hidden.topics[0].children.is_empty());
    a_clicked_map_starts_at_the_click_and_a_new_proposal_is_balanced_by_rows();
}

#[test]
fn preview_keeps_only_frozen_topics_samples_and_allocated_photo_slots() {
    use canvas_model::mind_map::{MapContent, MapEdit, MindMap};
    use canvas_model::stroke::{Point, StrokeStyle};

    let mut map = MindMap::default();
    for asset_id in [3, 5] {
        let content = MapContent::Photo { asset_id, rect: [10., 10., 50., 40.] };
        map.apply(MapEdit::Add { topic: 1, content }).unwrap();
    }
    let points = vec![Point { x: 12., y: 34., width: 1. }].into();
    let content = MapContent::Ink { style: StrokeStyle::DEFAULT_PEN, points };
    map.apply(MapEdit::Add { topic: 1, content }).unwrap();
    let child = map.apply(MapEdit::Insert { parent: 1, side: BranchSide::Right, index: 0 }).unwrap();
    map.apply(MapEdit::Heading { id: child, text: "Excluded".into() }).unwrap();
    let mut geometry = map.geometry().unwrap();
    geometry.topics.retain(|topic| topic.id == 1);
    let frozen = canvas_export::ExportMap { map: map.into(), geometry };
    let source = canvas_export::preview::PreviewEmbed {
        left: 0., top: 0., right: 1., bottom: 1., image: None, text: None, page: None,
        mind_map: Some(frozen), sound: None, page_images: vec![(5, 0)], page_width: 200., ink_from: 3,
    };
    let preview = canvelis_core::preview::PreviewEmbed::from(source);
    let map = preview.mind_map.unwrap();
    assert_eq!(map.topics.len(), 1);
    let root = &map.topics[0];
    assert!(root.children.is_empty());
    assert_eq!(root.items.len(), 2);
    assert_eq!(root.items[0].content.photo.as_ref().unwrap().asset_id, 5);
    assert_eq!(root.items[1].content.ink.as_ref().unwrap().points, [12., 34., 1.]);
    assert_eq!(preview.page_images, [(5, 0)]);
    assert_eq!(preview.ink_from, 3);
}

fn a_clicked_map_starts_at_the_click_and_a_new_proposal_is_balanced_by_rows() {
    new_canvas();
    let id = add_mind_map(revision(), "Clicked".into(), Some((300., 200.)), None).unwrap();
    assert_eq!(mind_map_hit(revision(), 300. - 90., 200. - 30.), Some((id, 1)));
    assert_eq!(mind_map_hit(revision(), 600., 400.), Some((0, 0)));
    undo();
    let changes = r#"[["root",0,"Trip"],["add",-1,"Food"],["add",-2,"Ramen"],["add",-2,"Sushi"],["add",-2,"Tea"],
        ["add",-1,"Places"],["add",-1,"Travel"],["add",-1,"Budget"]]"#;
    let id = apply_map_proposal(revision(), 0, 0, 0, changes.into()).unwrap();
    let map = mind_map(id, revision()).unwrap();
    let side = |name: &str| map.topics.iter().find(|t| t.heading == name).unwrap().side;
    assert_eq!(side("Food"), BranchSide::Right);
    assert!(["Places", "Travel", "Budget"].iter().all(|name| side(name) == BranchSide::Left));
}
