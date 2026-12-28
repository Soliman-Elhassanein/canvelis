use std::alloc::{GlobalAlloc, Layout, System};
use std::hint::black_box;
use std::sync::atomic::{AtomicUsize, Ordering};

use canvas_editor::pages::{CanvasConfig, CoverRequest};
use canvas_editor::{SelectMode, Session, Tool};
use canvas_model::coords::CanvasPos;
use canvas_model::embed::EmbedPlace;
use canvas_model::order::OrderKey;
use canvas_model::paper::SpaceKind;
use canvas_model::scene::Scene;
use canvas_model::stroke::{Point, StrokeStyle};

struct Counting;

static CALLS: AtomicUsize = AtomicUsize::new(0);
static BYTES: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        CALLS.fetch_add(1, Ordering::Relaxed);
        BYTES.fetch_add(layout.size(), Ordering::Relaxed);
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        CALLS.fetch_add(1, Ordering::Relaxed);
        BYTES.fetch_add(size, Ordering::Relaxed);
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

fn count_allocs<T>(step: impl FnOnce() -> T) -> (T, usize, usize) {
    let calls_before = CALLS.load(Ordering::Relaxed);
    let bytes_before = BYTES.load(Ordering::Relaxed);
    let result = black_box(step());
    (
        result,
        CALLS.load(Ordering::Relaxed) - calls_before,
        BYTES.load(Ordering::Relaxed) - bytes_before,
    )
}

type StrokeState = (u32, StrokeStyle, [u32; 2], [u32; 4], Vec<[u32; 3]>);
type TileState = (CanvasPos, OrderKey, [u32; 4], Option<(u64, u64)>, usize, Vec<StrokeState>);
type SceneState = (Vec<usize>, Vec<TileState>, Vec<(u32, OrderKey, EmbedPlace)>);

fn scene_state(scene: &Scene) -> SceneState {
    let drawing_ids = scene.drawing_ids().collect();
    let tiles = scene
        .tiles()
        .iter()
        .map(|tile| {
            let strokes = tile
                .strokes
                .iter()
                .map(|stroke| {
                    let pts = stroke
                        .iter_points()
                        .map(|p| [p.x.to_bits(), p.y.to_bits(), p.width.to_bits()])
                        .collect();
                    (
                        stroke.group,
                        stroke.style,
                        stroke.offset.map(f32::to_bits),
                        stroke.bounds.map(f32::to_bits),
                        pts,
                    )
                })
                .collect();
            (
                tile.origin.clone(),
                tile.order.clone(),
                tile.bounds.map(f32::to_bits),
                tile.zoom_range.map(|(a, b)| (a.to_bits(), b.to_bits())),
                tile.non_empty_strokes,
                strokes,
            )
        })
        .collect();
    let embeds = scene
        .embeds
        .iter()
        .map(|e| (e.id, e.order.clone(), e.place.clone()))
        .collect();
    (drawing_ids, tiles, embeds)
}

fn single_page_transform_borrow() {
    let mut session = Session::default();
    session.set_viewport(1280.0, 800.0);
    let scene = session.scene_by_id_mut(0).unwrap();
    for i in 0..400usize {
        let x = 400.0 + (i % 20) as f64 * 10.0;
        let y = 410.0 + (i / 20) as f64 * 10.0;
        let points: Vec<_> = (0..8)
            .map(|step| Point {
                x: step as f32 * 1.5,
                y: ((step * 3 + i) % 5) as f32,
                width: 1.5 + (step % 2) as f32 * 0.25,
            })
            .collect();
        let anchor = CanvasPos::default().shifted([x - 640.0, y - 400.0]);
        scene.insert(&anchor, StrokeStyle::DEFAULT_PEN, i as u32 + 1, 1.0, points.into());
    }
    assert_eq!(scene.tiles().len(), 1);
    session.publish();
    session.set_tool(Tool::Select);
    session.set_select_mode(SelectMode::Rectangle);
    session.pointer_down(1, 60.0, 60.0, None, 0);
    session.pointer_move(1, 700.0, 700.0, None, 4_000);
    session.pointer_up(1, 8_000);
    assert_eq!(session.selection_count(), 400);

    let before_snap = session.snapshot();
    let before_state = scene_state(&before_snap.scene);
    session.transform_selection([300.0, 300.0], 1.15, 0.3, [20.0, -10.0]);
    let after_snap = session.snapshot();
    let after_state = scene_state(&after_snap.scene);
    assert_ne!(after_state, before_state);
    assert_eq!(scene_state(&before_snap.scene), before_state);

    let ((), undo_calls, undo_bytes) = count_allocs(|| session.undo());
    println!("single_page undo calls={undo_calls} bytes={undo_bytes}");
    assert!(undo_calls < 64, "single_page undo allocated {undo_calls} times ({undo_bytes} bytes)");
    assert_eq!(scene_state(&session.snapshot().scene), before_state);
    assert_eq!(scene_state(&after_snap.scene), after_state);
    assert_eq!(scene_state(&session.snapshot().scene.reloaded()), before_state);

    let ((), redo_calls, redo_bytes) = count_allocs(|| session.redo());
    println!("single_page redo calls={redo_calls} bytes={redo_bytes}");
    assert!(redo_calls < 64, "single_page redo allocated {redo_calls} times ({redo_bytes} bytes)");
    assert_eq!(scene_state(&session.snapshot().scene), after_state);
    assert_eq!(scene_state(&before_snap.scene), before_state);

    session.undo();
    assert_eq!(scene_state(&session.snapshot().scene), before_state);
    session.redo();
    assert_eq!(scene_state(&session.snapshot().scene), after_state);
}

fn page_screen(session: &Session, pid: u64, x: f64, y: f64) -> [f64; 2] {
    session
        .page_camera_for_id(pid)
        .unwrap()
        .canvas_to_screen(&CanvasPos::default().shifted([x, y]), 1280.0, 800.0)
}

fn sweep_both_pages(session: &mut Session, p0: u64, p1: u64) {
    session.set_tool(Tool::ErasePart);
    assert!(session.jump_to_page(0, 1));
    let s0 = page_screen(session, p0, 260.0, 40.0);
    let e0 = page_screen(session, p0, 260.0, 920.0);
    session.pointer_down(7, s0[0], s0[1], None, 0);
    session.pointer_move(7, e0[0], e0[1], None, 4_000);
    assert!(session.jump_to_page(1, 1));
    let e1 = page_screen(session, p1, 260.0, 40.0);
    session.pointer_move(7, e1[0], e1[1], None, 8_000);
    assert!(session.jump_to_page(0, 1));
    let s2 = page_screen(session, p0, 480.0, 40.0);
    let e2 = page_screen(session, p0, 480.0, 920.0);
    session.pointer_move(7, s2[0], s2[1], None, 12_000);
    session.pointer_move(7, e2[0], e2[1], None, 16_000);
    assert!(session.jump_to_page(1, 1));
    let e3 = page_screen(session, p1, 480.0, 40.0);
    session.pointer_move(7, e3[0], e3[1], None, 20_000);
    assert_eq!(session.scene_by_id(p0).unwrap().tiles()[0].strokes.len(), 480);
    assert_eq!(session.scene_by_id(p1).unwrap().tiles()[0].strokes.len(), 480);
}

fn multi_page_interleaved_erase_borrow() {
    let mut session = Session::default();
    session.set_viewport(1280.0, 800.0);
    session.new_configured_canvas(CanvasConfig {
        space_kind: SpaceKind::Pages,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: false,
        default_paper: Default::default(),
        cover: CoverRequest {
            has_cover: false,
            built_in_design: None,
            show_title: false,
            image_asset_id: None,
            pdf_page_index: None,
        },
        assets: Vec::new(),
    });
    session.add_page(false);
    let pages = session.list_pages();
    let p0 = pages[0].page_id;
    let p1 = pages[1].page_id;
    for pid in [p0, p1] {
        let scene = session.scene_by_id_mut(pid).unwrap();
        let anchor = CanvasPos::default();
        for i in 0..160usize {
            let y = 80.0 + i as f32 * 5.0;
            let pts = [Point { x: 120.0, y, width: 2.0 }, Point { x: 640.0, y, width: 2.0 }];
            scene.insert(&anchor, StrokeStyle::DEFAULT_PEN, i as u32 + 1, 1.0, pts.into());
        }
    }
    session.publish();
    let doc = (*session.snapshot()).clone();
    session.load(session.view().camera, doc);
    assert!(!session.can_undo());

    let committed = session.snapshot();
    let initial_pages = [
        scene_state(&committed.pages[0].scene),
        scene_state(&committed.pages[1].scene),
    ];

    sweep_both_pages(&mut session, p0, p1);
    let live_mid = session.live_snapshot();
    let live_pages = [
        scene_state(&live_mid.pages[0].scene),
        scene_state(&live_mid.pages[1].scene),
    ];
    let ((), cancel_calls, cancel_bytes) = count_allocs(|| session.cancel_stroke());
    println!("multi_page cancel calls={cancel_calls} bytes={cancel_bytes}");
    assert!(cancel_calls < 96, "multi_page cancel allocated {cancel_calls} times ({cancel_bytes} bytes)");
    let after_cancel = session.snapshot();
    assert_eq!(
        [scene_state(&after_cancel.pages[0].scene), scene_state(&after_cancel.pages[1].scene)],
        initial_pages
    );
    assert_eq!(
        [scene_state(&live_mid.pages[0].scene), scene_state(&live_mid.pages[1].scene)],
        live_pages
    );
    assert!(!session.can_undo());

    sweep_both_pages(&mut session, p0, p1);
    session.pointer_up(7, 24_000);
    let after_erase = session.snapshot();
    let erased_pages = [
        scene_state(&after_erase.pages[0].scene),
        scene_state(&after_erase.pages[1].scene),
    ];
    assert_eq!(erased_pages, live_pages);
    assert!(session.can_undo());

    let ((), undo_calls, undo_bytes) = count_allocs(|| session.undo());
    println!("multi_page undo calls={undo_calls} bytes={undo_bytes}");
    assert!(undo_calls < 96, "multi_page undo allocated {undo_calls} times ({undo_bytes} bytes)");
    let after_undo = session.snapshot();
    assert_eq!(
        [scene_state(&after_undo.pages[0].scene), scene_state(&after_undo.pages[1].scene)],
        initial_pages
    );
    assert_eq!(
        [scene_state(&after_erase.pages[0].scene), scene_state(&after_erase.pages[1].scene)],
        erased_pages
    );
    assert!(!session.can_undo() && session.can_redo());

    let ((), redo_calls, redo_bytes) = count_allocs(|| session.redo());
    println!("multi_page redo calls={redo_calls} bytes={redo_bytes}");
    assert!(redo_calls < 96, "multi_page redo allocated {redo_calls} times ({redo_bytes} bytes)");
    let after_redo = session.snapshot();
    assert!(session.can_undo() && !session.can_redo());
    assert_eq!(
        [scene_state(&after_redo.pages[0].scene), scene_state(&after_redo.pages[1].scene)],
        erased_pages
    );
    assert_eq!(
        [scene_state(&committed.pages[0].scene), scene_state(&committed.pages[1].scene)],
        initial_pages
    );
    assert_eq!(
        [
            scene_state(&after_redo.pages[0].scene.reloaded()),
            scene_state(&after_redo.pages[1].scene.reloaded()),
        ],
        erased_pages
    );
}

#[test]
fn history_replay_borrows_changes_without_cloning_vectors() {
    single_page_transform_borrow();
    multi_page_interleaved_erase_borrow();
}
