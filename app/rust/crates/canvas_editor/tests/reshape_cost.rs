use std::alloc::{GlobalAlloc, Layout, System};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::hint::black_box;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Instant;

use canvas_editor::{Corner, SelectMode, Session, Tool};
use canvas_model::coords::CanvasPos;
use canvas_model::interaction::InteractionSnapshot;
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

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) { unsafe { System.dealloc(ptr, layout) } }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        CALLS.fetch_add(1, Ordering::Relaxed);
        BYTES.fetch_add(size, Ordering::Relaxed);
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

struct Cost { ns: u128, calls: usize, bytes: usize }

fn cost<T>(step: impl FnOnce() -> T) -> (T, Cost) {
    let (calls, bytes) = (CALLS.load(Ordering::Relaxed), BYTES.load(Ordering::Relaxed));
    let started = Instant::now();
    let result = black_box(step());
    let ns = started.elapsed().as_nanos();
    (result, Cost { ns, calls: CALLS.load(Ordering::Relaxed) - calls, bytes: BYTES.load(Ordering::Relaxed) - bytes })
}

fn median(mut values: Vec<u128>) -> u128 {
    values.sort_unstable();
    values[values.len() / 2]
}

fn report(phase: &str, costs: &[Cost]) {
    let warm = if costs.len() > 1 { &costs[1..] } else { costs };
    println!(
        "reshape phase={phase} n={} first_ns={} warm_median_ns={} worst_ns={} median_allocations={} median_bytes={}",
        costs.len(), costs[0].ns, median(warm.iter().map(|c| c.ns).collect()), costs.iter().map(|c| c.ns).max().unwrap(),
        median(warm.iter().map(|c| c.calls as u128).collect()), median(warm.iter().map(|c| c.bytes as u128).collect()),
    );
}

fn canvas(total: usize, selected: usize) -> Session {
    let mut session = Session::default();
    session.set_viewport(1280.0, 800.0);
    let scene = session.scene_by_id_mut(0).unwrap();
    for i in 0..total {
        let (x, y) = if i < selected {
            (100.0 + (i % 120) as f64 * 3.0, 100.0 + (i / 120) as f64 * 6.0)
        } else {
            let rest = i - selected;
            (600.0 + (rest % 200) as f64 * 3.0, 60.0 + (rest / 200) as f64 * 1.5)
        };
        let points: Vec<_> = (0..12).map(|step| Point {
            x: step as f32 * 0.7, y: ((step * 7 + i) % 5) as f32, width: 1.0 + (step % 3) as f32 * 0.25,
        }).collect();
        let anchor = CanvasPos::default().shifted([x - 640.0, y - 400.0]);
        scene.insert(&anchor, StrokeStyle::DEFAULT_PEN, i as u32 + 1, 1.0, points.into());
    }
    session.publish();
    session.set_tool(Tool::Select);
    session.set_select_mode(SelectMode::Rectangle);
    session.pointer_down(1, 80.0, 60.0, None, 0);
    session.pointer_move(1, 540.0, 740.0, None, 4_000);
    session.pointer_up(1, 8_000);
    assert_eq!(session.selection_count() as usize, selected);
    session
}

fn digest(value: &impl std::fmt::Debug, hasher: &mut DefaultHasher) { format!("{value:?}").hash(hasher); }

fn seen(shown: &InteractionSnapshot, hasher: &mut DefaultHasher) {
    digest(&(&shown.selection, shown.selection_box, &shown.drag, shown.rested), hasher);
}

fn run(total: usize, selected: usize, frames: usize, measure: bool) -> u64 {
    let mut session = canvas(total, selected);
    let mut hasher = DefaultHasher::new();
    let (b, _) = session.selection_box().unwrap();
    let mut grab = [b[2], b[3]];
    let still = [60.0, -40.0];
    let sweep = |i: usize| [i as f64 * 4.0 - frames as f64 * 2.0, 40.0 - i as f64];

    let mut pulls = |session: &mut Session, phase: &str, grab: [f64; 2], by: &dyn Fn(usize) -> [f64; 2]| {
        let costs: Vec<_> = (0..frames).map(|i| {
            let [dx, dy] = by(i);
            let (shown, cost) = cost(|| {
                session.pointer_move(9, grab[0] + dx, grab[1] + dy, None, 0);
                session.interaction()
            });
            seen(&shown, &mut hasher);
            cost
        }).collect();
        if measure { report(phase, &costs); }
    };

    let ((), grabbed) = cost(|| session.start_pull(9, grab, Corner::Shape));
    pulls(&mut session, "hold", grab, &|_| still);
    pulls(&mut session, "reshape", grab, &sweep);
    let ((), released) = cost(|| session.pointer_up(9, 0));

    let (b, _) = session.selection_box().unwrap();
    grab = [b[2], b[3]];
    let document = session.snapshot();
    let ((), regrabbed) = cost(|| session.start_pull(9, grab, Corner::Shape));
    pulls(&mut session, "regrab", grab, &sweep);
    let ((), cancelled) = cost(|| session.cancel_stroke());
    assert!(Arc::ptr_eq(&document, &session.snapshot()));

    seen(&session.interaction(), &mut hasher);
    for stroke in document.scene.tiles().iter().flat_map(|tile| &tile.strokes) {
        digest(&(stroke.offset, stroke.bounds, stroke.points()), &mut hasher);
    }
    if measure {
        for (phase, cost) in [("grab", grabbed), ("release", released), ("grab_again", regrabbed), ("cancel", cancelled)] {
            report(phase, &[cost]);
        }
    }
    hasher.finish()
}

#[test]
fn reshape_cost() {
    let measure = std::env::var("CANVELIS_RESHAPE_BENCH").as_deref() == Ok("1");
    assert!(!measure || !cfg!(debug_assertions), "run reshape timings with --release");
    let (total, selected, frames) = if measure { (100_000, 10_419, 120) } else { (400, 130, 6) };
    let first = run(total, selected, frames, measure);
    assert_eq!(first, run(total, selected, frames, measure), "the same input gives the same output");
    if measure { println!("reshape strokes={total} selected={selected} digest={first:016x}"); }
}
