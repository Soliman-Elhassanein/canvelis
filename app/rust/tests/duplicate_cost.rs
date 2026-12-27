use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicIsize, AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::Instant;

use canvelis_core::api::*;

struct Counting;

static CALLS: AtomicUsize = AtomicUsize::new(0);
static BYTES: AtomicUsize = AtomicUsize::new(0);
static LIVE: AtomicIsize = AtomicIsize::new(0);

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        CALLS.fetch_add(1, Ordering::Relaxed);
        BYTES.fetch_add(layout.size(), Ordering::Relaxed);
        LIVE.fetch_add(layout.size() as isize, Ordering::Relaxed);
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size() as isize, Ordering::Relaxed);
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        CALLS.fetch_add(1, Ordering::Relaxed);
        BYTES.fetch_add(size, Ordering::Relaxed);
        LIVE.fetch_add(size as isize - layout.size() as isize, Ordering::Relaxed);
        unsafe { System.realloc(ptr, layout, size) }
    }
}

static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

#[global_allocator]
static ALLOCATOR: Counting = Counting;

const W: f64 = 1280.0;
const H: f64 = 800.0;
const CANVAS_ID: [u8; 16] = [5; 16];
const SHARED_ALLOCATIONS_PER_STROKE: usize = 2;

struct Cost {
    micros: u128,
    calls: usize,
    bytes: usize,
    kept: isize,
}

fn measure(step: impl FnOnce()) -> Cost {
    let (calls, bytes, live) = (CALLS.load(Ordering::Relaxed), BYTES.load(Ordering::Relaxed), LIVE.load(Ordering::Relaxed));
    let started = Instant::now();
    step();
    let micros = started.elapsed().as_micros();
    Cost {
        micros,
        calls: CALLS.load(Ordering::Relaxed) - calls,
        bytes: BYTES.load(Ordering::Relaxed) - bytes,
        kept: LIVE.load(Ordering::Relaxed) - live,
    }
}

fn report(label: &str, cost: &Cost) {
    eprintln!("{label:<32} {:>9} us {:>9} allocations {:>12} bytes {:>12} kept", cost.micros, cost.calls, cost.bytes, cost.kept);
}

fn lasso_all() {
    set_tool(Tool::Select);
    let path = [[2.0, 2.0], [W - 2.0, 2.0], [W - 2.0, H - 2.0], [2.0, H - 2.0], [2.0, 3.0]];
    pointer_down(9, path[0][0], path[0][1], None, 0);
    for (i, p) in path.iter().enumerate().skip(1) {
        pointer_move(9, p[0], p[1], None, 4_000 * i as u64);
    }
    pointer_up(9, 40_000);
}

fn same(a: &[u8], b: &[u8]) -> Result<(), String> {
    let strokes = |bytes: &[u8]| -> Vec<String> {
        let parsed = canvas_format::parse(bytes).expect("parses");
        parsed.tiles.iter().filter(|tile| !tile.strokes.is_empty()).map(|tile| format!("{tile:?}")).collect()
    };
    let (a, b) = (strokes(a), strokes(b));
    match a.iter().zip(&b).position(|(x, y)| x != y) {
        None if a.len() == b.len() => Ok(()),
        at => Err(format!("{} and {} tiles of ink differ from tile {at:?}", a.len(), b.len())),
    }
}

fn ink() -> Vec<u8> {
    save_document(CANVAS_ID.to_vec()).expect("saves")
}

#[test]
fn a_large_duplicate_shares_geometry_and_keeps_every_semantic() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let count = 100_000;
    load_scene(11, count);
    frame(W, H, 8_333, None, None);
    lasso_all();
    assert_eq!(selection_count(), count);
    frame(W, H, 8_333, None, None);
    let original = ink();

    let clone = measure(clone_selection);
    report("clone", &clone);
    assert_eq!(selection_count(), count, "the clone is selected");
    let first = measure(|| drop(frame(W, H, 8_333, None, None)));
    report("first frame after clone", &first);
    let cloned = ink();
    assert!(cloned.len() > original.len(), "the clone is saved");
    assert!(copy_selection());

    undo();
    frame(W, H, 8_333, None, None);
    assert_eq!(same(&ink(), &original), Ok(()), "undo leaves the document as it was");
    redo();
    frame(W, H, 8_333, None, None);
    assert_eq!(same(&ink(), &cloned), Ok(()), "redo brings the same clone back");

    let paste = measure(|| paste(40.0, 40.0));
    report("paste", &paste);
    frame(W, H, 8_333, None, None);
    assert_eq!(selection_count(), count, "the paste is selected");

    let reopened = ink();
    assert_eq!(open_document(reopened.clone()), Ok(CANVAS_ID.to_vec()), "the saved duplicate reopens");
    frame(W, H, 8_333, None, None);
    assert_eq!(same(&ink(), &reopened), Ok(()), "save and reopen keep every stroke");

    let shared = SHARED_ALLOCATIONS_PER_STROKE * count as usize + 4_096;
    assert!(clone.calls <= shared, "clone made {} allocations for {count} strokes", clone.calls);
    assert!(paste.calls <= shared, "paste made {} allocations for {count} strokes", paste.calls);
}

const LONG_STROKES: usize = 4_000;
const LONG_POINTS: usize = 64;
const LONG_ALLOCATIONS_PER_STROKE: usize = 4;

fn draw_long_strokes() {
    set_tool(Tool::Draw);
    let mut t = 0;
    for i in 0..LONG_STROKES {
        let (row, column) = ((i / 80) as f64, (i % 80) as f64);
        let at = [20.0 + column * 15.0, 20.0 + row * 15.0];
        t += 100_000;
        pointer_down(1, at[0], at[1], Some(0.5), t);
        for k in 1..LONG_POINTS {
            t += 4_000;
            let wiggle = if k % 2 == 0 { 0.0 } else { 3.0 };
            pointer_move(1, at[0] + k as f64 * 0.2 + wiggle, at[1] + k as f64 * 0.15, Some(0.5), t);
        }
        t += 4_000;
        pointer_up(1, t);
    }
}

#[test]
fn duplicating_long_strokes_keeps_no_copy_of_their_points() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    load_scene(11, 0);
    frame(W, H, 8_333, None, None);
    draw_long_strokes();
    frame(W, H, 8_333, None, None);
    lasso_all();
    assert_eq!(selection_count() as usize, LONG_STROKES);
    let original = ink();

    let clone = measure(clone_selection);
    report("long clone", &clone);
    let cloned = ink();
    assert!(copy_selection());
    let paste_same = measure(|| paste(60.0, 60.0));
    report("long paste of the clone", &paste_same);
    let pasted = ink();
    zoom_at(W / 2.0, H / 2.0, 1.5);
    let paste_zoomed = measure(|| paste(30.0, 30.0));
    report("long paste at another zoom", &paste_zoomed);
    frame(W, H, 8_333, None, None);

    undo();
    undo();
    undo();
    assert_eq!(same(&ink(), &original), Ok(()), "undo leaves the document as it was");
    redo();
    assert_eq!(same(&ink(), &cloned), Ok(()), "redo brings the same clone back");
    redo();
    assert_eq!(same(&ink(), &pasted), Ok(()), "redo brings the same paste back");
    redo();
    let reopened = ink();
    assert_eq!(open_document(reopened.clone()), Ok(CANVAS_ID.to_vec()), "the saved duplicate reopens");
    assert_eq!(same(&ink(), &reopened), Ok(()), "save and reopen keep every stroke");

    let point_bytes = (LONG_STROKES * LONG_POINTS * 12) as isize;
    let shared = LONG_ALLOCATIONS_PER_STROKE * LONG_STROKES + 4_096;
    for (step, cost) in [("clone", &clone), ("paste", &paste_same), ("paste at another zoom", &paste_zoomed)] {
        assert!(cost.calls <= shared, "{step} made {} allocations for {LONG_STROKES} strokes", cost.calls);
        assert!(cost.kept < point_bytes / 2, "{step} kept {} bytes, near a copy of the points ({point_bytes})", cost.kept);
    }
}
