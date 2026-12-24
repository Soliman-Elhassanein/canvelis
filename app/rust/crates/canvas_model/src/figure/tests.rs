use super::*;

fn at(degrees: f64) -> Spot { beyond([0.0; 2], degrees.to_radians(), 200.0) }

#[test]
fn a_line_snaps_to_level_and_upright_within_three_degrees_only() {
    for quarter in [0.0, 90.0, 180.0, 270.0] {
        for (off, snaps) in [(-2.9, true), (2.9, true), (-3.2, false), (3.2, false), (45.0, false)] {
            let to = at(quarter + off);
            let Figure::Line(a, b) = ShapeKind::Line.between([0.0; 2], to, false) else { panic!() };
            assert_eq!(a, [0.0; 2]);
            if snaps {
                assert!(b[0] == 0.0 || b[1] == 0.0, "{quarter} {off}: {b:?}");
                assert!((apart(a, b) - 200.0).abs() < 1e-9 && apart(b, to) < 11.0, "{quarter} {off}: {b:?}");
            } else {
                assert_eq!(b, to);
            }
        }
    }
}

#[test]
fn shift_turns_lines_and_arrows_in_steps_of_fifteen_degrees() {
    for degrees in 0..360 {
        let to = at(f64::from(degrees) + 0.3);
        let Figure::Arrow(_, b) = ShapeKind::Arrow.between([0.0; 2], to, true) else { panic!() };
        let angle = b[1].atan2(b[0]).to_degrees();
        let steps = angle / 15.0;
        assert!((steps - steps.round()).abs() < 1e-9 && apart(b, to) < 200.0 * 7.6_f64.to_radians(), "{degrees}: {angle}");
    }
}

#[test]
fn boxes_and_ellipses_become_even_within_five_percent_or_with_shift() {
    let sides = |kind: ShapeKind, to: Spot, exact: bool| match kind.between([10.0, 20.0], to, exact) {
        Figure::Polygon(corners) => [corners[2][0] - 10.0, corners[2][1] - 20.0],
        Figure::Ellipse { center, radii, .. } => [0, 1].map(|axis| (center[axis] - [10.0, 20.0][axis]).signum() * radii[axis] * 2.0),
        other => panic!("{other:?}"),
    };
    for kind in [ShapeKind::Rectangle, ShapeKind::Ellipse] {
        for (to, exact, want) in [
            ([110.0, 116.0], false, [100.0, 100.0]),
            ([110.0, 114.0], false, [100.0, 94.0]),
            ([-90.0, 116.0], false, [-100.0, 100.0]),
            ([110.0, 60.0], true, [100.0, 100.0]),
            ([-10.0, -180.0], true, [-200.0, -200.0]),
        ] {
            assert_eq!(sides(kind, to, exact), want, "{kind:?} to {to:?} with shift {exact}");
        }
    }
}
