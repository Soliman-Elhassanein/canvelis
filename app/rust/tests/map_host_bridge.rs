use canvelis_core::api::*;

const JOURNEY: &str = r#"[["root",0,"Journey"],["add",-1,"Tickets"]]"#;

fn shown() -> u64 {
    frame(1200., 800., 0, None, None).assistant_revision.unwrap()
}

fn saved() -> Vec<u8> {
    save_document(vec![7; 16]).unwrap()
}

fn problem(found: &MapCheck) -> Option<(MapProblem, Option<u32>)> {
    found.problem.map(|problem| (problem, found.change))
}

type Applied = (Option<(u32, u64, u32)>, Option<MapProblem>);

fn at(x: f64, y: f64) -> MapSpace {
    MapSpace { at: Some((x, y)), ..Default::default() }
}

fn refused(problem: MapProblem) -> Applied {
    (None, Some(problem))
}

fn create(changes: &str) -> MapCheck {
    check_map(canvas_generation(), 0, 0, 0, changes.into(), MapSpace::default(), None)
}

fn a_new_map_check_matches_its_commit_and_changes_nothing() {
    new_canvas();
    let uneven = r#"[["root",0,"A"],["add",-1,"B"],["add",-1,"C"],["add",-1,"D"],["add",-4,"E"],["add",-4,"F"]]"#;
    for (changes, count) in [(JOURNEY, 2), (uneven, 6)] {
        let (before, screen) = (saved(), shown());
        let found = check_map(canvas_generation(), 0, 0, 0, changes.into(), at(300., 200.), None);
        assert_eq!((problem(&found), found.topics.len()), (None, count));
        assert_eq!((saved(), shown(), can_undo()), (before, screen, false));
        let approval = found.approval.as_ref().unwrap();
        let (applied, problem) = apply_map(approval, screen);
        assert_eq!(problem, None);
        let (id, source, topic) = applied.unwrap();
        assert_eq!((source_revision(id), topic), (Some(source), 1));
        let made = mind_map(id, shown()).unwrap();
        for (preview, topic) in found.topics.iter().zip(&made.topics) {
            assert_eq!((&preview.heading, preview.rect), (&topic.heading, topic.rect));
        }
        assert_eq!(made.topics.iter().filter(|topic| topic.connector_endpoints.is_some()).count(), count - 1);
        assert_eq!(apply_map(approval, shown()), refused(MapProblem::Stale));
        undo();
        assert_eq!(apply_map(approval, shown()), refused(MapProblem::Stale));
        assert!(!can_undo() && can_redo());
        new_canvas();
    }
}

fn a_new_map_keeps_the_layout_it_was_checked_with() {
    let blank = || {
        new_canvas();
        shown()
    };
    for layout in [MapLayout::TwoSided, MapLayout::Horizontal, MapLayout::Vertical] {
        let screen = blank();
        let changes = r#"[["root",0,"A"],["add",-1,"B"],["add",-1,"C"],["add",-2,"D"]]"#;
        let found = check_map(canvas_generation(), 0, 0, 0, changes.into(), MapSpace::default(), Some(layout));
        let landing = found.landing.unwrap().rect;
        let (id, source, _) = apply_map(found.approval.as_ref().unwrap(), screen).0.unwrap();
        let made = mind_map(id, shown()).unwrap();
        assert_eq!(made.layout, layout);
        let rects = |map: &MindMapOut| map.topics.iter().map(|topic| topic.rect).collect::<Vec<_>>();
        assert_eq!(found.topics.iter().map(|topic| topic.rect).collect::<Vec<_>>(), rects(&made));
        assert_eq!((landing.2, landing.3), (made.bounds.2, made.bounds.3));

        let renamed = check_map(
            canvas_generation(), id, source, 1, r#"[["rename",1,"Z"]]"#.into(), MapSpace::default(), Some(MapLayout::TwoSided),
        );
        assert!(apply_map(renamed.approval.as_ref().unwrap(), shown()).0.is_some());
        assert_eq!(mind_map(id, shown()).unwrap().layout, layout);
        undo();
        undo();
        assert!(!can_undo(), "one new map is one step");

        let id = add_mind_map(blank(), "Map".into(), None, Some(layout)).unwrap();
        assert_eq!(mind_map(id, shown()).unwrap().layout, layout);
        undo();
        assert!(!can_undo());
    }
}

fn a_preview_carries_the_look_of_the_finished_map() {
    new_canvas();
    let uneven = r#"[["root",0,"A"],["add",-1,"B"],["add",-1,"C"],["add",-1,"D"],["add",-4,"E"],["add",-4,"F"]]"#;
    let found = create(uneven);
    let screen = shown();
    let (id, ..) = apply_map(found.approval.as_ref().unwrap(), screen).0.unwrap();
    let made = mind_map(id, shown()).unwrap();
    for (preview, topic) in found.topics.iter().zip(&made.topics) {
        assert_eq!(
            (preview.heading_size, preview.heading_at, preview.centered, preview.connector, preview.items),
            (topic.heading_size, topic.heading_at, topic.centered, topic.connector_endpoints, 0),
        );
    }
    let mut looks: Vec<_> = found.topics.iter().map(|topic| (topic.heading.as_str(), topic.depth, topic.primary)).collect();
    looks.sort_unstable();
    assert_eq!(looks, [("A", 0, 0), ("B", 1, 0), ("C", 1, 1), ("D", 1, 2), ("E", 2, 2), ("F", 2, 2)]);
}

fn faults_name_the_topic_that_caused_them() {
    new_canvas();
    let long = "x".repeat(257);
    let cases: Vec<(String, _)> = vec![
        (r#"[["root",0," "]]"#.into(), (MapProblem::Heading, Some(0))),
        (format!(r#"[["root",0,"A"],["add",-1,"{long}"]]"#), (MapProblem::Heading, Some(1))),
        (r#"[["root",0,"A"],["add",-1,"B"],["add",-1," b "]]"#.into(), (MapProblem::Repeated, Some(2))),
        (r#"[["root",0,"A"],["add",-2,"B"]]"#.into(), (MapProblem::Topic, Some(1))),
        (r#"[["root",0,"A"],["add",7,"B"]]"#.into(), (MapProblem::Topic, Some(1))),
        ("[]".into(), (MapProblem::Request, None)),
        ("{".into(), (MapProblem::Request, None)),
        ("x".repeat(12 * 1024 + 1), (MapProblem::Size, None)),
    ];
    for (changes, expected) in cases {
        assert_eq!(problem(&create(&changes)), Some(expected), "{changes}");
    }
    assert_eq!(problem(&check_map(canvas_generation(), 0, 0, 0, JOURNEY.into(), at(f64::NAN, 1.), None)), Some((MapProblem::Place, None)));
    assert!(!can_undo());
}

fn a_branch_check_returns_only_that_branch() {
    new_canvas();
    let initial = r#"[["root",0,"Journey"],["add",-1,"Tickets"],["add",-1,"Payments"]]"#;
    let id = apply_map_proposal(shown(), 0, 0, 0, initial.into()).unwrap();
    let source = source_revision(id).unwrap();
    let found = check_map(canvas_generation(), id, source, 2, r#"[["add",2,"Trains"]]"#.into(), MapSpace::default(), None);
    let headings: Vec<_> = found.topics.iter().map(|topic| (topic.heading.as_str(), topic.parent)).collect();
    assert_eq!(headings, [("Tickets", None), ("Trains", Some(0))]);
    let outside = check_map(canvas_generation(), id, source, 2, r#"[["rename",3,"Leak"]]"#.into(), MapSpace::default(), None);
    assert_eq!((problem(&outside), outside.topics.len()), (Some((MapProblem::Topic, Some(0))), 0));
}

fn another_document_never_takes_an_old_request() {
    for replace in [new_canvas as fn(), || load_scene(0, 0), || { open_document(saved()).unwrap(); }] {
        new_canvas();
        let id = apply_map_proposal(shown(), 0, 0, 0, JOURNEY.into()).unwrap();
        let source = source_revision(id).unwrap();
        let old = canvas_generation();
        let pending = [create(JOURNEY), check_map(old, id, source, 2, r#"[["rename",2,"Late"]]"#.into(), MapSpace::default(), None)]
            .map(|found| found.approval.unwrap());
        replace();
        let (screen, before) = (shown(), saved());
        assert_eq!(problem(&check_map(old, 0, 0, 0, JOURNEY.into(), MapSpace::default(), None)), Some((MapProblem::Stale, None)));
        for approval in &pending {
            assert_eq!(apply_map(approval, screen), refused(MapProblem::Stale));
        }
        assert_eq!((saved(), can_undo()), (before, false));
    }
}

fn a_busy_canvas_can_be_retried_and_undo_makes_a_source_stale() {
    new_canvas();
    let id = apply_map_proposal(shown(), 0, 0, 0, JOURNEY.into()).unwrap();
    let source = source_revision(id).unwrap();
    let check = || check_map(canvas_generation(), id, source, 2, r#"[["add",2,"Trains"]]"#.into(), MapSpace::default(), None).approval.unwrap();
    let (first, second) = (check(), check());
    let edit = |screen| apply_map(&first, screen);
    let old = shown();
    pan(20., 0., None);
    assert_eq!(edit(old), refused(MapProblem::Busy));
    set_tool(Tool::Draw);
    pointer_down(1, 40., 40., None, 100);
    assert_eq!(edit(shown()), refused(MapProblem::Busy));
    pointer_move(1, 90., 40., None, 200);
    pointer_up(1, 300);
    let (_, _, topic) = edit(shown()).0.unwrap();
    assert_eq!((topic, source_revision(id).is_some_and(|now| now > source)), (3, true));
    undo();
    assert_eq!(apply_map(&second, shown()), refused(MapProblem::Stale));
    assert!(can_redo());
}

fn a_new_map_lands_where_it_was_previewed_after_the_view_moves() {
    let root = |id: u32| {
        let card = frame(1200., 800., 0, None, None).pinned_embeds.into_iter().find(|card| card.id == id).unwrap();
        (card.rect[0], card.rect[1])
    };
    new_canvas();
    shown();
    let changes = r#"[["root",0,"Journey"]]"#;
    let check = || check_map(canvas_generation(), 0, 0, 0, changes.into(), at(300., 200.), None).approval.unwrap();
    let (kept, moved) = (check(), check());
    let (still, _) = apply_map(&kept, shown());
    pan(75., -40., None);
    zoom_at(600., 400., 1.5);
    let (later, _) = apply_map(&moved, shown());
    let ((ax, ay), (bx, by)) = (root(still.unwrap().0), root(later.unwrap().0));
    assert!((ax - bx).abs() < 0.001 && (ay - by).abs() < 0.001);
}

fn overlap(a: (f64, f64, f64, f64), b: (f64, f64, f64, f64)) -> bool {
    a.0 < b.0 + b.2 && b.0 < a.0 + a.2 && a.1 < b.1 + b.3 && b.1 < a.1 + a.3
}

fn a_new_map_finds_clear_space_near_the_centre_or_reports_none() {
    let request = |area, panels| {
        let space = MapSpace { at: None, area, panels };
        check_map(canvas_generation(), 0, 0, 0, JOURNEY.into(), space, None)
    };
    new_canvas();
    shown();
    let whole = request(None, vec![]).landing.unwrap();
    let centred = check_map(canvas_generation(), 0, 0, 0, JOURNEY.into(), at(600., 400.), None).landing.unwrap();
    assert_eq!((&whole, whole.page), (&centred, None));
    let panel = (500., 300., 200., 200.);
    let beside = request(None, vec![panel]).landing.unwrap();
    assert!(!overlap(beside.rect, panel));
    let before = (shown(), saved());
    for (area, panels) in [
        (None, vec![(0., 0., 1200., 800.)]),
        (Some((400., 0., 375., 800.)), vec![]),
        (Some((1500., 0., 375., 800.)), vec![]),
    ] {
        let none = request(area, panels);
        assert_eq!((problem(&none), none.approval.is_none()), (Some((MapProblem::Room, None)), true));
    }
    for (area, panels) in [(Some((f64::NAN, 0., 375., 800.)), vec![]), (None, vec![(0., 0., f64::INFINITY, 9.)])] {
        assert_eq!(problem(&request(area, panels)), Some((MapProblem::Place, None)));
    }
    assert_eq!((shown(), saved()), before);
    frame(375., 812., 0, None, None);
    assert_eq!(problem(&create(JOURNEY)), Some((MapProblem::Room, None)));
    let narrow = check_map(canvas_generation(), 0, 0, 0, JOURNEY.into(), at(187., 400.), None).landing.unwrap();
    assert_eq!((narrow.rect.2, narrow.rect.3), (whole.rect.2, whole.rect.3));
    shown();

    let first = create(JOURNEY);
    let stacked = create(JOURNEY);
    assert!(apply_map(&first.approval.unwrap(), shown()).0.is_some());
    let before = saved();
    assert_eq!(apply_map(stacked.approval.as_ref().unwrap(), shown()), refused(MapProblem::Room));
    assert_eq!(saved(), before);
    let next = create(JOURNEY);
    assert!(!overlap(next.landing.clone().unwrap().rect, whole.rect));
    let kept = next.landing.unwrap().rect;
    let (id, ..) = apply_map(&next.approval.unwrap(), shown()).0.unwrap();
    let card = frame(1200., 800., 0, None, None).pinned_embeds.into_iter().find(|card| card.id == id).unwrap();
    let rect = [kept.0, kept.1, kept.2, kept.3];
    assert!(card.rect.iter().zip(rect).all(|(shown, kept)| (shown - kept).abs() < 0.001));
    let tight = request(Some(whole.rect), vec![]);
    assert_eq!((problem(&tight), tight.landing), (Some((MapProblem::Room, None)), None));
    let over = check_map(canvas_generation(), 0, 0, 0, JOURNEY.into(), at(600., 400.), None);
    assert!(apply_map(&over.approval.unwrap(), shown()).0.is_some());

    new_canvas();
    shown();
    set_tool(Tool::Draw);
    pointer_down(1, 590., 380., None, 100);
    pointer_move(1, 620., 420., None, 200);
    pointer_up(1, 300);
    shown();
    assert!(!overlap(create(JOURNEY).landing.unwrap().rect, (590., 380., 30., 40.)));
}

fn paper_keeps_a_new_map_on_its_page_and_a_deleted_page_refuses_it() {
    new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages, page_width_mm: 210., page_height_mm: 297.,
        infinite_zoom: false, default_paper: Default::default(), assets: vec![], cover: CoverSpecOut::none(),
    });
    add_page(true);
    let paper = frame(1200., 800., 0, None, None);
    let found = create(JOURNEY);
    let landing = found.landing.clone().unwrap();
    let index = landing.page.unwrap();
    let page = paper.pages.iter().find(|page| page.page_number == index + 1).unwrap();
    let [left, top, right, bottom] = std::array::from_fn(|side| f64::from(page.rect_screen[side]));
    let (x, y, width, height) = landing.rect;
    assert!(x >= left && y >= top && x + width <= right && y + height <= bottom);
    assert_eq!(delete_page(index), None);
    let before = (shown(), saved());
    assert_eq!(apply_map(found.approval.as_ref().unwrap(), before.0), refused(MapProblem::Place));
    assert_eq!((shown(), saved()), before);
}

fn a_full_canvas_refuses_a_new_map_at_preview() {
    new_canvas();
    shown();
    for _ in 0..embeds_left() {
        assert!(add_mind_map(shown(), "Map".into(), None, None).is_some());
    }
    assert_eq!(problem(&create(JOURNEY)), Some((MapProblem::Place, None)));
}

#[test]
fn checked_map_requests_bind_the_document_and_change_it_once() {
    a_new_map_check_matches_its_commit_and_changes_nothing();
    a_new_map_keeps_the_layout_it_was_checked_with();
    a_preview_carries_the_look_of_the_finished_map();
    faults_name_the_topic_that_caused_them();
    a_branch_check_returns_only_that_branch();
    another_document_never_takes_an_old_request();
    a_new_map_lands_where_it_was_previewed_after_the_view_moves();
    a_busy_canvas_can_be_retried_and_undo_makes_a_source_stale();
    a_new_map_finds_clear_space_near_the_centre_or_reports_none();
    paper_keeps_a_new_map_on_its_page_and_a_deleted_page_refuses_it();
    a_full_canvas_refuses_a_new_map_at_preview();
}
