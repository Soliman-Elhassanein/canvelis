use super::*;
use canvas_model::asset::ImageAsset;
use canvas_model::embed::EmbedContent;
use canvas_model::mind_map::{BranchSide, MapContent, MapEdit, MindMap};
use canvas_model::order::OrderKey;
use canvas_model::stroke::{Point, StrokeStyle};

fn saved() -> MindMap {
    let mut map = MindMap { fitted: false, ..MindMap::default() };
    let root = Arc::make_mut(&mut map.topics[0]);
    root.centered = false;
    root.size = [200., 120.];
    map
}

fn pinned(map: Arc<MindMap>) -> Embed {
    let [_, _, width, height] = map.geometry().unwrap().bounds;
    Embed {
        id: 1,
        name: "Circulation".into(),
        order: OrderKey::default(),
        damaged: false,
        content: EmbedContent::MindMap(map),
        place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [width, height], window: width },
    }
}

fn photo(asset_id: u32) -> MapContent {
    MapContent::Photo { asset_id, rect: [5., 5., 32., 32.] }
}

fn asset(id: u32) -> ImageAsset {
    let bytes = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
    ImageAsset {
        id, mime: ImageMime::Png, width_px: 64, height_px: 48,
        bytes: bytes.as_slice().into(), sha256: [0; 32], see_through: false,
    }
}

fn branch(map: &mut MindMap, parent: u32) -> u32 {
    map.apply(MapEdit::Insert { parent, index: 0, side: BranchSide::Left }).unwrap()
}

#[test]
fn frozen_export_keeps_visible_geometry_and_skips_collapsed_assets() {
    let mut map = saved();
    let child = branch(&mut map, 1);
    let leaf = branch(&mut map, child);
    map.apply(MapEdit::Add { topic: child, content: photo(7) }).unwrap();
    map.apply(MapEdit::Add { topic: leaf, content: photo(8) }).unwrap();
    map.apply(MapEdit::Collapse { id: child, collapsed: true }).unwrap();
    let expected = map.geometry().unwrap();
    let mut live = Arc::new(map);
    let mut meta = canvas_format::DocumentMeta::infinite_default();
    meta.assets = vec![asset(7), asset(8), asset(!1)];
    meta.embeds.push(pinned(live.clone()));
    let document = canvas_format::snapshot_of(vec![], vec![], meta).into();
    let snapshot = ExportSnapshot { document, camera: Camera::default(), viewport: [800., 600.] };
    Arc::make_mut(&mut live).apply(MapEdit::Collapse { id: child, collapsed: false }).unwrap();
    for unit in [ExportUnit::Px, ExportUnit::Pt] {
        let out = geometry(&snapshot, ExportRange::WholeCanvas, None, None, unit);
        assert_eq!(out.images.iter().map(|a| a.asset_id).collect::<Vec<_>>(), [7]);
        let embed = &out.pages[0].embeds[0];
        assert_eq!(embed.asset_id, 0);
        assert_eq!(embed.page_width, expected.bounds[2]);
        let frozen = embed.mind_map.as_ref().unwrap();
        assert_eq!(frozen.geometry, expected);
        assert_eq!(frozen.geometry.topics.len(), 2);
        assert!(frozen.geometry.topics[1].connector.is_some());
        assert!(frozen.map.topic(child).unwrap().collapsed);
    }
}

#[test]
fn saved_preview_shares_points_with_paper_and_keeps_map_order() {
    use canvas_format::{DocumentStroke, DocumentTile};
    let mut map = saved();
    let child = branch(&mut map, 1);
    let path: Vec<_> = (0..100).map(|x| Point { x: x as f32, y: 50., width: 2. }).collect();
    let style = StrokeStyle::DEFAULT_PEN;
    let ink = MapContent::Ink { style, points: path.clone().into() };
    for content in [photo(7), ink, photo(7)] {
        map.apply(MapEdit::Add { topic: 1, content }).unwrap();
    }
    map.apply(MapEdit::Add { topic: child, content: photo(8) }).unwrap();
    map.apply(MapEdit::Collapse { id: 1, collapsed: true }).unwrap();
    let mut meta = canvas_format::DocumentMeta::infinite_default();
    meta.embeds.push(pinned(map.into()));
    meta.assets = vec![asset(7), asset(8)];
    let tile = DocumentTile {
        origin: Default::default(),
        order: OrderKey::from_bytes(&[32]).unwrap(),
        strokes: vec![DocumentStroke {
            time: None, sample_offsets: None, style, group: 1, offset: [0.; 2],
            drawn_zoom: 1., points: path.clone().into(),
        }],
    };
    let doc = canvas_format::snapshot_of(vec![tile], vec![], meta);
    let bytes = canvas_format::serialize(&doc, &Camera::default(), &[7; 16]).unwrap();
    for budget in [0, 12, 200] {
        let out = preview::preview_strokes(&bytes, budget);
        assert!(out.ok, "{:?}", out.message);
        let embed = &out.embeds[0];
        assert_eq!(embed.ink_from as usize, out.strokes.len());
        assert_eq!(embed.page_images, [(7, 0)]);
        assert_eq!(out.embed_images.len(), 1);
        let map = embed.mind_map.as_ref().unwrap();
        assert_eq!(map.geometry.topics.len(), 1);
        let items = &map.map.topic(1).unwrap().items;
        if budget == 0 {
            assert_eq!(items.len(), 2);
            assert!(out.strokes.is_empty());
            continue;
        }
        let MapContent::Ink { points, .. } = &items[1].content else { panic!() };
        assert_eq!(points.first(), path.first());
        assert_eq!(points.last(), path.last());
        let paper: usize = out.strokes.iter().map(|s| s.points.len() / 2).sum();
        assert!(paper > 0);
        assert_eq!(paper + points.len(), budget as usize);
    }
}

fn stroke(count: usize) -> MapContent {
    let points = (0..count).map(|i| Point { x: (i % 100) as f32, y: 80., width: 3. }).collect();
    MapContent::Ink { style: StrokeStyle::DEFAULT_PEN, points }
}

#[test]
fn page_clip_reserves_assets_and_ink_for_visible_items_but_keeps_crossing_edges() {
    let mut map = saved();
    let child = branch(&mut map, 1);
    map.apply(MapEdit::Place { id: child, manual: Some([2000., 0.]) }).unwrap();
    map.apply(MapEdit::Add { topic: 1, content: photo(1) }).unwrap();
    map.apply(MapEdit::Add { topic: 1, content: stroke(8) }).unwrap();
    for id in 2..=17 {
        map.apply(MapEdit::Add { topic: child, content: photo(id) }).unwrap();
    }
    map.apply(MapEdit::Add { topic: child, content: stroke(10_000) }).unwrap();
    let mut embed = pinned(map.into());
    let EmbedPlace::Pinned { origin, .. } = &mut embed.place else { unreachable!() };
    *origin = CanvasPos::default().shifted([50., 50.]);
    let mut meta = canvas_format::DocumentMeta::infinite_default();
    meta.space_kind = SpaceKind::Pages;
    meta.infinite_zoom = false;
    meta.assets = (1..=17).map(asset).collect();
    meta.pages.push(canvas_format::DocumentPage {
        id: 1, width_mm: 210., height_mm: 297., paper: Default::default(), tiles: vec![], embeds: vec![embed],
    });
    let doc = canvas_format::snapshot_of(vec![], vec![], meta);
    let bytes = canvas_format::serialize(&doc, &Camera::default(), &[7; 16]).unwrap();
    let preview = preview::preview_strokes(&bytes, 8);
    assert!(preview.ok, "{:?}", preview.message);
    assert_eq!(preview.embed_images.len(), 1);
    assert_eq!(preview.embeds[0].page_images, [(1, 0)]);
    let rendered = preview.embeds[0].mind_map.as_ref().unwrap();
    assert!(rendered.geometry.topics[1].connector.is_some());
    assert!(rendered.map.topic(child).unwrap().items.is_empty());
    let MapContent::Ink { points, .. } = &rendered.map.topic(1).unwrap().items[1].content else { panic!() };
    assert_eq!(points.len(), 8);

    let mut snapshot = ExportSnapshot { document: doc.into(), camera: Camera::default(), viewport: [800., 600.] };
    for range in [ExportRange::Screen, ExportRange::AllPages] {
        let out = geometry(&snapshot, range, None, None, ExportUnit::Pt);
        assert_eq!(out.images.iter().map(|a| a.asset_id).collect::<Vec<_>>(), [1]);
        let embed = &out.pages[0].embeds[0];
        assert!(embed.overflow);
        assert_eq!(embed.sheet, Some(0));
    }
    snapshot.camera.pos = CanvasPos::default().shifted([800., 100.]);
    let gap = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
    assert!(gap.images.is_empty());
    let crossing = gap.pages[0].embeds[0].mind_map.as_ref().unwrap();
    assert!(crossing.geometry.topics[1].connector.is_some());
    snapshot.camera.pos = CanvasPos::default().shifted([1700., 100.]);
    let overflow = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
    assert_eq!(overflow.images.iter().map(|a| a.asset_id).collect::<Vec<_>>(), (2..=17).collect::<Vec<_>>());
    assert!(overflow.pages[0].embeds[0].overflow);
}

#[test]
fn screen_clips_individual_items_and_ignores_rounded_away_maps() {
    let mut map = saved();
    for (asset_id, x) in [(1, 10.), (2, 100.), (3, 95.)] {
        let content = MapContent::Photo { asset_id, rect: [x, 10., 20., 20.] };
        map.apply(MapEdit::Add { topic: 1, content }).unwrap();
    }
    for xs in [[130., 140.], [-10., 120.]] {
        let points = xs.map(|x| Point { x, y: 50., width: 2. }).into();
        let content = MapContent::Ink { style: StrokeStyle::DEFAULT_PEN, points };
        map.apply(MapEdit::Add { topic: 1, content }).unwrap();
    }
    let mut meta = canvas_format::DocumentMeta::infinite_default();
    meta.assets = (1..=3).map(asset).collect();
    meta.embeds.push(pinned(map.into()));
    let doc = canvas_format::snapshot_of(vec![], vec![], meta);
    let mut snapshot = ExportSnapshot { document: doc.into(), camera: Camera::default(), viewport: [200., 200.] };
    let out = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
    assert_eq!(out.images.iter().map(|a| a.asset_id).collect::<Vec<_>>(), [1, 3]);
    let clipped = out.pages[0].embeds[0].mind_map.as_ref().unwrap();
    assert_eq!(clipped.photos().collect::<Vec<_>>(), [1, 3]);
    assert_eq!(clipped.items().count(), 3);
    let MapContent::Ink { points, .. } = clipped.items().next_back().unwrap() else { panic!() };
    assert_eq!(points[0].x, -10.);
    snapshot.camera.view_level = -4;
    snapshot.viewport = [800., 600.];
    let tiny = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
    assert!(tiny.pages[0].embeds.is_empty());
    assert!(tiny.images.is_empty());
}

fn path_map(coords: &[[f32; 2]], style: StrokeStyle) -> MindMap {
    let points = coords.iter().map(|&[x, y]| Point { x, y, width: 2. }).collect();
    let mut map = saved();
    map.apply(MapEdit::Add { topic: 1, content: MapContent::Ink { style, points } }).unwrap();
    map
}

fn corner_preview(map: MindMap, budget: u32) -> ExportMap {
    use canvas_model::paper::PX_PER_MM;
    let mut embed = pinned(map.into());
    let EmbedPlace::Pinned { origin, .. } = &mut embed.place else { unreachable!() };
    *origin = CanvasPos::default().shifted([210. * PX_PER_MM - 100., 297. * PX_PER_MM - 100.]);
    let mut meta = canvas_format::DocumentMeta::infinite_default();
    meta.space_kind = SpaceKind::Pages;
    meta.infinite_zoom = false;
    meta.pages.push(canvas_format::DocumentPage {
        id: 1, width_mm: 210., height_mm: 297., paper: Default::default(), tiles: vec![], embeds: vec![embed],
    });
    let doc = canvas_format::snapshot_of(vec![], vec![], meta);
    let bytes = canvas_format::serialize(&doc, &Camera::default(), &[7; 16]).unwrap();
    let out = preview::preview_strokes(&bytes, budget);
    assert!(out.ok, "{:?}", out.message);
    out.embeds.into_iter().next().unwrap().mind_map.unwrap()
}

#[test]
fn curve_reaching_inside_the_output_survives_but_fitted_line_does_not() {
    let coords = [[102., 10.], [102., 70.], [162., 100.]];
    for fitted in [false, true] {
        let mut style = StrokeStyle::DEFAULT_PEN;
        if fitted {
            style.dash = Some(canvas_model::dash::Dash { fitted: true, ..Default::default() });
        }
        let map = path_map(&coords, style);
        let mut meta = canvas_format::DocumentMeta::infinite_default();
        meta.embeds.push(pinned(map.clone().into()));
        let document = canvas_format::snapshot_of(vec![], vec![], meta).into();
        let snapshot = ExportSnapshot { document, camera: Camera::default(), viewport: [200., 200.] };
        let out = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
        let clipped = out.pages[0].embeds[0].mind_map.as_ref().unwrap();
        assert_eq!(clipped.items().count(), usize::from(!fitted));
        if !fitted {
            let MapContent::Ink { points, .. } = clipped.items().next().unwrap() else { panic!() };
            assert_eq!(points.len(), 3);
        }
        let preview = corner_preview(map, 64);
        assert_eq!(preview.items().count(), usize::from(!fitted));
        if !fitted {
            let MapContent::Ink { points, .. } = preview.items().next().unwrap() else { panic!() };
            assert!(points.iter().any(|p| p.x < 99.));
        }
    }
}

#[test]
fn corner_preview_never_connects_two_segments_outside_the_page() {
    let map = path_map(&[[130., 50.], [130., 110.], [50., 110.]], StrokeStyle::DEFAULT_PEN);
    assert_eq!(corner_preview(map, 2).items().count(), 0);
}

#[test]
fn disconnected_preview_runs_stay_separate_in_item_order_under_budget() {
    let coords = [[20., 20.], [130., 20.], [130., 80.], [20., 80.]];
    let map = path_map(&coords, StrokeStyle::DEFAULT_PEN);
    for budget in [0, 2, 4, 600] {
        let preview = corner_preview(map.clone(), budget);
        let items = &preview.map.topic(1).unwrap().items;
        assert!(items.windows(2).all(|pair| pair[0].id != pair[1].id));
        if budget >= 4 { assert_eq!(items.len(), 2); }
        let mut total = 0;
        for (index, item) in items.iter().enumerate() {
            let MapContent::Ink { points, .. } = &item.content else { panic!() };
            assert!(points.iter().all(|p| p.y == if index == 0 { 20. } else { 80. }));
            total += points.len();
        }
        assert!(total <= budget as usize);
    }
}

#[test]
fn budget_starved_filled_contours_stay_whole_or_drop_out_entirely() {
    let contour = [[20., 20.], [80., 20.], [80., 80.], [20., 80.], [20., 20.]];
    let zigzag = [[10., 50.], [30., 30.], [50., 50.], [70., 30.], [90., 50.]];
    let filled = path_map(&contour, StrokeStyle { fill_opacity: 25, ..StrokeStyle::DEFAULT_PEN });
    let open = path_map(&zigzag, StrokeStyle::DEFAULT_PEN);
    let ink = |map: &MindMap| {
        let preview = corner_preview(map.clone(), 4);
        preview.map.topic(1).unwrap().items.first().map(|item| {
            let MapContent::Ink { points, .. } = &item.content else { panic!() };
            points.iter().copied().collect::<Vec<_>>()
        })
    };
    assert_eq!(ink(&filled), None);
    let whole = corner_preview(filled, 5);
    let MapContent::Ink { points, .. } = &whole.map.topic(1).unwrap().items[0].content else { panic!() };
    assert_eq!(points.len(), 5);
    assert_eq!(points.last(), points.first());
    assert_eq!(ink(&open), Some(vec![
        Point { x: 10., y: 50., width: 2. },
        Point { x: 30., y: 30., width: 2. },
        Point { x: 50., y: 50., width: 2. },
        Point { x: 90., y: 50., width: 2. },
    ]));
}
