use std::alloc::{GlobalAlloc, Layout, System};
use std::hint::black_box;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Instant;

use canvas_audio::{Reader, Writer};
use canvas_editor::Session;
use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::scene::{InkTime, TileStroke};
use canvas_model::stroke::{Point, StrokeStyle};
use canvelis_core::api::{frame, open_document, pan, replay_layer_paths};

struct Counting;

#[global_allocator]
static ALLOCATOR: Counting = Counting;
static CALLS: AtomicUsize = AtomicUsize::new(0);
static BYTES: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        CALLS.fetch_add(1, Ordering::Relaxed);
        BYTES.fetch_add(layout.size(), Ordering::Relaxed);
        unsafe { System.alloc(layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        CALLS.fetch_add(1, Ordering::Relaxed);
        BYTES.fetch_add(size, Ordering::Relaxed);
        unsafe { System.realloc(ptr, layout, size) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }
}

fn measure(label: &str, steps: usize, mut step: impl FnMut(usize) -> usize) {
    let calls = CALLS.load(Ordering::Relaxed);
    let bytes = BYTES.load(Ordering::Relaxed);
    let start = Instant::now();
    let payload: usize = (0..steps).map(&mut step).sum();
    let ns = start.elapsed().as_nanos();
    let calls = CALLS.load(Ordering::Relaxed) - calls;
    let bytes = BYTES.load(Ordering::Relaxed) - bytes;
    eprintln!("{label} steps={steps} elapsed_ns={ns} allocations={calls} allocated_bytes={bytes} replay_sse_bytes={payload}");
}

#[test]
fn dense_replay_cost() {
    let mut session = Session::default();
    session.set_viewport(1280., 800.);
    let id = session.add_recorder().unwrap();
    assert!(session.set_sound(id, 17, 48000 * 3600));
    let mut document = session.snapshot();
    let scene = &mut Arc::make_mut(&mut document).scene;
    for i in 0..8192 {
        let points = (0..if i == 0 { 2048 } else { 4 }).map(|j| {
            let x = j as f32 * 0.25;
            Point { x, y: (x * 0.31).sin() * 8. + (i % 256) as f32, width: 1.5 }
        }).collect();
        scene.insert_with(&CanvasPos::default(), |offset| {
            TileStroke::new(StrokeStyle::DEFAULT_PEN, 0, points, offset, 1.)
                .timed(Some(InkTime { key: 17, start: i * 20000, end: i * 20000 + 18000 }))
        });
    }
    open_document(canvas_format::serialize(&document, &Camera::default(), &[7; 16]).unwrap()).unwrap();
    let mut held = None;
    let mut tick = |_: usize| {
        let output = frame(1280., 800., 8333, held, Some((id, 17)));
        held = output.tile_list;
        let groups = black_box(output.replay.unwrap());
        assert!(groups.len() >= 128);
        5 + 57 * groups.len()
    };
    measure("stationary_cold", 1, &mut tick);
    measure("stationary_warm", 1000, &mut tick);
    measure("panning", 1000, |i| {
        pan(if i.is_multiple_of(2) { 1. } else { -1. }, 0., None);
        tick(i)
    });
    let prefix = |n| {
        let paths = black_box(replay_layer_paths(0, Some((0, n as u32))));
        let path = &paths[0];
        assert_eq!(path.count, 2048);
        4 + 33 + 4 * (path.points.len() + path.contours.len())
    };
    measure("prefix_cold", 1, |_| prefix(512));
    measure("prefix_forward", 512, |i| prefix(513 + i * 2));
    measure("prefix_reverse", 512, |i| prefix(1534 - i * 2));
    measure("prefix_scrub", 512, |i| prefix(1 + i * 881 % 2047));
}

#[test]
fn pcm_cost() {
    let path = std::env::temp_dir().join(format!("capture-cost-{}.opus", std::process::id()));
    let mut writer = None;
    measure("pcm_cold", 1, |_| {
        writer = Some(Writer::create(&path).unwrap());
        0
    });
    let mut writer = writer.unwrap();
    let mut peak = 0;
    let pcm: Vec<_> = (0..48000).map(|i| ((i * 137) % 30_001 - 15_000) as i16).collect();
    let mut push = |i: usize| {
        let offset = i % 100 * 480;
        let started = Instant::now();
        writer.push(&pcm[offset..offset + 480]).unwrap();
        peak = peak.max(started.elapsed().as_nanos());
        0
    };
    measure("pcm_first_second", 100, &mut push);
    measure("pcm_warm", 3000, push);
    writer.finish().unwrap();
    let mut reader = Reader::open(&path).unwrap();
    assert_eq!(reader.len_samples(), 31 * 48000);
    let mut error = 0;
    for i in 0..100 {
        let sample = i * 39191 % reader.len_samples();
        reader.seek(sample).unwrap();
        let n = reader.read(&mut [0; 480]).unwrap();
        error = error.max(reader.samples().abs_diff(sample + n as u64));
    }
    eprintln!("peak_push_ns={peak} peak_reader_position_error_samples={error}");
    assert_eq!(error, 0);
    drop(reader);
    std::fs::remove_file(path).unwrap();
}
