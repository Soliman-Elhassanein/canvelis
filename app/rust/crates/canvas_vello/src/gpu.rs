use super::compose::{self, Painter, Prepared, Used};
use super::worker::Worker;
use super::{BezPath, SIDE};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use vello_cpu::color::{AlphaColor, Srgb};
use vello_cpu::kurbo::{Affine, Rect};
use vello_cpu::peniko::BlendMode;
use vello_gpu::{Image, ImageSource, RenderSize, RenderTargetConfig, Renderer, ResetOptions, Resources, Scene,
    TextureBindings, TextureId, TextureRegion};
use wgpu::*;

const FORMAT: TextureFormat = TextureFormat::Rgba8Unorm;

struct Target {
    renderer: Renderer,
    resources: Resources,
    texture: Texture,
    depth: TextureView,
    width: u16,
    height: u16,
}

impl Target {
    fn new(device: &Device, queue: &Queue, width: u16, height: u16) -> Self {
        let texture = device.create_texture(&TextureDescriptor {
            label: None,
            size: Extent3d { width: width.into(), height: height.into(), depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: TextureDimension::D2,
            format: FORMAT,
            usage: TextureUsages::RENDER_ATTACHMENT | TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let (renderer, resources) = Renderer::new(device, queue, &RenderTargetConfig { format: FORMAT, width, height });
        let depth = renderer.create_depth_texture_view(&RenderSize { width, height });
        Self { renderer, resources, texture, depth, width, height }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Budget {
    pub retain_pixels: u32,
    pub image_bytes: u64,
}

impl Budget {
    fn of(kind: DeviceType) -> Self {
        match kind {
            DeviceType::DiscreteGpu => Self { retain_pixels: compose::MAX_PIXELS, image_bytes: 512 << 20 },
            _ => Self { retain_pixels: 1 << 22, image_bytes: 128 << 20 },
        }
    }
}

const SHRINK_AFTER: u32 = 120;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Restarts {
    opened: u32,
    streak: u32,
    no_hardware: bool,
}

impl Restarts {
    pub const MAX_STREAK: u32 = 3;
    pub const MAX_OPENS: u32 = 16;

    const fn new() -> Self {
        Self { opened: 0, streak: 0, no_hardware: false }
    }

    fn may_open(&self) -> bool {
        !self.no_hardware && self.streak < Self::MAX_STREAK && self.opened < Self::MAX_OPENS
    }

    fn failed(&mut self) {
        self.streak += 1;
    }

    fn worked(&mut self) {
        self.streak = 0;
    }
}

struct Lost;

enum Unopened {
    NoHardware,
    Failed,
}

pub(crate) type Uploads = HashMap<u64, (u64, Texture)>;

#[cfg(any(feature = "reuse-uploads", feature = "upload-probes"))]
fn upload_bytes(images: &Uploads) -> u64 {
    images.values().map(|(_, t)| u64::from(t.width()) * u64::from(t.height()) * 4).sum()
}

#[cfg(feature = "reuse-uploads")]
impl Drop for Gpu {
    fn drop(&mut self) {
        drop(compose::take_uploads());
    }
}

struct Gpu {
    device: Device,
    queue: Queue,
    budget: Budget,
    lost: Arc<AtomicBool>,
    ink: Target,
    composed: Option<Target>,
    scene: Option<Scene>,
    oversized: u32,
    #[cfg(not(feature = "reuse-uploads"))]
    images: Uploads,
}

struct State {
    gpu: Option<Gpu>,
    restarts: Restarts,
}

static STATE: Mutex<State> = Mutex::new(State { gpu: None, restarts: Restarts::new() });
static GPU_WORKER: Worker = Worker::new("canvelis-vello-gpu");

fn state() -> MutexGuard<'static, State> {
    STATE.lock().unwrap_or_else(PoisonError::into_inner)
}

fn with_gpu<T>(work: impl FnOnce(&mut Gpu) -> Result<Option<T>, Lost>) -> Option<T> {
    let mut state = state();
    let state = &mut *state;
    if state.gpu.as_ref().is_some_and(|gpu| gpu.lost.load(Ordering::Acquire)) {
        state.gpu = None;
        state.restarts.failed();
    }
    if state.gpu.is_none() {
        if !state.restarts.may_open() {
            return None;
        }
        state.restarts.opened += 1;
        match std::panic::catch_unwind(Gpu::new) {
            Ok(Ok(gpu)) => state.gpu = Some(gpu),
            Ok(Err(Unopened::NoHardware)) => {
                state.restarts.no_hardware = true;
                return None;
            }
            Ok(Err(Unopened::Failed)) | Err(_) => {
                state.restarts.failed();
                return None;
            }
        }
    }
    let gpu = state.gpu.as_mut()?;
    let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| work(gpu))).unwrap_or(Err(Lost));
    match done {
        Ok(result) if !gpu.lost.load(Ordering::Acquire) => {
            state.restarts.worked();
            result
        }
        _ => {
            state.gpu = None;
            state.restarts.failed();
            None
        }
    }
}

pub(super) fn draw(
    paths: Vec<(BezPath, AlphaColor<Srgb>)>,
    width: u16,
    height: u16,
) -> Result<Vec<u8>, Vec<(BezPath, AlphaColor<Srgb>)>> {
    GPU_WORKER.run(move || match with_gpu(|gpu| gpu.draw(&paths, width, height).map(Some)) {
        Some(pixels) => Ok(pixels),
        None => Err(paths),
    })
}

pub(super) fn compose(prepared: Prepared) -> Result<Vec<u8>, Prepared> {
    GPU_WORKER.run(move || match with_gpu(|gpu| gpu.compose(&prepared)) {
        Some(pixels) => Ok(pixels),
        None => Err(prepared),
    })
}

pub(super) fn trim() {
    GPU_WORKER.run(|| {
        if let Some(gpu) = state().gpu.as_mut() {
            gpu.composed = None;
            gpu.scene = None;
            gpu.oversized = 0;
            #[cfg(not(feature = "reuse-uploads"))]
            gpu.images.clear();
            #[cfg(feature = "reuse-uploads")]
            drop(compose::take_uploads());
            gpu.ink.renderer.reset_and_shrink(&mut gpu.ink.resources);
        }
    });
}

struct GpuPainter<'a>(&'a mut Scene);

impl Painter for GpuPainter<'_> {
    fn fill(&mut self, color: AlphaColor<Srgb>, path: &BezPath, transform: Affine) {
        self.0.set_transform(transform);
        self.0.set_paint(color);
        self.0.fill_path(path);
    }

    fn image(&mut self, _: usize, image: &Used, source: Rect, transform: Affine) {
        let opaque = !image.pixmap.may_have_transparency();
        self.0.set_transform(transform);
        self.0.set_paint(Image {
            image: ImageSource::external_texture(TextureId(image.id), TextureRegion::Full, !opaque),
            sampler: compose::sampler(),
        });
        self.0.fill_rect(&source);
    }

    fn clip(&mut self, path: &BezPath) {
        self.0.set_transform(Affine::IDENTITY);
        self.0.push_clip_layer(path);
    }

    fn shadow(&mut self, color: AlphaColor<Srgb>, around: &BezPath, cast: &Rect, [radius, blur]: [f32; 2]) {
        self.0.set_transform(Affine::IDENTITY);
        self.0.set_paint(color);
        self.0.fill_blurred_rounded_rect_in(around, cast, radius, blur, false);
    }

    fn opacity(&mut self, alpha: f32) {
        self.0.push_opacity_layer(alpha);
    }

    fn blend(&mut self, mode: BlendMode) {
        self.0.push_blend_layer(mode);
    }

    fn pop(&mut self) {
        self.0.pop_layer();
    }
}

impl Gpu {
    fn new() -> Result<Self, Unopened> {
        let instance = super::instance::start(Backends::default());
        let adapter = pollster::block_on(instance.request_adapter(&RequestAdapterOptions {
            power_preference: PowerPreference::HighPerformance,
            ..Default::default()
        }))
        .map_err(|_| Unopened::NoHardware)?;
        let info = adapter.get_info();
        if info.device_type == DeviceType::Cpu {
            return Err(Unopened::NoHardware);
        }
        #[cfg(any(test, feature = "upload-probes"))]
        eprintln!("Vello GPU {} {:?}", info.name, info.backend);
        let (device, queue) =
            pollster::block_on(adapter.request_device(&DeviceDescriptor::default())).map_err(|_| Unopened::Failed)?;
        let lost = Arc::new(AtomicBool::new(false));
        let flag = lost.clone();
        device.set_device_lost_callback(move |_, _| flag.store(true, Ordering::Release));
        let flag = lost.clone();
        device.on_uncaptured_error(Arc::new(move |_| flag.store(true, Ordering::Release)));
        let ink = Target::new(&device, &queue, SIDE, SIDE);
        let budget = Budget::of(info.device_type);
        Ok(Self {
            device, queue, budget, lost, ink, composed: None, scene: None, oversized: 0,
            #[cfg(not(feature = "reuse-uploads"))]
            images: HashMap::new(),
        })
    }

    fn take_scene(&mut self, width: u16, height: u16) -> Scene {
        match self.scene.take() {
            Some(mut scene) => {
                scene.reset_with(ResetOptions { size: Some((width, height)), shrink: false });
                scene
            }
            None => Scene::new(width, height),
        }
    }

    fn draw(&mut self, paths: &[(BezPath, AlphaColor<Srgb>)], width: u16, height: u16) -> Result<Vec<u8>, Lost> {
        let mut scene = self.take_scene(SIDE, SIDE);
        for (path, color) in paths {
            scene.set_paint(*color);
            scene.fill_path(path);
        }
        let result = render(&self.device, &self.queue, &mut self.ink, &scene, &TextureBindings::new(), width, height);
        scene.reset();
        self.scene = Some(scene);
        result
    }

    fn compose(&mut self, prepared: &Prepared) -> Result<Option<Vec<u8>>, Lost> {
        let (width, height) = (prepared.width, prepared.height);
        let bytes: u64 = prepared.images.iter()
            .map(|used| u64::from(used.pixmap.width()) * u64::from(used.pixmap.height()) * 4)
            .sum();
        #[cfg(feature = "reuse-uploads")]
        let [mut displaced, mut older] = compose::take_uploads();
        #[cfg(not(feature = "reuse-uploads"))]
        let mut previous = std::mem::take(&mut self.images);
        if bytes > self.budget.image_bytes {
            return Ok(None);
        }
        #[cfg(feature = "reuse-uploads")]
        let mut previous = {
            let mut hits = HashMap::with_capacity(prepared.images.len());
            for used in &prepared.images {
                let cached = displaced.remove(&used.id).or_else(|| older.remove(&used.id));
                if let Some(entry) = cached.filter(|(serial, _)| *serial == used.serial) {
                    hits.insert(used.id, entry);
                }
            }
            drop(older);
            let spare = (self.budget.image_bytes - bytes).min(32 << 20);
            if displaced.len() > 64 || upload_bytes(&displaced) > spare {
                displaced.clear();
            }
            hits
        };
        #[cfg(feature = "upload-probes")]
        let mut resident = upload_bytes(&previous);
        #[cfg(all(feature = "upload-probes", feature = "reuse-uploads"))]
        {
            resident += upload_bytes(&displaced);
        }
        #[cfg(feature = "upload-probes")]
        let mut peak = resident;
        let mut bindings = TextureBindings::new();
        let mut fresh = HashMap::with_capacity(prepared.images.len());
        for used in &prepared.images {
            #[cfg(feature = "upload-probes")]
            {
                let prior = previous.get(&used.id);
                if prior.is_none_or(|(serial, _)| *serial != used.serial) {
                    resident += used.pixmap.data_as_u8_slice().len() as u64;
                    peak = peak.max(resident);
                    if let Some((_, texture)) = prior {
                        resident -= u64::from(texture.width()) * u64::from(texture.height()) * 4;
                    }
                }
            }
            let texture = match previous.remove(&used.id) {
                Some((serial, texture)) if serial == used.serial => texture,
                _ => self.upload(used),
            };
            bindings.insert(TextureId(used.id), texture.create_view(&Default::default()));
            fresh.insert(used.id, (used.serial, texture));
        }
        #[cfg(feature = "upload-probes")]
        eprintln!("upload active_bytes={bytes} peak_bytes={peak}");
        #[cfg(feature = "reuse-uploads")]
        {
            debug_assert!(upload_bytes(&fresh) + upload_bytes(&displaced) <= self.budget.image_bytes);
            compose::keep_uploads([fresh, displaced]);
        }
        #[cfg(not(feature = "reuse-uploads"))]
        {
            drop(previous);
            self.images = fresh;
        }
        let mut scene = self.take_scene(width, height);
        compose::paint(prepared, &mut GpuPainter(&mut scene));
        self.fit_target(width, height);
        let target = self.composed.as_mut().expect("fitted");
        let result = render(&self.device, &self.queue, target, &scene, &bindings, width, height).map(Some);
        scene.reset();
        self.scene = Some(scene);
        result
    }

    fn fit_target(&mut self, width: u16, height: u16) {
        let area = |w: u16, h: u16| u32::from(w) * u32::from(h);
        let fits = self.composed.as_ref().is_some_and(|t| t.width >= width && t.height >= height);
        let wasteful = self.composed.as_ref().is_some_and(|t| area(t.width, t.height) / 4 > area(width, height));
        self.oversized = if fits && wasteful { self.oversized + 1 } else { 0 };
        if fits && self.oversized < SHRINK_AFTER {
            return;
        }
        let grown = match self.composed.take() {
            Some(old) if !fits => (old.width.max(width), old.height.max(height)),
            _ => (width, height),
        };
        let (w, h) = if area(grown.0, grown.1) <= self.budget.retain_pixels { grown } else { (width, height) };
        self.oversized = 0;
        self.composed = Some(Target::new(&self.device, &self.queue, w, h));
    }

    fn upload(&self, used: &Used) -> Texture {
        let size = Extent3d {
            width: used.pixmap.width().into(),
            height: used.pixmap.height().into(),
            depth_or_array_layers: 1,
        };
        let texture = self.device.create_texture(&TextureDescriptor {
            label: None,
            size,
            mip_level_count: 1,
            sample_count: 1,
            dimension: TextureDimension::D2,
            format: FORMAT,
            usage: TextureUsages::TEXTURE_BINDING | TextureUsages::COPY_DST,
            view_formats: &[],
        });
        self.queue.write_texture(
            texture.as_image_copy(),
            used.pixmap.data_as_u8_slice(),
            TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(size.width * 4), rows_per_image: None },
            size,
        );
        #[cfg(test)]
        testing::WRITES.fetch_add(1, Ordering::Relaxed);
        #[cfg(feature = "upload-probes")]
        eprintln!("write_texture id={} serial={} bytes={}", used.id, used.serial, used.pixmap.data_as_u8_slice().len());
        used.uploads.fetch_add(1, Ordering::Relaxed);
        texture
    }
}

fn render(device: &Device, queue: &Queue, target: &mut Target, scene: &Scene, bindings: &TextureBindings,
    width: u16, height: u16) -> Result<Vec<u8>, Lost> {
    let mut encoder = device.create_command_encoder(&Default::default());
    let view = target.texture.create_view(&Default::default());
    target
        .renderer
        .render(
            scene,
            &mut target.resources,
            &mut encoder,
            vello_gpu::RenderTarget { view: &view, depth_view: Some(&target.depth) },
            bindings,
            Default::default(),
        )
        .map_err(|_| Lost)?;
    let row = u32::from(width) * 4;
    let stride = row.next_multiple_of(COPY_BYTES_PER_ROW_ALIGNMENT);
    let buffer = device.create_buffer(&BufferDescriptor {
        label: None,
        size: u64::from(stride) * u64::from(height),
        usage: BufferUsages::COPY_DST | BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    encoder.copy_texture_to_buffer(
        target.texture.as_image_copy(),
        TexelCopyBufferInfo {
            buffer: &buffer,
            layout: TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(stride), rows_per_image: None },
        },
        Extent3d { width: width.into(), height: height.into(), depth_or_array_layers: 1 },
    );
    let index = queue.submit([encoder.finish()]);
    let slice = buffer.slice(..);
    let (tx, rx) = std::sync::mpsc::channel();
    slice.map_async(MapMode::Read, move |r| {
        let _ = tx.send(r);
    });
    device
        .poll(PollType::Wait { submission_index: Some(index), timeout: Some(std::time::Duration::from_secs(5)) })
        .map_err(|_| Lost)?;
    rx.try_recv().map_err(|_| Lost)?.map_err(|_| Lost)?;
    let mut pixels = Vec::with_capacity(row as usize * height as usize);
    for chunk in slice.get_mapped_range().map_err(|_| Lost)?.chunks_exact(stride as usize) {
        pixels.extend_from_slice(&chunk[..row as usize]);
    }
    Ok(pixels)
}

#[cfg(test)]
pub(crate) mod testing {
    use super::*;
    use std::sync::{RwLock, RwLockReadGuard, RwLockWriteGuard};

    static EXCLUSIVE: RwLock<()> = RwLock::new(());

    pub fn shared() -> RwLockReadGuard<'static, ()> {
        EXCLUSIVE.read().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn exclusive() -> RwLockWriteGuard<'static, ()> {
        EXCLUSIVE.write().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn lose() -> bool {
        state().gpu.as_ref().map(|gpu| gpu.device.destroy()).is_some()
    }

    pub fn opened() -> u32 {
        state().restarts.opened
    }

    pub fn retained() -> Option<(u16, u16)> {
        state().gpu.as_ref()?.composed.as_ref().map(|t| (t.width, t.height))
    }

    pub(super) static WRITES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

    pub fn writes() -> u64 {
        WRITES.load(Ordering::Relaxed)
    }

    pub fn uploaded() -> usize {
        #[cfg(feature = "reuse-uploads")]
        {
            compose::upload_count()
        }
        #[cfg(not(feature = "reuse-uploads"))]
        {
            state().gpu.as_ref().map_or(0, |gpu| gpu.images.len())
        }
    }

    pub fn constrain(budget: Budget) -> Option<Budget> {
        state().gpu.as_mut().map(|gpu| std::mem::replace(&mut gpu.budget, budget))
    }
}

#[cfg(test)]
mod tests {
    use super::testing::*;
    use super::*;
    use crate::compose::{put_image, drop_image, Composition, Op};
    use crate::Raster;

    const ID: [f64; 6] = [1., 0., 0., 1., 0., 0.];

    fn required() -> bool {
        std::env::var_os("CANVELIS_REQUIRE_GPU").is_some()
    }

    fn view(width: u16, height: u16, image: u64) -> (Raster, Option<Raster>) {
        let (w, h) = (f32::from(width), f32::from(height));
        let points = [0., 0., w, 0., w, h, 0., h, 2., 3., w - 2., 3., w - 2., 9., 2., 9.];
        let ops = [
            Op::Fill { argb: 0xffffffff, contours: 1, transform: ID },
            Op::Fill { argb: 0xff1565c0, contours: 1, transform: ID },
            Op::Image { image, source: [0., 0., 4., 4.], transform: [2., 0., 0., 2., 1., 12.] },
        ];
        let c = Composition { width, height, ops: &ops, points: &points, counts: &[4, 4] };
        let cpu = crate::compose::compose(&c, false).unwrap();
        let gpu = crate::compose::compose(&c, true).filter(|r| r.gpu);
        (cpu, gpu)
    }

    fn checker() -> Vec<u8> {
        (0..16).flat_map(|i| if (i + i / 4) % 2 == 0 { [200, 30, 30, 255] } else { [20, 20, 20, 255] }).collect()
    }

    fn assert_close(cpu: &Raster, gpu: &Raster, what: &str) {
        let far = cpu.pixels.as_chunks::<4>().0.iter().zip(gpu.pixels.as_chunks::<4>().0)
            .filter(|(a, b)| a.iter().zip(*b).any(|(x, y)| x.abs_diff(*y) > 16)).count();
        assert_eq!(far, 0, "{what}: {far} pixels far from the CPU's");
    }

    #[test]
    fn restarts_stop_after_a_failing_streak_a_lifetime_cap_or_no_hardware() {
        let mut r = Restarts::new();
        for _ in 0..Restarts::MAX_STREAK {
            assert!(r.may_open());
            r.failed();
        }
        assert!(!r.may_open(), "a streak of failures without a working frame stops reopening");
        r.worked();
        assert!(r.may_open(), "a working frame ends the streak");
        r.opened = Restarts::MAX_OPENS;
        assert!(!r.may_open(), "the process opens a bounded number of devices");
        let mut none = Restarts::new();
        none.no_hardware = true;
        assert!(!none.may_open(), "no hardware adapter is never asked for again");
    }

    #[test]
    fn alternating_views_count_texture_writes_replacements_and_pressure() {
        let _alone = exclusive();
        trim();
        let (a, b) = (0x5eed_0110, 0x5eed_0111);
        let size = 1024;
        let bytes = u64::from(size) * u64::from(size) * 4;
        let register = |id, color: [u8; 4]| {
            assert!(put_image(id, size, size, color.repeat(bytes as usize / 4)));
        };
        register(a, [200, 30, 30, 255]);
        register(b, [20, 20, 20, 255]);
        let before = writes();
        let (cpu, first) = view(96, 64, a);
        let Some(first) = first else {
            assert!(!required());
            drop_image(a);
            drop_image(b);
            return;
        };
        assert_close(&cpu, &first, "first upload");
        let normal = constrain(Budget { retain_pixels: 1 << 22, image_bytes: bytes * 2 }).unwrap();
        let reuse = cfg!(feature = "reuse-uploads");
        for id in [b, a, b, a] {
            let (cpu, gpu) = view(96, 64, id);
            let gpu = gpu.unwrap();
            assert_close(&cpu, &gpu, "revisit");
            if id == a {
                assert_eq!(gpu.pixels, first.pixels);
            }
        }
        let expected = if reuse { 2 } else { 5 };
        assert_eq!(writes() - before, expected);
        assert_eq!(uploaded(), if reuse { 2 } else { 1 });
        register(b, [20, 200, 20, 255]);
        let (cpu, gpu) = view(96, 64, b);
        assert_close(&cpu, &gpu.unwrap(), "changed while displaced");
        assert_eq!(writes() - before, expected + 1);
        constrain(Budget { retain_pixels: 1 << 22, image_bytes: bytes });
        for id in [a, b] {
            assert!(view(96, 64, id).1.is_some());
            assert_eq!(uploaded(), 1);
        }
        assert_eq!(writes() - before, expected + if reuse { 2 } else { 3 });
        trim();
        assert_eq!(uploaded(), 0);
        let after_trim = writes();
        assert_eq!(view(96, 64, a).1.unwrap().pixels, first.pixels);
        drop_image(a);
        register(a, [200, 30, 30, 255]);
        assert_eq!(view(96, 64, a).1.unwrap().pixels, first.pixels);
        assert_eq!(writes() - after_trim, 2);
        constrain(normal);
        let c = 0x5eed_0113;
        register(c, [50, 50, 50, 255]);
        for id in [b, c] {
            assert!(view(96, 64, id).1.is_some());
        }
        let before_expired = writes();
        assert_eq!(view(96, 64, a).1.unwrap().pixels, first.pixels);
        assert_eq!(writes() - before_expired, 1);
        drop_image(c);
        drop_image(a);
        drop_image(b);
        if reuse {
            assert_eq!(uploaded(), 0);
        }
        trim();
    }

    #[test]
    fn a_lost_device_opens_again_and_draws_what_the_cpu_draws() {
        let _alone = exclusive();
        let image = 0x5eed_0101;
        assert!(put_image(image, 4, 4, checker()));
        let (cpu, gpu) = view(96, 64, image);
        let Some(gpu) = gpu else {
            assert!(!required(), "no GPU drew the view");
            drop_image(image);
            return;
        };
        assert_close(&cpu, &gpu, "before the loss");
        let before = opened();
        let prior_writes = writes();
        assert!(lose());
        let mut drew = None;
        for attempt in 0..2 {
            let (cpu, after) = view(96, 64, image);
            if let Some(after) = after {
                assert_close(&cpu, &after, "after the loss");
                drew = Some(attempt);
                break;
            }
        }
        assert!(drew.is_some(), "the GPU drew again within two views of the loss");
        assert!(writes() > prior_writes, "the replacement device uploads its own texture");
        assert_eq!(opened(), before + 1, "one new device replaced the lost one");
        drop_image(image);
    }

    #[test]
    fn constrained_budgets_bound_kept_targets_and_uploads_and_trim_frees_them() {
        let _alone = exclusive();
        let image = 0x5eed_0102;
        assert!(put_image(image, 4, 4, checker()));
        if view(32, 32, image).1.is_none() {
            assert!(!required(), "no GPU drew the view");
            drop_image(image);
            return;
        }
        let normal = constrain(Budget { retain_pixels: 200 * 200, image_bytes: 4 * 4 * 4 }).unwrap();
        let mut largest = 200 * 200;
        for (w, h) in [(180, 120), (120, 180), (300, 250), (64, 48), (300, 250)] {
            let (cpu, gpu) = view(w, h, image);
            assert_close(&cpu, &gpu.expect("the GPU draws views within the budget"), "a changing size");
            largest = u32::max(largest, u32::from(w) * u32::from(h));
            let (kw, kh) = retained().unwrap();
            assert!(kw >= w && kh >= h, "the kept target holds the view");
            assert!(u32::from(kw) * u32::from(kh) <= largest, "{kw}x{kh} kept past the budget after {w}x{h}");
        }
        assert_eq!(retained(), Some((300, 250)), "too large to grow, the target fits the last view");
        for _ in 0..SHRINK_AFTER {
            let (cpu, gpu) = view(40, 30, image);
            assert_close(&cpu, &gpu.unwrap(), "a small view in a large target");
        }
        assert_eq!(retained(), Some((40, 30)), "a long run of small views shrinks the kept target");
        let (cpu, gpu) = view(300, 250, image);
        assert_close(&cpu, &gpu.unwrap(), "growing again after shrinking");

        let big = 0x5eed_0103;
        assert!(put_image(big, 8, 8, [checker(), checker(), checker(), checker()].concat()));
        let (cpu, gpu) = view(64, 64, big);
        assert!(gpu.is_none(), "images over the budget leave the view to the CPU");
        assert_eq!(cpu.pixels.len(), 64 * 64 * 4);
        let ops = [Op::Image { image: big, source: [0., 0., 8., 8.], transform: ID }];
        let c = Composition { width: 8, height: 8, ops: &ops, points: &[], counts: &[] };
        let fallback = compose::compose(&c, true).unwrap();
        assert!(!fallback.gpu);
        assert_eq!(fallback.pixels, compose::compose(&c, false).unwrap().pixels);
        assert_eq!(uploaded(), 0, "nothing over the budget stays uploaded");
        assert!(view(64, 64, image).1.is_some(), "the device still works after refusing a view");

        trim();
        assert_eq!((retained(), uploaded()), (None, 0), "trim frees the target and images");
        let (cpu, gpu) = view(96, 64, image);
        assert_close(&cpu, &gpu.expect("views draw after a trim"), "after a trim");
        constrain(normal);
        drop_image(image);
        drop_image(big);
    }
}
