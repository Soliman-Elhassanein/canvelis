use super::tiny_images::{tiny_jpeg, tiny_png};
use super::*;

fn save(
    tiles: &[DocumentTile],
    camera: &Camera,
    canvas_id: &[u8],
    bookmarks: &[DocumentBookmark],
    meta: &DocumentMeta,
) -> Result<Vec<u8>, String> {
    serialize(&snapshot_of(tiles.to_vec(), bookmarks.to_vec(), meta.clone()), camera, canvas_id)
}

fn sample() -> (Vec<DocumentTile>, Camera) {
    let origin = CanvasPos::default().shifted([100.5, -300.25]);
    let points: Arc<[Point]> = vec![
        Point { x: 0.0, y: 0.0, width: 2.0 },
        Point { x: 10.5, y: -3.25, width: 2.0 },
    ]
    .into();
    let highlight = StrokeStyle { fill_opacity: 0, dash: None, kind: BrushKind::Highlight, color: 0xFF38_BDF8 };
    let tiles = vec![DocumentTile {
        origin,
        order: OrderKey::default(),
        strokes: vec![
            DocumentStroke {
                sample_offsets: None, time: None,
                style: StrokeStyle::DEFAULT_PEN,
                group: 7,
                offset: [0.25, -0.5],
                drawn_zoom: 1.0,
                points: points.clone(),
            },
            DocumentStroke { sample_offsets: None, time: None, style: highlight, group: 9, offset: [1.0, 2.0], drawn_zoom: 2.0, points },
        ],
    }];
    (tiles, Camera::default())
}

fn sample_asset(id: u32, mime: ImageMime, width_px: u32, height_px: u32, bytes: Vec<u8>) -> ImageAsset {
    let sha256 = match_asset(&[], &bytes).0;
    let see_through = may_be_see_through(mime, &bytes);
    ImageAsset { id, mime, width_px, height_px, bytes: bytes.into(), sha256, see_through }
}

fn v4_pages_sample() -> (Camera, Vec<DocumentBookmark>, DocumentMeta) {
    let (tiles, camera) = sample();
    let assets = vec![
        sample_asset(1, ImageMime::Png, 120, 160, tiny_png()),
        sample_asset(2, ImageMime::Jpeg, 200, 150, tiny_jpeg()),
    ];
    let custom_pattern = PaperSpec {
        pattern: PaperPattern::CustomPattern,
        paper_color: 0xFF23_262E,
        base_pattern: PaperPattern::Grid,
        spacing_mm: 6.5,
        margin_enabled: true,
        margin_mm: 28.0,
        line_color: 0xFF6E_7891,
        image_asset_id: None,
        image_cover_fit: true,
    };
    let custom_image = PaperSpec {
        pattern: PaperPattern::CustomImage,
        image_asset_id: Some(2),
        ..PaperSpec::default()
    };
    let meta = DocumentMeta {
        assistant_pin: None,
        laser: Arc::default(),
        embeds: vec![], floating_embeds: vec![],
        space_kind: SpaceKind::Pages,
        infinite_zoom: false,
        default_paper: custom_pattern.clone(),
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        cover: CoverKind::Image { asset_id: 1 },
        assets,
        pages: vec![
            DocumentPage {
                embeds: vec![],
                id: 10,
                width_mm: 210.0,
                height_mm: 297.0,
                paper: custom_pattern,
                tiles: tiles.clone(),
            },
            DocumentPage {
                embeds: vec![],
                id: 25,
                width_mm: 210.0,
                height_mm: 297.0,
                paper: custom_image,
                tiles: Vec::new(),
            },
        ],
    };
    let bookmarks = vec![DocumentBookmark {
        page_id: 25,
        name: "Diagram".to_string(),
        pos: CanvasPos::default().shifted([50.0, 60.0]),
        view_level: 0,
        zoom: 2.0,
    }];
    (camera, bookmarks, meta)
}

#[test]
fn round_trips_the_id_tiles_and_camera_exactly() {
    let (tiles, camera) = sample();
    let id = [9_u8; 16];
    let mut meta = DocumentMeta::infinite_default();
    meta.infinite_zoom = false;
    let bytes = save(&tiles, &camera, &id, &[], &meta).unwrap();
    let ParsedDocument {
        canvas_id: parsed_id,
        camera: parsed_camera,
        tiles: parsed_tiles,
        bookmarks: parsed_bookmarks,
        meta: parsed_meta,
    } = parse(&bytes).unwrap();
    assert_eq!(parsed_id, id);
    assert_eq!(parsed_camera, camera);
    assert!(parsed_bookmarks.is_empty());
    assert_eq!(parsed_meta.space_kind, SpaceKind::Infinite);
    assert!(!parsed_meta.infinite_zoom);
    assert_eq!(parsed_tiles.len(), tiles.len());
    assert_eq!(parsed_tiles[0].origin, tiles[0].origin);
    assert_eq!(parsed_tiles[0].strokes.len(), 2);
    for (parsed, saved) in parsed_tiles[0].strokes.iter().zip(&tiles[0].strokes) {
        assert_eq!(parsed.style, saved.style);
        assert_eq!(parsed.group, saved.group);
        assert_eq!(parsed.offset, saved.offset);
        assert_eq!(&*parsed.points, &*saved.points);
    }
}

#[test]
fn v4_pages_assets_covers_and_bookmarks_round_trip() {
    let (camera, bookmarks, meta) = v4_pages_sample();
    let id = [14_u8; 16];
    let bytes = save(&[], &camera, &id, &bookmarks, &meta).unwrap();
    let parsed = parse(&bytes).unwrap();
    assert_eq!(parsed.canvas_id, id);
    assert!(parsed.tiles.is_empty());
    assert_eq!(parsed.bookmarks, bookmarks);
    assert_eq!(parsed.meta.space_kind, SpaceKind::Pages);
    assert!(!parsed.meta.infinite_zoom);
    assert_eq!(parsed.meta.cover, CoverKind::Image { asset_id: 1 });
    assert_eq!(parsed.meta.assets, meta.assets);
    assert_eq!(parsed.meta.pages.len(), 2);
    assert_eq!(parsed.meta.pages[0].id, 10);
    assert_eq!(parsed.meta.pages[0].paper, meta.default_paper);
    assert_eq!(parsed.meta.pages[0].tiles[0].strokes.len(), 2);
    assert_eq!(parsed.meta.pages[1].id, 25);
    assert_eq!(parsed.meta.pages[1].paper.image_asset_id, Some(2));

    let mut pdf_hook_meta = meta.clone();
    pdf_hook_meta.cover = CoverKind::PdfPage { page_index: 4 };
    let pdf_bytes = save(&[], &camera, &id, &bookmarks, &pdf_hook_meta).unwrap();
    assert_eq!(parse(&pdf_bytes).unwrap().meta.cover, CoverKind::PdfPage { page_index: 4 });
}

fn version_one(tiles: &[DocumentTile], camera: &Camera, id: &[u8]) -> Vec<u8> {
    let mut writer = Writer { bytes: Vec::new() };
    writer.bytes.extend_from_slice(&MAGIC);
    writer.u16(1);
    writer.bytes.extend_from_slice(id);
    writer.pos(&camera.pos);
    writer.i64(camera.view_level);
    writer.f64(camera.zoom);
    writer.u32(tiles.len() as u32);
    for tile in tiles {
        writer.pos(&tile.origin);
        writer.u32(tile.strokes.len() as u32);
        for stroke in &tile.strokes {
            writer.f32(stroke.offset[0]);
            writer.f32(stroke.offset[1]);
            writer.u32(stroke.points.len() as u32);
            for point in stroke.points.iter() {
                writer.f32(point.x);
                writer.f32(point.y);
                writer.f32(point.width);
            }
        }
    }
    writer.bytes
}

fn version_two(tiles: &[DocumentTile], camera: &Camera, id: &[u8]) -> Vec<u8> {
    let mut writer = Writer { bytes: Vec::new() };
    writer.bytes.extend_from_slice(&MAGIC);
    writer.u16(2);
    writer.bytes.extend_from_slice(id);
    writer.pos(&camera.pos);
    writer.i64(camera.view_level);
    writer.f64(camera.zoom);
    writer.tiles(scene_of(tiles.to_vec(), vec![]).tiles(), 2).unwrap();
    writer.bytes
}

fn version_three(
    tiles: &[DocumentTile],
    camera: &Camera,
    id: &[u8],
    bookmarks: &[DocumentBookmark],
) -> Vec<u8> {
    let mut writer = Writer { bytes: version_two(tiles, camera, id) };
    writer.bytes[4..6].copy_from_slice(&3_u16.to_le_bytes());
    writer.u32(bookmarks.len() as u32);
    for bookmark in bookmarks {
        let name_bytes = bookmark.name.as_bytes();
        writer.u32(name_bytes.len() as u32);
        writer.bytes.extend_from_slice(name_bytes);
        writer.pos(&bookmark.pos);
        writer.i64(bookmark.view_level);
        writer.f64(bookmark.zoom);
    }
    writer.bytes
}

#[test]
fn version_one_and_three_open_as_infinite_blank_with_infinite_zoom() {
    let (tiles, camera) = sample();
    let bytes = version_one(&tiles, &camera, &[3_u8; 16]);
    assert_eq!(classify(&bytes), DocumentClass::Readable);
    let parsed = parse(&bytes).unwrap();
    assert_eq!(parsed.canvas_id, [3_u8; 16]);
    assert_eq!(parsed.camera, camera);
    assert!(parsed.bookmarks.is_empty());
    assert_eq!(parsed.meta.space_kind, SpaceKind::Infinite);
    assert!(parsed.meta.infinite_zoom);
    assert_eq!(parsed.meta.default_paper, PaperSpec::default());
    assert_eq!(parsed.tiles[0].strokes.iter().map(|s| s.group).collect::<Vec<_>>(), [0, 1]);
    for (parsed_s, saved) in parsed.tiles[0].strokes.iter().zip(&tiles[0].strokes) {
        assert_eq!(parsed_s.style, StrokeStyle::DEFAULT_PEN);
        assert_eq!(parsed_s.offset, saved.offset);
        assert_eq!(&*parsed_s.points, &*saved.points);
    }

    let v3_bookmarks = vec![DocumentBookmark {
        page_id: 0,
        name: "Origin".to_string(),
        pos: CanvasPos::default(),
        view_level: 0,
        zoom: 1.0,
    }];
    let v3_bytes = version_three(&tiles, &camera, &[3_u8; 16], &v3_bookmarks);
    let parsed_v3 = parse(&v3_bytes).unwrap();
    assert_eq!(parsed_v3.meta.space_kind, SpaceKind::Infinite);
    assert!(parsed_v3.meta.infinite_zoom);
    assert_eq!(parsed_v3.bookmarks, v3_bookmarks);

    let resaved = save(
        &parsed.tiles,
        &parsed.camera,
        &parsed.canvas_id,
        &parsed.bookmarks,
        &parsed.meta,
    )
    .unwrap();
    assert_eq!(u16::from_le_bytes([resaved[4], resaved[5]]), FORMAT_WITHOUT_PDF);
}

#[test]
fn unknown_brushes_and_newer_versions_are_refused() {
    let (tiles, camera) = sample();
    let meta = DocumentMeta::infinite_default();
    let mut prefix = Writer { bytes: Vec::new() };
    prefix.pos(&camera.pos);
    prefix.i64(camera.view_level);
    prefix.f64(camera.zoom);
    prefix.u32(tiles.len() as u32);
    prefix.pos(&tiles[0].origin);
    prefix.u32(tiles[0].strokes.len() as u32);
    let brush = 4 + 2 + ID_BYTES + prefix.bytes.len();
    let bytes = save(&tiles, &camera, &[1_u8; 16], &[], &meta).unwrap();
    assert_eq!(bytes[brush], 0, "the first stroke starts with the pen brush");
    let mut unknown = bytes.clone();
    unknown[brush] = 2;
    assert_eq!(parse(&unknown).unwrap_err(), "brush 2 is unknown");
    assert_eq!(classify(&unknown), DocumentClass::Corrupt);
    let mut newer = bytes.clone();
    newer[4] = (FORMAT_VERSION + 1) as u8;
    assert_eq!(classify(&newer), DocumentClass::NewerVersion);
    assert!(parse(&newer).unwrap_err().contains("newer"));
}

#[test]
fn every_truncation_is_rejected_without_panicking() {
    let (camera, bookmarks, meta) = v4_pages_sample();
    let bytes = save(&[], &camera, &[1_u8; 16], &bookmarks, &meta).unwrap();
    for end in 0..bytes.len() {
        assert!(!parse(&bytes[..end]).unwrap_err().is_empty(), "prefix {end}");
    }
    let mut trailing = bytes.clone();
    trailing.push(0);
    assert!(parse(&trailing).is_err());
}

#[test]
fn rejects_broken_headers_and_values() {
    let (tiles, camera) = sample();
    let id = [1_u8; 16];
    let meta = DocumentMeta::infinite_default();
    let bytes = save(&tiles, &camera, &id, &[], &meta).unwrap();
    let mut broken = bytes.clone();
    broken[0] = b'X';
    assert_eq!(parse(&broken).unwrap_err(), "this file is not a Canvelis canvas");
    for version in [0_u8, (FORMAT_VERSION + 1) as u8] {
        let mut broken = bytes.clone();
        broken[4] = version;
        broken[5] = 0;
        assert!(parse(&broken).is_err(), "version {version}");
    }
    assert_eq!(parse(&broken[..2]).unwrap_err(), "the file ends early");

    let mut writer = Writer { bytes: Vec::new() };
    writer.bytes.extend_from_slice(&MAGIC);
    writer.u16(FORMAT_VERSION);
    writer.bytes.extend_from_slice(&id);
    writer.pos(&CanvasPos::default());
    writer.i64(0);
    writer.f64(0.0);
    let zero_zoom = writer.bytes.clone();
    writer.bytes.clear();
    writer.bytes.extend_from_slice(&MAGIC);
    writer.u16(FORMAT_VERSION);
    writer.bytes.extend_from_slice(&id);
    writer.pos(&CanvasPos::default());
    writer.i64(0);
    writer.f64(f64::NAN);
    let nan_zoom = writer.bytes.clone();

    writer.bytes.clear();
    writer.bytes.extend_from_slice(&MAGIC);
    writer.u16(FORMAT_WITHOUT_ORDER);
    writer.bytes.extend_from_slice(&id);
    writer.pos(&CanvasPos::default());
    writer.i64(0);
    writer.f64(1.0);
    writer.u32(1);
    writer.pos(&CanvasPos::default());
    writer.u32(1);
    writer.u8(0);
    writer.u32(StrokeStyle::DEFAULT_PEN.color);
    writer.u32(0);
    writer.f32(0.0);
    writer.f32(0.0);
    writer.u32(0);
    let empty_stroke = writer.bytes.clone();
    let mut nan_point = empty_stroke.clone();
    nan_point.pop();
    nan_point.extend_from_slice(&1_u32.to_le_bytes());
    nan_point.extend_from_slice(&f32::NAN.to_le_bytes());
    nan_point.extend_from_slice(&0.0_f32.to_le_bytes());
    nan_point.extend_from_slice(&0.0_f32.to_le_bytes());
    let mut negative_width = empty_stroke.clone();
    negative_width.pop();
    negative_width.extend_from_slice(&1_u32.to_le_bytes());
    negative_width.extend_from_slice(&0.0_f32.to_le_bytes());
    negative_width.extend_from_slice(&0.0_f32.to_le_bytes());
    negative_width.extend_from_slice(&(-1.0_f32).to_le_bytes());
    let mut huge_count = empty_stroke.clone();
    huge_count.pop();
    huge_count.extend_from_slice(&u32::MAX.to_le_bytes());
    let mut huge_cell = empty_stroke.clone();
    huge_cell.splice(22..26, (MAX_CELL_BYTES as u32 + 1).to_le_bytes());

    for (name, bytes) in [
        ("zero zoom", &zero_zoom[..]),
        ("nan zoom", &nan_zoom[..]),
        ("empty stroke", &empty_stroke[..]),
        ("nan point", &nan_point[..]),
        ("negative width", &negative_width[..]),
        ("huge point count", &huge_count[..]),
        ("huge cell", &huge_cell[..]),
    ] {
        assert!(!parse(bytes).unwrap_err().is_empty(), "{name}");
    }

    let mut deep = empty_stroke.clone();
    deep.splice(22..30, 4097_i64.to_le_bytes());
    assert!(!parse(&deep).unwrap_err().is_empty(), "level out of range");
    assert_eq!(
        save(&tiles, &camera, &[0_u8; 15], &[], &meta).unwrap_err(),
        "the canvas id is 15 bytes, not 16"
    );
}

#[test]
fn rejects_i64_min_levels_and_out_of_range_zoom_without_panicking() {
    let mut cam_pos_min = Writer { bytes: Vec::new() };
    cam_pos_min.bytes.extend_from_slice(&MAGIC);
    cam_pos_min.u16(FORMAT_VERSION);
    cam_pos_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
    cam_pos_min.i64(i64::MIN);
    cam_pos_min.bigint(&0.into());
    cam_pos_min.bigint(&0.into());
    cam_pos_min.f32(0.0);
    cam_pos_min.f32(0.0);
    cam_pos_min.i64(0);
    cam_pos_min.f64(1.0);
    cam_pos_min.u32(0);
    cam_pos_min.u32(0);
    assert!(parse(&cam_pos_min.bytes).is_err());

    let mut view_level_min = Writer { bytes: Vec::new() };
    view_level_min.bytes.extend_from_slice(&MAGIC);
    view_level_min.u16(FORMAT_VERSION);
    view_level_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
    view_level_min.pos(&CanvasPos::default());
    view_level_min.i64(i64::MIN);
    view_level_min.f64(1.0);
    view_level_min.u32(0);
    view_level_min.u32(0);
    assert!(parse(&view_level_min.bytes).is_err());

    let mut tile_level_min = Writer { bytes: Vec::new() };
    tile_level_min.bytes.extend_from_slice(&MAGIC);
    tile_level_min.u16(FORMAT_WITHOUT_ORDER);
    tile_level_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
    tile_level_min.pos(&CanvasPos::default());
    tile_level_min.i64(0);
    tile_level_min.f64(1.0);
    tile_level_min.u32(1);
    tile_level_min.i64(i64::MIN);
    tile_level_min.bigint(&0.into());
    tile_level_min.bigint(&0.into());
    tile_level_min.f32(0.0);
    tile_level_min.f32(0.0);
    tile_level_min.u32(0);
    tile_level_min.u32(0);
    assert!(parse(&tile_level_min.bytes).is_err());

    let (tiles, _) = sample();
    let meta = DocumentMeta::infinite_default();
    for bad_zoom in [
        0.0,
        -1.0,
        0.5,
        f64::MIN_POSITIVE,
        1e-300,
        LEVEL_SCALE,
        1e300,
        f64::MAX,
        f64::INFINITY,
        f64::NAN,
    ] {
        let bad_cam = Camera { zoom: bad_zoom, ..Camera::default() };
        let bytes = save(&tiles, &bad_cam, &[1_u8; ID_BYTES], &[], &meta).unwrap();
        assert!(parse(&bytes).is_err(), "zoom {bad_zoom} should be rejected");
    }

    for good_zoom in [1.0, LEVEL_SCALE - 1.0] {
        let good_cam = Camera { zoom: good_zoom, ..Camera::default() };
        let bytes = save(&tiles, &good_cam, &[1_u8; ID_BYTES], &[], &meta).unwrap();
        assert!(parse(&bytes).is_ok(), "zoom {good_zoom} should be accepted");
    }
}

#[test]
fn replace_canvas_id_updates_readable_v1_v2_v3_v4_and_preserves_bookmarks() {
    let (tiles, camera) = sample();
    let old_id = [1_u8; ID_BYTES];
    let new_id = [42_u8; ID_BYTES];
    let bookmarks = vec![
        DocumentBookmark {
            page_id: 0,
            name: "Formulas".to_string(),
            pos: CanvasPos::default().shifted([24.5, -18.25]),
            view_level: 1,
            zoom: 4.5,
        },
        DocumentBookmark {
            page_id: 0,
            name: "Summary".to_string(),
            pos: CanvasPos::default(),
            view_level: 0,
            zoom: 1.0,
        },
    ];

    let v3_bytes = version_three(&tiles, &camera, &old_id, &bookmarks);
    let reid_v3 = replace_canvas_id(&v3_bytes, &new_id).unwrap();
    assert_ne!(reid_v3, v3_bytes);
    let parsed_v3 = parse(&reid_v3).unwrap();
    assert_eq!(parsed_v3.canvas_id, new_id);
    assert_eq!(parsed_v3.tiles.len(), 1);
    assert_eq!(parsed_v3.bookmarks, bookmarks);
    assert_eq!(parse(&v3_bytes).unwrap().canvas_id, old_id);

    let v2_bytes = version_two(&tiles, &camera, &old_id);
    let reid_v2 = replace_canvas_id(&v2_bytes, &new_id).unwrap();
    let parsed_v2 = parse(&reid_v2).unwrap();
    assert_eq!(parsed_v2.canvas_id, new_id);
    assert_eq!(parsed_v2.tiles.len(), 1);
    assert!(parsed_v2.bookmarks.is_empty());

    let v1_bytes = version_one(&tiles, &camera, &old_id);
    let reid_v1 = replace_canvas_id(&v1_bytes, &new_id).unwrap();
    assert_eq!(parse(&reid_v1).unwrap().canvas_id, new_id);

    let (v4_cam, v4_bm, v4_meta) = v4_pages_sample();
    let v4_bytes = save(&[], &v4_cam, &old_id, &v4_bm, &v4_meta).unwrap();
    let reid_v4 = replace_canvas_id(&v4_bytes, &new_id).unwrap();
    let parsed_v4 = parse(&reid_v4).unwrap();
    assert_eq!(parsed_v4.canvas_id, new_id);
    assert_eq!(parsed_v4.bookmarks, v4_bm);
    assert_eq!(parsed_v4.meta.pages.len(), 2);

    assert!(replace_canvas_id(b"corrupt", &new_id).is_none());
    let mut newer = v4_bytes.clone();
    newer[4..6].copy_from_slice(&(FORMAT_VERSION + 1).to_le_bytes());
    assert!(replace_canvas_id(&newer, &new_id).is_none());
    assert!(replace_canvas_id(&v4_bytes, &[7_u8; 15]).is_none());
}

#[test]
fn v3_bookmarks_truncation_and_malformed_bounds_are_rejected() {
    let (tiles, camera) = sample();
    let meta = DocumentMeta::infinite_default();
    let bookmark = DocumentBookmark {
        page_id: 0,
        name: "Intro".to_string(),
        pos: CanvasPos::default().shifted([5.0, -7.5]),
        view_level: 0,
        zoom: 2.5,
    };
    let valid = save(&tiles, &camera, &[5_u8; ID_BYTES], std::slice::from_ref(&bookmark), &meta).unwrap();
    for end in 0..valid.len() {
        assert!(parse(&valid[..end]).is_err(), "truncated at {end}");
    }

    let too_long_name = "a".repeat(MAX_BOOKMARK_NAME_BYTES + 1);
    assert!(save(
        &tiles,
        &camera,
        &[5_u8; ID_BYTES],
        &[DocumentBookmark { name: too_long_name, ..bookmark.clone() }],
        &meta,
    )
    .is_err());

    let mut writer = Writer {
        bytes: version_two(&tiles, &camera, &[5_u8; ID_BYTES]),
    };
    writer.bytes[4..6].copy_from_slice(&3_u16.to_le_bytes());
    writer.u32(1);
    writer.u32(2);
    writer.bytes.extend_from_slice(&[0xFF, 0xFE]);
    writer.pos(&bookmark.pos);
    writer.i64(0);
    writer.f64(1.0);
    assert!(parse(&writer.bytes).is_err());

    let mut bad_zoom = Writer {
        bytes: version_two(&tiles, &camera, &[5_u8; ID_BYTES]),
    };
    bad_zoom.bytes[4..6].copy_from_slice(&3_u16.to_le_bytes());
    bad_zoom.u32(1);
    bad_zoom.u32(1);
    bad_zoom.bytes.push(b'A');
    bad_zoom.pos(&bookmark.pos);
    bad_zoom.i64(0);
    bad_zoom.f64(0.5);
    assert!(parse(&bad_zoom.bytes).is_err());
}

#[test]
fn parsing_equal_images_shares_bytes_and_preserves_both_ids() {
    let (camera, bookmarks, mut meta) = v4_pages_sample();
    meta.assets[1] = ImageAsset { id: 2, ..meta.assets[0].clone() };
    let saved = save(&[], &camera, &[8; ID_BYTES], &bookmarks, &meta).unwrap();
    let assets = parse(&saved).unwrap().meta.assets;
    assert_eq!(assets, meta.assets);
    assert!(Arc::ptr_eq(&assets[0].bytes, &assets[1].bytes));
}

#[test]
fn v4_rejects_malicious_assets_dimensions_and_dangling_references() {
    let (camera, bookmarks, base_meta) = v4_pages_sample();
    let id = [8_u8; 16];

    let mut bad_png = base_meta.clone();
    bad_png.assets[0].bytes = Arc::from(&b"not-a-png"[..]);
    assert!(save(&[], &camera, &id, &bookmarks, &bad_png).is_err());

    let mut oversized = base_meta.clone();
    let mut bytes = tiny_png();
    bytes.resize(MAX_IMAGE_ASSET_BYTES + 1, 0);
    oversized.assets[0].bytes = bytes.into();
    assert!(save(&[], &camera, &id, &bookmarks, &oversized).is_err());

    let mut too_many_assets = base_meta.clone();
    too_many_assets.assets = (1..=(MAX_IMAGE_ASSETS as u32 + 1))
        .map(|aid| sample_asset(aid, ImageMime::Png, 10, 10, tiny_png()))
        .collect();
    assert!(save(&[], &camera, &id, &bookmarks, &too_many_assets).is_err());

    let mut total_overflow = base_meta.clone();
    let mut four_mb = tiny_png();
    four_mb.resize(MAX_IMAGE_ASSET_BYTES, 0);
    let large = sample_asset(1, ImageMime::Png, 100, 100, four_mb);
    total_overflow.assets = (1..=9_u32)
        .map(|id| ImageAsset { id, ..large.clone() })
        .collect();
    assert!(save(&[], &camera, &id, &bookmarks, &total_overflow).is_err());

    let mut dangling_cover = base_meta.clone();
    dangling_cover.cover = CoverKind::Image { asset_id: 999 };
    assert!(save(&[], &camera, &id, &bookmarks, &dangling_cover).is_err());

    let mut img_on_infinite = DocumentMeta::infinite_default();
    img_on_infinite.default_paper.pattern = PaperPattern::CustomImage;
    img_on_infinite.default_paper.image_asset_id = Some(1);
    img_on_infinite.assets = vec![sample_asset(1, ImageMime::Png, 10, 10, tiny_png())];
    assert!(save(&[], &camera, &id, &[], &img_on_infinite).is_err());

    for bad_w in [49.9, 2000.1, f64::NAN, f64::INFINITY] {
        let mut bad_dim = base_meta.clone();
        bad_dim.page_width_mm = bad_w;
        assert!(save(&[], &camera, &id, &bookmarks, &bad_dim).is_err());
    }

    let mut dup_page_id = base_meta.clone();
    dup_page_id.pages[1].id = dup_page_id.pages[0].id;
    assert!(save(&[], &camera, &id, &bookmarks, &dup_page_id).is_err());

    let mut zero_pages = base_meta.clone();
    zero_pages.pages.clear();
    assert!(save(&[], &camera, &id, &bookmarks, &zero_pages).is_err());
}

#[test]
fn v5_accepts_only_valid_optional_zoom_limits() {
    let (tiles, camera) = sample();
    let mut bytes = save(&tiles, &camera, &[7; ID_BYTES], &[], &DocumentMeta::infinite_default()).unwrap();
    let limits = |min: f64, max: f64| [min.to_le_bytes(), max.to_le_bytes()].concat();
    let mut newer = bytes.clone();
    newer.extend(limits(0.5, 8.0));
    assert!(parse(&newer).is_err());

    bytes.truncate(bytes.len() - 8);
    bytes[4] = 5;
    let end = bytes.len();
    assert_eq!(parse(&bytes).unwrap().tiles[0].strokes.len(), 2);
    for (min, max) in [(0.1, 16.0), (0.5, 8.0)] {
        bytes.truncate(end);
        bytes.extend(limits(min, max));
        let parsed = parse(&bytes).unwrap();
        assert_eq!(parsed.tiles[0].strokes[1].points, tiles[0].strokes[1].points);
    }
    assert!(parse(&bytes[..end + 8]).is_err());
    bytes.push(0);
    assert!(parse(&bytes).is_err());
    for (min, max) in [(0.0, 0.0), (0.1, 17.0), (2.0, 1.0), (f64::NAN, 1.0), (1.0, 1.0000001)] {
        bytes.truncate(end);
        bytes.extend(limits(min, max));
        assert!(parse(&bytes).is_err());
    }
}

#[test]
fn v5_drawn_zoom_and_v4_backwards_compatibility() {
    let (mut tiles, camera) = sample();
    tiles[0].strokes[0].drawn_zoom = 1.0;
    tiles[0].strokes[1].drawn_zoom = 2.0;
    let mut meta = DocumentMeta::infinite_default();
    meta.infinite_zoom = false;
    let id = [19_u8; ID_BYTES];

    let bytes = save(&tiles, &camera, &id, &[], &meta).unwrap();
    let parsed = parse(&bytes).unwrap();
    assert_eq!(parsed.tiles[0].strokes[0].drawn_zoom, 1.0);
    assert_eq!(parsed.tiles[0].strokes[1].drawn_zoom, 2.0);

    let mut v4_writer = Writer { bytes: Vec::new() };
    v4_writer.bytes.extend_from_slice(&MAGIC);
    v4_writer.u16(4);
    v4_writer.bytes.extend_from_slice(&id);
    v4_writer.pos(&camera.pos);
    v4_writer.i64(camera.view_level);
    v4_writer.f64(camera.zoom);
    v4_writer.tiles(scene_of(tiles.clone(), vec![]).tiles(), 4).unwrap();
    v4_writer.u32(0);
    v4_writer.u8(0);
    v4_writer.bool(false);
    v4_writer.paper(&meta.default_paper);
    v4_writer.u32(0);
    let parsed_v4 = parse(&v4_writer.bytes).unwrap();
    assert_eq!(parsed_v4.tiles[0].strokes[0].drawn_zoom, 0.0);
}

fn pinned(id: u32, asset_id: u32, level: i64) -> Embed {
    let origin = CanvasPos { level, ..CanvasPos::default() }.shifted([-23.5, 17.25]);
    Embed {
        id, name: format!("Image {id}"), content: EmbedContent::Image { asset_id },
        place: EmbedPlace::Pinned { origin, size: [3.125, 9.5], window: 340.0 },
        order: OrderKey::default(), damaged: false,
    }
}

fn encoded(meta: &DocumentMeta) -> Result<Vec<u8>, String> {
    save(&[], &Camera::default(), &[4; ID_BYTES], &[], meta)
}

#[test]
fn format_six_preserves_places_order_and_missing_images() {
    for mut meta in [DocumentMeta::infinite_default(), v4_pages_sample().2] {
        meta.assets.push(sample_asset(3, ImageMime::Png, 10, 10, tiny_png()));
        meta.assets.push(sample_asset(4, ImageMime::Jpeg, 10, 10, tiny_jpeg()));
        let list = if meta.pages.is_empty() { &mut meta.embeds } else { &mut meta.pages[1].embeds };
        list.extend([pinned(1, 3, 0), pinned(2, 3, 4), pinned(3, 3, 21), pinned(4, 99, 0)]);
        list[3].damaged = true;
        for (id, state) in [(5, FloatingState::Open), (6, FloatingState::Minimized), (7, FloatingState::Closed)] {
            let mut e = pinned(id, if id == 7 { 4 } else { 3 }, 0);
            e.place = EmbedPlace::Floating { rect: [-1.25, 4.5, 77.0, 35.0], window: 340.0, state };
            meta.floating_embeds.push(e);
        }
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 6);
        assert_eq!(classify(&bytes), DocumentClass::Readable);
        let copy = replace_canvas_id(&bytes, &[7; ID_BYTES]).unwrap();
        assert_eq!(&copy[22..], &bytes[22..]);
        let loaded = parse(&copy).unwrap().meta;
        assert!(loaded.all_embeds().eq(meta.all_embeds()));
        assert_eq!(loaded.assets, meta.assets);
        assert_eq!(encoded(&loaded).unwrap(), bytes);
    }
}

fn pdf(link: PdfLink) -> PdfEmbed {
    let mark = |page, shape| PdfMark { page, color: 0x66F5_C518, shape };
    let marks = vec![
        mark(41, PdfShape::Ink { highlighter: true, width: 0.01, points: Arc::from([[0.125, 0.5], [0.25, 0.625]]) }),
        mark(60, PdfShape::Note { at: [0.9, 0.25], text: "ملاحظة".into() }),
        mark(42, PdfShape::Text {
            kind: PdfTextMark::StrikeOut, lines: Arc::from([[0.125, 0.25, 0.5, 0.3125]]), words: "one line".into(),
        }),
    ];
    PdfEmbed {
        window_size: None, link, pages: vec![PageRange { first: 40, count: 12 }, PageRange { first: 60, count: 1 }],
        view: PdfView { page: 41, down: 0.25, across: 0.125, zoom: 1.5 }, marks: Arc::new(marks), marks_stay: true,
    }
}

fn with_pdf(id: u32, pdf: PdfEmbed) -> Embed {
    let mut embed = Embed { content: EmbedContent::Pdf(Arc::new(pdf)), ..pinned(id, 1, 0) };
    if let EmbedPlace::Pinned { window, .. } = &mut embed.place { *window = 612.5; }
    embed
}

#[test]
fn full_length_alone_needs_format_15_and_both_sizes_are_checked() {
    let mut meta = DocumentMeta::infinite_default();
    let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
    meta.embeds.push(with_pdf(1, book.clone()));
    let old = encoded(&meta).unwrap();
    assert_eq!(old[4], 10);
    assert_eq!(encoded(&parse(&old).unwrap().meta).unwrap(), old);
    book.window_size = Some([612.5, 400.25]);
    meta.embeds.push(with_pdf(2, book));
    let long = &mut meta.embeds[1];
    long.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [612.5, 371000.75], window: 612.5 };
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 15);
    assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
    for value in [371000.75_f64, 400.25] {
        let at = bytes.windows(8).position(|b| b == value.to_le_bytes()).unwrap();
        for bad in [0.0_f64, -1.0, f64::INFINITY, f64::NAN, 1e20] {
            let mut broken = bytes.clone();
            broken[at..at + 8].copy_from_slice(&bad.to_le_bytes());
            assert!(parse(&broken).is_err());
        }
    }
    meta.embeds[0].place = meta.embeds[1].place.clone();
    assert!(encoded(&meta).is_err());
}

#[test]
fn ordered_pdfs_only_extend_the_height_limit_for_the_column() {
    let mut meta = DocumentMeta::infinite_default();
    let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
    let mut item = with_pdf(1, book.clone());
    item.order = key(&[0x81]);
    item.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [540.0, 16384.0], window: 540.0 };
    meta.embeds.push(item);
    let old = encoded(&meta).unwrap();
    assert_eq!(old[4], 14);
    book.window_size = Some([540.0, 16384.0]);
    meta.embeds[0].content = EmbedContent::Pdf(Arc::new(book));
    for (width, height, valid) in [(540.0, 1e8, true), (540.0, 1e8 + 1.0, false), (16385.0, 371000.0, false)] {
        meta.embeds[0].place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [width, height], window: width };
        let bytes = encoded(&meta);
        assert_eq!(bytes.is_ok(), valid);
        if let Ok(bytes) = bytes {
            assert_eq!(bytes[4], 15);
            assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
        }
    }
    assert_eq!(encoded(&parse(&old).unwrap().meta).unwrap(), old);
}

#[test]
fn pdfs_keep_their_links_pages_view_marks_and_window() {
    for mut meta in [DocumentMeta::infinite_default(), v4_pages_sample().2] {
        let without = encoded(&meta).unwrap();
        assert_eq!(without[4], 6);
        let list = if meta.pages.is_empty() { &mut meta.embeds } else { &mut meta.pages[1].embeds };
        list.extend([with_pdf(1, pdf(PdfLink::Copy { file_name: "كتاب 1a2b.pdf".into() })), pinned(2, 99, 0)]);
        list[1].damaged = true;
        let mut floating = with_pdf(3, pdf(PdfLink::Original { path: "/home/me/book.pdf".into() }));
        floating.place = EmbedPlace::Floating { rect: [1.0, 2.0, 300.0, 400.0], window: 300.0, state: FloatingState::Open };
        meta.floating_embeds.push(floating);
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 10);
        let loaded = parse(&bytes).unwrap().meta;
        assert!(loaded.all_embeds().eq(meta.all_embeds()));
        assert_eq!(encoded(&loaded).unwrap(), bytes);
        for end in without.len()..bytes.len() {
            assert!(parse(&bytes[..end]).is_err(), "prefix {end}");
        }
        let mut older = bytes;
        let width = older.windows(8).position(|w| w == 612.5_f64.to_le_bytes()).unwrap();
        older.drain(width..width + 8);
        let mut first = with_pdf(1, pdf(PdfLink::Copy { file_name: "كتاب 1a2b.pdf".into() }));
        if let EmbedPlace::Pinned { window, .. } = &mut first.place { *window = 540.0; }
        for version in [7, 9] {
            older[4] = version;
            assert_eq!(parse(&older).unwrap().meta.all_embeds().find(|e| e.id == 1), Some(&first));
        }
        older[4] = 6;
        assert_eq!(classify(&older), DocumentClass::Corrupt);
    }
    let mut floating = with_pdf(3, pdf(PdfLink::Original { path: "/home/me/book.pdf".into() }));
    floating.place = EmbedPlace::Floating { rect: [1.0, 2.0, 300.0, 400.0], window: 300.0, state: FloatingState::Open };
    let mut meta = DocumentMeta::infinite_default();
    meta.floating_embeds.push(floating);
    assert_eq!(encoded(&meta).unwrap()[4], 7, "an older app can still open a floating PDF");
}

#[test]
fn a_website_keeps_a_picture_and_its_page_width_only_while_it_is_pinned() {
    let mut meta = DocumentMeta::infinite_default();
    let web = |address: &str| Embed {
        content: EmbedContent::Web { address: address.into(), picture: None },
        place: EmbedPlace::Floating { rect: [1.0, 2.0, 300.0, 400.0], window: 300.0, state: FloatingState::Closed }, ..pinned(4, 1, 0)
    };
    meta.floating_embeds.push(web("https://مثال.example/a?b=1"));
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 9);
    let loaded = parse(&bytes).unwrap().meta;
    assert_eq!(loaded.floating_embeds, meta.floating_embeds);
    assert_eq!(encoded(&loaded).unwrap(), bytes);
    let mut older = bytes.clone();
    older[4] = 7;
    assert_eq!(classify(&older), DocumentClass::Corrupt);
    let shown = |picture, window| Embed {
        content: EmbedContent::Web { address: "https://a.example/".into(), picture },
        place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [280.0, 310.0], window }, ..pinned(5, 1, 0)
    };
    meta.embeds.push(shown(Some(1), 560.0));
    let bytes_with_picture = encoded(&meta).unwrap();
    assert_eq!(parse(&bytes_with_picture).unwrap().meta.embeds, [Embed { damaged: true, ..shown(Some(1), 560.0) }]);
    let width = bytes_with_picture.windows(8).position(|w| w == 560.0_f64.to_le_bytes()).unwrap();
    let mut eight = bytes_with_picture;
    eight.drain(width..width + 8);
    eight[4] = 8;
    assert_eq!(parse(&eight).unwrap().meta.embeds, [Embed { damaged: true, ..shown(Some(1), 280.0) }]);
    for size in [[60000.0, 90000.0], [0.5, 0.3]] {
        let mut far = meta.clone();
        far.embeds[0].place = EmbedPlace::Pinned { origin: CanvasPos::default(), size, window: 777.0 };
        let mut eight = encoded(&far).unwrap();
        let width = eight.windows(8).position(|w| w == 777.0_f64.to_le_bytes()).unwrap();
        eight.drain(width..width + 8);
        eight[4] = 8;
        let opened = parse(&eight).unwrap().meta;
        assert_eq!(parse(&encoded(&opened).unwrap()).unwrap().meta.embeds, opened.embeds, "{size:?}");
    }
    for (picture, window) in [(None, 560.0), (Some(0), 560.0), (Some(1), 0.0), (Some(1), f64::NAN), (Some(1), 1e9)] {
        meta.embeds[0] = shown(picture, window);
        assert!(encoded(&meta).is_err());
    }
    meta.embeds.clear();
    let mut other = bytes;
    let scheme = other.windows(8).position(|w| w == b"https://").unwrap();
    other[scheme..scheme + 8].copy_from_slice(b"file:///");
    assert!(parse(&other).is_err());
    meta.floating_embeds[0] = web("file:///etc/passwd");
    assert!(encoded(&meta).is_err());
}

#[test]
fn only_a_scaled_floating_window_needs_format_eleven_and_it_keeps_its_page_width() {
    let web = |width: f64| Embed {
        content: EmbedContent::Web { address: "https://a.example/".into(), picture: None },
        place: EmbedPlace::Floating { rect: [1.0, 2.0, 336.0, 372.0], window: width, state: FloatingState::Minimized }, ..pinned(4, 1, 0)
    };
    let book = |width: f64| Embed {
        content: EmbedContent::Pdf(Arc::new(pdf(PdfLink::Copy { file_name: "a.pdf".into() }))), id: 5, ..web(width)
    };
    let mut meta = DocumentMeta::infinite_default();
    meta.floating_embeds = vec![book(336.0)];
    assert_eq!(encoded(&meta).unwrap()[4], 7);
    meta.floating_embeds.push(web(336.0));
    let unscaled = encoded(&meta).unwrap();
    assert_eq!(unscaled[4], 9);
    assert_eq!(parse(&unscaled).unwrap().meta.floating_embeds, meta.floating_embeds);
    meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
    let mut picture = pinned(6, 1, 0);
    picture.place = EmbedPlace::Floating { rect: [1.0, 2.0, 30.0, 40.0], window: 340.0, state: FloatingState::Open };
    for scaled in [web(560.0), book(560.0), web(210.0)] {
        meta.floating_embeds = vec![book(336.0), picture.clone(), scaled];
        meta.floating_embeds[0].id = 7;
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 11);
        let loaded = parse(&bytes).unwrap().meta;
        assert_eq!(loaded.floating_embeds, meta.floating_embeds);
        assert_eq!(encoded(&loaded).unwrap(), bytes);
        for end in unscaled.len() - 300..bytes.len() {
            assert!(parse(&bytes[..end]).is_err(), "prefix {end}");
        }
    }
    meta.floating_embeds = vec![web(560.0)];
    let bytes = encoded(&meta).unwrap();
    let width = bytes.windows(8).position(|w| w == 560.0_f64.to_le_bytes()).unwrap();
    for bad in [0.0, -560.0, 0.5, 1e9, f64::NAN, f64::INFINITY] {
        let mut damaged = bytes.clone();
        damaged[width..width + 8].copy_from_slice(&bad.to_le_bytes());
        assert_eq!(classify(&damaged), DocumentClass::Corrupt, "{bad}");
        meta.floating_embeds = vec![web(bad)];
        assert!(encoded(&meta).is_err(), "{bad}");
    }
}

#[test]
fn an_image_keeps_its_page_width_and_an_older_one_opens_with_a_width_that_suits_its_size() {
    let image = |id, size: [f64; 2], window| Embed {
        damaged: true, place: EmbedPlace::Pinned { origin: CanvasPos::default(), size, window }, ..pinned(id, 9, 0)
    };
    let floating = |id, side: f64, window| Embed {
        place: EmbedPlace::Floating { rect: [1.0, 2.0, side, side], window, state: FloatingState::Open }, ..image(id, [1.0; 2], 0.0)
    };
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds = vec![image(1, [64.0, 48.0], 340.0), image(2, [810.0, 540.0], 810.0), image(3, [7200.0, 4800.0], 1024.0), image(4, [0.01, 900.0], 340.0)];
    meta.floating_embeds = vec![floating(5, 96.0, 340.0), floating(6, 500.0, 500.0)];
    let six = encoded(&meta).unwrap();
    assert_eq!(six[4], 6, "an older app can still open images that kept the width they started with");
    assert!(parse(&six).unwrap().meta.all_embeds().eq(meta.all_embeds()));

    let scaled = Embed {
        content: EmbedContent::Web { address: "https://a.example/".into(), picture: None }, damaged: false, ..floating(7, 300.0, 560.0)
    };
    let mut eleven = meta.clone();
    eleven.floating_embeds.push(scaled);
    let bytes = encoded(&eleven).unwrap();
    assert_eq!(bytes[4], 11);
    assert!(parse(&bytes).unwrap().meta.all_embeds().eq(eleven.all_embeds()));

    for changed in [image(1, [64.0, 48.0], 212.5), floating(5, 96.0, 212.5)] {
        let mut resized = meta.clone();
        let place = if changed.id == 1 { &mut resized.embeds[0] } else { &mut resized.floating_embeds[0] };
        *place = changed;
        let bytes = encoded(&resized).unwrap();
        assert_eq!(bytes[4], 12);
        let loaded = parse(&bytes).unwrap().meta;
        assert!(loaded.all_embeds().eq(resized.all_embeds()));
        assert_eq!(encoded(&loaded).unwrap(), bytes);
        let width = bytes.windows(8).position(|w| w == 212.5_f64.to_le_bytes()).unwrap();
        for bad in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            let mut damaged = bytes.clone();
            damaged[width..width + 8].copy_from_slice(&bad.to_le_bytes());
            assert_eq!(classify(&damaged), DocumentClass::Corrupt, "{bad}");
        }
    }
}

fn text(id: u32, words: &str) -> Embed {
    Embed {
        id, name: format!("Text {id}"), content: EmbedContent::Text(Arc::new(TextEmbed::new(words.into(), 0xFF1B_2340, 20.0, 400.0))),
        place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [60.5, 35.25], window: 121.0 },
        order: OrderKey::default(), damaged: false,
    }
}

#[test]
fn ordered_pdf_and_text_keep_the_lowest_compatible_format() {
    let mut meta = DocumentMeta::infinite_default();
    let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
    let mut item = with_pdf(1, book.clone());
    item.order = key(&[0x81]);
    meta.embeds = vec![text(2, "Margin"), item];
    for version in [14, 15, 16] {
        if version == 15 {
            book.window_size = Some([612.5, 400.25]);
            meta.embeds[1].content = EmbedContent::Pdf(Arc::new(book.clone()));
            meta.embeds[1].place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [612.5, 371000.75], window: 612.5 };
        }
        if version == 16 {
            let EmbedContent::Text(words) = &mut meta.embeds[0].content else { unreachable!() };
            *words = Arc::new((**words).clone().with_background(Some(0xFFFF_FFFF)));
        }
        let mut bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], version);
        assert_eq!(classify(&bytes), DocumentClass::Readable);
        let reopened = parse(&bytes).unwrap().meta;
        assert_eq!(reopened.embeds, meta.embeds);
        assert_eq!(encoded(&reopened).unwrap(), bytes);
        bytes[4..6].copy_from_slice(&u16::MAX.to_le_bytes());
        assert_eq!(classify(&bytes), DocumentClass::NewerVersion);
        assert!(parse(&bytes).err().unwrap().contains("newer than this app"));
    }
}

#[test]
fn visual_versions_round_trip_with_full_length_and_floating_text() {
    let mut meta = DocumentMeta::infinite_default();
    let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
    book.window_size = Some([612.5, 400.25]);
    let mut column = with_pdf(1, book);
    column.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [612.5, 371000.75], window: 612.5 };
    meta.embeds.push(column);
    let mut words = text(2, "Floating");
    words.place = EmbedPlace::Floating { rect: [20.0, 40.0, 200.0, 70.0], window: 100.0, state: FloatingState::Open };
    meta.floating_embeds.push(words);
    let old = encoded(&meta).unwrap();
    assert_eq!(old[4], 16);
    meta.assets.push(sample_asset(1, ImageMime::Png, 1, 1, tiny_png()));
    let versions = Arc::from([Arc::from("<html>"), Arc::from("é".repeat(100_000))]);
    meta.embeds.push(Embed { content: EmbedContent::Visual { versions, shown: 1, picture: Some(1) }, ..pinned(3, 1, 0) });
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 17);
    let reopened = parse(&bytes).unwrap().meta;
    assert_eq!(reopened.embeds, meta.embeds);
    assert_eq!(reopened.floating_embeds, meta.floating_embeds);
    let at = bytes.windows(6).position(|b| b == b"<html>").unwrap();
    for (back, value) in [(10, 0), (10, 6), (9, 2), (1, 255), (0, 255)] {
        let mut broken = bytes.clone();
        broken[at - back] = value;
        assert!(parse(&broken).is_err());
    }
    assert!(parse(&bytes[..at + 2]).is_err());
    meta.embeds.pop();
    meta.assets.clear();
    assert_eq!(encoded(&meta).unwrap(), old);
}

#[test]
fn floating_text_without_background_needs_sixteen() {
    let mut meta = DocumentMeta::infinite_default();
    let mut words = text(1, "Floating");
    words.place = EmbedPlace::Floating { rect: [20.0, 40.0, 200.0, 70.0], window: 100.0, state: FloatingState::Open };
    meta.floating_embeds.push(words);
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 16);
    assert_eq!(parse(&bytes).unwrap().meta.floating_embeds, meta.floating_embeds);
}

#[test]
fn text_background_uses_sixteen_only_when_needed() {
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds = vec![text(1, "one"), text(2, "two")];
    let old = encoded(&meta).unwrap();
    assert_eq!(old[4], 13);
    assert_eq!(encoded(&parse(&old).unwrap().meta).unwrap(), old);
    let EmbedContent::Text(words) = &mut meta.embeds[0].content else { unreachable!() };
    *words = Arc::new((**words).clone().with_background(Some(0xFFFF_FFFF)));
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 16);
    assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
    meta.embeds[0] = text(1, "one");
    assert_eq!(encoded(&meta).unwrap(), old);
}

#[test]
fn only_a_canvas_with_text_needs_the_new_format_and_it_keeps_the_text_exactly() {
    let mut meta = DocumentMeta::infinite_default();
    meta.assets.push(sample_asset(1, ImageMime::Png, 1, 1, tiny_png()));
    let mut wide = pinned(1, 1, 0);
    let EmbedPlace::Pinned { window, .. } = &mut wide.place else { unreachable!() };
    *window = 1000.0;
    meta.embeds = vec![wide];
    assert_eq!(encoded(&meta).unwrap()[4], FORMAT_WITHOUT_TEXT as u8, "a canvas without text still opens in older versions");
    meta.embeds.push(text(2, "# مرحبا\n**bold**"));
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], FORMAT_WITHOUT_ORDER as u8);
    assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
}

#[test]
fn damaged_or_oversized_text_never_loses_the_rest_of_the_canvas() {
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds = vec![text(1, "first"), text(2, "MARKER"), text(3, "last")];
    let bytes = encoded(&meta).unwrap();
    let at = bytes.windows(6).position(|w| w == b"MARKER").unwrap();
    let read = |bytes: &[u8]| -> Vec<_> {
        parse(bytes).unwrap().meta.embeds.iter().map(|e| (e.id, e.content.text().unwrap().text.clone())).collect()
    };
    let mut broken = bytes.clone();
    broken[at] = 0xFF;
    assert_eq!(read(&broken), [(1, "first".into()), (2, "\u{FFFD}ARKER".into()), (3, "last".into())]);
    let size = at + 6 + 4;
    let mut broken = bytes.clone();
    broken[size..size + 8].copy_from_slice(&f64::NAN.to_le_bytes());
    assert_eq!(read(&broken), [(1, "first".into()), (3, "last".into())]);
    let mut long = bytes[..at - 4].to_vec();
    long.extend_from_slice(&((MAX_TEXT_BYTES + 3) as u32).to_le_bytes());
    long.extend("é".repeat(MAX_TEXT_BYTES / 2 + 1).bytes().chain(*b"x"));
    long.extend_from_slice(&bytes[at + 6..]);
    let kept = read(&long);
    assert_eq!((kept.len(), kept[1].1.len()), (3, MAX_TEXT_BYTES));
}

#[test]
fn an_older_floating_window_of_any_size_opens_unscaled_and_is_written_back_unchanged() {
    let mut meta = DocumentMeta::infinite_default();
    for (id, side) in [(1, 0.25), (2, 560.0), (3, 90000.0)] {
        meta.floating_embeds.push(Embed {
            content: EmbedContent::Web { address: "https://a.example/".into(), picture: None },
            place: EmbedPlace::Floating { rect: [1.0, 2.0, side, side], window: side, state: FloatingState::Open }, ..pinned(id, 1, 0)
        });
    }
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 9);
    for version in [8, 9, 10] {
        let mut older = bytes.clone();
        older[4] = version;
        let loaded = parse(&older).unwrap().meta;
        assert_eq!(loaded.floating_embeds, meta.floating_embeds);
        assert_eq!(encoded(&loaded).unwrap(), bytes);
    }
}

#[test]
fn a_pdf_that_breaks_its_own_rules_is_refused_on_save_and_open() {
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds.push(with_pdf(1, pdf(PdfLink::Copy { file_name: "a.pdf".into() })));
    let mut bytes = encoded(&meta).unwrap();
    let name = bytes.windows(5).position(|w| w == b"a.pdf").unwrap();
    bytes[name + 1] = b'/';
    assert!(parse(&bytes).is_err());
    meta.embeds[0] = with_pdf(1, pdf(PdfLink::Copy { file_name: "../a.pdf".into() }));
    assert!(encoded(&meta).is_err());
}

#[test]
fn old_formats_have_no_embeds_and_keep_old_asset_limits() {
    let camera = Camera::default();
    let id = [0; ID_BYTES];
    let mut legacy = encoded(&DocumentMeta::infinite_default()).unwrap();
    legacy.truncate(legacy.len() - 8);
    legacy[4] = 4;
    let mut five = legacy.clone();
    five[4] = 5;
    for bytes in [version_one(&[], &camera, &id), version_two(&[], &camera, &id),
        version_three(&[], &camera, &id, &[]), legacy, five.clone()]
    {
        assert_eq!(parse(&bytes).unwrap().meta.all_embeds().count(), 0);
    }
    let offset = five.len() - 4;
    five[offset..].copy_from_slice(&65_u32.to_le_bytes());
    assert!(parse(&five).unwrap_err().contains("too many images"));
    five[4] = (FORMAT_VERSION + 1) as u8;
    assert_eq!(classify(&five), DocumentClass::NewerVersion);
}

#[test]
fn format_six_checks_counts_and_lengths_before_reading_payloads() {
    let mut meta = DocumentMeta::infinite_default();
    let mut bytes = encoded(&meta).unwrap();
    let count = bytes.len() - 12;
    bytes[count..count + 4].copy_from_slice(&265_u32.to_le_bytes());
    assert!(parse(&bytes).unwrap_err().contains("too many images"));
    bytes[count..count + 4].fill(0);
    bytes[count + 4..count + 8].copy_from_slice(&201_u32.to_le_bytes());
    assert!(parse(&bytes).unwrap_err().contains("Too many embeds"));
    meta.assets.push(sample_asset(1, ImageMime::Png, 1, 1, tiny_png()));
    let mut bytes = encoded(&meta).unwrap();
    let length = count + 4 + 13;
    for n in [1024, MAX_EMBED_BYTES as u32 + 1, u32::MAX] {
        bytes[length..length + 4].copy_from_slice(&n.to_le_bytes());
        assert!(parse(&bytes).is_err());
    }
    meta.embeds = (1..=201).map(|id| pinned(id, 1, 0)).collect();
    assert!(encoded(&meta).is_err());
}

#[test]
fn format_six_allows_both_asset_classes_at_capacity() {
    let mut meta = DocumentMeta::infinite_default();
    for id in 1..=264 {
        let mut png = tiny_png();
        png.extend_from_slice(&u32::to_le_bytes(id));
        meta.assets.push(sample_asset(id, ImageMime::Png, 1, 1, png));
        if id > 64 { meta.embeds.push(pinned(id, id, 0)); }
    }
    let mut bytes = encoded(&meta).unwrap();
    assert_eq!(parse(&bytes).unwrap().meta.assets.len(), 264);
    let mut section = Writer { bytes: vec![] };
    section.embeds(&meta.embeds, FORMAT_WITHOUT_PDF, true);
    let start = bytes.len() - section.bytes.len() - 4;
    bytes.truncate(start);
    bytes.extend_from_slice(&[0; 8]);
    assert!(parse(&bytes).is_err());
    meta.embeds.pop();
    assert!(encoded(&meta).is_err());
}

fn padded_image(id: u32, len: usize) -> ImageAsset {
    let mut bytes = tiny_png();
    bytes.resize(len, 0);
    sample_asset(id, ImageMime::Png, 1, 1, bytes)
}

#[test]
fn shared_images_must_fit_both_classes() {
    let mut meta = v4_pages_sample().2;
    meta.assets.push(padded_image(3, MAX_IMAGE_ASSET_BYTES + 1));
    meta.pages[0].embeds.push(pinned(1, 3, 0));
    let mut bytes = encoded(&meta).unwrap();
    assert!(parse(&bytes).is_ok());
    meta.cover = CoverKind::Image { asset_id: 3 };
    assert!(encoded(&meta).is_err());
    let mut suffix = Writer { bytes: vec![] };
    suffix.cover(CoverKind::Image { asset_id: 1 });
    suffix.u32(2);
    suffix.u64(meta.pages[0].id);
    let offset = bytes.windows(suffix.bytes.len()).rposition(|w| w == suffix.bytes).unwrap();
    bytes[offset + 1..offset + 5].copy_from_slice(&3_u32.to_le_bytes());
    assert!(parse(&bytes).is_err());
}

#[test]
fn format_six_checks_inclusive_byte_totals_on_save_and_open() {
    let mut meta = DocumentMeta::infinite_default();
    let full = padded_image(1, MAX_IMAGE_ASSET_BYTES);
    meta.assets = (1..=33).map(|id| ImageAsset { id, ..full.clone() }).collect();
    meta.embeds = (9..=33).map(|id| pinned(id, id, 0)).collect();
    let mut bytes = encoded(&meta).unwrap();
    assert!(parse(&bytes).is_ok());
    let count = encoded(&DocumentMeta::infinite_default()).unwrap().len() - 12;
    let last_len = count + 4 + 32 * (17 + MAX_IMAGE_ASSET_BYTES) + 13;
    bytes[last_len..last_len + 4].copy_from_slice(&(MAX_IMAGE_ASSET_BYTES as u32 + 1).to_le_bytes());
    assert!(parse(&bytes).unwrap_err().contains("total embedded image size"));
    let first_len = count + 4 + 13;
    bytes[first_len..first_len + 4].copy_from_slice(&(MAX_IMAGE_ASSET_BYTES as u32 - 1).to_le_bytes());
    bytes.remove(first_len + 3 + MAX_IMAGE_ASSET_BYTES);
    bytes.insert(last_len + 3 + MAX_IMAGE_ASSET_BYTES, 0);
    assert!(parse(&bytes).unwrap_err().contains("Embed images exceed limit"));
    drop(bytes);
    meta.assets[32] = padded_image(33, MAX_IMAGE_ASSET_BYTES + 1);
    meta.assets[0] = padded_image(1, MAX_IMAGE_ASSET_BYTES - 1);
    assert!(encoded(&meta).is_err());
    meta.assets[0] = full;
    meta.assets.truncate(8);
    meta.embeds.clear();
    meta.assets[7] = padded_image(8, MAX_IMAGE_ASSET_BYTES - tiny_png().len() + 1);
    meta.assets.push(sample_asset(9, ImageMime::Png, 1, 1, tiny_png()));
    assert!(encoded(&meta).is_err());
    meta.embeds.push(pinned(1, 9, 0));
    let mut bytes = encoded(&meta).unwrap();
    let mut section = Writer { bytes: vec![] };
    section.embeds(&meta.embeds, FORMAT_WITHOUT_PDF, true);
    bytes.truncate(bytes.len() - section.bytes.len() - 4);
    bytes.extend_from_slice(&[0; 8]);
    assert!(parse(&bytes).unwrap_err().contains("Paper images exceed limit"));
}

fn key(bytes: &[u8]) -> OrderKey {
    OrderKey::from_bytes(bytes).unwrap()
}

fn make_tile(order: OrderKey, offset_x: f32) -> DocumentTile {
    let mut tiles = sample().0;
    tiles[0].order = order;
    tiles[0].strokes[0].offset[0] = offset_x;
    tiles.remove(0)
}

#[test]
fn format_14_round_trips_keys_on_embeds_tiles_pages_and_floating_and_resaves_identically() {
    let mut meta = DocumentMeta::infinite_default();
    meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
    let mut raised = pinned(1, 1, 0);
    raised.order = key(&[0x81]);
    let mut floating = pinned(2, 1, 0);
    floating.place = EmbedPlace::Floating { rect: [1.0, 2.0, 40.0, 30.0], window: 340.0, state: FloatingState::Open };
    floating.order = key(&[0x82]);
    meta.embeds = vec![raised];
    meta.floating_embeds = vec![floating];
    let tiles = vec![make_tile(OrderKey::default(), 0.0), make_tile(key(&[0x81]), 5.0)];
    let bytes = save(&tiles, &Camera::default(), &[14; ID_BYTES], &[], &meta).unwrap();
    assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 14);
    let parsed = parse(&bytes).unwrap();
    assert_eq!(parsed.tiles.iter().map(|t| t.order.clone()).collect::<Vec<_>>(), [OrderKey::default(), key(&[0x81])]);
    assert_eq!(parsed.meta.embeds[0].order, key(&[0x81]));
    assert_eq!(parsed.meta.floating_embeds[0].order, key(&[0x82]));
    let resaved = save(&parsed.tiles, &parsed.camera, &parsed.canvas_id, &parsed.bookmarks, &parsed.meta).unwrap();
    assert_eq!(resaved, bytes);

    let mut pages_meta = v4_pages_sample().2;
    pages_meta.assets.push(sample_asset(3, ImageMime::Png, 10, 10, tiny_png()));
    let mut page_embed = pinned(1, 3, 0);
    page_embed.order = key(&[0x83]);
    pages_meta.pages[1].embeds = vec![page_embed];
    pages_meta.pages[1].tiles = vec![make_tile(key(&[0x83]), 1.0), make_tile(OrderKey::default(), 2.0)];
    let page_bytes = save(&[], &Camera::default(), &[15; ID_BYTES], &[], &pages_meta).unwrap();
    assert_eq!(u16::from_le_bytes([page_bytes[4], page_bytes[5]]), 14);
    let parsed_pages = parse(&page_bytes).unwrap();
    assert_eq!(parsed_pages.meta.pages[1].embeds[0].order, key(&[0x83]));
    assert_eq!(parsed_pages.meta.pages[1].tiles[0].order, key(&[0x83]));
    assert_eq!(parsed_pages.meta.pages[1].tiles[1].order, OrderKey::default());
    assert_eq!(
        save(&parsed_pages.tiles, &parsed_pages.camera, &parsed_pages.canvas_id, &parsed_pages.bookmarks, &parsed_pages.meta).unwrap(),
        page_bytes,
    );

    let out_of_order_tiles = vec![make_tile(key(&[0x81]), 0.0), make_tile(OrderKey::default(), 3.0)];
    let tile_bytes = save(&out_of_order_tiles, &Camera::default(), &[16; ID_BYTES], &[], &DocumentMeta::infinite_default()).unwrap();
    assert_eq!(u16::from_le_bytes([tile_bytes[4], tile_bytes[5]]), 14);
    let parsed_tiles = parse(&tile_bytes).unwrap();
    assert_eq!(parsed_tiles.tiles[0].order, key(&[0x81]));
    assert_eq!(parsed_tiles.tiles[1].order, OrderKey::default());
    assert_eq!(
        save(&parsed_tiles.tiles, &parsed_tiles.camera, &parsed_tiles.canvas_id, &parsed_tiles.bookmarks, &parsed_tiles.meta).unwrap(),
        tile_bytes,
    );

    let mut below_meta = DocumentMeta::infinite_default();
    below_meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
    below_meta.embeds = vec![pinned(1, 1, 0)];
    let below_tiles = vec![make_tile(key(&[0x7F]), 0.0)];
    let below_bytes = save(&below_tiles, &Camera::default(), &[17; ID_BYTES], &[], &below_meta).unwrap();
    assert_eq!(u16::from_le_bytes([below_bytes[4], below_bytes[5]]), 14);
    let parsed_below = parse(&below_bytes).unwrap();
    assert_eq!(parsed_below.tiles[0].order, key(&[0x7F]));
    assert_eq!(parsed_below.meta.embeds[0].order, OrderKey::default());
    assert_eq!(
        save(&parsed_below.tiles, &parsed_below.camera, &parsed_below.canvas_id, &parsed_below.bookmarks, &parsed_below.meta).unwrap(),
        below_bytes,
    );

    let mut default_len_meta = DocumentMeta::infinite_default();
    default_len_meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
    let mut raised_last = pinned(2, 1, 0);
    raised_last.order = key(&[0x81]);
    default_len_meta.embeds = vec![pinned(1, 1, 0), raised_last];
    let mixed_bytes = save(&[], &Camera::default(), &[18; ID_BYTES], &[], &default_len_meta).unwrap();
    assert_eq!(u16::from_le_bytes([mixed_bytes[4], mixed_bytes[5]]), 14);
    let parsed_mixed = parse(&mixed_bytes).unwrap();
    assert_eq!(parsed_mixed.meta.embeds[0].order, OrderKey::default());
    assert_eq!(parsed_mixed.meta.embeds[1].order, key(&[0x81]));
    assert_eq!(&mixed_bytes[mixed_bytes.len() - 7..mixed_bytes.len() - 4], &[1, 0, 0x81]);
}

#[test]
fn text_box_without_raised_order_uses_format_13_and_unraised_canvas_keeps_older_format() {
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds = vec![text(1, "Plain note")];
    let bytes = encoded(&meta).unwrap();
    assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 13);

    let ordered_tiles = vec![make_tile(OrderKey::default(), 0.0), make_tile(key(&[0x81]), 5.0)];
    let tile_bytes = save(&ordered_tiles, &Camera::default(), &[19; ID_BYTES], &[], &meta).unwrap();
    assert_eq!(u16::from_le_bytes([tile_bytes[4], tile_bytes[5]]), 13);
    let opened = parse(&tile_bytes).unwrap();
    assert_eq!(opened.meta.embeds[0].order, OrderKey::default());
}

#[test]
fn damaged_oversized_truncated_and_unsorted_keys_are_refused() {
    let mut meta = DocumentMeta::infinite_default();
    meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
    let mut raised = pinned(1, 1, 0);
    raised.order = key(&[0x81]);
    meta.embeds = vec![raised];
    let tiles = vec![make_tile(key(&[0x82]), 0.0)];
    let bytes = save(&tiles, &Camera::default(), &[20; ID_BYTES], &[], &meta).unwrap();
    assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 14);

    for end in 0..bytes.len() {
        assert!(parse(&bytes[..end]).is_err(), "prefix {end}");
    }
    let mut trailing = bytes.clone();
    trailing.push(0);
    assert!(parse(&trailing).is_err());

    let mut newer = bytes.clone();
    newer[4..6].copy_from_slice(&(FORMAT_VERSION + 1).to_le_bytes());
    assert_eq!(classify(&newer), DocumentClass::NewerVersion);

    let tile_key_at = bytes.windows(3).position(|w| w == [1, 0, 0x82]).unwrap();
    let embed_key_at = bytes.windows(3).position(|w| w == [1, 0, 0x81]).unwrap();
    for (name, at) in [("tile", tile_key_at), ("embed", embed_key_at)] {
        for bad in [vec![0x00], vec![0x80, 0x00], vec![0x80; 1025]] {
            let mut broken = bytes[..at].to_vec();
            broken.extend_from_slice(&(bad.len() as u16).to_le_bytes());
            broken.extend_from_slice(&bad);
            broken.extend_from_slice(&bytes[at + 3..]);
            assert!(parse(&broken).is_err(), "{name} key len {}", bad.len());
            assert_eq!(classify(&broken), DocumentClass::Corrupt, "{name} key len {}", bad.len());
        }
        let mut huge_len = bytes.clone();
        huge_len[at..at + 2].copy_from_slice(&u16::MAX.to_le_bytes());
        assert!(parse(&huge_len).is_err(), "{name} u16::MAX key");
        assert_eq!(classify(&huge_len), DocumentClass::Corrupt, "{name} u16::MAX key");
    }

    let mut unsorted_meta = DocumentMeta::infinite_default();
    unsorted_meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
    let mut high = pinned(1, 1, 0);
    high.order = key(&[0x85]);
    let mut low = pinned(2, 1, 0);
    low.order = key(&[0x80]);
    unsorted_meta.embeds = vec![high, low];
    let mut unsorted_snapshot = snapshot_of(vec![], vec![], unsorted_meta);
    unsorted_snapshot.scene.embeds.swap(0, 1);
    let saved_sorted = serialize(&unsorted_snapshot, &Camera::default(), &[21; ID_BYTES]).unwrap();
    let parsed_sorted = parse(&saved_sorted).unwrap();
    assert_eq!(
        parsed_sorted.meta.embeds.iter().map(|e| (e.id, e.order.clone())).collect::<Vec<_>>(),
        [(2, key(&[0x80])), (1, key(&[0x85]))],
    );
    assert_eq!(
        save(&parsed_sorted.tiles, &parsed_sorted.camera, &parsed_sorted.canvas_id, &parsed_sorted.bookmarks, &parsed_sorted.meta).unwrap(),
        saved_sorted,
    );

    let mut raw_unsorted = save(&[], &Camera::default(), &[21; ID_BYTES], &[], &DocumentMeta::infinite_default()).unwrap();
    raw_unsorted[4..6].copy_from_slice(&14_u16.to_le_bytes());
    let mut w = Writer { bytes: Vec::new() };
    w.u32(2);
    for (id, ord) in [(1_u32, &[0x85u8][..]), (2_u32, &[0x80u8][..])] {
        w.u32(id);
        w.u8(0);
        w.u16(1);
        w.bytes.push(b'a');
        w.u32(1);
        w.f64(340.0);
        w.pos(&CanvasPos::default());
        w.f64(10.0);
        w.f64(10.0);
        w.u16(ord.len() as u16);
        w.bytes.extend_from_slice(ord);
    }
    w.u32(0);
    w.u32(0);
    raw_unsorted.truncate(raw_unsorted.len() - 12);
    raw_unsorted.extend_from_slice(&w.bytes);
    assert!(parse(&raw_unsorted).is_err());
}

fn typed_page_embed(id: u32, text: &str, images: Vec<u32>, paper_mm: Option<[f64; 2]>, window: f64, height: f64) -> Embed {
    Embed {
        id,
        name: format!("Page {id}"),
        content: EmbedContent::Page(Arc::new(TypedPageEmbed::new(text.into(), images, paper_mm))),
        place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [window, height], window },
        order: OrderKey::default(),
        damaged: false,
    }
}

#[test]
fn ink_on_a_different_page_keeps_the_link_and_ignores_reversed_times() {
    let (camera, bookmarks, mut meta) = v4_pages_sample();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 0 };
    meta.pages[1].embeds.push(sound);
    let time = InkTime { key: 17, start: 40, end: 80 };
    meta.pages[0].tiles[0].strokes[1].time = Some(time);
    let mut bytes = save(&[], &camera, &[1; ID_BYTES], &bookmarks, &meta).unwrap();
    let restored = |bytes: &[u8]| parse(bytes).unwrap().meta.pages[0].tiles[0].strokes[1].time;
    assert_eq!(restored(&bytes), Some(time));
    let pos = bytes.len() - 60;
    bytes[pos + 12..pos + 20].copy_from_slice(&100_u64.to_le_bytes());
    let digest = canvas_model::asset::sha256(&bytes[pos..pos + 28]);
    bytes[pos + 28..].copy_from_slice(&digest);
    assert_eq!(restored(&bytes), None);
}

#[test]
fn timed_ink_is_optional_checked_and_clipped() {
    let (mut tiles, camera) = sample();
    let mut meta = DocumentMeta::infinite_default();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 123 };
    meta.embeds.push(sound);
    let tile = &mut tiles[0];
    tile.strokes = vec![tile.strokes[0].clone(); 10000];
    let encode = |tiles: &[DocumentTile], meta: &DocumentMeta| save(tiles, &camera, &[1; ID_BYTES], &[], meta).unwrap();
    let base = encode(&tiles, &meta);
    let time = InkTime { key: 17, start: 12, end: 130 };
    for stroke in &mut tiles[0].strokes { stroke.time = Some(time); }
    let bytes = encode(&tiles, &meta);
    assert_eq!(bytes[4], 19);
    assert_eq!(bytes.len() - base.len(), 280032);
    let opened = parse(&bytes).unwrap();
    assert!(opened.tiles[0].strokes.iter().all(|s| s.time == Some(InkTime { end: 123, ..time })));
    for i in [base.len(), base.len() + 6, bytes.len() - 2] {
        let mut broken = bytes.clone();
        broken[i] ^= 1;
        for data in [&broken[..], &broken[..i]] {
            assert!(parse(data).unwrap().tiles[0].strokes.iter().all(|s| s.time.is_none()));
        }
    }
    meta.embeds.push(typed_page_embed(2, "Text", vec![], None, 540., 200.));
    let mixed = encode(&tiles, &meta);
    assert_eq!(mixed[4], 20);
    assert!(parse(&mixed).unwrap().tiles[0].strokes[0].time.is_some());
    meta.embeds.remove(0);
    let plain = encode(&tiles, &meta);
    assert!(parse(&plain).unwrap().tiles[0].strokes[0].time.is_none());
    for stroke in &mut tiles[0].strokes { stroke.time = None; }
    assert_eq!(plain, encode(&tiles, &meta));
}

#[test]
fn format_19_sound_round_trip_and_mixed_pages() {
    let mut meta = DocumentMeta::infinite_default();
    let original = encoded(&meta).unwrap();
    let mut sound = typed_page_embed(1, "", vec![], None, 290.0, 60.0);
    sound.name = "Recording".into();
    sound.content = EmbedContent::Sound { key: 17, samples: 123456789 };
    meta.embeds.push(sound);
    let mut bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 19);
    let tag = bytes.windows(9).position(|w| w == b"Recording").unwrap() - 3;
    assert_eq!(bytes[tag], 6);
    assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
    assert_eq!(classify(&bytes), DocumentClass::Readable);
    bytes[4] = 18;
    assert!(parse(&bytes).is_err());
    meta.embeds.push(typed_page_embed(2, "Notes", vec![], None, 540.0, 320.0));
    let mixed = encoded(&meta).unwrap();
    assert_eq!(mixed[4], 20);
    assert_eq!(parse(&mixed).unwrap().meta.embeds, meta.embeds);
    meta.embeds.clear();
    assert_eq!(encoded(&meta).unwrap(), original);
}

#[test]
fn format_20_round_trips_typed_pages_and_rejects_page_tag_in_19() {
    let mut meta = DocumentMeta::infinite_default();
    meta.assets.push(sample_asset(1, ImageMime::Png, 1, 1, tiny_png()));
    meta.assets.push(sample_asset(2, ImageMime::Png, 1, 1, tiny_png()));
    meta.embeds.push(typed_page_embed(1, "# مرحبا\n![a](asset:1)\n![b](asset:2)", vec![1, 2], None, 540.0, 320.0));
    let mut floating = typed_page_embed(2, "", vec![], Some([210.0, 297.0]), 400.0, 500.0);
    floating.place = EmbedPlace::Floating { rect: [20.0, 40.0, 400.0, 500.0], window: 400.0, state: FloatingState::Open };
    meta.floating_embeds.push(floating);
    let bytes = encoded(&meta).unwrap();
    assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 20);
    assert_eq!(classify(&bytes), DocumentClass::Readable);
    let parsed = parse(&bytes).unwrap().meta;
    assert_eq!(parsed.embeds, meta.embeds);
    assert_eq!(parsed.floating_embeds, meta.floating_embeds);
    assert_eq!(encoded(&parsed).unwrap(), bytes);

    for end in 0..bytes.len() {
        assert!(parse(&bytes[..end]).is_err(), "prefix {end}");
    }
    let mut trailing = bytes.clone();
    trailing.push(0);
    assert!(parse(&trailing).is_err());

    let mut nineteen = bytes.clone();
    nineteen[4..6].copy_from_slice(&19_u16.to_le_bytes());
    assert_eq!(classify(&nineteen), DocumentClass::Corrupt);
    assert!(parse(&nineteen).unwrap_err().contains("Unknown embed type"));

    let mut eighteen = bytes.clone();
    eighteen[4..6].copy_from_slice(&18_u16.to_le_bytes());
    assert!(parse(&eighteen).is_err());

    let tag_pos = bytes.windows(6).position(|w| w == b"Page 1").unwrap() - 3;
    assert_eq!(bytes[tag_pos], 7);
    let mut sound_tag = bytes.clone();
    sound_tag[tag_pos] = 6;
    assert!(parse(&sound_tag).is_err());
}

#[test]
fn mapped_dashes_save_identically_without_caching_transformed_points() {
    use canvas_model::dash::Dash;
    use canvas_model::scene::{PointMap, SharedPoints};

    let (mut tiles, camera) = sample();
    let points: Arc<[Point]> = (0..8192)
        .map(|i| Point { x: i as f32, y: (i % 7) as f32, width: if i == 0 { 2.5 } else { 4.0 } })
        .collect();
    let mapped = SharedPoints::from(points).mapped(PointMap::Paste {
        scale: 3.0, base: [4.0, -8.0], zoom: 2.0,
    });
    tiles[0].strokes.truncate(1);
    let stroke = &mut tiles[0].strokes[0];
    stroke.style.dash = Some(Dash { phase: 1.25, fitted: true, solid_from: Some(8190) });
    stroke.points = mapped.iter().collect();
    let lazy = TileStroke::shared(
        stroke.style, stroke.group, mapped.clone(), stroke.offset, stroke.drawn_zoom, &mut Vec::new(),
    );
    let id = [42; ID_BYTES];
    let meta = DocumentMeta::infinite_default();
    let expected = save(&tiles, &camera, &id, &[], &meta).unwrap();
    let mut document = snapshot_of(vec![], vec![], meta);
    document.scene = Scene::from_tiles([(tiles[0].origin.clone(), OrderKey::default(), vec![lazy])], vec![]);
    assert!(mapped.is_lazy_shared());
    let bytes = serialize(&document, &camera, &id).unwrap();
    assert!(mapped.is_lazy_shared());
    assert_eq!(bytes, expected);
    let parsed = parse(&bytes).unwrap();
    let saved = &parsed.tiles[0].strokes[0];
    assert_eq!(saved.points[0].width, 3.75);
    assert_eq!(saved.style.dash, tiles[0].strokes[0].style.dash);
}

#[test]
fn empty_dashed_stroke_is_rejected_before_writing_metadata() {
    let (mut tiles, camera) = sample();
    tiles[0].strokes[0].style.dash = Some(canvas_model::dash::Dash::default());
    tiles[0].strokes[0].points = Arc::from([]);
    assert!(save(&tiles, &camera, &[1; ID_BYTES], &[], &DocumentMeta::infinite_default()).is_err());
}

#[test]
fn dashes_stay_at_18_and_previous_minimum_writers_keep_their_versions() {
    let mut meta = DocumentMeta::infinite_default();
    let mut tiles = sample().0;
    tiles[0].strokes[0].style.dash = Some(canvas_model::dash::Dash { phase: 0.0, fitted: false, solid_from: None });
    let dash_bytes = save(&tiles, &Camera::default(), &[22; ID_BYTES], &[], &meta).unwrap();
    assert_eq!(u16::from_le_bytes([dash_bytes[4], dash_bytes[5]]), 18);
    assert!(parse(&dash_bytes).is_ok());

    meta.embeds.push(typed_page_embed(1, "Notes", vec![], None, 540.0, 200.0));
    let both = save(&tiles, &Camera::default(), &[23; ID_BYTES], &[], &meta).unwrap();
    assert_eq!(u16::from_le_bytes([both[4], both[5]]), 20);
    assert_eq!(parse(&both).unwrap().meta.embeds, meta.embeds);
}

#[test]
fn typed_page_malformed_and_missing_image_refs() {
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds.push(typed_page_embed(1, "Keep me\n![gone](asset:9)", vec![9], None, 540.0, 200.0));
    let bytes = encoded(&meta).unwrap();
    assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 20);
    let parsed = parse(&bytes).unwrap().meta;
    assert!(!parsed.embeds[0].damaged);
    assert_eq!(parsed.embeds[0].content.page().unwrap().text, "Keep me\n![gone](asset:9)");
    assert_eq!(parsed.embeds[0].content.page().unwrap().images, vec![9]);
    assert_eq!(encoded(&parsed).unwrap(), bytes);

    let mut zero_meta = DocumentMeta::infinite_default();
    zero_meta.embeds.push(typed_page_embed(1, "Bad", vec![0], None, 540.0, 200.0));
    assert!(encoded(&zero_meta).is_err());

    let mut dup_meta = DocumentMeta::infinite_default();
    dup_meta.embeds.push(typed_page_embed(1, "Dup", vec![3, 3], None, 540.0, 200.0));
    assert!(encoded(&dup_meta).is_err());

    let ref_pos = bytes.windows(4).position(|w| w == 9_u32.to_le_bytes()).unwrap();
    let mut raw_zero = bytes.clone();
    raw_zero[ref_pos..ref_pos + 4].copy_from_slice(&0_u32.to_le_bytes());
    assert!(parse(&raw_zero).is_err());

    let mut raw_many = bytes[..ref_pos - 4].to_vec();
    raw_many.extend_from_slice(&((MAX_PAGE_IMAGES + 1) as u32).to_le_bytes());
    raw_many.extend_from_slice(&bytes[ref_pos..]);
    assert!(parse(&raw_many).is_err());

    let mut bad_paper = DocumentMeta::infinite_default();
    bad_paper.embeds.push(typed_page_embed(1, "Paper", vec![], Some([10.0, 297.0]), 540.0, 200.0));
    assert!(encoded(&bad_paper).is_err());

    let mut raw_dup = bytes[..ref_pos - 4].to_vec();
    raw_dup.extend_from_slice(&2_u32.to_le_bytes());
    raw_dup.extend_from_slice(&9_u32.to_le_bytes());
    raw_dup.extend_from_slice(&9_u32.to_le_bytes());
    raw_dup.extend_from_slice(&bytes[ref_pos + 4..]);
    assert!(parse(&raw_dup).is_err());
}

fn laser_sample(key: u64, at: u64, phase: u8) -> LaserSample {
    LaserSample { key, at, phase, page: 0, pos: CanvasPos::default().shifted([4.25, -3.5]) }
}

#[test]
fn laser_follows_legacy_ink_inside_the_timing_digest() {
    let (_, _, mut meta) = v4_pages_sample();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 0 };
    meta.pages[1].embeds.push(sound);
    let time = InkTime { key: 17, start: 40, end: 80 };
    meta.pages[0].tiles[0].strokes[1].time = Some(time);
    let legacy = encoded(&meta).unwrap();
    assert!(parse(&legacy).unwrap().meta.laser.is_empty());
    let mut first = laser_sample(17, 40, 0);
    first.page = 10;
    first.pos.cell[0] = BigInt::from(-1) << 512;
    meta.laser = Arc::new(vec![first, LaserSample { page: 25, ..laser_sample(17, 80, 1) },
        laser_sample(17, 80, 2), laser_sample(17, 81, 3)]);
    let mut bytes = encoded(&meta).unwrap();
    let start = legacy.len() - 32;
    assert_eq!(bytes[..start], legacy[..start]);
    assert_eq!((bytes.len() - legacy.len()) % 28, 0);
    assert_eq!(bytes[start..start + 4], u32::MAX.to_le_bytes());
    let opened = parse(&bytes).unwrap();
    assert_eq!(opened.meta.laser, meta.laser);
    assert_eq!(opened.meta.pages[0].tiles[0].strokes[1].time, Some(time));
    bytes[start + 4] ^= 1;
    let damaged = parse(&bytes).unwrap();
    assert!(damaged.meta.laser.is_empty());
    assert_eq!(damaged.meta.pages[0].tiles[0].strokes[1].time, None);
}

#[test]
fn laser_only_saves_known_recordings_and_valid_clocks_per_key() {
    let mut meta = DocumentMeta::infinite_default();
    for id in [1, 2] {
        let mut sound = typed_page_embed(id, "", vec![], None, 290., 60.);
        sound.content = EmbedContent::Sound { key: id.into(), samples: 100 };
        meta.embeds.push(sound);
    }
    let legacy = encoded(&meta).unwrap();
    let mut invalid = laser_sample(1, 20, 0);
    invalid.pos.offset[1] = f32::NAN;
    meta.laser = Arc::new(vec![invalid, laser_sample(3, 0, 0), laser_sample(1, 101, 0), laser_sample(1, 40, 4)]);
    assert_eq!(encoded(&meta).unwrap(), legacy);
    let valid = vec![laser_sample(1, 50, 0), laser_sample(2, 10, 0), laser_sample(1, 100, 2)];
    Arc::make_mut(&mut meta.laser).extend(valid.clone());
    Arc::make_mut(&mut meta.laser).push(laser_sample(1, 99, 3));
    assert_eq!(*parse(&encoded(&meta).unwrap()).unwrap().meta.laser, valid);
}

#[test]
fn malformed_laser_with_valid_digest_does_not_damage_ink() {
    let (mut tiles, camera) = sample();
    let mut meta = DocumentMeta::infinite_default();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 100 };
    meta.embeds.push(sound);
    let time = InkTime { key: 17, start: 1, end: 2 };
    tiles[0].strokes[0].time = Some(time);
    let save_meta = |m: &DocumentMeta| save(&tiles, &camera, &[1; ID_BYTES], &[], m).unwrap();
    let start = save_meta(&meta).len() - 32;
    meta.laser = Arc::new(vec![laser_sample(17, 10, 0), laser_sample(17, 20, 1)]);
    let bytes = save_meta(&meta);
    for (offset, value) in [
        (4, 17 << 8 | 4), (5, 18), (21, 1), (37, u32::MAX), (47, f32::INFINITY.to_bits()), (56 + 13, 9),
    ] {
        let mut bad = bytes.clone();
        bad[start + offset..start + offset + 4].copy_from_slice(&value.to_le_bytes());
        let end = bad.len() - 32;
        let digest = canvas_model::asset::sha256(&bad[start - 28..end]);
        bad[end..].copy_from_slice(&digest);
        let opened = parse(&bad).unwrap();
        assert!(opened.meta.laser.is_empty());
        assert_eq!(opened.tiles[0].strokes[0].time, Some(time));
    }
}

#[test]
fn red_trail_round_trips_alongside_laser_without_extra_ink() {
    let mut meta = DocumentMeta::infinite_default();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 100 };
    meta.embeds.push(sound);
    meta.laser = Arc::new([0, 1, 2, 8, 9, 10, 8, 11].into_iter().enumerate()
        .map(|(at, phase)| laser_sample(17, at as u64, phase)).collect());
    let opened = parse(&encoded(&meta).unwrap()).unwrap();
    assert_eq!(opened.meta.laser, meta.laser);
    assert!(opened.tiles.is_empty());
}

#[test]
fn red_trail_requires_a_reader_that_preserves_mixed_recordings() {
    let mut meta = DocumentMeta::infinite_default();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 100 };
    meta.embeds.push(sound);
    meta.laser = Arc::new(vec![laser_sample(17, 10, 0), laser_sample(17, 20, 2)]);
    let old = encoded(&meta).unwrap();
    assert_eq!(old[4], 19);
    assert_eq!(parse(&old).unwrap().meta.laser, meta.laser);
    Arc::make_mut(&mut meta.laser).extend([laser_sample(17, 30, 8), laser_sample(17, 40, 10)]);
    let mixed = encoded(&meta).unwrap();
    assert_eq!(u16::from_le_bytes([mixed[4], mixed[5]]), 21);
    assert_eq!(classify(&mixed), DocumentClass::Readable);
    let opened = parse(&mixed).unwrap();
    assert_eq!(opened.meta.laser, meta.laser);
    assert_eq!(encoded(&opened.meta).unwrap(), mixed);
    let (mut tiles, camera) = sample();
    let shape = &mut tiles[0].strokes[0];
    shape.points = [[0., 0.], [40., 0.], [40., 20.], [0., 20.], [0., 0.]].map(|[x, y]| Point { x, y, width: 3. }).into();
    shape.style.fill_opacity = 50;
    let filled = save(&tiles, &camera, &[4; ID_BYTES], &[], &meta).unwrap();
    assert_eq!(filled[4], 22);
    let restored = parse(&filled).unwrap();
    assert_eq!(restored.meta.laser, meta.laser);
    assert_eq!(restored.tiles[0].strokes[0].style.fill_opacity, 50);
    tiles[0].strokes[0].style.fill_opacity = 0;
    assert_eq!(save(&tiles, &camera, &[4; ID_BYTES], &[], &meta).unwrap()[4], 21);
}

#[test]
fn reopening_an_orphaned_trail_end_preserves_the_preceding_laser() {
    let (_, _, mut meta) = v4_pages_sample();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 60000 };
    meta.pages[0].embeds.push(sound);
    let start = encoded(&meta).unwrap().len();
    let event = |at, phase| LaserSample { page: 10, ..laser_sample(17, at, phase) };
    meta.laser = Arc::new(vec![event(100, 0), event(120, 2)]);
    let expected = encoded(&meta).unwrap();
    let terminal = expected.len() - 32;
    for finish in [2, 3, 10, 11] {
        meta.laser = Arc::new(vec![event(100, 0), event(120, 2), event(5020, finish)]);
        let mut bytes = encoded(&meta).unwrap();
        bytes[terminal + 21..terminal + 29].copy_from_slice(&99u64.to_le_bytes());
        let end = bytes.len() - 32;
        let digest = canvas_model::asset::sha256(&bytes[start..end]);
        bytes[end..].copy_from_slice(&digest);
        let reopened = parse(&bytes).unwrap().meta;
        assert_eq!(encoded(&reopened).unwrap(), expected);
    }
}

#[test]
fn deleted_page_trails_leave_no_release_or_cancel_in_the_recording() {
    let (_, _, mut meta) = v4_pages_sample();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 60000 };
    meta.pages[0].embeds.push(sound);
    meta.pages.pop();
    let event = |page, at, phase| LaserSample { page, ..laser_sample(17, at, phase) };
    for (keep, version) in [(None, 19), (Some(0), 19), (Some(8), 21)] {
        let retained: Vec<_> = keep.into_iter().flat_map(|base| {
            [event(10, 100, base), event(10, 110, base + 1), event(10, 120, base + 2)]
        }).collect();
        meta.laser = Arc::new(retained.clone());
        let expected = encoded(&meta).unwrap();
        assert_eq!(expected[4], version);
        for finish in [10, 11] {
            meta.laser = Arc::new(retained.clone());
            Arc::make_mut(&mut meta.laser).extend([event(25, 5000, 8), event(25, 5010, 9), event(25, 5020, finish)]);
            let bytes = encoded(&meta).unwrap();
            assert_eq!(bytes[4], version);
            let reopened = parse(&bytes).unwrap().meta;
            assert_eq!(*reopened.laser, retained);
            assert_eq!(bytes, expected);
            assert_eq!(encoded(&reopened).unwrap(), expected);
        }
    }
}

#[test]
fn red_trail_only_raises_the_version_for_samples_that_are_saved() {
    let mut meta = DocumentMeta::infinite_default();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 100 };
    meta.embeds.push(sound);
    for version in [19, 20] {
        if version == 20 {
            meta.embeds.push(typed_page_embed(2, "Notes", vec![], None, 540., 200.));
        }
        meta.laser = Arc::default();
        let ordinary = encoded(&meta).unwrap();
        assert_eq!(ordinary[4], version);
        meta.laser = Arc::new(vec![laser_sample(18, 0, 8), laser_sample(17, 101, 9)]);
        assert_eq!(encoded(&meta).unwrap(), ordinary);
        meta.laser = Arc::new(vec![laser_sample(17, 1, 8), laser_sample(17, 50, 10)]);
        let red = encoded(&meta).unwrap();
        assert_eq!(red[4], 21);
        let mut reopened = parse(&red).unwrap().meta;
        assert_eq!(reopened.laser, meta.laser);
        assert_eq!(encoded(&reopened).unwrap(), red);
        reopened.laser = Arc::default();
        assert_eq!(encoded(&reopened).unwrap(), ordinary);
    }
}

#[test]
fn assistant_pin_preserves_fill_and_sound_and_only_upgrades_when_present() {
    let (_, _, mut meta) = v4_pages_sample();
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 100 };
    meta.pages[1].embeds.push(sound);
    let time = InkTime { key: 17, start: 40, end: 80 };
    let stroke = &mut meta.pages[0].tiles[0].strokes[0];
    stroke.time = Some(time);
    stroke.points = [[0., 0.], [40., 0.], [40., 20.], [0., 0.]].map(|[x, y]| Point { x, y, width: 3. }).into();
    stroke.style.fill_opacity = 50;
    let old = encoded(&meta).unwrap();
    assert_eq!(old[4], 22);
    assert!(parse(&old).unwrap().meta.assistant_pin.is_none());
    let mut origin = CanvasPos::default().shifted([1.5, -2.25]);
    origin.cell[0] = BigInt::from(-1) << 512;
    meta.assistant_pin = Some(AssistantPin { page_id: 10, origin, size: [280., 410.], logical_width: 320. });
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 23);
    let opened = parse(&bytes).unwrap();
    let stroke = &opened.meta.pages[0].tiles[0].strokes[0];
    assert_eq!(stroke.time, Some(time));
    assert_eq!(stroke.style.fill_opacity, 50);
    assert_eq!(opened.meta.assistant_pin, meta.assistant_pin);
    meta.assistant_pin = None;
    assert_eq!(encoded(&meta).unwrap(), old);
}

#[test]
fn assistant_pin_rejects_bad_page_geometry_and_truncation() {
    let mut meta = DocumentMeta::infinite_default();
    let pin = AssistantPin { page_id: 0, origin: CanvasPos::default(), size: [280., 410.], logical_width: 320. };
    meta.assistant_pin = Some(pin.clone());
    let bytes = encoded(&meta).unwrap();
    assert_eq!(parse(&bytes).unwrap().meta.assistant_pin, meta.assistant_pin);
    assert!(parse(&bytes[..bytes.len()-1]).is_err());
    for invalid in [0., -1., f64::INFINITY, f64::NAN] {
        let mut corrupt = bytes.clone();
        corrupt[bytes.len()-8..].copy_from_slice(&invalid.to_le_bytes());
        assert!(parse(&corrupt).is_err());
        meta.assistant_pin = Some(AssistantPin { size: [invalid, 410.], ..pin.clone() });
        assert!(encoded(&meta).is_err());
    }
    let start = encoded(&DocumentMeta::infinite_default()).unwrap().len();
    assert_eq!(bytes[start], 1);
    let start = start + 1;
    let mut bad_page = bytes.clone();
    bad_page[start] = 4;
    assert!(parse(&bad_page).is_err());
    let mut bad_level = bytes.clone();
    bad_level[start+8..start+16].copy_from_slice(&i64::MIN.to_le_bytes());
    assert!(parse(&bad_level).is_err());
    meta.assistant_pin = Some(AssistantPin { page_id: 4, ..pin });
    assert!(encoded(&meta).is_err());
}

#[test]
fn version_23_requires_a_valid_presence_flag_even_without_a_pin() {
    let ordinary = encoded(&DocumentMeta::infinite_default()).unwrap();
    let mut bytes = ordinary.clone();
    bytes[4] = 23;
    assert!(parse(&bytes).is_err());
    bytes.push(2);
    assert!(parse(&bytes).is_err());
    *bytes.last_mut().unwrap() = 0;
    let opened = parse(&bytes).unwrap();
    assert!(opened.meta.assistant_pin.is_none());
    assert_eq!(encoded(&opened.meta).unwrap(), ordinary);
}

fn saved() -> canvas_model::mind_map::MindMap {
    let mut map = canvas_model::mind_map::MindMap { fitted: false, ..canvas_model::mind_map::MindMap::default() };
    let root = Arc::make_mut(&mut map.topics[0]);
    root.centered = false;
    root.size = [200., 120.];
    map
}

fn mixed_map() -> Embed {
    use canvas_model::mind_map::{BranchSide, MapContent, MapEdit, MapLayout};
    let mut map = saved();
    map.apply(MapEdit::Heading { id: 1, text: "موضوع".into() }).unwrap();
    map.apply(MapEdit::MoveHeading { id: 1, at: [15.5, 22.] }).unwrap();
    map.apply(MapEdit::Layout(MapLayout::Vertical)).unwrap();
    let child = map.apply(MapEdit::Insert { parent: 1, index: 0, side: BranchSide::Left }).unwrap();
    map.apply(MapEdit::Place { id: child, manual: Some([-260.25, 90.]) }).unwrap();
    map.apply(MapEdit::Collapse { id: child, collapsed: true }).unwrap();
    let style = StrokeStyle {
        kind: BrushKind::Highlight, color: 0xff123456, fill_opacity: 32,
        dash: Some(canvas_model::dash::Dash { phase: 2.25, solid_from: Some(2), fitted: true }),
    };
    let points = [[5., 6.], [22., 65.], [5., 40.], [5., 6.]].map(|[x, y]| Point { x, y, width: 3. }).into();
    for content in [
        MapContent::Text { text: "one".into(), rect: [0., 40., 60., 22.] },
        MapContent::Photo { asset_id: 73, rect: [70., 30., 42., 45.] },
        MapContent::Ink { style, points },
    ] {
        map.apply(MapEdit::Add { topic: child, content }).unwrap();
    }
    let [_, _, w, h] = map.geometry().unwrap().bounds;
    let mut embed = typed_page_embed(12, "", vec![], None, w, h);
    embed.content = EmbedContent::MindMap(Arc::new(map));
    embed
}

#[test]
fn mixed_map_survives_pin_removal_for_editable_copy_and_remains_editable() {
    use canvas_model::mind_map::MapEdit;
    let mut meta = DocumentMeta::infinite_default();
    meta.assets.push(sample_asset(73, ImageMime::Png, 1, 1, tiny_png()));
    meta.embeds.push(mixed_map());
    let map = &meta.embeds[0].content;
    assert!(map.has_asset(73));
    assert_eq!(map.asset_ids().collect::<Vec<_>>(), [73]);
    meta.assistant_pin = Some(AssistantPin { page_id: 0, origin: CanvasPos::default(), size: [280., 410.], logical_width: 320. });
    let original = encoded(&meta).unwrap();
    let mut copy = parse(&original).unwrap().meta;
    assert_eq!(copy.assistant_pin, meta.assistant_pin);
    assert_eq!(copy.embeds, meta.embeds);
    copy.assistant_pin = None;
    let bytes = encoded(&copy).unwrap();
    assert_eq!(bytes[4], 23);
    assert_eq!(bytes.last(), Some(&0));
    let opened = parse(&bytes).unwrap().meta;
    assert!(opened.assistant_pin.is_none());
    assert_eq!(opened.embeds, meta.embeds);
    assert_eq!(encoded(&opened).unwrap(), bytes);
    let mut edited = opened.embeds[0].content.mind_map().unwrap().clone();
    edited.apply(MapEdit::Heading { id: 1, text: "changed".into() }).unwrap();
    assert_eq!(edited.topic(1).unwrap().heading, "changed");
    assert_eq!(map.mind_map().unwrap().topic(1).unwrap().heading, "موضوع");
}

#[test]
fn map_rejects_unknown_assets_bad_placement_and_corrupt_payloads() {
    let mut meta = DocumentMeta::infinite_default();
    meta.embeds.push(mixed_map());
    assert!(encoded(&meta).is_err());
    meta.assets.push(sample_asset(73, ImageMime::Png, 1, 1, tiny_png()));
    let bytes = encoded(&meta).unwrap();
    let start = bytes.windows(7).position(|s| s == b"Page 12").unwrap() + 7;
    for (offset, value) in [(4, 22), (start, 0), (start+8, 3), (start+9, 255), (start+17, 255)] {
        let mut bad = bytes.clone();
        bad[offset] = value;
        assert!(parse(&bad).is_err(), "{offset}");
    }
    let photo = bytes.windows(12).position(|s| s[..4] == 73u32.to_le_bytes() && s[4..] == 70f64.to_le_bytes()).unwrap();
    let mut bad = bytes.clone();
    bad[photo] = 74;
    assert!(parse(&bad).is_err());
    for end in start..bytes.len() {
        assert!(parse(&bytes[..end]).is_err(), "{end}");
    }
    let mut embed = meta.embeds.pop().unwrap();
    let EmbedPlace::Pinned { size, window, .. } = embed.place else { unreachable!() };
    for (w, h, logical, valid) in [(size[0]*2., size[1]*2., window, true), (size[0], size[1]+1., window, false), (size[0], size[1], window+1., false)] {
        embed.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [w,h], window: logical };
        assert_eq!(embed.content.fits(&embed.place), valid);
    }
    embed.place = EmbedPlace::Floating { rect: [0.,0.,size[0],size[1]], window, state: FloatingState::Open };
    meta.floating_embeds.push(embed);
    assert!(encoded(&meta).is_err());
}

#[test]
fn paged_map_without_pin_preserves_sound_timing_and_fill() {
    let (_, _, mut meta) = v4_pages_sample();
    meta.assets.push(sample_asset(73, ImageMime::Png, 1, 1, tiny_png()));
    let mut sound = typed_page_embed(1, "", vec![], None, 290., 60.);
    sound.content = EmbedContent::Sound { key: 17, samples: 100 };
    meta.pages[1].embeds.push(sound);
    meta.pages[0].embeds.push(mixed_map());
    let time = InkTime { key: 17, start: 40, end: 80 };
    let stroke = &mut meta.pages[0].tiles[0].strokes[0];
    stroke.time = Some(time);
    stroke.points = [[0., 0.], [40., 0.], [40., 20.], [0., 0.]].map(|[x, y]| Point { x, y, width: 3. }).into();
    stroke.style.fill_opacity = 50;
    let bytes = encoded(&meta).unwrap();
    assert_eq!(bytes[4], 23);
    let opened = parse(&bytes).unwrap().meta;
    assert_eq!(opened.pages[0].embeds, meta.pages[0].embeds);
    let stroke = &opened.pages[0].tiles[0].strokes[0];
    assert_eq!(stroke.time, Some(time));
    assert_eq!(stroke.style.fill_opacity, 50);
    assert!(opened.assistant_pin.is_none());
}

#[test]
fn maps_cannot_consume_the_text_embed_allowance_before_validation() {
    let mut meta = DocumentMeta::infinite_default();
    meta.assets.push(sample_asset(73, ImageMime::Png, 1, 1, tiny_png()));
    meta.embeds.push(mixed_map());
    let bytes = encoded(&meta).unwrap();
    let start = bytes.windows(7).position(|s| s == b"Page 12").unwrap() - 7;
    let mut bad = bytes[..start-4].to_vec();
    bad.extend_from_slice(&(MAX_EMBEDS as u32 + 1).to_le_bytes());
    for id in 1..=MAX_EMBEDS as u32 {
        bad.extend_from_slice(&id.to_le_bytes());
        bad.extend_from_slice(&bytes[start+4..bytes.len()-5]);
    }
    bad.extend_from_slice(&bytes[start..start+5]);
    assert_eq!(parse(&bad).unwrap_err(), "Too many embeds");
}

#[test]
fn saved_maps_keep_their_bytes_and_new_maps_keep_their_fit_in_one_version() {
    use canvas_model::mind_map::{BranchSide, MapEdit, MindMap};
    for fitted in [false, true] {
        let mut map = if fitted { MindMap::default() } else { saved() };
        let child = map.apply(MapEdit::Insert { parent: 1, index: 0, side: BranchSide::Left }).unwrap();
        map.apply(MapEdit::Heading { id: child, text: "Places".into() }).unwrap();
        let [_, _, w, h] = map.geometry().unwrap().bounds;
        let mut embed = typed_page_embed(12, "", vec![], None, w, h);
        embed.content = EmbedContent::MindMap(Arc::new(map));
        let mut meta = DocumentMeta::infinite_default();
        meta.embeds.push(embed);
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 23);
        let opened = parse(&bytes).unwrap().meta;
        assert_eq!(opened.embeds, meta.embeds);
        assert_eq!(encoded(&opened).unwrap(), bytes);
    }
}
