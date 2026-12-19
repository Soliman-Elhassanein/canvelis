//! With tile production, serializing or exporting held part way, an edit from another thread
//! finishes in under 5 ms in every one of 100 runs. The holds are the bridge's own pauses
//! (`lock_hooks`) inside `frame`, `save_document` and `export_geometry`, so these checks cover the
//! lock scopes the app runs, not copies of them. A frame held between its read and its plan also
//! keeps the next frame waiting, so frames plan in the order they read.

use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

use canvelis_core::api::*;
use canvelis_core::export::{ExportRange, ExportUnit};
use canvelis_core::lock_hooks::{hold, Stage};

const RUNS: usize = 100;
const LIMIT: Duration = Duration::from_millis(5);
const W: f64 = 1280.0;
const H: f64 = 800.0;
const CANVAS_ID: [u8; 16] = [7; 16];

/// The bridge has one canvas; the three checks take turns with it.
static CANVAS: Mutex<()> = Mutex::new(());

fn start() -> std::sync::MutexGuard<'static, ()> {
    let turn = CANVAS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    load_scene(7, 1_000);
    set_tool(Tool::Draw);
    frame(W, H, 16_667);
    turn
}

/// One pen stroke and a read of the history, timed.
fn edit(run: usize) -> Duration {
    let id = 1_000 + run as u64;
    let y = 100.0 + (run % 50) as f64 * 12.0;
    let started = Instant::now();
    pointer_down(id, 200.0, y, None, 0);
    pointer_move(id, 400.0, y + 3.0, None, 8_000);
    pointer_move(id, 600.0, y, None, 16_000);
    pointer_up(id, 24_000);
    let undoable = can_undo();
    let took = started.elapsed();
    assert!(undoable, "run {run}: the stroke did not land");
    took
}

/// Runs `work` on another thread until `stage` is held, edits, and only then lets it go on.
fn while_held<T: Send + 'static>(stage: Stage, run: usize, work: impl FnOnce() -> T + Send + 'static) -> (Duration, T) {
    let held = hold(stage);
    let worker = thread::spawn(work);
    held.entered.recv_timeout(Duration::from_secs(10)).unwrap_or_else(|_| panic!("run {run}: {stage:?} never ran"));
    let took = edit(run);
    let still_held = !worker.is_finished();
    let _ = held.release.send(());
    let out = worker.join().unwrap();
    assert!(took < LIMIT, "run {run}: an edit took {took:?} while {stage:?} was held");
    assert!(still_held, "run {run}: {stage:?} was let go before the edit finished");
    (took, out)
}

fn report(stage: Stage, mut times: Vec<Duration>) {
    assert_eq!(times.len(), RUNS);
    times.sort();
    println!("{stage:?}: {RUNS} of {RUNS} edits under 5 ms, median {:?}, slowest {:?}", times[RUNS / 2], times[RUNS - 1]);
}

#[test]
fn lock_edits_never_wait_for_tile_production() {
    let _turn = start();
    let times = (0..RUNS).map(|run| {
        invalidate_tiles();
        let (took, frame) = while_held(Stage::Produce, run, || frame(W, H, 16_667));
        assert!(!frame.tiles.is_empty(), "run {run}: the held frame drew nothing");
        took
    }).collect();
    report(Stage::Produce, times);
}

#[test]
fn lock_edits_never_wait_for_a_save_and_the_save_keeps_its_start() {
    let _turn = start();
    let times = (0..RUNS).map(|run| {
        let before = save_document(CANVAS_ID.to_vec()).unwrap();
        let (took, saved) = while_held(Stage::Serialize, run, || save_document(CANVAS_ID.to_vec()).unwrap());
        assert!(saved == before, "run {run}: the save wrote an edit made after it started");
        took
    }).collect();
    report(Stage::Serialize, times);
}

#[test]
fn lock_edits_never_wait_for_an_export_and_the_export_keeps_its_start() {
    let _turn = start();
    let export = || export_geometry(&export_snapshot(W, H), ExportRange::Screen, None, None, ExportUnit::Px);
    let times = (0..RUNS).map(|run| {
        let before = export();
        let (took, exported) = while_held(Stage::Export, run, export);
        assert!(exported == before, "run {run}: the export drew an edit made after it started");
        took
    }).collect();
    report(Stage::Export, times);
}

#[test]
fn lock_frames_plan_in_the_order_they_read_and_keep_every_scene_event() {
    let _turn = start();
    assert_eq!(set_paper(PaperSpecOut { pattern: PaperPattern::Grid, ..Default::default() }, true), None);
    let held = hold(Stage::Read);
    let first = thread::spawn(|| frame(W, H, 16_667));
    held.entered.recv_timeout(Duration::from_secs(10)).expect("the first frame never read the session");
    let second = thread::spawn(|| frame(W, H, 16_667));
    thread::sleep(Duration::from_millis(100));
    let waited = !second.is_finished();
    let started = Instant::now();
    let _ = can_undo();
    let took = started.elapsed();
    let _ = held.release.send(());
    let (first, second) = (first.join().unwrap(), second.join().unwrap());
    assert!(waited, "a second frame went ahead of one that had read the session before it");
    assert!(took < LIMIT, "the session waited {took:?} for a frame between its read and its plan");
    assert!(!first.tiles.is_empty() && first.tiles.iter().all(|tile| tile.changed_mesh.is_some()),
        "the frame that read the paper change resends every tile");
    assert!(second.tiles.iter().all(|tile| tile.changed_mesh.is_none()), "the next frame reuses them");
}
