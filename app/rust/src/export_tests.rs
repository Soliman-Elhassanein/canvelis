use std::collections::HashMap;

use canvas_export::{geometry, survey, ExportSnapshot, EXPORT_DESK_COLOR, MAX_PAGE_PT, WHOLE_CANVAS_MARGIN_PX};
use canvas_format::DocumentMeta;
use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::embed::{Embed, EmbedContent};
use canvas_model::paper::{PaperPattern, SpaceKind, PAGE_GAP_PX};

use crate::api::{CoverSpecOut, NewCanvasConfig, PaperSpecOut, Tool};
use crate::export::*;
use crate::frames::Canvas;

const VIEW: [f64; 2] = [1000.0, 800.0];

fn draw(core: &mut Canvas, id: u64, points: &[[f64; 2]]) {
    core.pointer_down(id, points[0][0], points[0][1], None, 0);
    for (i, p) in points.iter().enumerate().skip(1) {
        core.pointer_move(id, p[0], p[1], None, i as u64 * 4_000);
    }
    core.pointer_up(id, points.len() as u64 * 4_000);
}

fn pen(core: &mut Canvas, color: u32) { core.set_pen_style(color, 3.0); }

fn grow(boxes: &mut HashMap<u32, [f64; 4]>, color: u32, x: f64, y: f64) {
    let b = boxes.entry(color).or_insert([f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY]);
    *b = [b[0].min(x), b[1].min(y), b[2].max(x), b[3].max(y)];
}

fn clamp(b: [f64; 4], size: [f64; 2]) -> [f64; 4] {
    [b[0].clamp(0.0, size[0]), b[1].clamp(0.0, size[1]), b[2].clamp(0.0, size[0]), b[3].clamp(0.0, size[1])]
}

fn screen_boxes(core: &mut Canvas) -> HashMap<u32, [f64; 4]> {
    core.invalidate_tiles();
    let frame = core.frame(VIEW[0], VIEW[1], 16_667);
    let mut boxes = HashMap::new();
    for tile in frame.tiles.iter().chain(frame.pages.iter().flat_map(|p| p.tiles.iter())) {
        let (mesh, runs) = (tile.changed_mesh.as_ref().unwrap(), tile.changed_styles.as_ref().unwrap());
        let t = tile.transform;
        for run in runs {
            for &i in &mesh.indices[run.index_start as usize..(run.index_start + run.index_count) as usize] {
                let v = [mesh.vertices[i as usize * 2], mesh.vertices[i as usize * 2 + 1]];
                grow(&mut boxes, run.color, f64::from(v[0] * t.scale + t.translate_x),
                    f64::from(v[1] * t.scale + t.translate_y));
            }
        }
    }
    boxes.into_iter().map(|(c, b)| (c, clamp(b, VIEW))).collect()
}

fn page_boxes(page: &ExportPage) -> HashMap<u32, [f64; 4]> {
    let mut boxes = HashMap::new();
    for run in &page.strokes {
        for &i in &page.mesh.indices[run.index_start as usize..(run.index_start + run.index_count) as usize] {
            grow(&mut boxes, run.color, f64::from(page.mesh.vertices[i as usize * 2]),
                f64::from(page.mesh.vertices[i as usize * 2 + 1]));
        }
    }
    boxes.into_iter().map(|(c, b)| (c, clamp(b, [page.width, page.height]))).collect()
}

fn snapshot(core: &Canvas) -> ExportSnapshotHandle { core.export_snapshot(VIEW[0], VIEW[1]) }

fn assert_placed_like_screen(core: &mut Canvas) -> Vec<u32> {
    let screen = screen_boxes(core);
    let handle = snapshot(core);
    for unit in [ExportUnit::Px, ExportUnit::Pt] {
        let g = export_geometry_of(&handle, ExportRange::Screen, None, None, unit);
        let k = g.unit_per_px;
        let page = &g.pages[0];
        assert_eq!([page.width, page.height], [VIEW[0] * k, VIEW[1] * k]);
        let exported = page_boxes(page);
        assert_eq!(exported.keys().collect::<std::collections::BTreeSet<_>>(),
            screen.keys().collect::<std::collections::BTreeSet<_>>(), "{unit:?}");
        for (color, b) in &screen {
            let e = exported[color];
            for axis in 0..4 {
                assert!((e[axis] - b[axis] * k).abs() <= 0.1, "{unit:?} {color:x}: {e:?} vs {b:?}");
            }
        }
    }
    let mut colors: Vec<u32> = screen.into_keys().collect();
    colors.sort_unstable();
    colors
}

fn pinned_image(id: u32, at: [f64; 2], size: [f64; 2]) -> Embed {
    Embed {
        id,
        name: format!("Image {id}"),
        content: EmbedContent::Image { asset_id: id },
        place: canvas_model::embed::EmbedPlace::Pinned {
            origin: CanvasPos::default().shifted(at),
            size,
            window: 340.0,
        },
        order: canvas_model::order::OrderKey::default(),
        damaged: false,
    }
}

#[test]
fn page_export_keeps_pinned_order_and_sheet_clip_and_counts_all_floating_states() {
    use canvas_model::embed::{EmbedPlace, FloatingState};
    let core = pages_core(2);
    let mut document = std::sync::Arc::unwrap_or_clone(core.snapshot());
    document.pages[0].scene.embeds = vec![
        pinned_image(2, [-16.0, 20.0], [64.0, 48.0]),
        pinned_image(1, [10.0, 30.0], [64.0, 48.0]),
        pinned_image(3, [20.0, 40.0], [0.001, 0.001]),
    ];
    for (id, state) in (4..).zip([FloatingState::Open, FloatingState::Minimized, FloatingState::Closed]) {
        let mut embed = pinned_image(id, [0.0; 2], [1.0; 2]);
        embed.place = EmbedPlace::Floating { rect: [10.0, 10.0, 1.0, 1.0], window: 340.0, state };
        document.floating_embeds.push(embed);
    }
    let snapshot = ExportSnapshot { document: document.into(), camera: core.view.camera.clone(), viewport: VIEW };
    let out = geometry(&snapshot, ExportRange::AllPages, None, None, ExportUnit::Px);
    let embeds = &out.pages[0].embeds;
    assert_eq!(embeds.iter().map(|e| e.asset_id).collect::<Vec<_>>(), [2, 1, 3]);
    assert_eq!(embeds[0].sheet, Some(0));
    assert!(embeds[0].overflow && !embeds[1].overflow);
    for (actual, expected) in [embeds[0].left, embeds[0].top, embeds[0].right, embeds[0].bottom]
        .into_iter().zip([-16.0, 20.0, 48.0, 68.0]) {
        assert!((actual - expected).abs() < 0.001);
    }
    assert!(out.pages[1].embeds.is_empty());
    assert_eq!(out.dropped_deep_ink, 0);
    let first = survey(&snapshot, ExportRange::PageRange, Some(1), Some(1), ExportFormat::Pdf, u32::MAX);
    assert!(first.has_ink && first.has_deep_embed);
    assert_eq!((first.deep_ink_count, first.floating_left_out), (1, 3));
    let second = survey(&snapshot, ExportRange::PageRange, Some(2), Some(2), ExportFormat::Svg, u32::MAX);
    assert!(!second.has_ink && !second.has_deep_embed);
    assert_eq!((second.deep_ink_count, second.floating_left_out), (0, 3));
    let copy = survey(&snapshot, ExportRange::WholeCanvas, None, None, ExportFormat::Canvelis, u32::MAX);
    assert!(copy.has_ink);
    assert_eq!(copy.floating_left_out, 0);
}

#[test]
fn whole_infinite_canvas_frames_a_pinned_image_outside_the_saved_view() {
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds.push(pinned_image(1, [5000.0, 5000.0], [64.0, 48.0]));
    let document = canvas_format::snapshot_of(vec![], vec![], meta).into();
    let snapshot = ExportSnapshot { document, camera: Camera::default(), viewport: VIEW };
    let screen = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
    assert!(screen.pages[0].embeds.is_empty());
    let whole = geometry(&snapshot, ExportRange::WholeCanvas, None, None, ExportUnit::Px);
    let page = &whole.pages[0];
    let [image] = page.embeds.as_slice() else { panic!("expected one exported image"); };
    assert!(image.left > 0.0 && image.top > 0.0 && image.right < page.width && image.bottom < page.height);
    assert!(((image.right - image.left) / (image.bottom - image.top) - 4.0 / 3.0).abs() < 1e-8);
}

#[test]
fn strokes_two_levels_apart_land_where_the_screen_shows_them() {
    let mut core = Canvas::default();
    core.frame(VIEW[0], VIEW[1], 16_667);
    let [a, b, c] = [0xFF10_0000_u32, 0xFF00_2000, 0xFF00_0030];
    pen(&mut core, a);
    draw(&mut core, 1, &[[300.0, 400.0], [500.0, 420.0], [700.0, 400.0]]);
    assert_eq!(assert_placed_like_screen(&mut core), vec![a]);

    let edge = [500.0, 418.5];
    core.zoom_at(edge[0], edge[1], 65_536.0 * 4.0);
    assert_eq!(core.view.camera.view_level, 1);
    pen(&mut core, b);
    draw(&mut core, 2, &[[420.0, 300.0], [500.0, 260.0], [580.0, 300.0]]);
    core.zoom_at(edge[0], edge[1], 65_536.0);
    assert_eq!(core.view.camera.view_level, 2);
    pen(&mut core, c);
    draw(&mut core, 3, &[[450.0, 350.0], [520.0, 330.0], [550.0, 350.0]]);
    assert_eq!(assert_placed_like_screen(&mut core), vec![c, a], "level L and L+2 in one frame");

    core.pan(37.25, -12.5);
    assert_eq!(assert_placed_like_screen(&mut core), vec![c, a]);
    core.zoom_at(edge[0], edge[1], 1.0 / 65_536.0);
    let colors = assert_placed_like_screen(&mut core);
    assert!(colors.contains(&b) && colors.contains(&a), "{colors:x?}");
    assert_eq!(export_survey_of(&snapshot(&core), ExportRange::Screen, None, None, ExportFormat::Pdf, u32::MAX).deep_ink_count, 1,
        "the stroke drawn a level deeper is far too thin here");
}

#[test]
fn deep_ink_at_a_thousandth_and_a_millionth_is_counted_and_left_out() {
    let mut core = Canvas::default();
    core.frame(VIEW[0], VIEW[1], 16_667);
    draw(&mut core, 1, &[[300.0, 400.0], [700.0, 400.0]]);
    core.zoom_at(500.0, 400.0, 1_000.0);
    draw(&mut core, 2, &[[450.0, 400.0], [550.0, 400.0]]);
    core.zoom_at(500.0, 400.0, 1_000.0);
    draw(&mut core, 3, &[[450.0, 400.0], [550.0, 400.0]]);
    core.zoom_at(500.0, 400.0, 1e-6);

    let handle = snapshot(&core);
    for range in [ExportRange::Screen, ExportRange::WholeCanvas] {
        for format in [ExportFormat::Pdf, ExportFormat::Svg, ExportFormat::Png] {
            let survey = export_survey_of(&handle, range, None, None, format, u32::MAX);
            assert!(survey.has_ink);
            assert_eq!(survey.deep_ink_count, 2, "{range:?} {format:?}");
        }
        let g = export_geometry_of(&handle, range, None, None, ExportUnit::Pt);
        assert_eq!(g.dropped_deep_ink, 2);
        assert_eq!(g.pages[0].strokes.len(), 1);
    }

    core.zoom_at(500.0, 400.0, 1_000.0);
    let deeper = snapshot(&core);
    assert_eq!(export_survey_of(&deeper, ExportRange::Screen, None, None, ExportFormat::Pdf, u32::MAX).deep_ink_count, 1,
        "at 1,000× only the millionth stroke is too thin");
    assert_eq!(export_geometry_of(&deeper, ExportRange::Screen, None, None, ExportUnit::Pt).pages[0].strokes.len(), 1,
        "the first and second strokes share a color and become one run");
}

#[test]
fn erased_strokes_never_appear_and_undo_brings_them_back() {
    let mut core = Canvas::default();
    core.frame(VIEW[0], VIEW[1], 16_667);
    pen(&mut core, 0xFF11_1111);
    draw(&mut core, 1, &[[300.0, 300.0], [700.0, 300.0]]);
    pen(&mut core, 0xFF22_2222);
    draw(&mut core, 2, &[[300.0, 500.0], [700.0, 500.0]]);
    core.set_tool(Tool::EraseStroke);
    draw(&mut core, 3, &[[500.0, 280.0], [500.0, 320.0]]);

    let colors = |core: &Canvas| -> Vec<u32> {
        let g = export_geometry_of(&snapshot(core), ExportRange::WholeCanvas, None, None, ExportUnit::Px);
        g.pages[0].strokes.iter().map(|s| s.color).collect()
    };
    assert_eq!(colors(&core), vec![0xFF22_2222]);
    core.undo();
    assert_eq!(colors(&core), vec![0xFF11_1111, 0xFF22_2222]);
}

#[test]
fn edits_after_the_snapshot_do_not_reach_the_export() {
    let mut core = Canvas::default();
    core.frame(VIEW[0], VIEW[1], 16_667);
    draw(&mut core, 1, &[[300.0, 300.0], [700.0, 300.0]]);
    let handle = snapshot(&core);
    let before = export_geometry_of(&handle, ExportRange::Screen, None, None, ExportUnit::Pt);
    let survey = export_survey_of(&handle, ExportRange::WholeCanvas, None, None, ExportFormat::Png, u32::MAX);

    draw(&mut core, 2, &[[300.0, 500.0], [700.0, 500.0]]);
    core.set_tool(Tool::EraseStroke);
    draw(&mut core, 3, &[[500.0, 280.0], [500.0, 320.0]]);
    core.pan(100.0, 50.0);
    core.zoom_at(500.0, 400.0, 3.0);

    assert_eq!(export_geometry_of(&handle, ExportRange::Screen, None, None, ExportUnit::Pt), before);
    assert_eq!(export_survey_of(&handle, ExportRange::WholeCanvas, None, None, ExportFormat::Png, u32::MAX), survey);
    assert_eq!(before.pages[0].strokes.len(), 1);
}

#[test]
fn an_empty_canvas_has_no_ink_and_the_screen_image_is_twice_the_view() {
    let core = Canvas::default();
    let survey = export_survey_of(&snapshot(&core), ExportRange::Screen, None, None, ExportFormat::Png, u32::MAX);
    assert_eq!(survey, ExportSurvey { has_ink: false, deep_ink_count: 0, has_deep_embed: false,
        floating_left_out: 0, png_width: 2000, png_height: 1600,
        png_limited: false });
    let canvelis = export_survey_of(&snapshot(&core), ExportRange::Screen, None, None, ExportFormat::Canvelis, u32::MAX);
    assert!(!canvelis.has_ink);
}

#[test]
fn whole_canvas_frames_the_ink_with_a_margin() {
    let mut core = Canvas::default();
    core.frame(VIEW[0], VIEW[1], 16_667);
    draw(&mut core, 1, &[[100.0, 100.0], [300.0, 150.0]]);
    draw(&mut core, 2, &[[600.0, 500.0], [900.0, 700.0]]);
    let g = export_geometry_of(&snapshot(&core), ExportRange::WholeCanvas, None, None, ExportUnit::Px);
    let page = &g.pages[0];
    let b = page_boxes(page)[&StrokeStyleDefault::COLOR];
    let margin = WHOLE_CANVAS_MARGIN_PX;
    assert!((b[0] - margin).abs() < 0.5 && (b[1] - margin).abs() < 0.5, "{b:?}");
    assert!((page.width - b[2] - margin).abs() < 0.5 && (page.height - b[3] - margin).abs() < 0.5, "{b:?} {page:?}");
    assert!(page.width.max(page.height) >= VIEW[0] - 1.0, "never smaller than the screen");
    assert!(page.infinite_paper.is_some() && page.desk.is_none());
}

struct StrokeStyleDefault;
impl StrokeStyleDefault { const COLOR: u32 = canvas_model::stroke::DEFAULT_PEN_COLOR; }

#[test]
fn whole_canvas_pages_fit_the_largest_pdf_page() {
    let mut core = Canvas::default();
    core.frame(VIEW[0], VIEW[1], 16_667);
    draw(&mut core, 1, &[[490.0, 400.0], [510.0, 400.0]]);
    core.zoom_at(500.0, 400.0, 1.0 / 5_000.0);
    draw(&mut core, 2, &[[100.0, 100.0], [900.0, 700.0]]);
    core.zoom_at(500.0, 400.0, 5_000.0 * 2_000.0);
    let g = export_geometry_of(&snapshot(&core), ExportRange::WholeCanvas, None, None, ExportUnit::Pt);
    assert!(g.pages[0].width.max(g.pages[0].height) <= MAX_PAGE_PT + 1e-6, "{} {}", g.pages[0].width, g.pages[0].height);
}

fn pages_core(count: usize) -> Canvas {
    let mut core = Canvas::default();
    core.new_configured_canvas(NewCanvasConfig {
        space_kind: SpaceKind::Pages,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: PaperSpecOut { pattern: PaperPattern::Lined, ..PaperSpecOut::default() },
        cover: CoverSpecOut::none(),
        assets: Vec::new(),
    });
    for _ in 1..count { core.add_page(true); }
    core.jump_to_page(0, 1);
    core.frame(VIEW[0], VIEW[1], 16_667);
    core
}

fn first_sheet(core: &mut Canvas) -> [f64; 4] {
    let r = &core.frame(VIEW[0], VIEW[1], 16_667).pages[0].rect_screen;
    [r[0], r[1], r[2], r[3]].map(f64::from)
}

#[test]
fn page_screen_export_is_the_view_on_a_white_desk_with_page_edges() {
    let mut core = pages_core(2);
    let r = first_sheet(&mut core);
    let at = |x: f64, y: f64| [r[0] + (r[2] - r[0]) * x, r[1] + (r[3] - r[1]) * y];
    pen(&mut core, 0xFF00_00AA);
    draw(&mut core, 1, &[at(0.2, 0.2), at(0.6, 0.3)]);
    pen(&mut core, 0xFFAA_0000);
    draw(&mut core, 2, &[at(0.8, 0.5), at(1.4, 0.55)]);
    assert_placed_like_screen(&mut core);

    let g = export_geometry_of(&snapshot(&core), ExportRange::Screen, None, None, ExportUnit::Pt);
    assert_eq!(g.pages.len(), 1);
    let page = &g.pages[0];
    assert_eq!([page.width, page.height], [VIEW[0] * 0.75, VIEW[1] * 0.75], "the page is the view itself");
    assert_eq!(page.desk, Some(0xFFFF_FFFF), "the desk is plain white whatever the theme");
    assert!(page.sheets.iter().all(|s| s.edge));
    assert!((page.sheets[0].left - r[0] * 0.75).abs() < 0.01 && (page.sheets[0].top - r[1] * 0.75).abs() < 0.01);
    let runs: Vec<_> = page.strokes.iter().map(|s| (s.color, s.sheet, s.overflow)).collect();
    assert_eq!(runs, vec![(0xFF00_00AA, Some(0), false), (0xFFAA_0000, Some(0), true)]);
}

#[test]
fn all_pages_are_paper_sized_and_whole_canvas_is_one_page_holding_them_all() {
    let mut core = pages_core(2);
    let r = first_sheet(&mut core);
    draw(&mut core, 1, &[[r[0] + 20.0, r[1] + 30.0], [r[0] - 200.0, r[1] + 40.0]]);
    let handle = snapshot(&core);

    let all = export_geometry_of(&handle, ExportRange::AllPages, None, None, ExportUnit::Pt);
    assert_eq!(all.pages.len(), 2);
    for page in &all.pages {
        assert!((page.width - 210.0 / 25.4 * 72.0).abs() < 1e-6 && (page.height - 297.0 / 25.4 * 72.0).abs() < 1e-6);
        assert_eq!(page.sheets.len(), 1);
        assert!(!page.sheets[0].edge && page.desk.is_none());
        assert_eq!(page.sheets[0].paper.pattern, PaperPattern::Lined);
    }
    assert_eq!(all.pages[0].strokes.len(), 1);
    assert!(all.pages[1].strokes.is_empty());
    assert!((all.stack_height - (2.0 * all.pages[0].height + PAGE_GAP_PX * 0.75)).abs() < 1e-6);
    assert!((all.pages[1].top - (all.pages[0].height + PAGE_GAP_PX * 0.75)).abs() < 1e-6);

    let whole = export_geometry_of(&handle, ExportRange::WholeCanvas, None, None, ExportUnit::Pt);
    assert_eq!(whole.pages.len(), 1);
    let page = &whole.pages[0];
    assert_eq!(page.sheets.len(), 2);
    assert_eq!(page.desk, Some(EXPORT_DESK_COLOR));
    let ink = page_boxes(page).into_values().next().unwrap();
    let left = page.sheets.iter().map(|s| s.left).fold(f64::INFINITY, f64::min).min(ink[0]);
    let bottom = page.sheets.iter().map(|s| s.bottom).fold(0.0, f64::max);
    assert!(ink[0] < page.sheets[0].left, "overflow ink outside the page is kept");
    assert!(page.strokes[0].overflow);
    assert!(left > 1.0 && bottom < page.height - 1.0, "everything sits inside a margin");
    let gap = page.sheets[1].top - page.sheets[0].bottom;
    let height = page.sheets[0].bottom - page.sheets[0].top;
    assert!((gap / height - PAGE_GAP_PX / (297.0 * canvas_model::paper::PX_PER_MM)).abs() < 1e-6, "stacked with their gap");

    assert_eq!(export_survey_of(&handle, ExportRange::AllPages, None, None, ExportFormat::Pdf, u32::MAX).deep_ink_count, 0);
    let png = export_survey_of(&handle, ExportRange::AllPages, None, None, ExportFormat::Png, u32::MAX);
    assert_eq!(png.png_width, (all.pages[0].width / 0.75 * 2.0).ceil() as u32);
}

#[test]
fn page_range_exports_only_the_chosen_pages_at_paper_size() {
    let mut core = pages_core(4);
    core.jump_to_page(1, 1);
    let r2 = core.frame(VIEW[0], VIEW[1], 16_667)
        .pages
        .iter()
        .find(|p| p.page_number == 2)
        .unwrap()
        .rect_screen
        .clone();
    pen(&mut core, 0xFF00_AA00);
    draw(&mut core, 1, &[
        [f64::from(r2[0]) + 20.0, f64::from(r2[1]) + 20.0],
        [f64::from(r2[0]) + 80.0, f64::from(r2[1]) + 40.0],
    ]);

    let handle = snapshot(&core);
    let sub = export_geometry_of(&handle, ExportRange::PageRange, Some(2), Some(3), ExportUnit::Pt);
    assert_eq!(sub.pages.len(), 2);
    assert_eq!(sub.pages[0].strokes.len(), 1);
    assert!(sub.pages[1].strokes.is_empty());
    assert!((sub.pages[1].top - (sub.pages[0].height + PAGE_GAP_PX * 0.75)).abs() < 1e-6);

    let sub_survey = export_survey_of(&handle, ExportRange::PageRange, Some(2), Some(3), ExportFormat::Png, u32::MAX);
    assert!(sub_survey.has_ink);
    let only_last_two = export_survey_of(&handle, ExportRange::PageRange, Some(3), Some(4), ExportFormat::Png, u32::MAX);
    assert!(!only_last_two.has_ink);

    let single = export_geometry_of(&handle, ExportRange::PageRange, Some(3), Some(3), ExportUnit::Pt);
    assert_eq!(single.pages.len(), 1);

    let clamped = export_geometry_of(&handle, ExportRange::PageRange, Some(10), Some(2), ExportUnit::Pt);
    assert_eq!(clamped.pages.len(), 1);
}

fn add_image(core: &mut Canvas, at: [f64; 2]) -> u32 {
    let bytes = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
    let ticket = core.begin_add_images(canvas_editor::embeds::images::AddAt::Point(at[0], at[1]));
    let item = canvas_editor::embeds::images::intake::parse(bytes, None, String::new(), Some(&core.add_budget()))
        .unwrap()
        .item
        .unwrap();
    core.add_images(&ticket, &[item.into()]).added[0]
}

fn solid_tile(order: canvas_model::order::OrderKey, color: u32, y: f32) -> (CanvasPos, canvas_model::order::OrderKey, Vec<canvas_model::scene::TileStroke>) {
    use canvas_model::scene::TileStroke;
    use canvas_model::stroke::{BrushKind, Point, StrokeStyle};
    let points: std::sync::Arc<[Point]> = [
        Point { x: 100.0, y, width: 10.0 },
        Point { x: 300.0, y, width: 10.0 },
    ].into();
    let style = StrokeStyle { fill_opacity: 0, dash: None, color, kind: BrushKind::Pen };
    (CanvasPos::default(), order, vec![TileStroke::new(style, 1, points, [0.0, 0.0], 1.0)])
}

#[test]
fn raised_card_splits_same_color_runs_and_sets_ink_from_on_infinite_and_pages() {
    use canvas_editor::embeds::LayerStep;
    let red = 0xFFFF_0000;
    let blue = 0xFF00_00FF;

    let mut infinite = Canvas::default();
    infinite.frame(VIEW[0], VIEW[1], 16_667);
    pen(&mut infinite, red);
    draw(&mut infinite, 1, &[[400.0, 400.0], [520.0, 400.0]]);
    let id = add_image(&mut infinite, [500.0, 400.0]);
    assert!(!infinite.reorder_embed(id, LayerStep::Top));
    draw(&mut infinite, 2, &[[480.0, 400.0], [600.0, 400.0]]);
    pen(&mut infinite, blue);
    draw(&mut infinite, 3, &[[480.0, 420.0], [600.0, 420.0]]);

    let handle = snapshot(&infinite);
    for range in [ExportRange::Screen, ExportRange::WholeCanvas] {
        let g = export_geometry_of(&handle, range, None, None, ExportUnit::Px);
        let page = &g.pages[0];
        assert_eq!(page.embeds.len(), 1, "{range:?}");
        assert_eq!(page.embeds[0].ink_from, 1, "{range:?}");
        assert_eq!(
            page.strokes.iter().map(|s| s.color).collect::<Vec<_>>(),
            vec![red, red, blue],
            "{range:?}"
        );
    }

    let mut pages = pages_core(1);
    pages.jump_to_page(0, 1);
    let r = first_sheet(&mut pages);
    let mid_y = (r[1] + r[3]) * 0.5;
    pen(&mut pages, red);
    draw(&mut pages, 1, &[[r[2] - 80.0, mid_y - 20.0], [r[2] + 80.0, mid_y - 20.0]]);
    let id = add_image(&mut pages, [r[2] - 40.0, mid_y]);
    assert!(pages.resize_pinned_embed(id, [r[2] - 32.0, mid_y - 24.0, 64.0, 48.0], None, true));
    assert!(!pages.reorder_embed(id, LayerStep::Top));
    draw(&mut pages, 2, &[[r[2] - 80.0, mid_y + 20.0], [r[2] + 80.0, mid_y + 20.0]]);

    let handle = snapshot(&pages);
    for range in [ExportRange::Screen, ExportRange::WholeCanvas, ExportRange::AllPages] {
        let g = export_geometry_of(&handle, range, None, None, ExportUnit::Px);
        let page = &g.pages[0];
        assert_eq!(page.embeds.len(), 1, "{range:?}");
        assert!(page.embeds[0].overflow, "{range:?}");
        assert_eq!(page.embeds[0].ink_from, 1, "{range:?}");
        assert_eq!(
            page.strokes.iter().map(|s| (s.color, s.overflow)).collect::<Vec<_>>(),
            vec![(red, true), (red, true)],
            "{range:?}"
        );
    }
}

#[test]
fn export_orders_multiple_raised_cards_out_of_order_tiles_and_ink_under_default_embed() {
    use canvas_model::order::OrderKey;
    use canvas_model::scene::Scene;
    let key = |b: u8| OrderKey::from_bytes(&[b]).unwrap();
    let (blue, red, green) = (0xFF00_00FF, 0xFFFF_0000, 0xFF00_FF00);

    let mut e1 = pinned_image(1, [100.0, 100.0], [80.0, 80.0]);
    e1.order = OrderKey::default();
    let mut e2 = pinned_image(2, [100.0, 100.0], [80.0, 80.0]);
    e2.order = key(0x81);
    let mut e3 = pinned_image(3, [100.0, 100.0], [80.0, 80.0]);
    e3.order = key(0x82);

    let mut document = canvas_format::snapshot_of(vec![], vec![], DocumentMeta::infinite_default());
    document.scene = Scene::from_tiles(
        vec![
            solid_tile(key(0x82), green, 130.0),
            solid_tile(key(0x7F), blue, 100.0),
            solid_tile(OrderKey::default(), red, 110.0),
            solid_tile(key(0x81), red, 120.0),
        ],
        vec![e1, e2, e3],
    );
    let snap = ExportSnapshot {
        document: document.into(),
        camera: Camera { pos: CanvasPos::default().shifted([200.0, 120.0]), view_level: 0, zoom: 1.0 },
        viewport: VIEW,
    };
    let out = geometry(&snap, ExportRange::Screen, None, None, ExportUnit::Px);
    let page = &out.pages[0];
    assert_eq!(
        page.strokes.iter().map(|s| s.color).collect::<Vec<_>>(),
        vec![blue, red, red, green]
    );
    assert_eq!(page.embeds.iter().map(|e| (e.asset_id, e.ink_from)).collect::<Vec<_>>(), vec![(1, 1), (2, 2), (3, 3)]);

    let mut unraised = canvas_format::snapshot_of(vec![], vec![], DocumentMeta::infinite_default());
    unraised.scene = Scene::from_tiles(
        vec![
            solid_tile(OrderKey::default(), red, 100.0),
            solid_tile(OrderKey::default(), red, 120.0),
        ],
        vec![pinned_image(1, [100.0, 100.0], [80.0, 80.0]), pinned_image(2, [120.0, 120.0], [80.0, 80.0])],
    );
    let unraised_out = geometry(&ExportSnapshot {
        document: unraised.into(),
        camera: Camera { pos: CanvasPos::default().shifted([200.0, 120.0]), view_level: 0, zoom: 1.0 },
        viewport: VIEW,
    }, ExportRange::Screen, None, None, ExportUnit::Px);
    assert_eq!(unraised_out.pages[0].embeds.iter().map(|e| e.ink_from).collect::<Vec<_>>(), vec![0, 0]);
    assert_eq!(unraised_out.pages[0].strokes.len(), 1);

    let mut top_only = canvas_format::snapshot_of(vec![], vec![], DocumentMeta::infinite_default());
    let mut above = pinned_image(1, [100.0, 100.0], [80.0, 80.0]);
    above.order = key(0x85);
    top_only.scene = Scene::from_tiles(vec![solid_tile(OrderKey::default(), red, 100.0)], vec![above]);
    let top_out = geometry(&ExportSnapshot {
        document: top_only.into(),
        camera: Camera { pos: CanvasPos::default().shifted([200.0, 120.0]), view_level: 0, zoom: 1.0 },
        viewport: VIEW,
    }, ExportRange::Screen, None, None, ExportUnit::Px);
    assert_eq!(top_out.pages[0].embeds[0].ink_from, top_out.pages[0].strokes.len() as u32);
}
