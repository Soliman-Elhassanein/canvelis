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
