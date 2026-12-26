use std::sync::Mutex;
use std::time::Instant;

use canvelis_core::api::*;

static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

const W: f64 = 1600.0;
const H: f64 = 900.0;

fn lasso_all() {
    set_tool(Tool::Select);
    let path = [[2.0, 2.0], [W - 2.0, 2.0], [W - 2.0, H - 2.0], [2.0, H - 2.0], [2.0, 3.0]];
    pointer_down(9, path[0][0], path[0][1], None, 0);
    for (i, p) in path.iter().enumerate().skip(1) {
        pointer_move(9, p[0], p[1], None, 4_000 * i as u64);
    }
    pointer_up(9, 40_000);
}

fn time_us<T>(f: impl FnOnce() -> T) -> (u128, T) {
    let started = Instant::now();
    let out = f();
    (started.elapsed().as_micros(), out)
}

fn measure_duplicate_profile(label: &str, count: u32) {
    load_scene(42, count);
    let (cold_prime_us, prime_out) = time_us(|| frame(W, H, 8_333, None));
    let prime_mesh_tiles = prime_out.tiles.iter().filter(|t| t.changed_mesh.is_some()).count();

    lasso_all();
    assert_eq!(selection_count(), count, "{label}: all strokes selected");
    let (select_frame_us, _) = time_us(|| frame(W, H, 8_333, None));

    let (cold_clone_us, _) = time_us(clone_selection);
    assert_eq!(selection_count(), count, "{label}: cloned strokes selected");

    let (first_frame_after_clone_us, clone_frame) = time_us(|| frame(W, H, 8_333, None));
    let clone_changed_tiles = clone_frame.tiles.iter().filter(|t| t.changed_mesh.is_some()).count();
    let clone_selection_vertices = clone_frame
        .selection
        .as_ref()
        .and_then(|s| s.mesh.as_ref())
        .map(|m| m.vertices.len())
        .unwrap_or(0);

    let (steady_frame_us, _) = time_us(|| frame(W, H, 8_333, None));

    let (drop_us, _) = time_us(|| {
        pointer_down(10, 4.0, 4.0, None, 100_000);
        pointer_up(10, 104_000);
    });
    let (first_frame_after_drop_us, drop_frame) = time_us(|| frame(W, H, 8_333, None));
    let drop_changed_tiles = drop_frame.tiles.iter().filter(|t| t.changed_mesh.is_some()).count();

    let cold_minus_steady_frame_us = first_frame_after_clone_us.saturating_sub(steady_frame_us);
    let delta_pct = if first_frame_after_clone_us > 0 {
        (cold_minus_steady_frame_us as f64 / first_frame_after_clone_us as f64) * 100.0
    } else {
        0.0
    };

    eprintln!(
        "DUPLICATE_PROFILE label={label} strokes={count} cold_prime_us={cold_prime_us} \
         prime_mesh_tiles={prime_mesh_tiles} select_frame_us={select_frame_us} \
         cold_clone_us={cold_clone_us} first_frame_after_clone_us={first_frame_after_clone_us} \
         clone_changed_tiles={clone_changed_tiles} clone_selection_vertices={clone_selection_vertices} \
         steady_frame_us={steady_frame_us} drop_us={drop_us} \
         first_frame_after_drop_us={first_frame_after_drop_us} drop_changed_tiles={drop_changed_tiles} \
         cold_minus_steady_frame_us={cold_minus_steady_frame_us} cold_minus_steady_pct={delta_pct:.1}"
    );
}

#[test]
fn cold_duplication_and_first_frame_delta() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    measure_duplicate_profile("seeded_10k", 10_000);
    measure_duplicate_profile("seeded_100k", 100_000);
}

#[test]
fn million_stroke_navigation_rust_core_profile() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let (load_us, _) = time_us(|| load_scene(42, 1_000_000));
    zoom_at(W / 2.0, H / 2.0, (W / 1100.0).min(H / 900.0));
    let (cold_frame_us, first) = time_us(|| frame(W, H, 8_333, None));
    let cold_tiles = first.tiles.len();
    let cold_changed = first.tiles.iter().filter(|t| t.changed_mesh.is_some()).count();

    let mut pan_us = Vec::with_capacity(40);
    let mut minimap_us = Vec::with_capacity(40);
    let mut pan_tiles = 0usize;
    let mut pan_changed = 0usize;
    for i in 0..40 {
        let dir = if i < 20 { 1.0 } else { -1.0 };
        pan(dir * 4.0, dir * 2.0);
        let (us, out) = time_us(|| frame(W, H, 8_333, None));
        let (mm_us, _) = time_us(|| minimap_snapshot(1.4));
        pan_us.push(us);
        minimap_us.push(mm_us);
        pan_tiles = out.tiles.len();
        pan_changed += out.tiles.iter().filter(|t| t.changed_mesh.is_some()).count();
    }

    let mut zoom_us = Vec::with_capacity(40);
    let mut zoom_tiles = 0usize;
    let mut zoom_changed = 0usize;
    for i in 0..40 {
        let factor = if i < 20 { 1.0025 } else { 1.0 / 1.0025 };
        zoom_at(W / 2.0, H / 2.0, factor);
        let (us, out) = time_us(|| frame(W, H, 8_333, None));
        zoom_us.push(us);
        zoom_tiles = out.tiles.len();
        zoom_changed += out.tiles.iter().filter(|t| t.changed_mesh.is_some()).count();
    }

    pan_us.sort_unstable();
    minimap_us.sort_unstable();
    zoom_us.sort_unstable();
    let p95 = |v: &[u128]| v[(v.len() * 95).div_ceil(100) - 1];
    eprintln!(
        "MILLION_RUST_PROFILE load_us={load_us} cold_frame_us={cold_frame_us} cold_tiles={cold_tiles} \
         cold_changed={cold_changed} pan_p50_us={} pan_p95_us={} minimap_p95_us={} pan_tiles={pan_tiles} \
         pan_changed={pan_changed} zoom_p50_us={} zoom_p95_us={} zoom_tiles={zoom_tiles} zoom_changed={zoom_changed}",
        pan_us[pan_us.len() / 2],
        p95(&pan_us),
        p95(&minimap_us),
        zoom_us[zoom_us.len() / 2],
        p95(&zoom_us),
    );
}
