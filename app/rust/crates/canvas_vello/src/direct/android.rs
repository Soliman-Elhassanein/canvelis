use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use ash::vk;
use vello_gpu::{RenderSize, RenderTargetConfig, Renderer, Resources};
use wgpu::hal::api::Vulkan;
use wgpu::rwh::{AndroidDisplayHandle, AndroidNdkWindowHandle, RawDisplayHandle, RawWindowHandle};

use super::ink::{draw_scenes, Tiles};
use super::ring::Ring;
use super::{image_bytes, residency, surface_alpha, Frame, Limits, Refusal, Rendered, Shared, TargetInfo, TargetResidency, SLOTS};

const FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba8Unorm;

#[link(name = "android")]
unsafe extern "C" {
    fn ANativeWindow_fromSurface(env: *mut c_void, surface: *mut c_void) -> *mut c_void;
    fn ANativeWindow_acquire(window: *mut c_void);
    fn ANativeWindow_release(window: *mut c_void);
}

#[repr(transparent)]
pub struct NativeWindow {
    ptr: NonNull<c_void>,
}

unsafe impl Send for NativeWindow {}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn canvelis_vello_android_window_from_jni_surface(
    env: *mut c_void,
    surface: *mut c_void,
) -> Option<NativeWindow> {
    if env.is_null() || surface.is_null() {
        return None;
    }
    let raw = unsafe { ANativeWindow_fromSurface(env, surface) };
    NonNull::new(raw).map(|ptr| NativeWindow { ptr })
}

impl NativeWindow {
    fn as_non_null(&self) -> NonNull<c_void> {
        self.ptr
    }

    fn as_ptr(&self) -> *mut c_void {
        self.ptr.as_ptr()
    }

    fn clone_ref(&self) -> Self {
        unsafe { ANativeWindow_acquire(self.ptr.as_ptr()) };
        Self { ptr: self.ptr }
    }
}

impl Drop for NativeWindow {
    fn drop(&mut self) {
        unsafe { ANativeWindow_release(self.ptr.as_ptr()) };
    }
}

struct Image {
    serial: u64,
    width: u32,
    height: u32,
    view: wgpu::TextureView,
    texture: wgpu::Texture,
}

struct Draw {
    renderer: Renderer,
    resources: Resources,
    depth: wgpu::TextureView,
    size: (u32, u32),
}

struct SurfaceBinding {
    surface: Option<wgpu::Surface<'static>>,
    window: NativeWindow,
    size: (u32, u32),
    format: wgpu::TextureFormat,
}

unsafe impl Send for SurfaceBinding {}

impl SurfaceBinding {
    fn new(
        instance: &wgpu::Instance,
        adapter: &wgpu::Adapter,
        device: &wgpu::Device,
        window: &NativeWindow,
        size: (u32, u32),
    ) -> Result<Self, Refusal> {
        let owned = window.clone_ref();
        let surface = unsafe {
            instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::RawHandle {
                raw_display_handle: Some(RawDisplayHandle::Android(AndroidDisplayHandle::new())),
                raw_window_handle: RawWindowHandle::AndroidNdk(AndroidNdkWindowHandle::new(owned.as_non_null())),
            })
        }
        .map_err(|_| Refusal::Lost)?;
        let mut binding = Self {
            surface: Some(surface),
            window: owned,
            size,
            format: FORMAT,
        };
        binding.configure(adapter, device, size)?;
        Ok(binding)
    }

    fn configure(
        &mut self,
        adapter: &wgpu::Adapter,
        device: &wgpu::Device,
        size: (u32, u32),
    ) -> Result<(), Refusal> {
        let surface = self.surface.as_ref().ok_or(Refusal::Lost)?;
        let caps = surface.get_capabilities(adapter);
        if !caps.formats.contains(&FORMAT) || !caps.usages.contains(wgpu::TextureUsages::COPY_DST) {
            return Err(Refusal::Lost);
        }
        let alpha_mode = surface_alpha(&caps.alpha_modes).ok_or(Refusal::Lost)?;
        surface.configure(
            device,
            &wgpu::SurfaceConfiguration {
                usage: wgpu::TextureUsages::COPY_DST | wgpu::TextureUsages::RENDER_ATTACHMENT,
                format: FORMAT,
                color_space: wgpu::SurfaceColorSpace::Auto,
                width: size.0,
                height: size.1,
                present_mode: wgpu::PresentMode::Fifo,
                desired_maximum_frame_latency: 1,
                alpha_mode,
                view_formats: vec![],
            },
        );
        self.size = size;
        self.format = FORMAT;
        Ok(())
    }
}

impl Drop for SurfaceBinding {
    fn drop(&mut self) {
        self.surface = None;
    }
}

struct Gpu {
    tiles: Tiles,
    images: Vec<Option<Image>>,
    surfaces: Vec<Option<SurfaceBinding>>,
    draw: Option<Draw>,
    residency: TargetResidency,
    next_serial: u64,
}

impl Gpu {
    fn live_bytes(&self) -> ([u64; SLOTS], u64) {
        let mut slots = [0u64; SLOTS];
        for (dst, image) in slots.iter_mut().zip(&self.images) {
            if let Some(img) = image {
                *dst = image_bytes(img.texture.width(), img.texture.height()).unwrap_or(0);
            }
        }
        let depth = self
            .draw
            .as_ref()
            .and_then(|d| image_bytes(d.size.0, d.size.1))
            .unwrap_or(0);
        (slots, depth)
    }
}

struct Shares {
    ring: Ring,
}

struct Hardware {
    instance: wgpu::Instance,
    adapter: wgpu::Adapter,
    device: wgpu::Device,
    queue: wgpu::Queue,
    name: String,
    device_uuid: [u8; 16],
    driver_uuid: [u8; 16],
    limits: Limits,
    lost: Arc<AtomicBool>,
}

impl Hardware {
    fn shared() -> Result<Arc<Self>, String> {
        static SHARED: Mutex<Option<Arc<Hardware>>> = Mutex::new(None);
        let mut shared = SHARED.lock().map_err(|_| "the GPU device is poisoned")?;
        if let Some(hardware) = shared.as_ref().filter(|h| !h.lost.load(Ordering::Acquire)) {
            return Ok(hardware.clone());
        }
        let hardware = Arc::new(Self::open()?);
        #[cfg(feature = "direct-probes")]
        eprintln!("direct android device opened");
        *shared = Some(hardware.clone());
        Ok(hardware)
    }

    fn open() -> Result<Self, String> {
        let instance = crate::instance::start(wgpu::Backends::VULKAN);
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            ..Default::default()
        }))
        .map_err(|e| format!("no Vulkan adapter: {e}"))?;
        let adapter_info = adapter.get_info();
        if adapter_info.device_type == wgpu::DeviceType::Cpu {
            return Err(format!("{} is a software adapter", adapter_info.name));
        }
        let (device_uuid, driver_uuid, device_local_bytes) = unsafe {
            let hal = adapter.as_hal::<Vulkan>().ok_or("the adapter is not Vulkan")?;
            let caps = hal.physical_device_capabilities();
            if !caps.supports_extension(ash::khr::swapchain::NAME) {
                return Err(format!("{} lacks VK_KHR_swapchain", adapter_info.name));
            }
            let raw_instance = hal.shared_instance().raw_instance();
            let physical = hal.raw_physical_device();
            let mut id_props = vk::PhysicalDeviceIDProperties::default();
            let mut props = vk::PhysicalDeviceProperties2::default().push_next(&mut id_props);
            raw_instance.get_physical_device_properties2(physical, &mut props);
            let memory = raw_instance.get_physical_device_memory_properties(physical);
            let device_local: u64 = memory
                .memory_heaps_as_slice()
                .iter()
                .filter(|heap| heap.flags.contains(vk::MemoryHeapFlags::DEVICE_LOCAL))
                .map(|heap| heap.size)
                .sum();
            (id_props.device_uuid, id_props.driver_uuid, device_local)
        };
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor::default()))
            .map_err(|e| format!("cannot create Vulkan device: {e}"))?;
        let lost = Arc::new(AtomicBool::new(false));
        let flag = lost.clone();
        device.set_device_lost_callback(move |_, _| flag.store(true, Ordering::Release));
        let flag = lost.clone();
        device.on_uncaptured_error(Arc::new(move |_| flag.store(true, Ordering::Release)));
        let limits = Limits::of(
            adapter_info.device_type,
            adapter.limits().max_texture_dimension_2d,
            device_local_bytes,
        );
        Ok(Self {
            instance,
            adapter,
            device,
            queue,
            name: adapter_info.name,
            device_uuid,
            driver_uuid,
            limits,
            lost,
        })
    }
}

pub struct Target {
    pub info: TargetInfo,
    #[cfg(feature = "direct-probes")]
    probe: super::Probe,
    hardware: Arc<Hardware>,
    gpu: Mutex<Gpu>,
    shares: Mutex<Shares>,
    lost: AtomicBool,
    reserved_bytes: AtomicU64,
}

impl Target {
    pub fn open(id: u64) -> Result<Self, String> {
        #[cfg(feature = "direct-probes")]
        let start = std::time::Instant::now();
        let hardware = Hardware::shared()?;
        #[cfg(feature = "direct-probes")]
        eprintln!("direct android id={id} adapter={:?} open_ns={}", hardware.name, start.elapsed().as_nanos());
        Ok(Self {
            info: TargetInfo {
                id,
                adapter: hardware.name.clone(),
                device_uuid: hardware.device_uuid,
                driver_uuid: hardware.driver_uuid,
                limits: hardware.limits,
            },
            hardware,
            gpu: Mutex::new(Gpu {
                tiles: Tiles::default(),
                images: (0..SLOTS).map(|_| None).collect(),
                surfaces: (0..SLOTS).map(|_| None).collect(),
                draw: None,
                residency: TargetResidency::default(),
                next_serial: 1,
            }),
            shares: Mutex::new(Shares { ring: Ring::new(SLOTS) }),
            lost: AtomicBool::new(false),
            reserved_bytes: AtomicU64::new(0),
            #[cfg(feature = "direct-probes")]
            probe: super::Probe::default(),
        })
    }

    pub fn lose(&self) {
        self.lost.store(true, Ordering::Release);
    }

    fn is_lost(&self) -> bool {
        self.lost.load(Ordering::Acquire) || self.hardware.lost.load(Ordering::Acquire)
    }

    fn live(&self) -> Result<(), Refusal> {
        if self.is_lost() { Err(Refusal::Lost) } else { Ok(()) }
    }

    pub fn ring<T>(&self, change: impl FnOnce(&mut Ring) -> Result<T, Refusal>) -> Result<T, Refusal> {
        self.live()?;
        change(&mut self.shares.lock().map_err(|_| Refusal::Lost)?.ring)
    }

    pub fn acquire(&self, slot: usize, generation: u64, _known_serial: u64) -> Result<Shared, Refusal> {
        self.live()?;
        let gpu = measure_direct!(self.probe.presentation_lock, self.gpu.lock()).map_err(|_| Refusal::Lost)?;
        let image = gpu.images.get(slot).and_then(Option::as_ref).ok_or(Refusal::Invalid)?;
        measure_direct!(self.probe.presentation_lock, self.shares.lock()).map_err(|_| Refusal::Lost)?.ring.acquire(slot, generation)?;
        Ok(Shared {
            serial: image.serial,
            width: image.width,
            height: image.height,
            memory_size: image_bytes(image.width, image.height).unwrap_or(0),
        })
    }

    pub fn render(&self, frame: &Frame) -> Result<Rendered, Refusal> {
        self.live()?;
        if frame.width > self.info.limits.max_side || frame.height > self.info.limits.max_side {
            return Err(Refusal::Invalid);
        }
        let mut gpu = self.gpu.lock().map_err(|_| Refusal::Lost)?;
        gpu.tiles.update(frame.changed, frame.keep)?;
        let scenes = gpu.tiles.fill_scenes(frame.width, frame.height, frame.pages, frame.placements)?;
        let (slot, owed) = match self.ring(|ring| ring.begin().ok_or(Refusal::Busy)) {
            Ok(pair) => pair,
            Err(refusal) => {
                gpu.tiles.recycle_scenes(scenes);
                return Err(refusal);
            }
        };
        let size = (frame.width, frame.height);
        let slot_matches = gpu.images[slot]
            .as_ref()
            .is_some_and(|img| (img.width, img.height) == size);
        let depth_matches = gpu.draw.as_ref().is_some_and(|d| d.size == size);
        let reserved = {
            let mut global = residency().lock().map_err(|_| Refusal::Lost)?;
            gpu.residency.begin_draw(
                &mut global,
                slot,
                size,
                slot_matches,
                depth_matches,
                self.info.limits.budget_bytes,
            )
        };
        if let Err(refusal) = reserved {
            gpu.tiles.recycle_scenes(scenes);
            self.shares.lock().map_err(|_| Refusal::Lost)?.ring.finish(slot, frame.generation, Err(owed));
            return Err(refusal);
        }
        self.reserved_bytes.store(gpu.residency.reserved(), Ordering::Release);
        #[cfg(feature = "direct-probes")]
        self.probe.peak_reserved_bytes.fetch_max(gpu.residency.reserved(), Ordering::Relaxed);
        let done = self.draw(&mut gpu, slot, size, &scenes);
        gpu.tiles.recycle_scenes(scenes);
        {
            let (live_slots, live_depth) = gpu.live_bytes();
            if let Ok(mut global) = residency().lock() {
                gpu.residency.sync_after_draw(&mut global, live_slots, live_depth);
            }
            self.reserved_bytes.store(gpu.residency.reserved(), Ordering::Release);
        }
        let mut shares = self.shares.lock().map_err(|_| Refusal::Lost)?;
        match done {
            Ok(()) => {
                shares.ring.finish(slot, frame.generation, Ok(()));
                Ok(Rendered { slot: slot as u32, generation: frame.generation, width: frame.width, height: frame.height })
            }
            Err(refusal) => {
                shares.ring.finish(slot, frame.generation, Err(owed));
                if refusal == Refusal::Lost {
                    self.lose();
                }
                Err(refusal)
            }
        }
    }

    fn draw(&self, gpu: &mut Gpu, slot: usize, size: (u32, u32), scenes: &[vello_gpu::Scene]) -> Result<(), Refusal> {
        let old = gpu.images[slot].take_if(|img| (img.width, img.height) != size);
        if gpu.images[slot].is_none() {
            let serial = gpu.next_serial;
            gpu.next_serial += 1;
            let texture = self.hardware.device.create_texture(&wgpu::TextureDescriptor {
                label: Some("canvelis android direct ink"),
                size: wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: FORMAT,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC
                    | wgpu::TextureUsages::TEXTURE_BINDING,
                view_formats: &[],
            });
            let view = texture.create_view(&Default::default());
            gpu.images[slot] = Some(Image { serial, width: size.0, height: size.1, view, texture });
        }
        if gpu.draw.as_ref().is_none_or(|d| d.size != size) {
            gpu.draw = None;
            let config = RenderTargetConfig { format: FORMAT, width: size.0 as u16, height: size.1 as u16 };
            let (renderer, resources) = Renderer::new(&self.hardware.device, &self.hardware.queue, &config);
            let depth = renderer.create_depth_texture_view(&RenderSize { width: config.width, height: config.height });
            gpu.draw = Some(Draw { renderer, resources, depth, size });
        }
        let image = gpu.images[slot].as_ref().expect("made above");
        let draw = gpu.draw.as_mut().expect("made above");
        let mut encoder = self.hardware.device.create_command_encoder(&Default::default());
        let onto = vello_gpu::RenderTarget { view: &image.view, depth_view: Some(&draw.depth) };
        draw_scenes(&mut draw.renderer, &mut draw.resources, &mut encoder, onto, scenes)
            .map_err(|_| Refusal::Lost)?;
        let index = self.hardware.queue.submit([encoder.finish()]);
        let waited = measure_direct!(self.probe.fence, self.hardware.device.poll(wgpu::PollType::Wait {
            submission_index: Some(index),
            timeout: Some(std::time::Duration::from_secs(5)),
        }));
        drop(old);
        if waited.is_err() {
            self.hardware.lost.store(true, Ordering::Release);
        }
        if self.is_lost() {
            return Err(Refusal::Lost);
        }
        Ok(())
    }

    pub fn present_window(&self, slot: usize, generation: u64, window: &NativeWindow) -> Result<(u32, u32, bool), Refusal> {
        self.live()?;
        if slot >= SLOTS {
            return Err(Refusal::Invalid);
        }
        let mut gpu = measure_direct!(self.probe.presentation_lock, self.gpu.lock()).map_err(|_| Refusal::Lost)?;
        let (width, height) = {
            let image = gpu.images.get(slot).and_then(Option::as_ref).ok_or(Refusal::Invalid)?;
            (image.width, image.height)
        };
        measure_direct!(self.probe.presentation_lock, self.shares.lock()).map_err(|_| Refusal::Lost)?.ring.acquire(slot, generation)?;
        let mut imported = false;
        let result = (|| -> Result<(), Refusal> {
            let needs_surface = gpu.surfaces[slot]
                .as_ref()
                .is_none_or(|s| s.window.as_ptr() != window.as_ptr());
            if needs_surface {
                gpu.surfaces[slot] = None;
                let binding = SurfaceBinding::new(
                    &self.hardware.instance,
                    &self.hardware.adapter,
                    &self.hardware.device,
                    window,
                    (width, height),
                )?;
                gpu.surfaces[slot] = Some(binding);
                imported = true;
            } else if let Some(binding) = gpu.surfaces[slot].as_mut() {
                if binding.size != (width, height) {
                    binding.configure(&self.hardware.adapter, &self.hardware.device, (width, height))?;
                    imported = true;
                }
            }
            let output = {
                let binding = gpu.surfaces[slot].as_mut().ok_or(Refusal::Lost)?;
                let surface = binding.surface.as_ref().ok_or(Refusal::Lost)?;
                match surface.get_current_texture() {
                    wgpu::CurrentSurfaceTexture::Success(frame)
                    | wgpu::CurrentSurfaceTexture::Suboptimal(frame) => frame,
                    wgpu::CurrentSurfaceTexture::Outdated => {
                        binding.configure(&self.hardware.adapter, &self.hardware.device, (width, height))?;
                        let surface = binding.surface.as_ref().ok_or(Refusal::Lost)?;
                        match surface.get_current_texture() {
                            wgpu::CurrentSurfaceTexture::Success(frame)
                            | wgpu::CurrentSurfaceTexture::Suboptimal(frame) => frame,
                            _ => return Err(Refusal::Lost),
                        }
                    }
                    _ => return Err(Refusal::Lost),
                }
            };
            let src = &gpu.images[slot].as_ref().ok_or(Refusal::Invalid)?.texture;
            let mut encoder = self.hardware.device.create_command_encoder(&Default::default());
            encoder.copy_texture_to_texture(
                src.as_image_copy(),
                output.texture.as_image_copy(),
                wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
            );
            let index = self.hardware.queue.submit([encoder.finish()]);
            self.hardware.queue.present(output);
            let waited = measure_direct!(self.probe.fence, self.hardware.device.poll(wgpu::PollType::Wait {
                submission_index: Some(index),
                timeout: Some(std::time::Duration::from_secs(5)),
            }));
            if waited.is_err() {
                self.hardware.lost.store(true, Ordering::Release);
            }
            if self.is_lost() {
                return Err(Refusal::Lost);
            }
            Ok(())
        })();
        if let Err(refusal) = result {
            let _ = measure_direct!(self.probe.presentation_lock, self.shares.lock()).map(|mut s| s.ring.release(slot, generation));
            if refusal == Refusal::Lost {
                self.lose();
            }
            return Err(refusal);
        }
        Ok((width, height, imported))
    }

    pub fn detach_slot(&self, slot: usize) {
        let _ = measure_direct!(self.probe.fence, self.hardware.device.poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: Some(std::time::Duration::from_secs(2)),
        }));
        if let Ok(mut gpu) = self.gpu.lock() {
            if let Some(entry) = gpu.surfaces.get_mut(slot) {
                *entry = None;
            }
        }
    }

    pub fn detach_window(&self) {
        let _ = measure_direct!(self.probe.fence, self.hardware.device.poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: Some(std::time::Duration::from_secs(2)),
        }));
        if let Ok(mut gpu) = self.gpu.lock() {
            for entry in &mut gpu.surfaces {
                *entry = None;
            }
        }
    }
}

impl Drop for Target {
    fn drop(&mut self) {
        let _ = measure_direct!(self.probe.fence, self.hardware.device.poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: Some(std::time::Duration::from_secs(5)),
        }));
        if let Ok(mut gpu) = self.gpu.lock() {
            for entry in &mut gpu.surfaces {
                *entry = None;
            }
            if let Ok(mut global) = residency().lock() {
                gpu.residency.release_all(&mut global);
            }
            self.reserved_bytes.store(0, Ordering::Release);
        } else {
            let old = self.reserved_bytes.swap(0, Ordering::AcqRel);
            if old > 0 {
                if let Ok(mut global) = residency().lock() {
                    global.release(old);
                }
            }
        }
        #[cfg(feature = "direct-probes")]
        eprintln!("direct id={} {:?}", self.info.id, self.probe);
    }
}
