use std::alloc::{GlobalAlloc, Layout, System};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::Instant;

use canvas_editor::{Corner, SelectMode, Session, Tool, UndoAction};
use canvas_format::{parse, serialize, snapshot_of};
use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::document::Page;
use canvas_model::paper::SpaceKind;
use canvas_model::stroke::{Point, StrokeStyle};

struct Counting;

#[global_allocator]
static ALLOCATOR: Counting = Counting;
static ALLOCATED: AtomicUsize = AtomicUsize::new(0);
static FREED: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOCATED.fetch_add(layout.size(), Relaxed);
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        FREED.fetch_add(layout.size(), Relaxed);
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        ALLOCATED.fetch_add(size, Relaxed);
        FREED.fetch_add(layout.size(), Relaxed);
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[derive(Default)]
struct Samples(Vec<(u128, usize)>);

impl Samples {
    fn measure(&mut self, step: impl FnOnce()) {
        let before = ALLOCATED.load(Relaxed);
        let start = Instant::now();
        step();
        let ns = start.elapsed().as_nanos();
        self.0.push((ns, ALLOCATED.load(Relaxed).wrapping_sub(before)));
    }

    fn report(&self, phase: &str, first: usize) {
        let mut warm = self.0[first..].to_vec();
        warm.sort_unstable();
        let p95 = warm[(warm.len() * 95).div_ceil(100) - 1].0;
        println!("phase={phase} warm_p95_ns={p95} first_n={first} samples_ns_bytes={:?}", self.0);
    }
}

fn fixture(pages: usize, count: usize, fragmented: bool) -> Session {
    let mut session = Session::default();
    let mut doc = session.document_now();
    doc.space_kind = SpaceKind::Pages;
    doc.infinite_zoom = false;
    for page in 0..pages {
        let mut scene = canvas_model::scene::Scene::default();
        for i in 0..count {
            let selected = if fragmented { i % 2 == 0 } else { i % 512 < 256 };
            let x = if selected { 280 } else { 440 };
            let at = CanvasPos::default().shifted([(x + i % 32) as f64, (540 + i / 32 % 32) as f64]);
            let points = [Point { x: 0.0, y: 0.0, width: 1.0 }, Point { x: 3.0, y: 2.0, width: 1.0 }];
            scene.insert(&at, StrokeStyle::DEFAULT_PEN, (page * count + i + 1) as u32, 1.0, points.into());
        }
        doc.pages.push(Page {
            id: page as u64 + 1,
            width_mm: doc.page_width_mm,
            height_mm: doc.page_height_mm,
            paper: doc.default_paper.clone(),
            scene,
        });
    }
    session.load(Camera::default(), doc);
    session.set_viewport(1000.0, 1000.0);
    session.set_tool(Tool::Select);
    session.set_select_mode(SelectMode::Rectangle);
    session
}

fn saved(session: &Session) -> Vec<u8> {
    serialize(&session.snapshot(), &Camera::default(), &[5; 16]).unwrap()
}

fn check(session: &Session, expected: &[u8], undo: usize, redo: usize) {
    assert_eq!((session.history.undo.len(), session.history.redo.len()), (undo, redo));
    assert!(saved(session) == expected, "document differs at undo={undo} redo={redo}");
}

fn reopen(bytes: &[u8]) {
    let parsed = parse(bytes).unwrap();
    let mut session = Session::default();
    session.load(parsed.camera, snapshot_of(parsed.tiles, parsed.bookmarks, parsed.meta));
    check(&session, bytes, 0, 0);
}

#[test]
fn history_layout_order_preserves_subsets_and_rejects_invalid_names() {
    let default = [(1, false), (1, true), (3, false), (3, true)];
    assert!(history_layouts(None).unwrap().eq(default));
    assert!(history_layouts(Some("reverse")).unwrap().eq(default.into_iter().rev()));
    assert!(history_layouts(Some("1-fragmented")).unwrap().eq([(1, true)]));
    assert!(history_layouts(Some("3-contiguous,1-fragmented")).unwrap().eq([(3, false), (1, true)]));
    for invalid in ["", "2-contiguous", "1-fragmented,", "reverse,1-contiguous", "3-fragmented,3-fragmented"] {
        assert!(history_layouts(Some(invalid)).is_none(), "{invalid}");
    }
}

fn history_layouts(spec: Option<&str>) -> Option<impl Iterator<Item = (usize, bool)>> {
    let mut layouts = [(1, false), (1, true), (3, false), (3, true)];
    let mut count = layouts.len();
    match spec {
        None => {}
        Some("reverse") => layouts.reverse(),
        Some(list) => {
            count = 0;
            for name in list.split(',') {
                let layout = match name {
                    "1-contiguous" => (1, false),
                    "1-fragmented" => (1, true),
                    "3-contiguous" => (3, false),
                    "3-fragmented" => (3, true),
                    _ => return None,
                };
                if layouts[..count].contains(&layout) { return None; }
                *layouts.get_mut(count)? = layout;
                count += 1;
            }
        }
    }
    Some(layouts.into_iter().take(count))
}

#[test]
fn selection_history() {
    let bench = std::env::var("CANVELIS_HISTORY_BENCH").as_deref() == Ok("1");
    assert!(!bench || !cfg!(debug_assertions), "run history timings with --release");
    let (layouts, custom_layout) = match std::env::var("CANVELIS_HISTORY_LAYOUT") {
        Ok(value) => (history_layouts(Some(&value)), true),
        Err(std::env::VarError::NotPresent) => (history_layouts(None), false),
        Err(_) => panic!("invalid CANVELIS_HISTORY_LAYOUT"),
    };
    let layouts = layouts.expect("invalid CANVELIS_HISTORY_LAYOUT");
    let actions: [usize; 4] = match std::env::var("CANVELIS_HISTORY_TRANSFORMS").as_deref() {
        Err(std::env::VarError::NotPresent) | Ok("move-rotate-resize") => [0, 1, 2, 3],
        Ok("move-resize-rotate") => [0, 2, 1, 3],
        Ok("rotate-move-resize") => [1, 0, 2, 3],
        Ok("rotate-resize-move") => [1, 2, 0, 3],
        Ok("resize-move-rotate") => [2, 0, 1, 3],
        Ok("resize-rotate-move") => [2, 1, 0, 3],
        _ => panic!("invalid CANVELIS_HISTORY_TRANSFORMS"),
    };
    assert!(bench || (!custom_layout && actions == [0, 1, 2, 3]), "history controls require CANVELIS_HISTORY_BENCH=1");
    let (count, rounds) = if bench { (8192, 21) } else { (1024, 2) };
    for (pages, fragmented) in layouts {
        let mut states = Vec::new();
        let mut costs: [Samples; 6] = Default::default();
        for round in 0..rounds {
            let mut session = fixture(pages, count, fragmented);
            if round == 0 { states.push(saved(&session)); }
            let mut depth = 0;
            for page in 0..pages {
                assert!(session.jump_to_page(page as u32, 1));
                session.pointer_down(1, 350.0, 440.0, None, 0);
                session.pointer_move(1, 470.0, 560.0, None, 4000);
                session.pointer_up(1, 8000);
                assert_eq!(session.selection_count() as usize, count / 2);
                for &(_, index) in session.interaction.select.strokes().iter() {
                    assert!(if fragmented { index % 2 == 0 } else { index < 256 });
                }
                let (b, _) = session.selection_box().unwrap();
                session.start_pull(2, [b[2], b[3]], Corner::Shape);
                session.pointer_move(2, b[2] + 20.0, b[3] + 10.0, None, 12000);
                assert!(session.interaction.select.gesture().is_some());
                session.cancel_stroke();
                assert!(session.interaction.select.gesture().is_none());
                check(&session, &states[depth], depth, 0);

                for index in actions {
                    costs[index].measure(|| match index {
                        0 => session.nudge_selection(8.0, 5.0),
                        1 => session.transform_selection([430.0, 500.0], 1.0, 0.25, [0.0; 2]),
                        2 => session.resize_selection_step(12.0),
                        _ => session.delete_selection(),
                    });
                    depth += 1;
                    if round == 0 {
                        let next = saved(&session);
                        assert!(next != states[depth - 1]);
                        states.push(next);
                    }
                    check(&session, &states[depth], depth, 0);
                }
            }
            for i in (0..depth).rev() {
                costs[4].measure(|| session.undo());
                check(&session, &states[i], i, depth - i);
            }
            for (i, state) in states.iter().enumerate().skip(1) {
                costs[5].measure(|| session.redo());
                check(&session, state, i, depth - i);
            }
            if round == 0 {
                let records: usize = session.history.undo.iter().map(|action| match action {
                    UndoAction::Edit { strokes, .. } => strokes.len(),
                    _ => panic!("unexpected history action"),
                }).sum();
                let before = FREED.load(Relaxed);
                drop(std::mem::take(&mut session.history.undo));
                let freed = FREED.load(Relaxed).wrapping_sub(before);
                for state in &states { reopen(state); }
                if bench {
                    let mut hash = DefaultHasher::new();
                    states.hash(&mut hash);
                    println!("pages={pages} strokes_per_page={count} fragmented={fragmented} depth={depth} records={records} undo_freed_bytes={freed} digest={:016x}", hash.finish());
                }
            }
        }
        if bench {
            let phases = ["move", "rotate", "resize", "delete", "undo", "redo"];
            if custom_layout || actions != [0, 1, 2, 3] {
                println!("actions={:?}", actions.map(|index| phases[index]));
            }
            for (phase, samples) in phases.into_iter().zip(costs) {
                samples.report(phase, samples.0.len() / rounds);
            }
        }
    }
}
