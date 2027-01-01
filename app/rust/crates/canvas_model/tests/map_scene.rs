use canvas_model::{
    coords::{Camera, CanvasPos},
    dash::Dash,
    embed::{Embed, EmbedContent, EmbedPlace},
    erase::Eraser,
    mind_map::{BranchSide, MapEdit, MindMap},
    order::OrderKey,
    scene::{EraseMode, Scene, TileStroke},
    stroke::{Point, StrokeStyle},
};
use std::sync::Arc;

fn saved() -> MindMap {
    let mut map = MindMap { fitted: false, ..MindMap::default() };
    let root = Arc::make_mut(&mut map.topics[0]);
    root.centered = false;
    root.size = [200., 120.];
    map
}

fn map() -> Embed {
    let mut m = saved();
    m.apply(MapEdit::Insert { parent: 1, index: 0, side: BranchSide::Left }).unwrap();
    Embed {
        id: 1,
        name: "Map".into(),
        content: EmbedContent::MindMap(Arc::new(m)),
        damaged: false,
        place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [228., 60.], window: 456. },
        order: OrderKey::from_bytes(&[0x82]).unwrap(),
    }
}

#[test]
fn scaled_left_child_and_root_shield_only_topic_ink() {
    let stroke = |x| {
        TileStroke::new(
            StrokeStyle::DEFAULT_PEN,
            1,
            Arc::from([Point { x, y: 30., width: 3. }, Point { x: x + 4., y: 30., width: 3. }]),
            [0.; 2],
            1.,
        )
    };
    let mut scene = Scene::from_tiles(
        [(CanvasPos::default(), OrderKey::from_bytes(&[0x81]).unwrap(), vec![stroke(50.), stroke(114.), stroke(150.)])],
        vec![map()],
    );
    let cam = Camera::default();
    let vp = [800., 600.];
    for x in [450., 550.] {
        assert_eq!(scene.embed_at(&cam, vp, [x, 330.]), Some(1));
        assert_eq!(scene.pick_at(&cam, vp, [x, 330.], 4.), None);
        assert!(scene.pick_at_with_visibility(&cam, vp, [x, 330.], 4., |_| false).is_some());
    }
    assert_eq!(scene.embed_at(&cam, vp, [514., 330.]), None);
    assert_eq!(scene.pick_at(&cam, vp, [514., 330.], 4.), Some((0, 1)));
    assert_eq!(scene.select(&cam, vp, &[[399., 299.], [640., 299.], [640., 361.], [399., 361.]]), [(0, 1)]);
    let mut changed = vec![];
    for x in [450., 550., 514.] {
        scene.erase(&cam, vp, [[x, 330.]; 2], 5., EraseMode::Part, &mut changed);
        assert_eq!(changed.is_empty(), x != 514.);
    }
}

#[test]
fn lasso_only_counts_topics() {
    let mut e = map();
    let EmbedContent::MindMap(m) = &mut e.content else { panic!() };
    Arc::make_mut(m).apply(MapEdit::Place { id: 2, manual: Some([-1000., 0.]) }).unwrap();
    let r = [0., 0., 1200., 120.];
    let lasso = |l, r| [[l, 0.], [r, 0.], [r, 120.], [l, 120.]];
    assert!(!e.lasso_picks(&lasso(210., 990.), r));
    assert!(e.lasso_picks(&lasso(0., 200.), r));
}

#[test]
fn styled_split_preserves_phase_and_ignores_gaps() {
    let points = [Point { x: 0., y: 0., width: 4. }, Point { x: 100., y: 0., width: 4. }];
    let at = |x| Eraser { a: [x, 0.], b: [x, 0.], radius: 1. };
    let dash = Dash { phase: 1., fitted: true, solid_from: None };
    let split = |x| dash.erase_with(&points, at(x), &[], false, |d, p| (d, p));
    assert!(split(14.).is_none());
    let pieces = split(27.).unwrap();
    assert_eq!(pieces.len(), 2);
    let (suffix, p) = &pieces[1];
    assert_eq!(p[0].x, 30.);
    let parts = at(27.).cut_with(&points, &[], |_, index, fraction| (index, fraction)).unwrap();
    assert_eq!(suffix.unwrap().phase, Dash::phase_at(4. + 100. * parts[1].1, 4.));
    assert_eq!(parts[0], (0, 0.));
    assert!((parts[1].1 - 0.30).abs() < 1e-6);
}
