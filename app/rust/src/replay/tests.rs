use super::*;
use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::dash::Dash;
use canvas_model::scene::{InkTime, TileStroke};
use canvas_model::stroke::{Point, StrokeStyle};

fn recording() -> Arc<DocumentSnapshot> {
    let mut document = canvas_editor::Session::default().snapshot();
    let scene = &mut Arc::make_mut(&mut document).scene;
    for (i, dash) in [None, None, Some(Dash { phase: 1.25, ..Dash::default() })].into_iter().enumerate() {
        let points = (0..100).map(|n| {
            let x = (n - usize::from(n % 7 == 1)) as f32;
            Point { x, y: (x * 0.5).sin() * (i + 1) as f32 * 8., width: 1. + n as f32 / 100. }
        }).collect();
        scene.insert_with(&CanvasPos::default(), |offset| {
            TileStroke::new(StrokeStyle { dash, ..StrokeStyle::DEFAULT_PEN }, 0, points, offset, 1.)
                .timed(Some(InkTime { key: 17, start: 0, end: 100 }))
        });
    }
    document
}

#[test]
fn a_filled_shape_preserves_timing_and_the_following_prefix_index() {
    let mut document = canvas_editor::Session::default().snapshot();
    let scene = &mut Arc::make_mut(&mut document).scene;
    for fill_opacity in [25, 0] {
        let points = [[0., 0.], [40., 0.], [40., 20.], [0., 20.], [0., 0.]].map(|[x, y]| Point { x, y, width: 2. });
        scene.insert_with(&CanvasPos::default(), |offset| {
            TileStroke::new(StrokeStyle { fill_opacity, ..StrokeStyle::DEFAULT_PEN }, 0, points.into(), offset, 1.)
                .timed(Some(InkTime { key: 17, start: 10, end: 100 }))
        });
    }
    let mut replay = Replay::default();
    replay.update(Some(17), &document, &InteractionSnapshot::default());
    let paths = replay.paths(0, None);
    assert_eq!(paths.len(), 3);
    assert_eq!((paths[0].color >> 24, paths[0].start, paths[0].end), (64, 100, 100));
    assert_eq!((paths[1].start, paths[1].end), (10, 100));
    assert_eq!(replay.paths(0, Some((2, 5)))[0].points, paths[2].points);
}

#[test]
fn prefix_matches_whole_rebuild_at_every_seek() {
    let document = recording();
    let mut replay = Replay::default();
    replay.update(Some(17), &document, &InteractionSnapshot::default());
    for position in [0, 1, 2, 0] {
        for n in [47].into_iter().chain(0..100).chain([100, 120, 43, 47, 2, 98, 0, 35]) {
            let group = &replay.groups[0];
            let stroke = &group.tile.strokes[position];
            let offset = std::array::from_fn(|i| stroke.offset[i] - group.center[i]);
            let mut expected = Mesh::default();
            expected.append_ink(&stroke.points()[..n.min(100)], offset, stroke.style.dash, true);
            let actual = replay.paths(0, Some((position as u32, n as u32))).pop().unwrap();
            assert_eq!(actual.contours, expected.outline_counts);
            assert!(actual.points.iter().map(|x| x.to_bits()).eq(expected.outline_points.iter().map(|x| x.to_bits())), "{position} {n}");
        }
    }
}

#[test]
fn placement_tracks_camera_viewport_members_snapshot_and_key() {
    let mut replay = Replay::default();
    let mut document = recording();
    let mut interaction = InteractionSnapshot::default();
    let mut scenes = [ScenePlan::<()> { page: 0, index: 0, camera: Camera::default(), screen: [0.; 4], tiles: vec![] }];
    let viewport = [640., 480.];
    replay.update(Some(17), &document, &interaction);
    let first = replay.visible(&scenes, viewport).unwrap();
    assert_eq!(first[0].members, 7);
    assert_eq!(replay.visible(&scenes, viewport).unwrap()[0].x, first[0].x);
    assert_eq!(replay.visible(&scenes, [840., 480.]).unwrap()[0].x, first[0].x + 100.);
    scenes[0].camera.pan(-10., 0.);
    assert_eq!(replay.visible(&scenes, viewport).unwrap()[0].x, first[0].x - 10.);
    scenes[0].camera.zoom = 2.;
    assert_eq!(replay.visible(&scenes, viewport).unwrap()[0].scale, 2.);
    scenes[0].page = 2;
    assert!(replay.visible(&scenes, viewport).unwrap().is_empty());
    scenes[0].page = 0;
    interaction.hidden = vec![(0, 0)].into();
    replay.update(Some(17), &document, &interaction);
    assert_eq!(replay.visible(&scenes, viewport).unwrap()[0].members, 6);
    interaction.selection_page = 1;
    replay.update(Some(17), &document, &interaction);
    assert_eq!(replay.visible(&scenes, viewport).unwrap()[0].members, 7);
    Arc::make_mut(&mut document).scene = Default::default();
    replay.update(Some(17), &document, &interaction);
    assert!(replay.visible(&scenes, viewport).unwrap().is_empty());
    replay.update(Some(18), &recording(), &interaction);
    assert!(replay.visible(&scenes, viewport).unwrap().is_empty());
    replay.update(None, &document, &interaction);
    assert!(replay.visible(&scenes, viewport).is_none());
}

#[test]
fn later_crossings_follow_replay_across_tiles_without_acquiring_its_clock() {
    let mut document = canvas_editor::Session::default().snapshot();
    let scene = &mut Arc::make_mut(&mut document).scene;
    for (x, key) in [(240., None), (240., Some(17)), (257., None), (275., Some(18)), (320., None)] {
        let anchor = CanvasPos::default().shifted([x, 0.]);
        scene.insert_with(&anchor, |offset| {
            let points = Arc::from([0., 20.].map(|x| Point { x, y: 0., width: 2. }));
            TileStroke::new(StrokeStyle::DEFAULT_PEN, 0, points, offset, 1.)
                .timed(key.map(|key| InkTime { key, start: 10, end: 20 }))
        });
    }
    let mut replay = Replay::default();
    let hidden = replay.update(Some(17), &document, &InteractionSnapshot::default()).unwrap();
    assert_eq!(hidden[&0], [(0, 1), (1, 0), (1, 1)]);
    assert_eq!(replay.paths(0, None)[0].count, 2);
    let fixed = replay.paths(1, None);
    assert_eq!(fixed.len(), 2);
    assert!(fixed.iter().all(|s| s.count == 0 && !s.points.is_empty() && s.sample_offsets.is_none()));
    assert!(replay.paths(1, Some((1, 1))).is_empty());
    let hidden = replay.update(Some(18), &document, &InteractionSnapshot::default()).unwrap();
    assert_eq!(hidden[&0], [(1, 1)]);
    assert_eq!(replay.paths(0, None)[0].count, 2);
}

#[test]
fn distant_recorded_marks_leave_dense_ink_in_the_gap_native() {
    let mut document = canvas_editor::Session::default().snapshot();
    let scene = &mut Arc::make_mut(&mut document).scene;
    for i in 0..8194 {
        let x = match i { 0 => 0., 1 => 220., _ => 100. };
        scene.insert_with(&CanvasPos::default().shifted([x, 0.]), |offset| {
            let points = Arc::from([0., 5.].map(|x| Point { x, y: 0., width: 2. }));
            TileStroke::new(StrokeStyle::DEFAULT_PEN, 0, points, offset, 1.)
                .timed((i < 2).then_some(InkTime { key: 17, start: 10, end: 20 }))
        });
    }
    let mut replay = Replay::default();
    let hidden = replay.update(Some(17), &document, &InteractionSnapshot::default()).unwrap();
    assert_eq!(hidden[&0], [(0, 0), (0, 1)]);
    assert_eq!(replay.groups.len(), 1);
    assert_eq!(replay.paths(0, None).len(), 2);
}

#[test]
fn disjoint_mixed_tiles_do_not_scan_all_earlier_groups() {
    for (base, width, height) in [(0., 5., 0.), (0., 0., 1536.), (2_199_023_255_552., 0., 5.)] {
        let mut document = canvas_editor::Session::default().snapshot();
        let scene = &mut Arc::make_mut(&mut document).scene;
        for i in 0..2048 {
            for x in [0., 24.] {
                let anchor = CanvasPos::default().shifted([base + i as f64 * 512. + x, 0.]);
                scene.insert_with(&anchor, |offset| {
                    let points = Arc::from([0., 1.].map(|t| Point { x: t * width, y: t * height, width: 2. }));
                    TileStroke::new(StrokeStyle::DEFAULT_PEN, 0, points, offset, 1.)
                        .timed((x == 0.).then_some(InkTime { key: 17, start: 10, end: 20 }))
                });
            }
        }
        let mut replay = Replay::default();
        let hidden = replay.update(Some(17), &document, &InteractionSnapshot::default()).unwrap();
        assert_eq!(hidden[&0].len(), 2048);
        assert!(replay.candidates < 4096);
    }
}

#[test]
fn permanent_and_timed_overflow_share_one_desk_layer_in_original_order() {
    let mut document = canvas_editor::Session::default().snapshot();
    let mut scene = Scene::default();
    for (end, timed) in [(20., false), (140., false), (130., true)] {
        scene.insert_with(&CanvasPos::default(), |offset| {
            let points = Arc::from([10., end].map(|x| Point { x, y: 20., width: 2. }));
            TileStroke::new(StrokeStyle::DEFAULT_PEN, 0, points, offset, 1.)
                .timed(timed.then_some(InkTime { key: 17, start: 10, end: 20 }))
        });
    }
    Arc::make_mut(&mut document).pages.push(canvas_model::document::Page {
        id: 1, width_mm: 100. / PX_PER_MM, height_mm: 100. / PX_PER_MM, paper: Default::default(), scene,
    });
    let mut replay = Replay::default();
    let hidden = replay.update(Some(17), &document, &InteractionSnapshot::default()).unwrap();
    assert_eq!(hidden[&1], [(0, 1), (0, 2)]);
    let paths = replay.paths(0, None);
    assert_eq!((paths[0].count, paths[1].count), (0, 2));
    assert!(replay.update(Some(18), &document, &InteractionSnapshot::default()).unwrap().is_empty());
}

#[test]
fn later_page_overflow_follows_replay_but_earlier_sheets_stay_native() {
    let mut document = canvas_editor::Session::default().snapshot();
    for id in [4, 9, 2] {
        let mut scene = Scene::default();
        for (y, end) in [(10., 20.), (30., 140.)] {
            scene.insert_with(&CanvasPos::default(), |offset| {
                let points = Arc::from([10., end].map(|x| Point { x, y, width: 2. }));
                TileStroke::new(StrokeStyle::DEFAULT_PEN, 0, points, offset, 1.)
                    .timed((id == 9 && y == 10.).then_some(InkTime { key: 17, start: 10, end: 20 }))
            });
        }
        Arc::make_mut(&mut document).pages.push(canvas_model::document::Page {
            id, width_mm: 100. / PX_PER_MM, height_mm: 100. / PX_PER_MM, paper: Default::default(), scene,
        });
    }
    let mut replay = Replay::default();
    let hidden = replay.update(Some(17), &document, &InteractionSnapshot::default()).unwrap();
    assert!(!hidden.contains_key(&4));
    assert_eq!(hidden[&9], [(0, 0), (0, 1)]);
    assert_eq!(hidden[&2], [(0, 1)]);
    assert_eq!(replay.paths(1, None)[0].count, 0);
}
