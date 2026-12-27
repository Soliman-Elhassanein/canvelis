use std::sync::Mutex;

use canvelis_core::api::{
    debug_session_stats, frame, new_canvas, pointer_down, pointer_move, pointer_up, redo, set_tool,
    undo, Tool,
};

static SERIAL: Mutex<()> = Mutex::new(());

#[test]
fn new_canvas_clears_cached_mesh_bytes() {
    let _guard = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    new_canvas();
    let _ = frame(1200.0, 800.0, 8333, None, None);
    set_tool(Tool::Draw);
    pointer_down(1, 200.0, 200.0, None, 10_000);
    pointer_move(1, 280.0, 240.0, None, 14_000);
    pointer_up(1, 18_000);
    let _ = frame(1200.0, 800.0, 8333, None, None);
    let loaded = debug_session_stats();
    assert!(loaded.mesh_tile_bytes > 0 || loaded.mesh_shared_bytes > 0);

    new_canvas();
    let _ = frame(1200.0, 800.0, 8333, None, None);
    let closed = debug_session_stats();
    assert_eq!(closed.tile_count, 0);
    assert_eq!(closed.stroke_count, 0);
    assert_eq!(closed.mesh_tile_bytes, 0);
    assert_eq!(closed.mesh_shared_bytes, 0);
}

#[test]
fn balanced_same_block_draw_undo_redo_reuses_tile_without_vacant_growth() {
    let _guard = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    new_canvas();
    let _ = frame(1200.0, 800.0, 8333, None, None);
    set_tool(Tool::Draw);

    for cycle in 0..30u64 {
        let id = 1000 + cycle;
        let t = id * 32_000;
        pointer_down(id, 553.0, 411.0, None, t);
        pointer_move(id, 625.0, 417.0, None, t + 4_000);
        pointer_up(id, t + 8_000);
        undo();
        redo();
        undo();
    }
    let stats = debug_session_stats();
    assert_eq!(stats.stroke_count, 0);
    assert_eq!(stats.tile_count, 1);
    assert_eq!(stats.empty_tile_count, 1);
    assert_eq!(stats.undo_len, 0);
    assert_eq!(stats.redo_len, 1);
}
