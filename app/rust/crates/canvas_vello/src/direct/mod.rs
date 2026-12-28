#[cfg(feature = "direct-probes")]
#[derive(Default, Debug)]
struct Timing {
    calls: AtomicU64,
    ns: AtomicU64,
    longest_ns: AtomicU64,
}

#[cfg(feature = "direct-probes")]
impl Timing {
    fn record(&self, start: std::time::Instant) {
        let ns = start.elapsed().as_nanos() as u64;
        self.calls.fetch_add(1, Ordering::Relaxed);
        self.ns.fetch_add(ns, Ordering::Relaxed);
        self.longest_ns.fetch_max(ns, Ordering::Relaxed);
    }
}

#[cfg(feature = "direct-probes")]
#[derive(Default, Debug)]
struct Probe {
    presentation_lock: Timing,
    fence: Timing,
    peak_reserved_bytes: AtomicU64,
}

macro_rules! measure_direct {
    ($timer:expr, $work:expr) => {{
        #[cfg(feature = "direct-probes")]
        {
            let start = std::time::Instant::now();
            let result = $work;
            $timer.record(start);
            result
        }
        #[cfg(not(feature = "direct-probes"))]
        {
            $work
        }
    }};
}

#[cfg(target_os = "android")]
mod android;
#[cfg(target_os = "android")]
pub use android::NativeWindow;
#[cfg(target_os = "windows")]
mod dx12;
#[cfg(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "windows"))]
mod ink;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod metal;
pub mod ring;
#[cfg(target_os = "linux")]
mod vulkan;

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use crate::worker::Worker;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tint {
    Normal,
    Darken,
    Multiply,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct InkRun {
    pub argb: u32,
    pub tint: Option<Tint>,
    pub outline_start: u32,
    pub outline_count: u32,
    pub point_start: u32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Placement {
    pub tile: u64,
    pub scale: f64,
    pub angle: f64,
    pub dx: f64,
    pub dy: f64,
    pub page: Option<u32>,
}

pub const SLOTS: usize = 3;
pub const MAX_SIDE: u32 = 8192;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Limits {
    pub max_side: u32,
    pub budget_bytes: u64,
}

impl Limits {
    pub fn of(kind: wgpu::DeviceType, max_texture_2d: u32, device_local_bytes: u64) -> Self {
        Self::of_platform(kind, max_texture_2d, device_local_bytes, cfg!(any(target_os = "android", target_os = "ios")))
    }

    pub fn of_platform(kind: wgpu::DeviceType, max_texture_2d: u32, device_local_bytes: u64, mobile: bool) -> Self {
        let discrete = matches!(kind, wgpu::DeviceType::DiscreteGpu) && !mobile;
        let side_cap = if discrete { MAX_SIDE } else { 4096 };
        let max_side = max_texture_2d.min(side_cap).max(1);
        let budget_bytes = match (device_local_bytes, discrete) {
            (0, true) => 256 << 20,
            (0, false) => 160 << 20,
            (memory, true) => (memory / 16).max(16 << 20),
            (memory, false) => (memory / 32).max(16 << 20),
        };
        Self { max_side, budget_bytes }
    }
}

#[cfg(any(target_os = "android", test))]
pub(crate) fn surface_alpha(offered: &[wgpu::CompositeAlphaMode]) -> Option<wgpu::CompositeAlphaMode> {
    [wgpu::CompositeAlphaMode::PreMultiplied, wgpu::CompositeAlphaMode::Inherit]
        .into_iter()
        .find(|mode| offered.contains(mode))
}

pub fn image_bytes(width: u32, height: u32) -> Option<u64> {
    u64::from(width).checked_mul(u64::from(height))?.checked_mul(4)
}

#[derive(Default, Debug)]
pub struct Residency {
    bytes: u64,
}

impl Residency {
    pub fn bytes(&self) -> u64 {
        self.bytes
    }

    fn replace(&mut self, old: u64, new: u64, budget: u64) -> Result<(), Refusal> {
        let next = self.bytes.saturating_sub(old).checked_add(new).ok_or(Refusal::Invalid)?;
        if new > old && next > budget {
            return Err(Refusal::Full);
        }
        self.bytes = next;
        Ok(())
    }

    pub fn release(&mut self, old: u64) {
        self.settle(old, 0);
    }

    fn settle(&mut self, old: u64, new: u64) {
        self.bytes = self.bytes.saturating_sub(old).saturating_add(new);
    }
}

#[derive(Default, Debug)]
pub struct TargetResidency {
    slots: [u64; SLOTS],
    depth: u64,
    reserved: u64,
}

impl TargetResidency {
    pub fn reserved(&self) -> u64 {
        self.reserved
    }

    pub fn actual(&self) -> u64 {
        self.slots.iter().copied().sum::<u64>() + self.depth
    }

    pub fn begin_draw(
        &mut self,
        global: &mut Residency,
        slot: usize,
        size: (u32, u32),
        slot_matches: bool,
        depth_matches: bool,
        budget: u64,
    ) -> Result<(), Refusal> {
        if slot >= SLOTS {
            return Err(Refusal::Invalid);
        }
        let img = image_bytes(size.0, size.1).ok_or(Refusal::Invalid)?;
        let new_slot = if slot_matches { self.slots[slot] } else { img };
        let new_depth = if depth_matches { self.depth } else { img };
        let kept = self.actual() - self.slots[slot] - self.depth;
        let next = kept.checked_add(new_slot).and_then(|sum| sum.checked_add(new_depth)).ok_or(Refusal::Invalid)?;
        global.replace(self.reserved, next, budget)?;
        self.reserved = next;
        Ok(())
    }

    pub fn sync_after_draw(
        &mut self,
        global: &mut Residency,
        live_slots: [u64; SLOTS],
        live_depth: u64,
    ) {
        self.slots = live_slots;
        self.depth = live_depth;
        let live = self.actual();
        global.settle(self.reserved, live);
        self.reserved = live;
    }

    pub fn release_all(&mut self, global: &mut Residency) {
        global.release(self.reserved);
        self.reserved = 0;
        self.slots = [0; SLOTS];
        self.depth = 0;
    }
}

#[cfg(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "windows"))]
pub(crate) fn residency() -> &'static Mutex<Residency> {
    static RESIDENCY: OnceLock<Mutex<Residency>> = OnceLock::new();
    RESIDENCY.get_or_init(Default::default)
}

pub fn total_reserved_bytes() -> u64 {
    #[cfg(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "windows"))]
    {
        residency().lock().map(|r| r.bytes()).unwrap_or(0)
    }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "windows")))]
    {
        0
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    Busy,
    Lost,
    Gone,
    Stale,
    Invalid,
    Full,
}

#[derive(Clone, Debug)]
pub struct TargetInfo {
    pub id: u64,
    pub adapter: String,
    pub device_uuid: [u8; 16],
    pub driver_uuid: [u8; 16],
    pub limits: Limits,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rendered {
    pub slot: u32,
    pub generation: u64,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Shared {
    pub serial: u64,
    pub width: u32,
    pub height: u32,
    pub memory_size: u64,
    #[cfg(target_os = "linux")]
    pub fds: Option<[i32; 3]>,
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    pub surface: Option<usize>,
    #[cfg(target_os = "windows")]
    pub handle: Option<usize>,
}

pub struct TileInk {
    pub id: u64,
    pub points: Vec<f32>,
    pub counts: Vec<u32>,
    pub runs: Vec<InkRun>,
}

pub struct Frame<'a> {
    pub generation: u64,
    pub width: u32,
    pub height: u32,
    pub changed: &'a [TileInk],
    pub keep: &'a [u64],
    pub pages: &'a [[f64; 4]],
    pub placements: &'a [Placement],
}

#[cfg(target_os = "linux")]
type Target = vulkan::Target;
#[cfg(target_os = "android")]
type Target = android::Target;
#[cfg(any(target_os = "macos", target_os = "ios"))]
type Target = metal::Target;
#[cfg(target_os = "windows")]
type Target = dx12::Target;

fn targets() -> &'static Mutex<HashMap<u64, Arc<Target>>> {
    static TARGETS: OnceLock<Mutex<HashMap<u64, Arc<Target>>>> = OnceLock::new();
    TARGETS.get_or_init(Default::default)
}

fn target(id: u64) -> Result<Arc<Target>, Refusal> {
    targets().lock().map_err(|_| Refusal::Lost)?.get(&id).cloned().ok_or(Refusal::Gone)
}

static DIRECT_WORKER: Worker = Worker::new("canvelis-vello-direct");

pub fn open() -> Result<TargetInfo, String> {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    DIRECT_WORKER.run(move || {
        let target = std::panic::catch_unwind(|| Target::open(id))
            .map_err(|_| "the GPU driver panicked while opening".to_string())??;
        let info = target.info.clone();
        targets().lock().map_err(|_| "target registry poisoned")?.insert(id, Arc::new(target));
        Ok(info)
    })
}

pub fn close(id: u64) {
    let removed = targets().lock().ok().and_then(|mut all| all.remove(&id));
    if let Some(target) = removed {
        DIRECT_WORKER.run(move || drop(target));
    }
}

pub fn render_owned(
    id: u64,
    generation: u64,
    (width, height): (u32, u32),
    changed: Vec<TileInk>,
    keep: Vec<u64>,
    pages: Vec<[f64; 4]>,
    placements: Vec<Placement>,
) -> Result<Rendered, Refusal> {
    DIRECT_WORKER.run(move || {
        let frame = Frame {
            generation,
            width,
            height,
            changed: &changed,
            keep: &keep,
            pages: &pages,
            placements: &placements,
        };
        render(id, &frame)
    })
}

pub fn render(id: u64, frame: &Frame) -> Result<Rendered, Refusal> {
    let target = target(id)?;
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| target.render(frame)))
        .unwrap_or_else(|_| {
            target.lose();
            Err(Refusal::Lost)
        })
}

pub fn discard(id: u64, slot: u32, generation: u64) -> Result<(), Refusal> {
    target(id)?.ring(|ring| ring.discard(slot as usize, generation))
}

pub fn acquire(id: u64, slot: u32, generation: u64, known_serial: u64) -> Result<Shared, Refusal> {
    target(id)?.acquire(slot as usize, generation, known_serial)
}

pub fn release(id: u64, slot: u32, generation: u64) -> Result<(), Refusal> {
    target(id)?.ring(|ring| ring.release(slot as usize, generation))
}

#[cfg(target_os = "android")]
pub fn present_window(id: u64, slot: u32, generation: u64, window: &NativeWindow)
    -> Result<(u32, u32, bool), Refusal> {
    let target = target(id)?;
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        target.present_window(slot as usize, generation, window)
    }))
    .unwrap_or_else(|_| {
        target.lose();
        Err(Refusal::Lost)
    })
}

#[cfg(target_os = "android")]
pub fn detach_slot(id: u64, slot: u32) {
    if let Ok(target) = target(id) {
        target.detach_slot(slot as usize);
    }
}

#[cfg(target_os = "android")]
pub fn detach_window(id: u64) {
    if let Ok(target) = target(id) {
        target.detach_window();
    }
}

#[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "windows")))]
mod unsupported {
    use super::*;

    pub struct Target {
        pub info: TargetInfo,
    }

    impl Target {
        pub fn open(_: u64) -> Result<Self, String> {
            Err("no direct transport on this platform yet".into())
        }
        pub fn lose(&self) {}
        pub fn render(&self, _: &Frame) -> Result<Rendered, Refusal> {
            Err(Refusal::Lost)
        }
        pub fn ring<T>(&self, _: impl FnOnce(&mut ring::Ring) -> Result<T, Refusal>) -> Result<T, Refusal> {
            Err(Refusal::Lost)
        }
        pub fn acquire(&self, _: usize, _: u64, _: u64) -> Result<Shared, Refusal> {
            Err(Refusal::Lost)
        }
    }
}
#[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "windows")))]
type Target = unsupported::Target;

#[cfg(test)]
mod tests {
    use super::*;

    fn draw_every_slot(global: &mut Residency, size: (u32, u32), budget: u64) -> Result<(), Refusal> {
        let bytes = image_bytes(size.0, size.1).unwrap();
        let mut target = TargetResidency::default();
        let mut live = [0; SLOTS];
        for slot in 0..SLOTS {
            target.begin_draw(global, slot, size, false, slot > 0, budget)?;
            live[slot] = bytes;
            target.sync_after_draw(global, live, bytes);
        }
        Ok(())
    }

    #[test]
    fn a_surface_that_only_inherits_its_alpha_is_used() {
        use wgpu::CompositeAlphaMode::{Inherit, Opaque, PreMultiplied};
        assert_eq!(surface_alpha(&[Inherit]), Some(Inherit));
        assert_eq!(surface_alpha(&[Inherit, PreMultiplied]), Some(PreMultiplied));
        assert_eq!(surface_alpha(&[Opaque]), None);
    }

    #[test]
    fn limits_scale_with_device_type_and_memory() {
        let discrete = Limits::of_platform(wgpu::DeviceType::DiscreteGpu, 16384, 16 << 30, false);
        assert_eq!(discrete.max_side, MAX_SIDE);
        assert_eq!(discrete.budget_bytes, 1 << 30);

        let integrated = Limits::of_platform(wgpu::DeviceType::IntegratedGpu, 16384, 32 << 30, false);
        assert_eq!(integrated.max_side, 4096);
        assert_eq!(integrated.budget_bytes, 1 << 30);

        let constrained = Limits::of_platform(wgpu::DeviceType::IntegratedGpu, 2048, 2 << 30, false);
        assert_eq!(constrained.max_side, 2048);
        assert_eq!(constrained.budget_bytes, 64 << 20);

        let mobile_high = Limits::of_platform(wgpu::DeviceType::IntegratedGpu, 16384, 8 << 30, true);
        assert_eq!(mobile_high.max_side, 4096);
        let mut global = Residency::default();
        for _ in 0..2 {
            assert_eq!(draw_every_slot(&mut global, (2800, 1840), mobile_high.budget_bytes), Ok(()));
        }

        let mobile_low = Limits::of_platform(wgpu::DeviceType::IntegratedGpu, 4096, 512 << 20, true);
        assert_eq!(mobile_low.max_side, 4096);
        assert_eq!(mobile_low.budget_bytes, 16 << 20);

        let current = Limits::of(wgpu::DeviceType::DiscreteGpu, 16384, 16 << 30);
        assert_eq!(
            current,
            Limits::of_platform(
                wgpu::DeviceType::DiscreteGpu,
                16384,
                16 << 30,
                cfg!(any(target_os = "android", target_os = "ios")),
            ),
        );
    }

    #[test]
    fn dragged_ink_gets_its_own_target_in_every_window_the_memory_allows() {
        use wgpu::DeviceType::{DiscreteGpu, IntegratedGpu};
        for (kind, memory, mobile, (width, height)) in [
            (DiscreteGpu, 16 << 30, false, (4048, 2204)),
            (DiscreteGpu, 8 << 30, false, (5120, 2880)),
            (IntegratedGpu, 16 << 30, false, (3456, 2234)),
            (IntegratedGpu, 8 << 30, true, (2960, 1848)),
        ] {
            let limits = Limits::of_platform(kind, 16384, memory, mobile);
            assert!(width <= limits.max_side && height <= limits.max_side);
            let mut global = Residency::default();
            for _ in 0..2 {
                assert_eq!(draw_every_slot(&mut global, (width, height), limits.budget_bytes), Ok(()), "{width}x{height}");
            }
        }
        for (kind, bytes) in [(DiscreteGpu, 256 << 20), (IntegratedGpu, 160 << 20)] {
            assert_eq!(Limits::of_platform(kind, 16384, 0, false).budget_bytes, bytes, "unknown memory");
        }
    }

    #[test]
    fn residency_bounds_combined_targets_before_allocation_and_releases_on_close() {
        let mut global = Residency::default();
        let mut main = TargetResidency::default();
        let mut selection = TargetResidency::default();
        let img = image_bytes(1000, 1000).unwrap();
        let budget = img * 5;

        for slot in 0..SLOTS {
            main.begin_draw(&mut global, slot, (1000, 1000), false, slot > 0, budget).unwrap();
            let mut live = [0; SLOTS];
            live[..=slot].fill(img);
            main.sync_after_draw(&mut global, live, img);
        }
        assert_eq!(global.bytes(), img * 4);

        assert_eq!(selection.begin_draw(&mut global, 0, (1000, 1000), false, false, budget), Err(Refusal::Full));
        assert_eq!(global.bytes(), img * 4);

        let small = image_bytes(500, 500).unwrap();
        selection.begin_draw(&mut global, 0, (500, 500), false, false, budget).unwrap();
        selection.sync_after_draw(&mut global, [small, 0, 0], small);
        assert_eq!(global.bytes(), img * 4 + small * 2);

        selection.release_all(&mut global);
        assert_eq!(global.bytes(), img * 4);
        main.release_all(&mut global);
        assert_eq!(global.bytes(), 0);
    }

    #[test]
    fn large_to_small_mixed_slot_shrink_accounts_for_held_slots() {
        let mut global = Residency::default();
        let mut main = TargetResidency::default();
        let mut selection = TargetResidency::default();
        let large = image_bytes(1000, 1000).unwrap();
        let small = image_bytes(100, 100).unwrap();
        let budget = large * 4 + small * 2;

        for slot in 0..SLOTS {
            main.begin_draw(&mut global, slot, (1000, 1000), false, slot > 0, budget).unwrap();
            let mut live = [0; SLOTS];
            live[..=slot].fill(large);
            main.sync_after_draw(&mut global, live, large);
        }
        assert_eq!(global.bytes(), large * 4);

        main.begin_draw(&mut global, 0, (100, 100), false, false, budget).unwrap();
        assert_eq!(global.bytes(), large * 2 + small * 2);

        main.sync_after_draw(&mut global, [small, large, large], small);
        assert_eq!(main.reserved(), large * 2 + small * 2);
        assert_eq!(global.bytes(), large * 2 + small * 2);

        let mut sel_live = [0; SLOTS];
        selection.begin_draw(&mut global, 0, (1000, 1000), false, false, budget).unwrap();
        sel_live[0] = large;
        selection.sync_after_draw(&mut global, sel_live, large);
        assert_eq!(global.bytes(), large * 4 + small * 2);
        assert_eq!(selection.begin_draw(&mut global, 1, (1000, 1000), false, true, budget), Err(Refusal::Full));

        main.begin_draw(&mut global, 0, (100, 100), true, true, budget).unwrap();
        main.sync_after_draw(&mut global, [small, large, large], small);
        assert_eq!(global.bytes(), large * 4 + small * 2);
    }
    #[test]
    fn a_window_that_fills_the_budget_can_be_resized_step_by_step() {
        let sizes = [(3456, 2234), (3455, 2234), (3456, 2235), (1200, 800), (3456, 2235)];
        let budget = image_bytes(3456, 2235).unwrap() * (SLOTS as u64 + 1);
        let mut global = Residency::default();
        let mut main = TargetResidency::default();
        let mut slots = [(0, 0); SLOTS];
        let mut depth = (0, 0);
        let bytes = |(width, height)| image_bytes(width, height).unwrap();
        for (step, slot) in (0..sizes.len() * 4).map(|draw| (draw / 4, draw % SLOTS)) {
            let size = sizes[step];
            let matches = (slots[slot] == size, depth == size);
            assert_eq!(main.begin_draw(&mut global, slot, size, matches.0, matches.1, budget), Ok(()), "{size:?} on {slot}");
            (slots[slot], depth) = (size, size);
            main.sync_after_draw(&mut global, slots.map(bytes), bytes(depth));
            assert_eq!(global.bytes(), slots.map(bytes).iter().sum::<u64>() + bytes(depth));
            assert!(global.bytes() <= budget);
        }
    }

    #[test]
    fn a_draw_that_keeps_its_old_image_counts_that_image() {
        let mut global = Residency::default();
        let mut main = TargetResidency::default();
        let (large, small) = (image_bytes(1000, 1000).unwrap(), image_bytes(100, 100).unwrap());
        main.begin_draw(&mut global, 0, (1000, 1000), false, false, large * 4).unwrap();
        main.sync_after_draw(&mut global, [large, 0, 0], large);
        main.begin_draw(&mut global, 0, (100, 100), false, false, large * 4).unwrap();
        assert_eq!(global.bytes(), small * 2);
        main.sync_after_draw(&mut global, [large, 0, 0], 0);
        assert_eq!((global.bytes(), main.reserved()), (large, large));
    }
}
