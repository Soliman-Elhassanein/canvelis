use canvas_format::{parse, serialize, snapshot_of, DocumentMeta, DocumentStroke, DocumentTile};
use canvas_model::dash::Dash;
use canvas_model::stroke::{Point, StrokeStyle};

#[test]
fn old_writer_bytes_are_preserved() {
    for version in [6, 7, 9, 10, 11, 12, 13, 14, 15, 16, 17] {
        let path = format!("{}/tests/fixtures/v{version}.cnvl", env!("CARGO_MANIFEST_DIR"));
        let bytes = std::fs::read(path).unwrap();
        let old = parse(&bytes).unwrap();
        let snapshot = snapshot_of(old.tiles, old.bookmarks, old.meta);
        assert_eq!(serialize(&snapshot, &old.camera, &old.canvas_id).unwrap(), bytes, "format {version}");
    }
}

#[test]
fn dashed_pieces_reopen_and_nonfinite_values_and_invalid_indices_fail() {
    let dash = Dash { phase: 1.5, solid_from: Some(2), fitted: true };
    let points = [0.0, 60.0, 120.0].map(|x| Point { x, y: 0.0, width: 2.0 });
    let stroke = DocumentStroke {
        sample_offsets: None, time: None,
        style: StrokeStyle { dash: Some(dash), ..StrokeStyle::DEFAULT_PEN },
        group: 51, offset: [0.0; 2], drawn_zoom: 1.0, points: points.into(),
    };
    let tile = DocumentTile { origin: Default::default(), order: Default::default(), strokes: vec![stroke] };
    let snapshot = snapshot_of(vec![tile], vec![], DocumentMeta::infinite_default());
    let bytes = serialize(&snapshot, &Default::default(), &[5; 16]).unwrap();
    assert_eq!(bytes[4], 18);
    let parsed = parse(&bytes).unwrap();
    let stored = &parsed.tiles[0].strokes[0];
    assert_eq!((stored.group, stored.style.dash), (51, Some(dash)));
    assert_eq!(&*stored.points, &points);
    let at = bytes.windows(8).position(|w| w == 6.0_f64.to_le_bytes()).unwrap();
    for (offset, value) in [(0, f64::INFINITY), (8, f64::NAN)] {
        let mut bad = bytes.clone();
        bad[at + offset..at + offset + 8].copy_from_slice(&value.to_le_bytes());
        assert!(parse(&bad).is_err());
    }
    let mut bad = bytes.clone();
    bad[at + 18] = 3;
    assert!(parse(&bad).is_err());
    let mut bad = bytes.clone();
    bad[at - 5..at - 1].copy_from_slice(&0_f32.to_le_bytes());
    assert!(parse(&bad).is_err());
    assert!(parse(&bytes[..at + 16]).is_err());
    for (offset, value) in [(0, 6.0_f64.next_up()), (0, 1e-30), (8, -1.0), (8, 12.0), (8, 12.0_f64.next_up()), (8, f64::MAX)] {
        let mut shifted = bytes.clone();
        shifted[at + offset..at + offset + 8].copy_from_slice(&value.to_le_bytes());
        let loaded = parse(&shifted).unwrap();
        assert!((0.0..6.0).contains(&loaded.tiles[0].strokes[0].style.dash.unwrap().phase));
    }
}

fn line(width: f32, length: f32, phase: f64) -> DocumentStroke {
    let dash = Dash { phase, ..Dash::default() };
    DocumentStroke {
        sample_offsets: None, time: None,
        style: StrokeStyle { dash: Some(dash), ..StrokeStyle::DEFAULT_PEN },
        group: 0, offset: [0.; 2], drawn_zoom: 1.,
        points: [0., length].map(|x| Point { x, y: 0., width }).into(),
    }
}

fn round_trip(strokes: Vec<DocumentStroke>) -> Vec<DocumentStroke> {
    let tile = DocumentTile { origin: Default::default(), order: Default::default(), strokes };
    let snapshot = snapshot_of(vec![tile], vec![], DocumentMeta::infinite_default());
    let bytes = serialize(&snapshot, &Default::default(), &[5; 16]).unwrap();
    assert_eq!(bytes[4], 18);
    parse(&bytes).unwrap().tiles.remove(0).strokes
}

#[test]
fn thousands_of_dashed_lines_can_always_be_saved() {
    let strokes = vec![line(3., 1008., 0.); 4700];
    assert_eq!(round_trip(strokes).len(), 4700);
}

#[test]
fn an_overlong_line_round_trips_with_both_ends_visible() {
    let original = line(1e-30, 1e20, 4.);
    let reopened = round_trip(vec![original.clone()]).remove(0);
    for stroke in [original, reopened] {
        let mut runs = 0;
        stroke.style.dash.unwrap().runs(&stroke.points, |run| {
            assert_eq!(run, &*stroke.points);
            runs += 1;
        });
        assert_eq!(runs, 1);
    }
}

fn spans(stroke: &DocumentStroke) -> Vec<f64> {
    let mut result = Vec::new();
    stroke.style.dash.unwrap().runs(&stroke.points, |run| {
        result.extend(run.iter().map(|p| f64::from(p.x) / f64::from(p.width)));
    });
    result
}

#[test]
fn phase_round_trips_at_extreme_widths_after_erase_and_scale() {
    use canvas_model::scene::{AffineMap, EraseMode, Scene};
    let mut strokes = Vec::new();
    for width in [1e-35, 1e-17, 0.1, 1., 3., 17., 1e20, 1e35] {
        for phase in [-1e-30, 0., 1.2345, 3., 5.8, 6.0_f64.next_down(), 6., 6.0_f64.next_up()] {
            strokes.push(line(width, width * 23., phase));
        }
    }
    for scale in [0.5, 1.1, 5., 120.] {
        let mut scene = Scene::default();
        let original = line(2., 100., 0.);
        scene.insert(&Default::default(), original.style, 0, 1., original.points);
        let mut changes = Vec::new();
        scene.erase(&Default::default(), [400.; 2], [[227., 200.]; 2], 1.1, EraseMode::Part, &mut changes);
        assert_eq!(scene.tiles()[0].strokes.len(), 2);
        scene.transform_affine(&Default::default(), [400.; 2], &[(0, 1)], [200.; 2],
            AffineMap { linear: [scale, 0., 0., scale], translate: [0.; 2], width_scale: scale });
        let piece = &scene.tiles()[0].strokes[1];
        assert!(piece.style.dash.unwrap().fitted);
        strokes.push(DocumentStroke {
            sample_offsets: None, time: piece.time,
            style: piece.style, group: piece.group, offset: piece.offset, drawn_zoom: piece.drawn_zoom,
            points: piece.points().clone(),
        });
    }
    for (before, after) in strokes.iter().zip(round_trip(strokes.clone())) {
        let (a, b) = (spans(before), spans(&after));
        assert_eq!(a.len(), b.len());
        assert!(a.iter().zip(b).all(|(x, y)| (x - y).abs() < 1e-5));
    }
}
