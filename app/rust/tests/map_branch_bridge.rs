use std::sync::Arc;

use canvas_model::mind_map::{MapEdit, MindMap};
use canvelis_core::api::*;

const TRIP: &str = r#"[["root",0,"Trip"],["add",-1,"Places"],["add",-1,"Food"],["add",-1,"Travel"],["add",-2,"Tokyo"],["add",-2,"Kyoto"],["add",-5,"Shibuya"],["add",-4,"Flights"]]"#;
const TRIP_ROOT: u32 = 1;
const PLACES: u32 = 2;
const FOOD: u32 = 3;
const TRAVEL: u32 = 4;
const TOKYO: u32 = 5;
const KYOTO: u32 = 6;
const SHIBUYA: u32 = 7;
const FLIGHTS: u32 = 8;

type Shape = Vec<(u32, String, (f64, f64, f64, f64), BranchSide, bool, Vec<u32>)>;

fn shown() -> u64 {
    frame(1200., 800., 0, None, None).assistant_revision.unwrap()
}

fn saved() -> Vec<u8> {
    save_document(vec![7; 16]).unwrap()
}

fn trip() -> u32 {
    new_canvas();
    apply_map_proposal(shown(), 0, 0, 0, TRIP.into()).unwrap()
}

fn shape(map: u32) -> Shape {
    mind_map(map, shown()).unwrap().topics.into_iter()
        .map(|t| (t.id, t.heading, t.rect, t.side, t.collapsed, t.children)).collect()
}

fn edit(kind: MapEditKind, topic: u32) -> MapEditIn {
    MapEditIn {
        kind, topic: Some(topic), parent: None, index: None, side: None, text: None, at: None,
        size: None, collapsed: None, layout: None, item: None, content: None,
    }
}

fn by_hand(map: u32, change: MapEditIn) {
    let turn = begin_mind_map_edit(map, shown()).unwrap();
    assert!(edit_mind_map(&turn, vec![change], vec![]).is_some());
}

fn fold(map: u32, topic: u32, collapsed: bool) {
    by_hand(map, MapEditIn { collapsed: Some(collapsed), ..edit(MapEditKind::Collapse, topic) });
}

fn step(action: MapBranchAction, topic: u32) -> MapBranchStep {
    MapBranchStep { action, topic, target: None, by: None }
}

fn onto(action: MapBranchAction, topic: u32, target: u32) -> MapBranchStep {
    MapBranchStep { target: Some(target), ..step(action, topic) }
}

fn by(topic: u32, x: f64, y: f64) -> MapBranchStep {
    MapBranchStep { by: Some((x, y)), ..step(MapBranchAction::Move, topic) }
}

fn check(map: u32, root: u32, change: MapBranchStep) -> MapCheck {
    check_map_branch(canvas_generation(), map, source_revision(map).unwrap(), root, change)
}

fn listed(found: &MapCheck) -> Vec<(&str, bool)> {
    found.topics.iter().map(|topic| (topic.heading.as_str(), topic.collapsed)).collect()
}

fn corner(map: u32, topic: u32) -> (f64, f64) {
    let (_, _, (x, y, ..), ..) = shape(map).into_iter().find(|row| row.0 == topic).unwrap();
    (x, y)
}

fn refuses(map: u32, root: u32, change: MapBranchStep, problem: MapProblem) {
    let (before, redo) = (saved(), can_redo());
    let found = check(map, root, change);
    assert_eq!((found.problem, found.change, found.topics.len()), (Some(problem), None, 0), "{change:?}");
    assert!(found.approval.is_none() && !found.reveals_hidden);
    assert_eq!((saved(), can_redo()), (before, redo));
}

fn every_change_equals_the_manual_edit_and_is_one_history_step() {
    use MapBranchAction::*;
    let reparent = |topic, parent, index, side| MapEditIn {
        parent: Some(parent), index: Some(index), side: Some(side), ..edit(MapEditKind::Reparent, topic)
    };
    for layout in [MapLayout::TwoSided, MapLayout::Horizontal, MapLayout::Vertical] {
        let start = || {
            let map = trip();
            if layout != MapLayout::TwoSided {
                by_hand(map, MapEditIn { topic: None, layout: Some(layout), ..edit(MapEditKind::Layout, 1) });
            }
            map
        };
        let map = start();
        let side = |topic| shape(map).into_iter().find(|row| row.0 == topic).unwrap().3;
        let (x, y) = corner(map, KYOTO);
        let cases = [
            (by(KYOTO, 40., 300.), MapEditIn { at: Some((x + 40., y + 300.)), ..edit(MapEditKind::Place, KYOTO) }),
            (onto(Reparent, TOKYO, FOOD), reparent(TOKYO, FOOD, 0, side(FOOD))),
            (onto(Reparent, TOKYO, PLACES), reparent(TOKYO, PLACES, 1, side(PLACES))),
            (onto(Reparent, KYOTO, TRIP_ROOT), reparent(KYOTO, TRIP_ROOT, 3, side(KYOTO))),
            (onto(Before, KYOTO, TOKYO), reparent(KYOTO, PLACES, 0, side(TOKYO))),
            (onto(Before, PLACES, FOOD), reparent(PLACES, TRIP_ROOT, 0, side(FOOD))),
            (onto(After, PLACES, FOOD), reparent(PLACES, TRIP_ROOT, 1, side(FOOD))),
            (step(Collapse, PLACES), MapEditIn { collapsed: Some(true), ..edit(MapEditKind::Collapse, PLACES) }),
        ];
        for (change, manual) in cases {
            let map = start();
            by_hand(map, manual);
            let expected = (saved(), shape(map));
            let map = start();
            let (before, original) = (saved(), shape(map));
            let found = check(map, TRIP_ROOT, change);
            assert_eq!(found.problem, None, "{change:?}");
            assert_eq!((saved(), shape(map)), (before.clone(), original.clone()));
            let approval = found.approval.as_ref().unwrap();
            let (applied, problem) = apply_map(approval, shown());
            assert_eq!((applied, problem), (Some((map, source_revision(map).unwrap(), change.topic)), None));
            assert_eq!((saved(), shape(map)), expected, "{change:?}");
            let preview: Vec<_> = found.topics.iter().map(|t| (t.heading.clone(), t.rect, t.collapsed)).collect();
            let made: Vec<_> = expected.1.iter().map(|t| (t.1.clone(), t.2, t.4)).collect();
            assert_eq!(preview, made);
            assert!(!found.reveals_hidden);
            let stale = (None, Some(MapProblem::Stale));
            assert_eq!(apply_map(approval, shown()), stale);
            undo();
            assert_eq!((saved(), shape(map)), (before, original));
            assert_eq!(apply_map(approval, shown()), stale);
            assert!(can_redo());
            redo();
            assert_eq!((saved(), shape(map)), expected);
        }
    }
}

fn unfolding_never_shows_the_hidden_topics() {
    use MapBranchAction::*;
    let map = trip();
    let open = shape(map);
    fold(map, PLACES, true);
    let found = check(map, TRIP_ROOT, step(Expand, PLACES));
    let mut names = listed(&found);
    names.sort();
    assert_eq!(names, [("Flights", false), ("Food", false), ("Places", false), ("Travel", false), ("Trip", false)]);
    assert!(found.reveals_hidden);
    for topic in &found.topics {
        assert_eq!(Some(topic.rect), open.iter().find(|row| row.1 == topic.heading).map(|row| row.2));
    }
    assert!(apply_map(&found.approval.unwrap(), shown()).0.is_some());
    assert_eq!(shape(map), open);

    fold(map, PLACES, true);
    let found = check(map, TRIP_ROOT, onto(Reparent, FLIGHTS, PLACES));
    let names: Vec<_> = listed(&found);
    assert!(found.reveals_hidden && names.contains(&("Flights", false)) && names.contains(&("Places", false)));
    assert!(!names.iter().any(|(name, _)| ["Tokyo", "Kyoto", "Shibuya"].contains(name)));
    assert_eq!(apply_map(&found.approval.unwrap(), shown()).0.map(|applied| applied.2), Some(FLIGHTS));
    let places = shape(map).into_iter().find(|row| row.0 == PLACES).unwrap();
    assert_eq!((places.4, places.5), (false, vec![TOKYO, KYOTO, FLIGHTS]));
}

fn a_folded_branch_moves_with_its_hidden_topics() {
    let map = trip();
    let gap = |map| {
        let (parent, child) = (corner(map, TOKYO), corner(map, SHIBUYA));
        (child.0 - parent.0, child.1 - parent.1)
    };
    let (x, y) = corner(map, SHIBUYA);
    by_hand(map, MapEditIn { at: Some((x, y - 200.)), ..edit(MapEditKind::Place, SHIBUYA) });
    let before = gap(map);
    fold(map, TOKYO, true);
    let found = check(map, PLACES, by(TOKYO, 60., -400.));
    assert_eq!(listed(&found), [("Places", false), ("Tokyo", true), ("Kyoto", false)]);
    assert!(!found.reveals_hidden && apply_map(&found.approval.unwrap(), shown()).0.is_some());
    let bytes = saved();
    open_document(bytes).unwrap();
    fold(map, TOKYO, false);
    let after = gap(map);
    assert!((after.0 - before.0).abs() < 1e-9 && (after.1 - before.1).abs() < 1e-9);
}

fn a_move_to_the_root_keeps_the_side_on_screen() {
    new_canvas();
    let uneven = r#"[["root",0,"A"],["add",-1,"B"],["add",-1,"C"],["add",-2,"E"],["add",-3,"F"],["add",-3,"G"]]"#;
    let map = apply_map_proposal(shown(), 0, 0, 0, uneven.into()).unwrap();
    let side = |topic| shape(map).into_iter().find(|row| row.0 == topic).unwrap().3;
    assert_eq!(side(4), BranchSide::Left);
    let found = check(map, 1, onto(MapBranchAction::Reparent, 4, 1));
    assert!(apply_map(&found.approval.unwrap(), shown()).0.is_some());
    assert_eq!(side(4), BranchSide::Left);
}

fn a_change_of_only_the_unseen_side_is_refused() {
    use MapBranchAction::*;
    new_canvas();
    let uneven = r#"[["root",0,"A"],["add",-1,"B"],["add",-1,"C"],["add",-2,"E"],["add",-3,"F"],["add",-3,"G"]]"#;
    let map = apply_map_proposal(shown(), 0, 0, 0, uneven.into()).unwrap();
    for layout in [MapLayout::TwoSided, MapLayout::Horizontal, MapLayout::Vertical] {
        if layout != MapLayout::TwoSided {
            by_hand(map, MapEditIn { topic: None, layout: Some(layout), ..edit(MapEditKind::Layout, 1) });
        }
        fold(map, 3, true);
        undo();
        for change in [onto(Reparent, 4, 2), onto(Reparent, 6, 3), onto(Before, 5, 6), onto(After, 6, 5), onto(Reparent, 3, 1)] {
            refuses(map, 1, change, MapProblem::Repeated);
        }
        assert!(can_redo());
        for change in [onto(After, 5, 6), onto(Before, 6, 5), onto(Reparent, 4, 3)] {
            assert_eq!(check(map, 1, change).problem, None, "{change:?}");
        }
    }
    let (x, y) = corner(map, 4);
    by_hand(map, MapEditIn { at: Some((x + 300., y + 300.)), ..edit(MapEditKind::Place, 4) });
    let found = check(map, 1, onto(Reparent, 4, 2));
    assert!(apply_map(&found.approval.unwrap(), shown()).0.is_some());
    assert_eq!(corner(map, 4), (x, y));
}

fn open_older_map() -> u32 {
    let mut map = MindMap { fitted: false, ..MindMap::default() };
    let root = Arc::make_mut(&mut map.topics[0]);
    root.centered = false;
    root.size = [200., 120.];
    for (id, parent, index, text) in [(2, 1, 0, "Places"), (3, 1, 1, "Food"), (4, 2, 0, "Tokyo"), (5, 2, 1, "Kyoto")] {
        let side = if id == 3 { BranchSide::Left } else { BranchSide::Right };
        map.apply(MapEdit::Insert { parent, index, side }).unwrap();
        map.apply(MapEdit::Heading { id, text: text.into() }).unwrap();
    }
    let mut session = canvas_editor::Session::default();
    session.view.viewport = [1200., 800.];
    let id = session.add_mind_map("", map).unwrap();
    let bytes = canvas_format::serialize(&session.snapshot_to_save(), &session.view.camera, &[7; 16]).unwrap();
    open_document(bytes).unwrap();
    id
}

fn older_maps_change_as_by_hand_and_keep_their_form() {
    use MapBranchAction::*;
    let map = open_older_map();
    assert!(mind_map(map, shown()).unwrap().topics.iter().all(|topic| !topic.centered));
    let (x, y) = corner(map, 4);
    let reparent = |topic, parent, index, side| MapEditIn {
        parent: Some(parent), index: Some(index), side: Some(side), ..edit(MapEditKind::Reparent, topic)
    };
    for (change, manual) in [
        (by(4, 40., 400.), MapEditIn { at: Some((x + 40., y + 400.)), ..edit(MapEditKind::Place, 4) }),
        (onto(Reparent, 4, 3), reparent(4, 3, 0, BranchSide::Left)),
        (onto(After, 4, 5), reparent(4, 2, 1, BranchSide::Right)),
        (step(Collapse, 2), MapEditIn { collapsed: Some(true), ..edit(MapEditKind::Collapse, 2) }),
    ] {
        let map = open_older_map();
        by_hand(map, manual);
        let expected = (saved(), shape(map));
        let map = open_older_map();
        let before = (saved(), shape(map));
        let found = check(map, 1, change);
        assert!(apply_map(found.approval.as_ref().unwrap(), shown()).0.is_some());
        assert_eq!((saved(), shape(map)), expected, "{change:?}");
        let preview: Vec<_> = found.topics.iter().map(|t| (t.heading.clone(), t.rect)).collect();
        assert_eq!(preview, expected.1.iter().map(|t| (t.1.clone(), t.2)).collect::<Vec<_>>());
        open_document(expected.0.clone()).unwrap();
        assert_eq!((saved(), shape(map)), expected);
        assert!(mind_map(map, shown()).unwrap().topics.iter().all(|topic| !topic.centered));
        if change.action == Collapse {
            let found = check(map, 1, step(Expand, 2));
            assert!(found.reveals_hidden && apply_map(&found.approval.unwrap(), shown()).0.is_some());
            assert_eq!(shape(map), before.1);
        }
    }
}

fn impossible_changes_are_refused_before_approval() {
    use MapBranchAction::*;
    let map = trip();
    for change in [
        onto(Reparent, TRIP_ROOT, PLACES), by(TRIP_ROOT, 10., 10.), onto(Reparent, PLACES, PLACES),
        onto(Reparent, PLACES, TOKYO), onto(Reparent, PLACES, SHIBUYA), onto(Before, TOKYO, FLIGHTS),
        onto(After, TOKYO, TOKYO), onto(Before, TRIP_ROOT, PLACES), step(Collapse, KYOTO), step(Expand, KYOTO),
        onto(Reparent, 99, PLACES), onto(Reparent, TOKYO, 99), step(Collapse, 0),
    ] {
        refuses(map, TRIP_ROOT, change, MapProblem::Topic);
    }
    for change in [
        onto(Reparent, KYOTO, PLACES), onto(Before, TOKYO, KYOTO), onto(After, KYOTO, TOKYO), step(Expand, PLACES),
    ] {
        refuses(map, TRIP_ROOT, change, MapProblem::Repeated);
    }
    for change in [
        by(TOKYO, 0., 0.), step(Move, TOKYO), step(Reparent, TOKYO), onto(Move, TOKYO, FOOD), onto(Collapse, PLACES, FOOD),
        MapBranchStep { by: Some((1., 1.)), ..onto(Reparent, TOKYO, FOOD) },
    ] {
        refuses(map, TRIP_ROOT, change, MapProblem::Request);
    }
    let (root, kyoto) = (corner(map, TRIP_ROOT), corner(map, KYOTO));
    for change in [
        by(KYOTO, f64::NAN, 0.), by(KYOTO, f64::INFINITY, 0.), by(KYOTO, 1e9, 0.),
        by(KYOTO, root.0 - kyoto.0, root.1 - kyoto.1),
    ] {
        refuses(map, TRIP_ROOT, change, MapProblem::Place);
    }
    fold(map, PLACES, true);
    refuses(map, TRIP_ROOT, step(Collapse, PLACES), MapProblem::Repeated);
    for change in [step(Collapse, TOKYO), by(KYOTO, 9., 9.), onto(Reparent, FOOD, TOKYO), onto(Reparent, PLACES, SHIBUYA)] {
        refuses(map, TRIP_ROOT, change, MapProblem::Topic);
    }
}

fn a_manual_position_makes_the_same_place_a_real_change() {
    let map = trip();
    let (x, y) = corner(map, KYOTO);
    by_hand(map, MapEditIn { at: Some((x, y + 200.)), ..edit(MapEditKind::Place, KYOTO) });
    let found = check(map, TRIP_ROOT, onto(MapBranchAction::Reparent, KYOTO, PLACES));
    assert!(apply_map(&found.approval.unwrap(), shown()).0.is_some());
    assert_eq!(corner(map, KYOTO), (x, y));
}

fn a_grant_covers_only_its_own_branch() {
    use MapBranchAction::*;
    let map = trip();
    for change in [
        by(PLACES, 10., 400.), onto(Reparent, PLACES, TRIP_ROOT), onto(After, PLACES, FOOD), onto(Reparent, TOKYO, FOOD),
        onto(Reparent, TOKYO, TRIP_ROOT), onto(Reparent, FLIGHTS, PLACES), step(Collapse, TRAVEL), step(Collapse, TRIP_ROOT),
    ] {
        refuses(map, PLACES, change, MapProblem::Topic);
    }
    let found = check(map, PLACES, step(Collapse, PLACES));
    assert_eq!(listed(&found), [("Places", true)]);
    let found = check(map, PLACES, onto(Reparent, KYOTO, TOKYO));
    let rows: Vec<_> = found.topics.iter().map(|topic| (topic.heading.as_str(), topic.parent)).collect();
    assert_eq!(rows, [("Places", None), ("Tokyo", Some(0)), ("Shibuya", Some(1)), ("Kyoto", Some(1))]);
    let missing = check_map_branch(canvas_generation(), 0, 0, 1, step(Collapse, 1));
    assert_eq!(missing.problem, Some(MapProblem::Topic));
}

fn hidden_or_outside_edits_end_an_approval() {
    let map = trip();
    fold(map, PLACES, true);
    for topic in [TOKYO, FOOD] {
        let found = check(map, PLACES, step(MapBranchAction::Expand, PLACES));
        by_hand(map, MapEditIn { text: Some("New".into()), ..edit(MapEditKind::Heading, topic) });
        undo();
        let before = saved();
        assert_eq!(apply_map(&found.approval.unwrap(), shown()), (None, Some(MapProblem::Stale)));
        assert_eq!((saved(), can_redo()), (before, true));
    }
}

fn limits_count_hidden_topics() {
    use MapBranchAction::*;
    new_canvas();
    let mut rows = vec![r#"["root",0,"T1"]"#.to_string()];
    rows.extend((1..32).map(|level| format!(r#"["add",-{level},"T{}"]"#, level + 1)));
    let map = apply_map_proposal(shown(), 0, 0, 0, format!("[{}]", rows.join(","))).unwrap();
    let branch = r#"[["add",1,"Branch"],["add",-1,"Leaf"]]"#;
    apply_map_proposal(shown(), map, source_revision(map).unwrap(), 1, branch.into()).unwrap();
    fold(map, 33, true);
    refuses(map, 1, onto(Reparent, 33, 32), MapProblem::Place);
    fold(map, 33, false);
    assert_eq!(check(map, 1, onto(Reparent, 34, 32)).problem, None);

    let map = trip();
    let insert = || MapEditIn {
        topic: None, parent: Some(PLACES), index: Some(0), side: Some(BranchSide::Right), ..edit(MapEditKind::Insert, 1)
    };
    let turn = begin_mind_map_edit(map, shown()).unwrap();
    assert!(edit_mind_map(&turn, (0..125).map(|_| insert()).collect(), vec![]).is_some());
    fold(map, PLACES, true);
    let found = check(map, TRIP_ROOT, onto(Reparent, FLIGHTS, PLACES));
    assert!(apply_map(&found.approval.unwrap(), shown()).0.is_some());
    let places = shape(map).into_iter().find(|row| row.0 == PLACES).unwrap();
    assert_eq!((places.5.len(), places.5.last()), (128, Some(&FLIGHTS)));
    fold(map, PLACES, true);
    refuses(map, TRIP_ROOT, onto(Reparent, FOOD, PLACES), MapProblem::Place);
}

fn changes_keep_notes_and_hold_the_map_root_still() {
    use MapBranchAction::*;
    let root = |map: u32| {
        let frame = frame(1200., 800., 0, None, None);
        let card = frame.pinned_embeds.into_iter().find(|card| card.id == map).unwrap();
        let (x, y) = corner(map, TRIP_ROOT);
        let bounds = mind_map(map, shown()).unwrap().bounds;
        (card.rect[0] + x - bounds.0, card.rect[1] + y - bounds.1)
    };
    let notes = |map: u32| mind_map(map, shown()).unwrap().topics.into_iter().find(|t| t.id == TOKYO).map(|t| t.items);
    let map = trip();
    let note = MapContentData {
        text: Some(MapTextData { text: "Hotel".into(), rect: (10., 90., 80., 30.) }), photo: None, ink: None,
    };
    by_hand(map, MapEditIn { size: Some((220., 160.)), ..edit(MapEditKind::Resize, TOKYO) });
    by_hand(map, MapEditIn { content: Some(note), ..edit(MapEditKind::Add, TOKYO) });
    let (items, start) = (notes(map), root(map));
    assert_eq!(items.as_ref().map(Vec::len), Some(1));
    for (change, listed) in [
        (by(TOKYO, 30., -500.), true), (onto(Reparent, TOKYO, FOOD), true), (onto(Before, FOOD, PLACES), true),
        (step(Collapse, FOOD), false), (step(Expand, FOOD), true),
    ] {
        let still = || {
            let now = root(map);
            assert!((now.0 - start.0).abs() < 0.001 && (now.1 - start.1).abs() < 0.001, "{change:?} {now:?} {start:?}");
        };
        let found = check(map, TRIP_ROOT, change);
        assert!(apply_map(&found.approval.unwrap(), shown()).0.is_some());
        still();
        undo();
        still();
        redo();
        still();
        assert_eq!(notes(map), if listed { items.clone() } else { None });
    }
}

fn a_branch_preview_keeps_the_look_and_links_nothing_outside() {
    use MapBranchAction::*;
    let map = trip();
    by_hand(map, MapEditIn { size: Some((220., 160.)), ..edit(MapEditKind::Resize, TOKYO) });
    let note = MapContentData {
        text: Some(MapTextData { text: "Hotel".into(), rect: (10., 90., 80., 30.) }), photo: None, ink: None,
    };
    by_hand(map, MapEditIn { content: Some(note), ..edit(MapEditKind::Add, TOKYO) });
    let looks = |found: &MapCheck| -> Vec<_> {
        found.topics.iter().map(|t| (t.heading.clone(), t.parent, t.depth, t.primary, t.connector.is_some(), t.items)).collect()
    };
    let whole = looks(&check(map, TRIP_ROOT, step(Collapse, TOKYO)));
    assert!(whole.contains(&("Food".into(), Some(0), 1, 1, true, 0)) && whole.contains(&("Travel".into(), Some(0), 1, 2, true, 0)));
    assert_eq!(whole[0], ("Trip".into(), None, 0, 0, false, 0));
    let places = check(map, PLACES, step(Collapse, TOKYO));
    assert_eq!(looks(&places), [
        ("Places".into(), None, 1, 0, false, 0), ("Tokyo".into(), Some(0), 2, 0, true, 1), ("Kyoto".into(), Some(0), 2, 0, true, 0),
    ]);
    assert_eq!(places.topics.iter().map(|t| t.heading_size).collect::<Vec<_>>(), [18., 16., 16.]);
    by_hand(map, MapEditIn { text: Some("More".into()), ..edit(MapEditKind::Heading, FLIGHTS) });
    fold(map, TOKYO, true);
    let source = source_revision(map).unwrap();
    let travel = check_map(
        canvas_generation(), map, source, TRAVEL, r#"[["add",4,"Trains"]]"#.into(), MapSpace::default(), None,
    );
    assert_eq!(looks(&travel), [
        ("Travel".into(), None, 1, 2, false, 0), ("More".into(), Some(0), 2, 2, true, 0), ("Trains".into(), Some(0), 2, 2, true, 0),
    ]);
    let unfolded = check(map, PLACES, step(Expand, TOKYO));
    assert!(unfolded.reveals_hidden);
    assert_eq!(looks(&unfolded), looks(&places));
}

fn the_assistant_bridge_still_refuses_every_branch_change() {
    let map = trip();
    let source = source_revision(map).unwrap();
    let before = saved();
    for action in ["move", "before", "after", "reparent", "collapse", "expand", "Collapse"] {
        for target in [PLACES, TOKYO] {
            let changes = format!(r#"[["{action}",{target},"Food"]]"#);
            assert_eq!(preview_map_proposal(map, source, TRIP_ROOT, changes.clone()), None);
            assert_eq!(apply_map_proposal(shown(), map, source, TRIP_ROOT, changes), None);
        }
    }
    assert_eq!(saved(), before);
}

#[test]
fn branch_requests_follow_the_manual_edits() {
    every_change_equals_the_manual_edit_and_is_one_history_step();
    unfolding_never_shows_the_hidden_topics();
    a_folded_branch_moves_with_its_hidden_topics();
    a_move_to_the_root_keeps_the_side_on_screen();
    a_change_of_only_the_unseen_side_is_refused();
    older_maps_change_as_by_hand_and_keep_their_form();
    impossible_changes_are_refused_before_approval();
    a_manual_position_makes_the_same_place_a_real_change();
    a_grant_covers_only_its_own_branch();
    hidden_or_outside_edits_end_an_approval();
    limits_count_hidden_topics();
    changes_keep_notes_and_hold_the_map_root_still();
    a_branch_preview_keeps_the_look_and_links_nothing_outside();
    the_assistant_bridge_still_refuses_every_branch_change();
}
