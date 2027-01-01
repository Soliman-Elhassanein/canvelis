use canvas_model::mind_map::{BranchSide::*, MapContent::*, MapEdit::*, MapLayout::*, *};
use canvas_model::stroke::{Point, StrokeStyle};
use std::sync::Arc;

fn child(m: &mut MindMap, parent: u32, side: BranchSide) -> u32 {
    m.apply(Insert { parent, index: m.topic(parent).unwrap().children.len(), side }).unwrap()
}
fn rect(m: &MindMap, id: u32) -> [f64; 4] {
    m.geometry().unwrap().topics.into_iter().find(|t| t.id == id).unwrap().rect
}
fn reject(m: &mut MindMap, edit: MapEdit) {
    let before = m.clone();
    assert!(m.apply(edit).is_err());
    assert_eq!(*m, before);
}

#[test]
fn axes_gaps_and_manual_branches() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Left);
    let b = child(&mut m, 1, Right);
    assert!(rect(&m, a)[0] < 0. && rect(&m, b)[0] > 200.);
    let g = m.geometry().unwrap();
    assert_eq!(g.hit([100., 60.]), Some(1));
    assert_eq!(g.hit([(200. + rect(&m, b)[0]) / 2., 60.]), None);
    m.apply(Layout(Horizontal)).unwrap();
    assert!(rect(&m, a)[0] > 200.);
    m.apply(Layout(Vertical)).unwrap();
    assert!(rect(&m, a)[1] > 120.);
    m.apply(Place { id: b, manual: Some([480., 400.]) }).unwrap();
    m.apply(Resize { id: a, size: [350., 256.] }).unwrap();
    assert_eq!(rect(&m, b), [480., 400., 200., 120.]);
    let end = m.geometry().unwrap().topics.into_iter().find(|t| t.id == b).unwrap().connector.unwrap()[1];
    assert!(end[0] == 480. || end[1] == 400.);
    assert_eq!(rect(&m, 1), [0., 0., 200., 120.]);
    let c = child(&mut m, b, Right);
    m.apply(Place { id: c, manual: Some([700., 640.]) }).unwrap();
    m.apply(Place { id: b, manual: Some([520., 460.]) }).unwrap();
    assert_eq!(rect(&m, c), [740., 700., 200., 120.]);
}

#[test]
fn stable_content_and_fresh_subtrees() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Right);
    let b = child(&mut m, a, Right);
    m.apply(Heading { id: a, text: "Valves".into() }).unwrap();
    m.apply(Add { topic: a, content: Photo { asset_id: 5, rect: [20., 40., 90., 60.] } }).unwrap();
    m.apply(Add {
        topic: a,
        content: Ink { style: StrokeStyle::DEFAULT_PEN, points: Arc::from([Point { x: 45., y: 60., width: 3. }]) },
    })
    .unwrap();
    let items = m.topic(a).unwrap().items.clone();
    m.apply(MoveHeading { id: a, at: [85., 5.] }).unwrap();
    m.apply(Collapse { id: a, collapsed: true }).unwrap();
    assert_eq!(m.geometry().unwrap().topics.len(), 2);
    let d = m.apply(Duplicate(a)).unwrap();
    assert_eq!(m.asset_ids(), [5]);
    assert_ne!(m.topic(d).unwrap().children, [b]);
    for (copy, old) in m.topic(d).unwrap().items.iter().zip(&items) {
        assert_ne!(copy.id, old.id);
        assert_eq!(copy.content, old.content);
    }
    m.apply(Reparent { id: d, parent: a, index: 0, side: Right }).unwrap();
    assert_eq!(m.topic(a).unwrap().children, [d, b]);
    reject(&mut m, Reparent { id: a, parent: d, index: 0, side: Left });
    reject(&mut m, Reparent { id: b, parent: a, index: 2, side: Right });
    m.apply(Reparent { id: b, parent: a, index: 0, side: Right }).unwrap();
    assert_eq!(m.topic(a).unwrap().children, [b, d]);
    assert_eq!(m.apply(Delete(d)).unwrap(), a);
    assert_eq!(m.topic(a).unwrap().items, items);
    assert_eq!(m.topic(a).unwrap().heading_at, [85., 5.]);
    let key = items[0].id;
    m.apply(Replace { topic: a, item: key, content: Text { text: "Free".into(), rect: [5., 6., 20., 15.] } }).unwrap();
    assert!(m.asset_ids().is_empty());
    m.apply(Remove { topic: a, item: key }).unwrap();
    assert_eq!(m.topic(a).unwrap().items, [items[1].clone()]);
}

#[test]
fn malformed_trees_and_limits_are_atomic() {
    let mut m = MindMap::default();
    reject(&mut m, Delete(1));
    reject(&mut m, Place { id: 1, manual: Some([1., 2.]) });
    reject(&mut m, MoveHeading { id: 1, at: [f64::NAN, 0.] });
    reject(&mut m, Resize { id: 1, size: [0., 12.] });
    reject(&mut m, Add { topic: 1, content: Photo { asset_id: 0, rect: [0., 0., 5., 6.] } });
    reject(&mut m, Add { topic: 1, content: Ink { style: StrokeStyle::DEFAULT_PEN, points: Arc::from([]) } });
    m.apply(Heading { id: 1, text: "a".repeat(MAX_MAP_TEXT_BYTES) }).unwrap();
    reject(&mut m, Heading { id: 1, text: "a".repeat(MAX_MAP_TEXT_BYTES + 1) });
    let mut id = 1;
    for _ in 0..MAX_DEPTH {
        id = child(&mut m, id, Right);
    }
    reject(&mut m, Insert { parent: id, index: 0, side: Right });
    reject(&mut m, Place { id, manual: Some([16384., 0.]) });
    m.next_id = u32::MAX;
    reject(&mut m, Insert { parent: 1, index: 0, side: Right });
    Arc::make_mut(&mut m.topics[0]).children.push(2);
    assert!(m.validate().is_err());
    Arc::make_mut(&mut m.topics[0]).children.clear();
    assert!(m.geometry().is_err());
}

#[test]
fn hidden_manual_positions_cannot_be_stranded() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Right);
    let b = child(&mut m, a, Right);
    let c = child(&mut m, 1, Left);
    m.apply(Place { id: b, manual: Some([256., 0.]) }).unwrap();
    assert_eq!(rect(&m, b), [256., 0., 200., 120.]);
    assert!(rect(&m, a)[1] >= 120.);
    m.apply(Collapse { id: a, collapsed: true }).unwrap();
    reject(&mut m, Place { id: c, manual: Some([256., 0.]) });
    reject(&mut m, Resize { id: 1, size: [400., 220.] });
    m.apply(Collapse { id: a, collapsed: false }).unwrap();
    assert_eq!(rect(&m, b), [256., 0., 200., 120.]);
}

#[test]
fn content_limits_include_hidden_items() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Left);
    m.apply(Collapse { id: 1, collapsed: true }).unwrap();
    let photo = Photo { asset_id: 7, rect: [10., 20., 190., 100.] };
    let t = Arc::make_mut(&mut m.topics[1]);
    for _ in 0..MAX_MAP_IMAGES {
        t.items.push(MapItem { id: m.next_id, content: photo.clone() });
        m.next_id += 1;
    }
    assert_eq!(m.asset_ids(), [7]);
    m.validate().unwrap();
    reject(&mut m, Add { topic: 1, content: photo });
    reject(&mut m, Resize { id: a, size: [190., 120.] });
    reject(&mut m, Remove { topic: 1, item: 3 });
    let p = Point { x: 3., y: 6., width: 2. };
    let ink = |points| Ink { style: StrokeStyle::DEFAULT_PEN, points };
    m.apply(Add { topic: a, content: ink(vec![p; MAX_MAP_POINTS].into()) }).unwrap();
    reject(&mut m, Add { topic: 1, content: ink(Arc::from([p])) });
    m.apply(Delete(a)).unwrap();
    assert!(m.asset_ids().is_empty());
    reject(&mut m, Add { topic: 1, content: ink(Arc::from([Point { x: f32::NAN, ..p }])) });
    reject(&mut m, Add { topic: 1, content: Text { text: String::new(), rect: [0., 0., f64::INFINITY, 20.] } });
}

#[test]
fn ordered_ink_fragments_keep_the_photo_above() {
    let mut m = MindMap::default();
    let ink = |x| Ink { style: StrokeStyle::DEFAULT_PEN, points: Arc::from([Point { x, y: 5., width: 1. }]) };
    let photo = Photo { asset_id: 3, rect: [0., 0., 10., 10.] };
    for content in [ink(1.), photo.clone()] {
        m.apply(Add { topic: 1, content }).unwrap();
    }
    reject(&mut m, SplitInk { topic: 1, item: 3, fragments: vec![ink(2.)] });
    reject(&mut m, SplitInk { topic: 1, item: 2, fragments: vec![ink(2.), photo.clone()] });
    m.apply(SplitInk { topic: 1, item: 2, fragments: vec![ink(2.), ink(3.)] }).unwrap();
    assert_eq!(
        m.topic(1).unwrap().items,
        [MapItem { id: 2, content: ink(2.) }, MapItem { id: 4, content: ink(3.) }, MapItem { id: 3, content: photo }]
    );
    m.apply(SplitInk { topic: 1, item: 2, fragments: vec![] }).unwrap();
    assert_eq!(m.topic(1).unwrap().items[0].id, 4);
}

#[test]
fn collapsing_a_neighbor_cannot_block_a_fitting_branch() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Right);
    let b = child(&mut m, 1, Right);
    let c = child(&mut m, a, Right);
    let d = child(&mut m, b, Right);
    let e = child(&mut m, b, Right);
    for id in [b, d, e] {
        m.apply(Resize { id, size: [100., 120.] }).unwrap();
    }
    let fixed = child(&mut m, 1, Right);
    m.apply(Place { id: fixed, manual: Some([600., 0.]) }).unwrap();
    m.apply(Resize { id: fixed, size: [200., 16200.] }).unwrap();
    for (id, collapsed) in [(b, true), (a, true), (a, false)] {
        m.apply(Collapse { id, collapsed }).unwrap();
        let g = m.geometry().unwrap();
        assert_eq!(rect(&m, fixed), [600., 0., 200., 16200.]);
        assert!(g.bounds[3] <= 16384.);
        assert!(!g.topics.iter().any(|t| t.id == d || t.id == e));
        assert_eq!(g.topics.iter().any(|t| t.id == c), id == b || !collapsed);
    }
}

#[test]
fn switching_sides_reflects_manual_descendants_including_hidden_ones() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Right);
    let b = child(&mut m, a, Right);
    let c = child(&mut m, b, Right);
    m.apply(Place { id: b, manual: Some([512., 0.]) }).unwrap();
    m.apply(Resize { id: c, size: [100., 120.] }).unwrap();
    m.apply(Place { id: c, manual: Some([780., 42.]) }).unwrap();
    m.apply(Collapse { id: b, collapsed: true }).unwrap();
    m.apply(Reparent { id: a, parent: 1, index: 0, side: Left }).unwrap();
    assert_eq!(rect(&m, a)[0], -256.);
    assert_eq!(rect(&m, b)[0], -512.);
    let end = m.geometry().unwrap().topics.into_iter().find(|t| t.id == b).unwrap().connector.unwrap();
    assert_eq!(end, [[-256., 60.], [-312., 60.]]);
    m.apply(Collapse { id: b, collapsed: false }).unwrap();
    assert_eq!(rect(&m, c), [-680., 42., 100., 120.]);
}

#[test]
fn restoring_auto_placement_translates_the_branch_without_its_old_obstacles() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Right);
    let b = child(&mut m, a, Right);
    m.apply(Place { id: a, manual: Some([256., 300.]) }).unwrap();
    m.apply(Place { id: b, manual: Some([256., 0.]) }).unwrap();
    m.apply(Place { id: a, manual: None }).unwrap();
    assert_eq!(rect(&m, a), [256., 0., 200., 120.]);
    assert_eq!(rect(&m, b), [256., -300., 200., 120.]);
    assert_eq!(m.topic(a).unwrap().manual, None);
}

#[test]
fn reparenting_keeps_relative_coordinates_and_rejects_fixed_collisions() {
    let mut m = MindMap::default();
    let a = child(&mut m, 1, Right);
    let b = child(&mut m, a, Right);
    let p = child(&mut m, 1, Right);
    m.apply(Place { id: b, manual: Some([550., 15.]) }).unwrap();
    let obstacle = child(&mut m, 1, Left);
    m.apply(Place { id: obstacle, manual: Some([806., 87.]) }).unwrap();
    let move_a = Reparent { id: a, parent: p, index: 0, side: Right };
    reject(&mut m, move_a.clone());
    m.apply(Delete(obstacle)).unwrap();
    m.apply(move_a).unwrap();
    assert_eq!(rect(&m, a), [512., 0., 200., 120.]);
    assert_eq!(rect(&m, b), [806., 87., 200., 120.]);
}

#[test]
fn manual_branch_orientation_overrides_the_original_side() {
    for (original, physical, x) in [(Right, Left, -256.), (Left, Right, 256.)] {
        let mut m = MindMap::default();
        let a = child(&mut m, 1, original);
        let b = child(&mut m, a, original);
        m.apply(Place { id: a, manual: Some([x, 0.]) }).unwrap();
        m.apply(Place { id: b, manual: Some([2. * x, 0.]) }).unwrap();

        let mut reset = m.clone();
        reset.apply(Place { id: a, manual: None }).unwrap();
        assert_eq!(rect(&reset, a)[0], -x);
        assert_eq!(rect(&reset, b)[0], -2. * x);

        m.apply(Reparent { id: a, parent: 1, index: 0, side: physical }).unwrap();
        assert_eq!(m.topic(a).unwrap().manual, None);
        assert_eq!(rect(&m, a)[0], x);
        assert_eq!(rect(&m, b)[0], 2. * x);
        assert_eq!(m.topic(b).unwrap().manual, Some([2. * x, 0.]));
    }
}
