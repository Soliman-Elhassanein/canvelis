use super::*;
use canvas_model::scene::{AffineMap, PointMap, SharedPoints};
use canvas_model::stroke::{Point, StrokeStyle};

fn snapshot(strokes: Vec<TileStroke>) -> ExportSnapshot {
    let mut document = canvas_format::snapshot_of(vec![], vec![], canvas_format::DocumentMeta::infinite_default());
    document.scene = Scene::from_tiles([(CanvasPos::default(), Default::default(), strokes)], vec![]);
    ExportSnapshot { document: document.into(), camera: Camera::default(), viewport: [128., 96.] }
}

#[test]
fn transformed_pressure_peak_reaches_the_frame_and_survives_the_depth_cutoff() {
    let points = SharedPoints::from(Arc::<[Point]>::from([
        Point { x: -8., y: 0., width: 0.001 },
        Point { x: 0., y: 0., width: 4. },
        Point { x: 8., y: 0., width: 0.001 },
    ])).mapped(PointMap::Affine(Box::new(AffineMap {
        linear: [0., -2., 2., 0.], translate: [64., 0.], width_scale: 2.,
    })));
    let style = StrokeStyle { color: 0x80123456, ..StrokeStyle::DEFAULT_PEN };
    let stroke = TileStroke::shared(style, 1, points, [3., 0.], 1., &mut vec![]);
    let light = StrokeStyle { kind: BrushKind::Highlight, ..style };
    let snapshot = snapshot(vec![stroke.clone(), stroke.restyled(light)]);
    for unit in [ExportUnit::Px, ExportUnit::Pt] {
        let out = geometry(&snapshot, ExportRange::Screen, None, None, unit);
        assert_eq!(out.dropped_deep_ink, 0);
        let page = &out.pages[0];
        assert_eq!(page.strokes.iter().map(|r| r.highlighter).collect::<Vec<_>>(), [false, true]);
        for run in &page.strokes {
            assert_eq!(run.color, style.color);
            assert!(f64::from(run.bounds[0]) < page.width);
            assert!(f64::from(run.bounds[2]) > page.width);
        }
    }
}

#[test]
fn coincident_samples_keep_the_first_width_for_export_visibility() {
    let points = [8., 0.001].map(|width| Point { x: 67., y: 0., width });
    let stroke = TileStroke::new(StrokeStyle::DEFAULT_PEN, 1, points.into(), [0.; 2], 1.);
    let snapshot = snapshot(vec![stroke]);
    let info = survey(&snapshot, ExportRange::Screen, None, None, ExportFormat::Svg, u32::MAX);
    assert!(info.has_ink);
    assert_eq!(info.deep_ink_count, 0);
}

#[test]
fn export_work_probe() {
    let dense = std::env::var_os("CANVELIS_EXPORT_PROBE").is_some();
    let count = if dense { 1024 } else { 16 };
    let strokes = (0..count).map(|group| {
        let style = StrokeStyle {
            fill_opacity: 0,
            kind: if group % 4 == 0 { BrushKind::Highlight } else { BrushKind::Pen },
            color: 0x80223344 + group,
            dash: (group % 4 == 1).then(Default::default),
        };
        let points = (0..128).map(|i| Point {
            x: i as f32 - 64., y: (i % 8) as f32 * 0.125,
            width: if group % 4 == 2 { 0.5 + i as f32 / 64. } else { 2. },
        }).collect();
        TileStroke::new(style, group, points, [0., group as f32 * 4.], 1.)
    }).collect();
    let snapshot = snapshot(strokes);
    for range in [ExportRange::Screen, ExportRange::WholeCanvas] {
        for format in [ExportFormat::Png, ExportFormat::Pdf, ExportFormat::Svg] {
            let unit = format.unit();
            let points = count as usize * 128;
            let trials = if dense { 6 } else { 1 };
            for trial in 0..trials {
                let start = std::time::Instant::now();
                let info = survey(&snapshot, range, None, None, format, u32::MAX);
                let survey_time = start.elapsed();
                assert!(info.has_ink && info.deep_ink_count == 0);
                let start = std::time::Instant::now();
                let out = geometry(&snapshot, range, None, None, unit);
                let elapsed = start.elapsed();
                let page = &out.pages[0];
                let visible = page.strokes.len() * 128;
                if range == ExportRange::Screen { assert_eq!(visible, 13 * 128); } else { assert_eq!(visible, points); }
                assert!(page.strokes.windows(2).all(|runs| runs[0].color < runs[1].color));
                if dense {
                    use std::hash::{DefaultHasher, Hash, Hasher};
                    let mesh = &page.mesh;
                    let bytes = 4 * (mesh.vertices.len() + mesh.indices.len() + mesh.outline_points.len() + mesh.outline_counts.len());
                    let mut hash = DefaultHasher::new();
                    mesh.indices.hash(&mut hash);
                    mesh.outline_counts.hash(&mut hash);
                    for value in mesh.vertices.iter().chain(&mesh.outline_points).chain(page.strokes.iter().flat_map(|s| &s.bounds)) {
                        value.to_bits().hash(&mut hash);
                    }
                    let digest = hash.finish();
                    eprintln!("{range:?} {format:?} trial={trial} bounds_points={points} visible_points={visible} mesh_bytes={bytes} digest={digest} survey={survey_time:?} geometry={elapsed:?}");
                }
            }
        }
    }
}
