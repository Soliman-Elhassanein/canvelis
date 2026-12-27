use crate::api::{VelloDirectFrame, VelloDirectStatus, VelloDirectTarget, VelloInkTile, VelloPicture};
#[cfg(not(target_arch = "wasm32"))]
use crate::api::VelloTint;

#[cfg(not(target_arch = "wasm32"))]
use canvas_vello::direct::{self, Refusal};

#[cfg(not(target_arch = "wasm32"))]
fn status(refusal: Refusal) -> VelloDirectStatus {
    match refusal {
        Refusal::Busy => VelloDirectStatus::Busy,
        Refusal::Lost => VelloDirectStatus::Lost,
        Refusal::Gone => VelloDirectStatus::Gone,
        Refusal::Stale => VelloDirectStatus::Stale,
        Refusal::Invalid => VelloDirectStatus::Invalid,
        Refusal::Full => VelloDirectStatus::Full,
    }
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn open() -> Result<VelloDirectTarget, String> {
    let info = direct::open()?;
    Ok(VelloDirectTarget {
        id: info.id as i64,
        slots: direct::SLOTS as u32,
        adapter: info.adapter,
        device_uuid: info.device_uuid.to_vec(),
        driver_uuid: info.driver_uuid.to_vec(),
        entry: entry(),
        max_side: info.limits.max_side,
        budget_bytes: info.limits.budget_bytes,
    })
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn close(target: i64) {
    direct::close(target as u64);
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn render(target: i64, generation: i64, changed: Vec<VelloInkTile>, keep: Vec<u64>, picture: VelloPicture)
    -> VelloDirectFrame {
    let VelloPicture { width, height, pages, placements } = picture;
    let refused = |refusal| VelloDirectFrame { status: status(refusal), slot: 0, generation, width, height };
    if generation <= 0 {
        return refused(Refusal::Invalid);
    }
    let changed: Vec<direct::TileInk> = changed.into_iter().map(|tile| direct::TileInk {
        id: tile.id,
        points: tile.points,
        counts: tile.counts,
        runs: tile.runs.iter().map(|run| direct::InkRun {
            argb: run.color,
            tint: run.tint.as_ref().map(|tint| match tint {
                VelloTint::Normal => direct::Tint::Normal,
                VelloTint::Darken => direct::Tint::Darken,
                VelloTint::Multiply => direct::Tint::Multiply,
            }),
            outline_start: run.outline_start,
            outline_count: run.outline_count,
            point_start: run.outline_point_start,
        }).collect(),
    }).collect();
    let placements: Vec<direct::Placement> = placements.iter()
        .map(|p| direct::Placement { tile: p.tile, scale: p.scale, angle: p.angle, dx: p.dx, dy: p.dy, page: p.page })
        .collect();
    let pages = pages.iter().map(|page| [page.left, page.top, page.right, page.bottom]).collect();
    match direct::render_owned(target as u64, generation as u64, (width, height), changed, keep, pages, placements) {
        Ok(done) => VelloDirectFrame {
            status: VelloDirectStatus::Ready, slot: done.slot, generation, width: done.width, height: done.height,
        },
        Err(refusal) => refused(refusal),
    }
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn discard(target: i64, slot: u32, generation: i64) -> VelloDirectStatus {
    match direct::discard(target as u64, slot, generation as u64) {
        Ok(()) => VelloDirectStatus::Ready,
        Err(refusal) => status(refusal),
    }
}

#[cfg(target_arch = "wasm32")]
pub(crate) fn open() -> Result<VelloDirectTarget, String> {
    Err("no direct transport on the web".into())
}

#[cfg(target_arch = "wasm32")]
pub(crate) fn close(_: i64) {}

#[cfg(target_arch = "wasm32")]
pub(crate) fn render(_: i64, generation: i64, _: Vec<VelloInkTile>, _: Vec<u64>, picture: VelloPicture) -> VelloDirectFrame {
    let VelloPicture { width, height, .. } = picture;
    VelloDirectFrame { status: VelloDirectStatus::Lost, slot: 0, generation, width, height }
}

#[cfg(target_arch = "wasm32")]
pub(crate) fn discard(_: i64, _: u32, _: i64) -> VelloDirectStatus {
    VelloDirectStatus::Lost
}

#[cfg(target_os = "linux")]
#[repr(C)]
pub struct CanvelisVelloShared {
    pub serial: u64,
    pub memory_size: u64,
    pub width: u32,
    pub height: u32,
    pub memory_fd: i32,
    pub acquire_fd: i32,
    pub release_fd: i32,
}

#[cfg(target_os = "linux")]
#[repr(C)]
pub struct CanvelisVelloEntry {
    pub acquire: unsafe extern "C" fn(i64, u32, i64, u64, *mut CanvelisVelloShared) -> i32,
    pub release: extern "C" fn(i64, u32, i64) -> i32,
    pub discard: extern "C" fn(i64, u32, i64) -> i32,
}

#[cfg(target_os = "linux")]
fn entry() -> i64 {
    static ENTRY: CanvelisVelloEntry = CanvelisVelloEntry { acquire, release, discard: give_back };
    &ENTRY as *const CanvelisVelloEntry as i64
}

#[cfg(all(
    not(target_os = "linux"),
    not(target_os = "android"),
    not(target_os = "macos"),
    not(target_os = "ios"),
    not(target_os = "windows"),
    not(target_arch = "wasm32"),
))]
fn entry() -> i64 {
    0
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
#[repr(C)]
pub struct CanvelisVelloShared {
    pub serial: u64,
    pub memory_size: u64,
    pub width: u32,
    pub height: u32,
    pub surface: usize,
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
#[repr(C)]
pub struct CanvelisVelloEntry {
    pub acquire: unsafe extern "C" fn(i64, u32, i64, u64, *mut CanvelisVelloShared) -> i32,
    pub release: extern "C" fn(i64, u32, i64) -> i32,
    pub discard: extern "C" fn(i64, u32, i64) -> i32,
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
fn entry() -> i64 {
    static ENTRY: CanvelisVelloEntry = CanvelisVelloEntry { acquire, release, discard: give_back };
    &ENTRY as *const CanvelisVelloEntry as i64
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
unsafe extern "C" fn acquire(target: i64, slot: u32, generation: i64, known_serial: u64,
    out: *mut CanvelisVelloShared) -> i32 {
    let shared = match direct::acquire(target as u64, slot, generation as u64, known_serial) {
        Ok(shared) => shared,
        Err(refusal) => return code(Err(refusal)),
    };
    let value = CanvelisVelloShared {
        serial: shared.serial,
        memory_size: shared.memory_size,
        width: shared.width,
        height: shared.height,
        surface: shared.surface.unwrap_or(0),
    };
    unsafe { out.write(value) };
    0
}

#[cfg(target_os = "windows")]
#[repr(C)]
pub struct CanvelisVelloShared {
    pub serial: u64,
    pub memory_size: u64,
    pub width: u32,
    pub height: u32,
    pub handle: usize,
}

#[cfg(target_os = "windows")]
#[repr(C)]
pub struct CanvelisVelloEntry {
    pub acquire: unsafe extern "C" fn(i64, u32, i64, u64, *mut CanvelisVelloShared) -> i32,
    pub release: extern "C" fn(i64, u32, i64) -> i32,
    pub discard: extern "C" fn(i64, u32, i64) -> i32,
}

#[cfg(target_os = "windows")]
fn entry() -> i64 {
    static ENTRY: CanvelisVelloEntry = CanvelisVelloEntry { acquire, release, discard: give_back };
    &ENTRY as *const CanvelisVelloEntry as i64
}

#[cfg(target_os = "windows")]
unsafe extern "C" fn acquire(target: i64, slot: u32, generation: i64, known_serial: u64,
    out: *mut CanvelisVelloShared) -> i32 {
    let shared = match direct::acquire(target as u64, slot, generation as u64, known_serial) {
        Ok(shared) => shared,
        Err(refusal) => return code(Err(refusal)),
    };
    let value = CanvelisVelloShared {
        serial: shared.serial,
        memory_size: shared.memory_size,
        width: shared.width,
        height: shared.height,
        handle: shared.handle.unwrap_or(0),
    };
    unsafe { out.write(value) };
    0
}

#[cfg(target_os = "android")]
fn entry() -> i64 {
    1
}

#[cfg(target_os = "android")]
unsafe extern "C" {
    fn canvelis_vello_android_window_from_jni_surface(
        env: *mut core::ffi::c_void,
        surface: *mut core::ffi::c_void,
    ) -> Option<direct::NativeWindow>;
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_com_canvelis_canvelis_VelloTextureChannel_nativePresentSurface(
    env: *mut core::ffi::c_void,
    _class: *mut core::ffi::c_void,
    target: i64,
    slot: i32,
    generation: i64,
    surface: *mut core::ffi::c_void,
) -> i32 {
    if target <= 0 || slot < 0 || generation <= 0 || env.is_null() || surface.is_null() {
        return -(VelloDirectStatus::Invalid as i32);
    }
    let Some(window) = (unsafe { canvelis_vello_android_window_from_jni_surface(env, surface) }) else {
        return -(VelloDirectStatus::Lost as i32);
    };
    match direct::present_window(target as u64, slot as u32, generation as u64, &window) {
        Ok((_, _, imported)) => if imported { 1 } else { 0 },
        Err(refusal) => -(status(refusal) as i32),
    }
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_canvelis_canvelis_VelloTextureChannel_nativeDetachSlot(
    _env: *mut core::ffi::c_void,
    _class: *mut core::ffi::c_void,
    target: i64,
    slot: i32,
) {
    if target > 0 && slot >= 0 {
        direct::detach_slot(target as u64, slot as u32);
    }
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_canvelis_canvelis_VelloTextureChannel_nativeDetachSurface(
    _env: *mut core::ffi::c_void,
    _class: *mut core::ffi::c_void,
    target: i64,
) {
    if target > 0 {
        direct::detach_window(target as u64);
    }
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_canvelis_canvelis_VelloTextureChannel_nativeRelease(
    _env: *mut core::ffi::c_void,
    _class: *mut core::ffi::c_void,
    target: i64,
    slot: i32,
    generation: i64,
) -> i32 {
    if target <= 0 || slot < 0 || generation <= 0 {
        return VelloDirectStatus::Invalid as i32;
    }
    code(direct::release(target as u64, slot as u32, generation as u64))
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_canvelis_canvelis_VelloTextureChannel_nativeDiscard(
    _env: *mut core::ffi::c_void,
    _class: *mut core::ffi::c_void,
    target: i64,
    slot: i32,
    generation: i64,
) -> i32 {
    if target <= 0 || slot < 0 || generation <= 0 {
        return VelloDirectStatus::Invalid as i32;
    }
    code(direct::discard(target as u64, slot as u32, generation as u64))
}

#[cfg(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "windows"))]
fn code(result: Result<(), Refusal>) -> i32 {
    match result {
        Ok(()) => 0,
        Err(refusal) => status(refusal) as i32,
    }
}

#[cfg(target_os = "linux")]
unsafe extern "C" fn acquire(target: i64, slot: u32, generation: i64, known_serial: u64,
    out: *mut CanvelisVelloShared) -> i32 {
    let shared = match direct::acquire(target as u64, slot, generation as u64, known_serial) {
        Ok(shared) => shared,
        Err(refusal) => return code(Err(refusal)),
    };
    let [memory_fd, acquire_fd, release_fd] = shared.fds.unwrap_or([-1; 3]);
    let value = CanvelisVelloShared {
        serial: shared.serial, memory_size: shared.memory_size, width: shared.width, height: shared.height,
        memory_fd, acquire_fd, release_fd,
    };
    unsafe { out.write(value) };
    0
}

#[cfg(any(target_os = "linux", target_os = "macos", target_os = "ios", target_os = "windows"))]
extern "C" fn release(target: i64, slot: u32, generation: i64) -> i32 {
    code(direct::release(target as u64, slot, generation as u64))
}

#[cfg(any(target_os = "linux", target_os = "macos", target_os = "ios", target_os = "windows"))]
extern "C" fn give_back(target: i64, slot: u32, generation: i64) -> i32 {
    code(direct::discard(target as u64, slot, generation as u64))
}
