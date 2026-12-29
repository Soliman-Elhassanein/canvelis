use canvas_model::figure::Figure;
use canvas_model::shape::{GrowingMesh, Mesh};
use canvas_model::stroke::{BrushKind, PenKind, Point, Stroke, StrokeStyle};

const FRAME_US: u64 = 16_667;

fn bits(mesh: &Mesh) -> (Vec<u32>, &[u32], Vec<u32>, &[u32]) {
    let of = |values: &[f32]| values.iter().map(|v| v.to_bits()).collect();
    (of(&mesh.vertices), &mesh.indices, of(&mesh.outline_points), &mesh.outline_counts)
}

fn assert_exact(stroke: &Stroke, live: &mut GrowingMesh, prediction: Option<u64>, at: &str) {
    let mut exact = Mesh::default();
    stroke.mesh(&mut exact, prediction);
    assert!(bits(stroke.live_mesh(live, prediction)) == bits(&exact), "live ink differs from a fresh build: {at}");
}

fn noise(i: u32) -> f32 {
    let mut x = i.wrapping_mul(2_654_435_761) ^ 0x9e37_79b9;
    x ^= x >> 15;
    x = x.wrapping_mul(2_246_822_519);
    x ^= x >> 13;
    (x % 10_000) as f32 / 10_000.0
}

fn write(stroke: &mut Stroke, live: &mut GrowingMesh, seed: u32, samples: u32, prediction: Option<u64>, at: &str) {
    let (mut x, mut y, mut angle) = (0.0_f32, 0.0_f32, 0.0_f32);
    for i in 0..samples {
        let n = |k: u32| noise(seed * 100_003 + i * 5 + k);
        if i % 19 < 16 {
            angle += if i % 13 == 0 { 1.6 + 1.5 * n(0) } else { (n(1) - 0.5) * 0.7 };
            let step = if i % 97 < 30 { 0.15 } else { 1.0 + 5.0 * n(2) };
            x += angle.cos() * step;
            y += angle.sin() * step;
        }
        let pressure = (i % 7 != 0).then_some(0.2 + 0.8 * n(3));
        stroke.push(x, y, pressure, u64::from(i) * 8_333);
        if n(4) < 0.7 {
            assert_exact(stroke, live, prediction, &format!("{at}, sample {i}"));
        }
    }
}

#[test]
fn growing_ink_is_the_fresh_build_for_every_pen_smoothing_and_prediction() {
    let mut live = GrowingMesh::default();
    let mut seed = 0;
    for kind in [PenKind::Pressure, PenKind::Fountain, PenKind::Ballpoint, PenKind::Dashed] {
        for smoothing in [0, 4, 8] {
            for prediction in [None, Some(FRAME_US)] {
                seed += 1;
                let mut stroke = Stroke::new(Default::default(), 3.0, 1.0).smoothed(smoothing).with_pen(kind);
                let at = format!("{kind:?}, smoothing {smoothing}, prediction {prediction:?}");
                write(&mut stroke, &mut live, seed, 500, prediction, &at);
                stroke.finish();
                assert_exact(&stroke, &mut live, prediction, &format!("{at}, lifted"));
            }
        }
    }
    let style = StrokeStyle { kind: BrushKind::Highlight, ..StrokeStyle::DEFAULT_PEN };
    write(&mut Stroke::new(Default::default(), 20.0, 1.0).styled(style), &mut live, 99, 500, None, "highlighter");
}

#[test]
fn growing_ink_follows_replaced_shortened_and_restarted_strokes() {
    let mut live = GrowingMesh::default();
    let mut stroke = Stroke::new(Default::default(), 3.0, 1.0);
    write(&mut stroke, &mut live, 7, 300, None, "before");
    let long = stroke.clone();
    for figure in [None, Some(Figure::Arrow([0.0; 2], [105.0, 0.0])), Some(Figure::Arrow([0.0; 2], [20.0, 60.0])), None] {
        stroke.redraw(figure.as_ref());
        assert_exact(&stroke, &mut live, None, "redrawn as a figure");
    }
    assert_exact(&long, &mut live, Some(FRAME_US), "the first stroke again");
    let mut short = Stroke::new(Default::default(), 3.0, 1.0);
    for (i, p) in long.points().iter().take(120).enumerate() {
        short.push(p.x, p.y, Some(p.width / 3.0), i as u64 * 8_333);
    }
    assert_exact(&short, &mut live, None, "a shorter stroke with the same start");
    assert_exact(&long, &mut live, None, "the longer stroke");
    assert_exact(&Stroke::new(Default::default(), 3.0, 1.0), &mut live, None, "no points");
    let mut dot = Stroke::new(Default::default(), 3.0, 1.0);
    for (x, width) in [(0.0, 1.0), (-0.0, 0.5), (0.0, 0.25), (4.0, 1.0), (4.0, 0.5), (9.0, 1.0)] {
        dot.push(x, 0.0, Some(width), 0);
        assert_exact(&dot, &mut live, None, "points that share a place");
    }
}

#[test]
fn a_replaced_end_that_shared_its_place_leaves_no_trace() {
    let line: Vec<Point> = (0..6).map(|i| Point { x: i as f32 * 5.0, y: (i % 2) as f32, width: 2.0 }).collect();
    let end = line[5];
    let mut live = GrowingMesh::default();
    for tip in [None, Some(Point { width: 9.0, ..end }), Some(Point { x: 30.0, y: 4.0, width: 2.0 }), None] {
        let mut exact = Mesh::default();
        exact.append_points(&line.iter().copied().chain(tip).collect::<Vec<_>>(), [0.0; 2]);
        assert!(bits(live.follow(&line, line.len(), tip, None)) == bits(&exact), "tip {tip:?}");
    }
}
