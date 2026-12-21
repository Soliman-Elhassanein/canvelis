use std::collections::HashMap;
use canvas_model::shape::Mesh;
pub use canvas_model::scene::MinimapStroke;

#[derive(Clone, Debug, PartialEq)]
pub struct InfinitePatternFrame {
    pub coarse_spacing_px: f32,
    pub fine_spacing_px: f32,
    pub fine_alpha: f32,
    pub phase_x_px: f32,
    pub phase_y_px: f32,
}

impl From<canvas_model::paper::InfinitePatternFrame> for InfinitePatternFrame {
    fn from(frame: canvas_model::paper::InfinitePatternFrame) -> Self {
        let canvas_model::paper::InfinitePatternFrame { coarse_spacing_px, fine_spacing_px, fine_alpha, phase_x_px, phase_y_px } = frame;
        Self { coarse_spacing_px, fine_spacing_px, fine_alpha, phase_x_px, phase_y_px }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Transform {
    pub scale: f32,
    pub translate_x: f32,
    pub translate_y: f32,
}

impl From<canvas_render::Transform> for Transform {
    fn from(t: canvas_render::Transform) -> Self {
        Self { scale: t.scale, translate_x: t.translate_x, translate_y: t.translate_y }
    }
}

#[derive(Clone, Debug)]
pub struct VisibleTile {
    pub id: u64,
    pub transform: Transform,
    pub changed_mesh: Option<Mesh>,
    /// How to paint `changed_mesh`, in draw order; sent with it.
    pub changed_styles: Option<Vec<StyleRun>>,
    /// Screen rectangle (left, top, right, bottom) holding all of the tile's ink.
    pub bounds: Vec<f32>,
    pub content_generation: Option<u64>,
    pub cloned_from: Option<u64>,
}

impl From<canvas_render::PlannedTile<canvas_mesh::MeshTile>> for VisibleTile {
    fn from(tile: canvas_render::PlannedTile<canvas_mesh::MeshTile>) -> Self {
        let (changed_mesh, changed_styles) = match tile.content {
            Some(canvas_mesh::MeshTile { mesh, runs }) => (Some(mesh), Some(runs.into_iter().map(StyleRun::from).collect())),
            None => (None, None),
        };
        Self {
            id: tile.id,
            transform: tile.transform.into(),
            changed_mesh,
            changed_styles,
            bounds: tile.bounds.to_vec(),
            content_generation: (tile.content_generation != 0).then_some(tile.content_generation),
            cloned_from: tile.cloned_from,
        }
    }
}

pub(crate) fn drawn(tiles: &[VisibleTile], cache: &mut HashMap<u64, Mesh>) -> Vec<[[f64; 2]; 3]> {
    for tile in tiles {
        if let Some(mesh) = &tile.changed_mesh { cache.insert(tile.id, mesh.clone()); }
    }
    tiles.iter().flat_map(|tile| {
        let t = tile.transform;
        let t = canvas_render::Transform { scale: t.scale, translate_x: t.translate_x, translate_y: t.translate_y };
        canvas_mesh::triangles(&cache[&tile.id], t).collect::<Vec<_>>()
    }).collect()
}

/// A slice of a mesh's indices painted one way. Neighboring pen strokes of one color share a
/// run; every highlighter stroke gets its own, so it can be blended as one layer.
#[derive(Clone, Debug, PartialEq)]
pub struct StyleRun {
    pub color: u32,
    pub is_highlighter: bool,
    pub index_start: u32,
    pub index_count: u32,
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
    /// For a highlighter, the rectangle (left, top, right, bottom) around the run's vertices in
    /// mesh coordinates, to size its blend layer; empty for a pen.
    pub bounds: Vec<f32>,
}

impl From<canvas_mesh::StyleRun> for StyleRun {
    fn from(run: canvas_mesh::StyleRun) -> Self {
        let canvas_mesh::StyleRun {
            color, is_highlighter, index_start, index_count, outline_start, outline_count, outline_point_start, bounds,
        } = run;
        Self { color, is_highlighter, index_start, index_count, outline_start, outline_count, outline_point_start, bounds }
    }
}

#[flutter_rust_bridge::frb(mirror(MinimapStroke))]
pub struct _MinimapStroke {
    /// Flat normalized `(x, y)` pairs in `[0, 1]` relative to the minimap extent.
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    /// Mean stroke width as a fraction of the minimap extent width.
    pub width_norm: f32,
    pub group: u32,
}

/// Every committed stroke of `scene` in draw order, as tile, offset, points and style.
#[cfg(test)]
pub(crate) fn ink(scene: &canvas_model::scene::Scene)
    -> Vec<(usize, [f32; 2], Vec<canvas_model::stroke::Point>, canvas_model::stroke::StrokeStyle)> {
    scene.tiles().iter().enumerate().flat_map(|(id, tile)| tile.strokes.iter()
        .map(move |stroke| (id, stroke.offset, stroke.iter_points().collect(), stroke.style))).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use canvas_model::coords::{BigInt, Camera, CanvasPos};
    use canvas_model::embed::{Embed, EmbedPlace};
    use canvas_model::scene::{EraseMode, Scene, StrokeEdit, TileStroke, MAX_MINIMAP_POINTS};
    use canvas_model::stroke::{BrushKind, Stroke, StrokeStyle};

    fn line(anchor: CanvasPos, length: f32, width: f32) -> Stroke {
        let mut stroke = Stroke::new(anchor, width, 1.0);
        stroke.push(0.0, 0.0, None, 0);
        stroke.push(length, 0.0, None, 10);
        stroke
    }

    #[test]
    fn fixed_seed_generates_ten_thousand_repeatable_strokes() {
        let mut a = Scene::default();
        let mut b = Scene::default();
        a.load_scene(42, 10_000);
        b.load_scene(42, 10_000);
        assert_eq!(a.tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 10_000);
        assert_eq!(a.tiles().len(), b.tiles().len());
        for (a, b) in a.tiles().iter().zip(b.tiles()) {
            assert_eq!(a.origin, b.origin);
            assert_eq!(a.bounds, b.bounds);
            for (a, b) in a.strokes.iter().zip(&b.strokes) {
                assert_eq!(a.points(), b.points());
                assert_eq!(a.offset, b.offset);
            }
        }
    }

    const RED: StrokeStyle = StrokeStyle { kind: BrushKind::Pen, color: 0xFFD9_3025 };
    const BLUE: StrokeStyle = StrokeStyle { kind: BrushKind::Pen, color: 0xFF1E_64E8 };
    const MARKER: StrokeStyle = StrokeStyle { kind: BrushKind::Highlight, color: 0xFFF5_C518 };

    #[test]
    fn erase_pieces_and_undo_keep_the_stroke_style() {
        let mut scene = Scene::default();
        scene.add(line(CanvasPos::default(), 100.0, 4.0).styled(MARKER));
        let mut changes = Vec::new();
        scene.erase(&Camera::default(), [1000.0, 800.0], [[550.0, 300.0], [550.0, 500.0]], 8.0,
            EraseMode::Part, &mut changes);
        let pieces = ink(&scene);
        assert_eq!(pieces.len(), 2);
        assert!(pieces.iter().all(|piece| piece.3 == MARKER));
        for change in changes.iter().rev() { scene.apply(change, false); }
        assert_eq!(ink(&scene).iter().map(|s| s.3).collect::<Vec<_>>(), [MARKER]);
        for change in &changes { scene.apply(change, true); }
        assert_eq!(ink(&scene), pieces);
        let reopened = ink(&scene.reloaded());
        assert_eq!(reopened, pieces);
    }

    const VIEW: [f64; 2] = [1000.0, 800.0];

    fn three_lines() -> Scene {
        let mut scene = Scene::default();
        for y in [0.0, 50.0, 100.0] { scene.add(line(CanvasPos::default().shifted([0.0, y]), 100.0, 4.0)); }
        scene
    }

    #[test]
    fn insert_matches_add_and_edits_undo_to_the_same_snapshot() {
        let added = three_lines();
        let mut inserted = Scene::default();
        for y in [0.0, 50.0, 100.0] {
            let stroke = line(CanvasPos::default().shifted([0.0, y]), 100.0, 4.0);
            let (anchor, style) = (stroke.anchor.clone(), stroke.style);
            let group = inserted.new_group();
            inserted.insert(&anchor, style, group, stroke.px_per_unit() as f32, stroke.into_points());
        }
        assert_eq!(ink(&inserted), ink(&added));

        let mut scene = three_lines();
        let before = ink(&scene);
        let camera = Camera::default();
        let all = [(0, 0), (0, 1), (0, 2)];
        let recolor = scene.edit(&camera, VIEW, &all, [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(s.restyled(MARKER))
        });
        let moved = scene.edit(&camera, VIEW, &all[..1], [0.0; 2], |s, _, _| {
            StrokeEdit::Replace(TileStroke::new(s.style, s.group, s.points().clone(), [s.offset[0] + 7.0, s.offset[1]], s.drawn_zoom))
        });
        let deleted = scene.edit(&camera, VIEW, &all[1..], [0.0; 2], |_, _, _| StrokeEdit::Delete);
        let kept = scene.edit(&camera, VIEW, &all[..1], [0.0; 2], |_, _, _| StrokeEdit::Keep);
        assert!(kept.is_empty());
        let after = ink(&scene);
        assert_eq!(after.len(), 1);
        assert_eq!(after[0].1[0], before[0].1[0] + 7.0);
        assert_eq!(after[0].3, MARKER);
        for changes in [&deleted, &moved, &recolor] {
            for change in changes.iter().rev() { scene.apply(change, false); }
        }
        assert_eq!(ink(&scene), before);
    }

    #[test]
    fn select_pick_and_bounds_on_screen() {
        let scene = three_lines();
        let camera = Camera::default();
        let around_middle = [[480.0, 430.0], [620.0, 430.0], [620.0, 470.0], [480.0, 470.0]];
        assert_eq!(scene.select(&camera, VIEW, &around_middle), [(0, 1)]);
        let left_half = [[480.0, 380.0], [552.0, 380.0], [552.0, 520.0], [480.0, 520.0]];
        assert_eq!(scene.select(&camera, VIEW, &left_half).len(), 3, "both ends are 2 points; one inside is half");
        assert_eq!(scene.pick_at(&camera, VIEW, [550.0, 503.0], 8.0), Some((0, 2)));
        assert_eq!(scene.pick_at(&camera, VIEW, [550.0, 525.0], 8.0), None);
        let b = scene.screen_bounds(&camera, VIEW, &[(0, 0), (0, 2)]);
        assert_eq!(b, [498.0, 398.0, 602.0, 502.0]);
    }

    fn pinned_image(id: u32, origin: CanvasPos, size: [f64; 2]) -> Embed {
        Embed {
            id,
            name: canvas_model::embed::image_name("", id),
            content: canvas_model::embed::EmbedContent::Image { asset_id: id },
            place: EmbedPlace::Pinned { origin, size },
            damaged: false,
        }
    }

    #[test]
    fn image_alone_sets_exact_fit_and_zoom_range() {
        for level in [0, 4, 21] {
            let origin = CanvasPos {
                level,
                cell: [BigInt::from(1) << 350usize, (-10).into()],
                offset: [0.125, 0.75],
            };
            let mut scene = Scene::default();
            scene.embeds.push(pinned_image(1, origin.clone(), [48.0, 24.0]));
            assert!(scene.has_ink());
            assert_eq!(scene.nearest_ink_frame(0), Some((origin.clone(), level)));
            assert_eq!(scene.content_bounds(&origin, level, 2.0), Some([0.0, 0.0, 96.0, 48.0]));
            assert_eq!(scene.fit_bounds(&Camera::default()), Some((origin.clone(), level, [0.0, 0.0, 48.0, 24.0])));
            let (lo, hi) = scene.element_zoom_bounds_log10().unwrap();
            assert_eq!(lo, hi);
            assert!((lo - level as f64 * 16.0 * std::f64::consts::LOG10_2).abs() < 1e-10);
            let camera = Camera { pos: origin.shifted([-0.25, 0.5]), view_level: level, zoom: 2.0 };
            let visible = scene.visible_embeds(&camera, [100.0; 2]);
            assert_eq!(visible[0].1, [50.5, 49.0, 96.0, 48.0]);
        }
    }

    #[test]
    fn frame_culls_without_removing_images() {
        let mut scene = Scene::default();
        let origin = CanvasPos::default();
        scene.embeds.push(pinned_image(1, origin.clone(), [0.9, 0.5]));
        scene.embeds.push(pinned_image(2, origin.shifted([51.0, 0.0]), [10.0; 2]));
        scene.embeds.push(pinned_image(3, origin.shifted([-51.0, 0.0]), [2.0; 2]));
        scene.embeds.push(pinned_image(4, origin, [0.1, 1.0]));
        let ids: Vec<_> = scene.visible_embeds(&Camera::default(), [100.0; 2])
            .iter().map(|(embed, _)| embed.id).collect();
        assert_eq!(ids, [3, 4]);
        assert_eq!(scene.embeds.len(), 4);
    }

    #[test]
    fn normal_zoom_checks_image_level_size_and_far_edge() {
        let mut scene = Scene::default();
        scene.embeds.push(pinned_image(1, CanvasPos::default(), [0.25, 0.1]));
        assert!(!scene.has_ink_beyond_normal_zoom(None, 0.1));
        for (level, x, side) in [(0, 0.0, 0.24), (0, 59999.0, 2.0), (4, 0.0, 100.0)] {
            let origin = CanvasPos { level, ..CanvasPos::default() }.shifted([x, 0.0]);
            scene.embeds[0] = pinned_image(1, origin, [side; 2]);
            assert!(scene.has_ink_beyond_normal_zoom(None, 0.1));
        }
    }

    #[test]
    fn minimap_reserves_complete_image_outlines_before_sampling_ink() {
        let mut scene = Scene::default();
        let origin = CanvasPos::default();
        let extent = [0.0, 0.0, 100.0, 100.0];
        scene.embeds.push(pinned_image(1, origin.clone(), [50.0, 25.0]));
        scene.embeds.push(pinned_image(2, origin.shifted([101.0, 0.0]), [10.0; 2]));
        let outlines = scene.minimap_strokes(&origin, 0, 1.0, extent, 5);
        assert_eq!(outlines.len(), 1);
        assert_eq!(outlines[0].color, 0xff808080);
        assert_eq!(outlines[0].points, [0.0, 0.0, 0.5, 0.0, 0.5, 0.25, 0.0, 0.25, 0.0, 0.0]);
        scene.embeds.push(pinned_image(3, origin.shifted([90.0, 90.0]), [20.0; 2]));
        scene.add(line(origin.clone(), 30.0, 2.0).styled(RED));
        let mixed = scene.minimap_strokes(&origin, 0, 1.0, extent, 12);
        assert_eq!(mixed.len(), 3);
        assert_eq!(mixed[0], outlines[0]);
        assert_eq!(mixed[1].points.len(), 10);
        assert_eq!(mixed[2].color, RED.color);
        assert_eq!(scene.minimap_strokes(&origin, 0, 1.0, extent, 10), mixed[..2]);
    }

    #[test]
    fn minimap_bounds_colors_deep_zoom_safety_and_10k_cap() {
        let mut empty = Scene::default();
        assert!(!empty.has_ink());
        assert!(empty.content_bounds(&CanvasPos::default(), 0, 1.0).is_none());
        assert!(empty.fit_bounds(&Camera::default()).is_none());
        assert!(empty.minimap_strokes(&CanvasPos::default(), 0, 1.0, [0.0, 0.0, 100.0, 100.0], MAX_MINIMAP_POINTS).is_empty());

        let mut colored = Scene::default();
        let mut l_shape = Stroke::new(CanvasPos::default().shifted([10.0, 20.0]), 4.0, 1.0);
        l_shape.push(0.0, 0.0, None, 0);
        l_shape.push(40.0, 0.0, None, 10);
        l_shape.push(40.0, 40.0, None, 20);
        colored.add(l_shape.styled(RED));
        colored.add(line(CanvasPos::default().shifted([50.0, 60.0]), 20.0, 8.0).styled(MARKER));
        assert!(colored.has_ink());
        let (_, _, bounds) = colored.fit_bounds(&Camera::default()).unwrap();
        assert!(bounds[0] < bounds[2] && bounds[1] < bounds[3]);
        let strokes = colored.minimap_strokes(&CanvasPos::default(), 0, 1.0, [0.0, 0.0, 100.0, 100.0], MAX_MINIMAP_POINTS);
        assert_eq!(strokes.len(), 2);
        assert_eq!(strokes[0].color, RED.color);
        assert!(!strokes[0].is_highlighter);
        assert_eq!(strokes[0].points.len(), 6, "L-shape keeps start, corner, and end");
        assert!((strokes[0].width_norm - 0.04).abs() < 1e-4);
        assert_eq!(strokes[1].color, MARKER.color);
        assert!(strokes[1].is_highlighter);

        let zoomed_out_ref_zoom = canvas_model::coords::LEVEL_SCALE / 1.5;
        let scaled = colored.minimap_strokes(
            &CanvasPos::default(),
            -1,
            zoomed_out_ref_zoom,
            [0.0, 0.0, 100.0 / 1.5, 100.0 / 1.5],
            MAX_MINIMAP_POINTS,
        );
        assert_eq!(scaled.len(), 2);
        assert!((scaled[0].points[2] - 0.5).abs() < 1e-4, "corner x keeps 0.5 at -1.5x zoom");

        let mut deep_origin = CanvasPos::default();
        deep_origin.refine(200);
        colored.add(line(deep_origin, 10.0, 2.0).styled(BLUE));
        assert!(colored.content_bounds(&CanvasPos::default(), 0, 1.0).unwrap().iter().all(|v| v.is_finite()));
        assert!(!colored.minimap_strokes(&CanvasPos::default(), 0, 1.0, [0.0, 0.0, 100.0, 100.0], MAX_MINIMAP_POINTS).is_empty());

        empty.load_scene(9, 10_000);
        let started = std::time::Instant::now();
        let dense = empty.minimap_strokes(&CanvasPos::default(), 0, 1.0, [-600.0, -500.0, 600.0, 500.0], MAX_MINIMAP_POINTS);
        let total_pts: usize = dense.iter().map(|s| s.points.len() / 2).sum();
        assert!(total_pts <= MAX_MINIMAP_POINTS);
        assert!(!dense.is_empty());
        assert!(started.elapsed() < std::time::Duration::from_millis(50));
    }

    #[test]
    fn overflow_and_normal_zoom_bounds_check_scene_ink() {
        let w = 210.0 * canvas_model::paper::PX_PER_MM;
        let h = 297.0 * canvas_model::paper::PX_PER_MM;
        let mut scene = Scene::default();
        assert!(!scene.has_overflow_beyond_rect(w, h));
        scene.add(line(CanvasPos::default().shifted([20.0, 20.0]), 50.0, 2.0));
        assert!(!scene.has_overflow_beyond_rect(w, h));
        assert!(!scene.has_ink_beyond_normal_zoom(Some([w, h]), 0.10));

        scene.add(line(CanvasPos::default().shifted([w - 10.0, 50.0]), 60.0, 2.0));
        assert!(scene.has_overflow_beyond_rect(w, h));
        assert!(!scene.has_ink_beyond_normal_zoom(Some([w, h]), 0.10));

        scene.add(line(CanvasPos::default().shifted([40.0, 40.0]), 0.2, 0.02));
        assert!(scene.has_ink_beyond_normal_zoom(Some([w, h]), 0.10));

        let mut deep_scene = Scene::default();
        let mut deep_pos = CanvasPos::default();
        deep_pos.refine(2);
        deep_scene.add(line(deep_pos, 10.0, 2.0));
        assert!(deep_scene.has_ink_beyond_normal_zoom(None, 0.10));
    }
}
