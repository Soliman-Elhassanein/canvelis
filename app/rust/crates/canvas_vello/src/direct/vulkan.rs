use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use ash::vk;
use vello_gpu::{RenderSize, RenderTargetConfig, Renderer, Resources};
use wgpu::hal::api::Vulkan;

use super::ink::{draw_scenes, Tiles};
use super::ring::{Owed, Ring};
use super::{image_bytes, residency, Frame, Limits, Refusal, Rendered, Shared, TargetInfo, TargetResidency, SLOTS};

const FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba8Unorm;
const OPAQUE_FD: vk::ExternalMemoryHandleTypeFlags = vk::ExternalMemoryHandleTypeFlags::OPAQUE_FD;
const SEMAPHORE_FD: vk::ExternalSemaphoreHandleTypeFlags = vk::ExternalSemaphoreHandleTypeFlags::OPAQUE_FD;

#[derive(Clone, Copy)]
struct Handles {
    serial: u64,
    image: vk::Image,
    width: u32,
    height: u32,
    memory: vk::DeviceMemory,
    memory_size: u64,
    acquire: vk::Semaphore,
    release: vk::Semaphore,
}

struct Image {
    handles: Handles,
    view: wgpu::TextureView,
    texture: wgpu::Texture,
}

struct Draw {
    renderer: Renderer,
    resources: Resources,
    depth: wgpu::TextureView,
    size: (u32, u32),
}

struct Gpu {
    tiles: Tiles,
    images: Vec<Option<Image>>,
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
    handles: [Option<Handles>; SLOTS],
}

pub struct Target {
    pub info: TargetInfo,
    #[cfg(feature = "direct-probes")]
    probe: super::Probe,
    gpu: Mutex<Gpu>,
    shares: Mutex<Shares>,
    device: wgpu::Device,
    queue: wgpu::Queue,
    raw: ash::Device,
    family: u32,
    memory_fd: ash::khr::external_memory_fd::Device,
    semaphore_fd: ash::khr::external_semaphore_fd::Device,
    memory_type: Box<dyn Fn(u32) -> Option<u32> + Send + Sync>,
    lost: Arc<AtomicBool>,
    reserved_bytes: AtomicU64,
}

impl Target {
    pub fn open(id: u64) -> Result<Self, String> {
        #[cfg(feature = "direct-probes")]
        let start = std::time::Instant::now();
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
        let opened = unsafe {
            let hal = adapter.as_hal::<Vulkan>().ok_or("the adapter is not Vulkan")?;
            let caps = hal.physical_device_capabilities();
            for needed in [ash::khr::external_memory_fd::NAME, ash::khr::external_semaphore_fd::NAME] {
                if !caps.supports_extension(needed) {
                    return Err(format!("{} lacks {}", adapter_info.name, needed.to_string_lossy()));
                }
            }
            let instance = hal.shared_instance().raw_instance();
            let physical = hal.raw_physical_device();
            exportable(instance, physical)?;
            let (device_uuid, driver_uuid) = uuids(instance, physical);
            let memory = instance.get_physical_device_memory_properties(physical);
            let open = hal
                .open_with_callback(
                    wgpu::Features::empty(),
                    &wgpu::Limits::default(),
                    &wgpu::MemoryHints::Performance,
                    Some(Box::new(|args| args.extensions.push(ash::khr::external_semaphore_fd::NAME))),
                )
                .map_err(|e| format!("cannot open the device: {e}"))?;
            (open, device_uuid, driver_uuid, memory)
        };
        let (open, device_uuid, driver_uuid, memory) = opened;
        let (device, queue) = unsafe {
            adapter.create_device_from_hal(open, &wgpu::DeviceDescriptor::default())
        }
        .map_err(|e| format!("cannot create the device: {e}"))?;
        let lost = Arc::new(AtomicBool::new(false));
        let flag = lost.clone();
        device.set_device_lost_callback(move |_, _| flag.store(true, Ordering::Release));
        let flag = lost.clone();
        device.on_uncaptured_error(Arc::new(move |_| flag.store(true, Ordering::Release)));
        let (raw, instance, family) = unsafe {
            let hal = device.as_hal::<Vulkan>().ok_or("the device is not Vulkan")?;
            (hal.raw_device().clone(), hal.shared_instance().raw_instance().clone(), hal.queue_family_index())
        };
        let memory_fd = ash::khr::external_memory_fd::Device::new(&instance, &raw);
        let semaphore_fd = ash::khr::external_semaphore_fd::Device::new(&instance, &raw);
        let device_local_bytes: u64 = memory
            .memory_heaps_as_slice()
            .iter()
            .filter(|heap| heap.flags.contains(vk::MemoryHeapFlags::DEVICE_LOCAL))
            .map(|heap| heap.size)
            .sum();
        let limits = Limits::of(
            adapter_info.device_type,
            adapter.limits().max_texture_dimension_2d,
            device_local_bytes,
        );
        let types: Vec<vk::MemoryPropertyFlags> =
            memory.memory_types_as_slice().iter().map(|t| t.property_flags).collect();
        let memory_type = Box::new(move |bits: u32| {
            (0..types.len() as u32).find(|&i| {
                bits & (1 << i) != 0 && types[i as usize].contains(vk::MemoryPropertyFlags::DEVICE_LOCAL)
            })
        });
        #[cfg(feature = "direct-probes")]
        eprintln!("direct vulkan id={id} adapter={:?} open_ns={}", adapter_info.name, start.elapsed().as_nanos());
        Ok(Self {
            info: TargetInfo { id, adapter: adapter_info.name, device_uuid, driver_uuid, limits },
            device,
            queue,
            raw,
            family,
            memory_fd,
            semaphore_fd,
            memory_type,
            lost,
            reserved_bytes: AtomicU64::new(0),
            #[cfg(feature = "direct-probes")]
            probe: super::Probe::default(),
            gpu: Mutex::new(Gpu {
                tiles: Tiles::default(),
                images: (0..SLOTS).map(|_| None).collect(),
                draw: None,
                residency: TargetResidency::default(),
                next_serial: 1,
            }),
            shares: Mutex::new(Shares { ring: Ring::new(SLOTS), handles: [None; SLOTS] }),
        })
    }

    pub fn lose(&self) {
        self.lost.store(true, Ordering::Release);
    }

    fn live(&self) -> Result<(), Refusal> {
        if self.lost.load(Ordering::Acquire) { Err(Refusal::Lost) } else { Ok(()) }
    }

    pub fn ring<T>(&self, change: impl FnOnce(&mut Ring) -> Result<T, Refusal>) -> Result<T, Refusal> {
        self.live()?;
        change(&mut self.shares.lock().map_err(|_| Refusal::Lost)?.ring)
    }

    pub fn acquire(&self, slot: usize, generation: u64, known_serial: u64) -> Result<Shared, Refusal> {
        self.live()?;
        let mut shares = measure_direct!(self.probe.presentation_lock, self.shares.lock()).map_err(|_| Refusal::Lost)?;
        let handles = shares.handles.get(slot).copied().flatten().ok_or(Refusal::Invalid)?;
        shares.ring.acquire(slot, generation)?;
        let fds = if handles.serial == known_serial {
            None
        } else {
            Some(self.export(&handles).inspect_err(|_| self.lose())?)
        };
        Ok(Shared {
            serial: handles.serial,
            width: handles.width,
            height: handles.height,
            memory_size: handles.memory_size,
            fds,
        })
    }

    fn export(&self, handles: &Handles) -> Result<[i32; 3], Refusal> {
        unsafe {
            let memory = self.memory_fd
                .get_memory_fd(&vk::MemoryGetFdInfoKHR::default().memory(handles.memory).handle_type(OPAQUE_FD))
                .map_err(|_| Refusal::Lost)?;
            let semaphore = |s| self.semaphore_fd
                .get_semaphore_fd(&vk::SemaphoreGetFdInfoKHR::default().semaphore(s).handle_type(SEMAPHORE_FD));
            let Ok(acquire) = semaphore(handles.acquire) else {
                libc_close(memory);
                return Err(Refusal::Lost);
            };
            let Ok(release) = semaphore(handles.release) else {
                libc_close(memory);
                libc_close(acquire);
                return Err(Refusal::Lost);
            };
            Ok([memory, acquire, release])
        }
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
            .is_some_and(|img| (img.texture.width(), img.texture.height()) == size);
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
        let done = self.draw(&mut gpu, slot, owed, frame, &scenes);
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
            Ok(handles) => {
                shares.handles[slot] = Some(handles);
                shares.ring.finish(slot, frame.generation, Ok(()));
                Ok(Rendered { slot: slot as u32, generation: frame.generation, width: frame.width, height: frame.height })
            }
            Err((refusal, owed)) => {
                shares.ring.finish(slot, frame.generation, Err(owed));
                if refusal == Refusal::Lost {
                    self.lose();
                }
                Err(refusal)
            }
        }
    }

    fn draw(&self, gpu: &mut Gpu, slot: usize, owed: Owed, frame: &Frame, scenes: &[vello_gpu::Scene])
        -> Result<Handles, (Refusal, Owed)> {
        let size = (frame.width, frame.height);
        let old = gpu.images[slot].take_if(|image| (image.texture.width(), image.texture.height()) != size);
        let fresh = gpu.images[slot].is_none();
        if fresh {
            let serial = gpu.next_serial;
            gpu.next_serial += 1;
            match self.image(serial, size) {
                Ok(image) => gpu.images[slot] = Some(image),
                Err(refusal) => {
                    gpu.images[slot] = old;
                    return Err((refusal, owed));
                }
            }
        }
        let owed_on = old.as_ref().or(gpu.images[slot].as_ref()).map(|image| image.handles);
        if gpu.draw.as_ref().is_none_or(|d| d.size != size) {
            gpu.draw = None;
            let config = RenderTargetConfig { format: FORMAT, width: size.0 as u16, height: size.1 as u16 };
            let (renderer, resources) = Renderer::new(&self.device, &self.queue, &config);
            let depth = renderer.create_depth_texture_view(&RenderSize { width: config.width, height: config.height });
            gpu.draw = Some(Draw { renderer, resources, depth, size });
        }
        let image = gpu.images[slot].as_ref().expect("made above");
        let handles = image.handles;
        let draw = gpu.draw.as_mut().expect("made above");
        let mut encoder = self.device.create_command_encoder(&Default::default());
        let onto = vello_gpu::RenderTarget { view: &image.view, depth_view: Some(&draw.depth) };
        draw_scenes(&mut draw.renderer, &mut draw.resources, &mut encoder, onto, scenes)
            .map_err(|_| (Refusal::Lost, owed))?;
        let mut take = (!fresh).then(|| self.device.create_command_encoder(&Default::default()));
        let mut give = self.device.create_command_encoder(&Default::default());
        if let Some(take) = take.as_mut() {
            self.transfer(take, handles.image, false).map_err(|refusal| (refusal, owed))?;
        }
        self.transfer(&mut give, handles.image, true).map_err(|refusal| (refusal, owed))?;
        let commands = [take.map(|take| take.finish()), Some(encoder.finish()), Some(give.finish())];
        {
            let hal = unsafe { self.queue.as_hal::<Vulkan>() }.ok_or((Refusal::Lost, owed))?;
            if let Some(debt) = owed_on {
                match owed {
                    Owed::Nothing => {}
                    Owed::Acquire => hal.add_wait_semaphore(debt.acquire, None, vk::PipelineStageFlags::ALL_COMMANDS),
                    Owed::Release => hal.add_wait_semaphore(debt.release, None, vk::PipelineStageFlags::ALL_COMMANDS),
                }
            }
            hal.add_signal_semaphore(handles.acquire, None);
        }
        let index = self.queue.submit(commands.into_iter().flatten());
        let waited = measure_direct!(self.probe.fence, self.device.poll(wgpu::PollType::Wait {
            submission_index: Some(index),
            timeout: Some(std::time::Duration::from_secs(5)),
        }));
        drop(old);
        if waited.is_err() || self.lost.load(Ordering::Acquire) {
            return Err((Refusal::Lost, Owed::Acquire));
        }
        Ok(handles)
    }

    fn transfer(&self, encoder: &mut wgpu::CommandEncoder, image: vk::Image, to_external: bool)
        -> Result<(), Refusal> {
        let (from, to, src_access, dst_access, src_stage, dst_stage) = if to_external {
            (self.family, vk::QUEUE_FAMILY_EXTERNAL, vk::AccessFlags::COLOR_ATTACHMENT_WRITE, vk::AccessFlags::empty(),
                vk::PipelineStageFlags::COLOR_ATTACHMENT_OUTPUT, vk::PipelineStageFlags::BOTTOM_OF_PIPE)
        } else {
            (vk::QUEUE_FAMILY_EXTERNAL, self.family, vk::AccessFlags::empty(),
                vk::AccessFlags::COLOR_ATTACHMENT_READ | vk::AccessFlags::COLOR_ATTACHMENT_WRITE,
                vk::PipelineStageFlags::TOP_OF_PIPE, vk::PipelineStageFlags::COLOR_ATTACHMENT_OUTPUT)
        };
        let barrier = vk::ImageMemoryBarrier::default()
            .src_access_mask(src_access)
            .dst_access_mask(dst_access)
            .old_layout(vk::ImageLayout::COLOR_ATTACHMENT_OPTIMAL)
            .new_layout(vk::ImageLayout::COLOR_ATTACHMENT_OPTIMAL)
            .src_queue_family_index(from)
            .dst_queue_family_index(to)
            .image(image)
            .subresource_range(vk::ImageSubresourceRange {
                aspect_mask: vk::ImageAspectFlags::COLOR,
                base_mip_level: 0,
                level_count: 1,
                base_array_layer: 0,
                layer_count: 1,
            });
        unsafe {
            encoder.as_hal_mut::<Vulkan, _, _>(|hal| {
                let hal = hal.ok_or(Refusal::Lost)?;
                self.raw.cmd_pipeline_barrier(hal.raw_handle(), src_stage, dst_stage, vk::DependencyFlags::empty(),
                    &[], &[], &[barrier]);
                Ok(())
            })
        }
    }

    fn image(&self, serial: u64, (width, height): (u32, u32)) -> Result<Image, Refusal> {
        let raw = self.raw.clone();
        unsafe {
            let mut external = vk::ExternalMemoryImageCreateInfo::default().handle_types(OPAQUE_FD);
            let info = vk::ImageCreateInfo::default()
                .image_type(vk::ImageType::TYPE_2D)
                .format(vk::Format::R8G8B8A8_UNORM)
                .extent(vk::Extent3D { width, height, depth: 1 })
                .mip_levels(1)
                .array_layers(1)
                .samples(vk::SampleCountFlags::TYPE_1)
                .tiling(vk::ImageTiling::OPTIMAL)
                .usage(vk::ImageUsageFlags::COLOR_ATTACHMENT | vk::ImageUsageFlags::SAMPLED
                    | vk::ImageUsageFlags::TRANSFER_SRC | vk::ImageUsageFlags::TRANSFER_DST)
                .sharing_mode(vk::SharingMode::EXCLUSIVE)
                .initial_layout(vk::ImageLayout::UNDEFINED)
                .push_next(&mut external);
            let image = raw.create_image(&info, None).map_err(|_| Refusal::Lost)?;
            let needs = raw.get_image_memory_requirements(image);
            let Some(memory_type) = (self.memory_type)(needs.memory_type_bits) else {
                raw.destroy_image(image, None);
                return Err(Refusal::Lost);
            };
            let mut export = vk::ExportMemoryAllocateInfo::default().handle_types(OPAQUE_FD);
            let mut dedicated = vk::MemoryDedicatedAllocateInfo::default().image(image);
            let allocate = vk::MemoryAllocateInfo::default()
                .allocation_size(needs.size)
                .memory_type_index(memory_type)
                .push_next(&mut export)
                .push_next(&mut dedicated);
            let memory = match raw.allocate_memory(&allocate, None) {
                Ok(memory) => memory,
                Err(_) => {
                    raw.destroy_image(image, None);
                    return Err(Refusal::Lost);
                }
            };
            let semaphore = || {
                let mut export = vk::ExportSemaphoreCreateInfo::default().handle_types(SEMAPHORE_FD);
                raw.create_semaphore(&vk::SemaphoreCreateInfo::default().push_next(&mut export), None)
            };
            let made = raw.bind_image_memory(image, memory, 0).and_then(|()| Ok((semaphore()?, semaphore()?)));
            let (acquire, release) = match made {
                Ok(pair) => pair,
                Err(_) => {
                    raw.destroy_image(image, None);
                    raw.free_memory(memory, None);
                    return Err(Refusal::Lost);
                }
            };
            let destroy = raw.clone();
            let desc = wgpu::hal::TextureDescriptor {
                label: Some("canvelis direct ink"),
                size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: FORMAT,
                usage: wgpu::TextureUses::COLOR_TARGET | wgpu::TextureUses::RESOURCE
                    | wgpu::TextureUses::COPY_SRC | wgpu::TextureUses::COPY_DST,
                memory_flags: wgpu::hal::MemoryFlags::empty(),
                view_formats: vec![],
            };
            let hal = self.device.as_hal::<Vulkan>().ok_or(Refusal::Lost)?;
            let texture = hal.texture_from_raw(
                image,
                &desc,
                Some(Box::new(move || {
                    destroy.destroy_semaphore(acquire, None);
                    destroy.destroy_semaphore(release, None);
                    destroy.destroy_image(image, None);
                    destroy.free_memory(memory, None);
                })),
                wgpu::hal::vulkan::TextureMemory::External,
            );
            drop(hal);
            let texture = self.device.create_texture_from_hal::<Vulkan>(
                texture,
                &wgpu::TextureDescriptor {
                    label: desc.label,
                    size: desc.size,
                    mip_level_count: 1,
                    sample_count: 1,
                    dimension: wgpu::TextureDimension::D2,
                    format: FORMAT,
                    usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING
                        | wgpu::TextureUsages::COPY_SRC | wgpu::TextureUsages::COPY_DST,
                    view_formats: &[],
                },
                wgpu::TextureUses::UNINITIALIZED,
            );
            let view = texture.create_view(&Default::default());
            let handles = Handles { serial, image, width, height, memory, memory_size: needs.size, acquire, release };
            Ok(Image { handles, view, texture })
        }
    }
}

impl Drop for Target {
    fn drop(&mut self) {
        if let Ok(mut gpu) = self.gpu.lock() {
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
        let _ = measure_direct!(self.probe.fence, self.device.poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: Some(std::time::Duration::from_secs(5)),
        }));
        #[cfg(feature = "direct-probes")]
        eprintln!("direct id={} {:?}", self.info.id, self.probe);
    }
}

unsafe fn exportable(instance: &ash::Instance, physical: vk::PhysicalDevice) -> Result<(), String> {
    let mut external = vk::PhysicalDeviceExternalImageFormatInfo::default().handle_type(OPAQUE_FD);
    let info = vk::PhysicalDeviceImageFormatInfo2::default()
        .format(vk::Format::R8G8B8A8_UNORM)
        .ty(vk::ImageType::TYPE_2D)
        .tiling(vk::ImageTiling::OPTIMAL)
        .usage(vk::ImageUsageFlags::COLOR_ATTACHMENT | vk::ImageUsageFlags::SAMPLED)
        .push_next(&mut external);
    let mut properties = vk::ExternalImageFormatProperties::default();
    let mut out = vk::ImageFormatProperties2::default().push_next(&mut properties);
    unsafe { instance.get_physical_device_image_format_properties2(physical, &info, &mut out) }
        .map_err(|e| format!("no exportable RGBA8 images: {e}"))?;
    let features = properties.external_memory_properties.external_memory_features;
    if !features.contains(vk::ExternalMemoryFeatureFlags::EXPORTABLE) {
        return Err("RGBA8 images cannot be exported as file descriptors".into());
    }
    Ok(())
}

unsafe fn uuids(instance: &ash::Instance, physical: vk::PhysicalDevice) -> ([u8; 16], [u8; 16]) {
    let mut id = vk::PhysicalDeviceIDProperties::default();
    let mut properties = vk::PhysicalDeviceProperties2::default().push_next(&mut id);
    unsafe { instance.get_physical_device_properties2(physical, &mut properties) };
    (id.device_uuid, id.driver_uuid)
}

unsafe fn libc_close(fd: i32) {
    unsafe extern "C" {
        fn close(fd: i32) -> i32;
    }
    unsafe { close(fd) };
}

#[cfg(test)]
mod tests {
    use super::super::{ring::State, InkRun, Placement, TileInk, Tint};
    use super::*;

    fn boxed(id: u64) -> TileInk {
        TileInk {
            id,
            points: vec![0., 0., 6., 0., 6., 8., 0., 8., 2., 2., 2., 6., 4., 6., 4., 2.],
            counts: vec![4, 4],
            runs: vec![InkRun { argb: 0xff1234ab, tint: None, outline_start: 0, outline_count: 2, point_start: 0 }],
        }
    }

    fn flat(tile: u64, page: Option<u32>) -> Placement {
        Placement { tile, scale: 1., angle: 0., dx: 0., dy: 0., page }
    }

    fn open() -> Option<Target> {
        match Target::open(0) {
            Ok(target) => Some(target),
            Err(why) if std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() => panic!("no direct GPU: {why}"),
            Err(why) => {
                eprintln!("skipped, no direct GPU: {why}");
                None
            }
        }
    }

    impl Target {
        fn consume(&self, slot: u32, generation: u64) -> Vec<u8> {
            let gpu = self.gpu.lock().unwrap();
            let handles = self.shares.lock().unwrap().handles[slot as usize].unwrap();
            assert_eq!(gpu.images[slot as usize].as_ref().unwrap().handles.serial, handles.serial);
            let (width, height) = (handles.width, handles.height);
            let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: None,
                size: u64::from(width * height * 4),
                usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
                mapped_at_creation: true,
            });
            buffer.unmap();
            let raw_buffer = unsafe { buffer.as_hal::<Vulkan>().unwrap().raw_handle() };
            let color = vk::ImageSubresourceRange {
                aspect_mask: vk::ImageAspectFlags::COLOR,
                base_mip_level: 0,
                level_count: 1,
                base_array_layer: 0,
                layer_count: 1,
            };
            let take = vk::ImageMemoryBarrier::default()
                .dst_access_mask(vk::AccessFlags::TRANSFER_READ)
                .old_layout(vk::ImageLayout::COLOR_ATTACHMENT_OPTIMAL)
                .new_layout(vk::ImageLayout::TRANSFER_SRC_OPTIMAL)
                .src_queue_family_index(vk::QUEUE_FAMILY_EXTERNAL)
                .dst_queue_family_index(self.family)
                .image(handles.image)
                .subresource_range(color);
            let give = vk::ImageMemoryBarrier::default()
                .src_access_mask(vk::AccessFlags::TRANSFER_READ)
                .old_layout(vk::ImageLayout::TRANSFER_SRC_OPTIMAL)
                .new_layout(vk::ImageLayout::COLOR_ATTACHMENT_OPTIMAL)
                .src_queue_family_index(self.family)
                .dst_queue_family_index(vk::QUEUE_FAMILY_EXTERNAL)
                .image(handles.image)
                .subresource_range(color);
            let host = vk::BufferMemoryBarrier::default()
                .src_access_mask(vk::AccessFlags::TRANSFER_WRITE)
                .dst_access_mask(vk::AccessFlags::HOST_READ)
                .src_queue_family_index(vk::QUEUE_FAMILY_IGNORED)
                .dst_queue_family_index(vk::QUEUE_FAMILY_IGNORED)
                .buffer(raw_buffer)
                .size(vk::WHOLE_SIZE);
            let copy = vk::BufferImageCopy::default()
                .image_subresource(vk::ImageSubresourceLayers {
                    aspect_mask: vk::ImageAspectFlags::COLOR,
                    mip_level: 0,
                    base_array_layer: 0,
                    layer_count: 1,
                })
                .image_extent(vk::Extent3D { width, height, depth: 1 });
            let mut encoder = self.device.create_command_encoder(&Default::default());
            unsafe {
                encoder.as_hal_mut::<Vulkan, _, _>(|hal| {
                    let cmd = hal.unwrap().raw_handle();
                    self.raw.cmd_pipeline_barrier(cmd, vk::PipelineStageFlags::TOP_OF_PIPE,
                        vk::PipelineStageFlags::TRANSFER, vk::DependencyFlags::empty(), &[], &[], &[take]);
                    self.raw.cmd_copy_image_to_buffer(cmd, handles.image, vk::ImageLayout::TRANSFER_SRC_OPTIMAL,
                        raw_buffer, &[copy]);
                    self.raw.cmd_pipeline_barrier(cmd, vk::PipelineStageFlags::TRANSFER,
                        vk::PipelineStageFlags::BOTTOM_OF_PIPE | vk::PipelineStageFlags::HOST,
                        vk::DependencyFlags::empty(), &[], &[host], &[give]);
                });
                let hal = self.queue.as_hal::<Vulkan>().unwrap();
                hal.add_wait_semaphore(handles.acquire, None, vk::PipelineStageFlags::ALL_COMMANDS);
                hal.add_signal_semaphore(handles.release, None);
            }
            let index = self.queue.submit([encoder.finish()]);
            buffer.slice(..).map_async(wgpu::MapMode::Read, |r| r.unwrap());
            self.device.poll(wgpu::PollType::Wait { submission_index: Some(index), timeout: None }).unwrap();
            let data = buffer.slice(..).get_mapped_range().unwrap().to_vec();
            drop(gpu);
            self.ring(|r| r.release(slot as usize, generation)).unwrap();
            data
        }

        fn take(&self, slot: u32, generation: u64, known: u64) -> u64 {
            let shared = self.acquire(slot as usize, generation, known).unwrap();
            for fd in shared.fds.into_iter().flatten() {
                unsafe { libc_close(fd) };
            }
            shared.serial
        }

        fn state(&self, slot: u32) -> State {
            self.shares.lock().unwrap().ring.state(slot as usize).unwrap()
        }
    }

    fn frame<'a>(generation: u64, size: (u32, u32), changed: &'a [TileInk], keep: &'a [u64], at: &'a [Placement])
        -> Frame<'a> {
        Frame { generation, width: size.0, height: size.1, changed, keep, pages: &[], placements: at }
    }

    #[test]
    fn a_highlighter_tints_only_the_ink_already_below_it() {
        let Some(target) = open() else { return };
        const PEN: u32 = 0xff409020;
        let bar = |x: f32| [x, 0., x + 8., 0., x + 8., 20., x, 20.];
        let run = |argb, tint, at: u32| InkRun { argb, tint, outline_start: at, outline_count: 1, point_start: at * 8 };
        let ink = |id, points: Vec<f32>, runs: Vec<InkRun>| TileInk { id, points, counts: vec![4; runs.len()], runs };
        let wide = [0., 4., 40., 4., 40., 16., 0., 16.];
        let mut generation = 0;
        for (tint, argb, want) in [
            (Tint::Darken, 0xff80ff40, [0x40, 0x90, 0x20, 0xff]),
            (Tint::Multiply, 0xff80ff40, [0x20, 0x90, 0x08, 0xff]),
            (Tint::Normal, 0x80ffffff, [0xa0, 0xc8, 0x90, 0xff]),
        ] {
            let glow = |at| run(argb, Some(tint), at);
            let one = vec![ink(7, [bar(4.5), wide, bar(24.)].concat(), vec![run(PEN, None, 0), glow(1), run(PEN, None, 2)])];
            let apart = vec![
                ink(7, bar(4.5).to_vec(), vec![run(PEN, None, 0)]),
                ink(8, [wide, bar(24.)].concat(), vec![glow(0), run(PEN, None, 1)]),
            ];
            for tiles in [one, apart] {
                generation += 1;
                let ids: Vec<u64> = tiles.iter().map(|tile| tile.id).collect();
                let at: Vec<Placement> =
                    ids.iter().map(|&tile| flat(tile, None)).collect();
                let done = target.render(&frame(generation, (40, 20), &tiles, &ids, &at)).unwrap();
                target.take(done.slot, generation, 0);
                let data = target.consume(done.slot, generation);
                let px = |x: usize, y: usize| <[u8; 4]>::try_from(&data[(y * 40 + x) * 4..][..4]).unwrap();
                let near = |a: [u8; 4], b: [u8; 4]| a.iter().zip(b).all(|(a, b)| a.abs_diff(b) <= 2);
                let case = format!("{tint:?} in {} tiles", ids.len());
                assert_eq!(px(8, 2), [0x40, 0x90, 0x20, 0xff], "{case}: pen beside the highlighter");
                assert!(near(px(8, 10), want), "{case}: pen under the highlighter is {:x?}", px(8, 10));
                assert!(near(px(4, 10), want.map(|c| c / 2)), "{case}: a half covered pen edge is {:x?}", px(4, 10));
                assert_eq!(px(28, 10), [0x40, 0x90, 0x20, 0xff], "{case}: pen drawn over the highlighter");
                assert_eq!(px(18, 10), [0; 4], "{case}: no ink, no tint");
            }
        }
    }

    #[test]
    fn ink_lands_upright_in_shared_images() {
        let Some(target) = open() else { return };
        let at = [Placement { tile: 7, scale: 2., angle: 0., dx: 4., dy: 2., page: None }];
        let done = target.render(&frame(1, (40, 30), &[boxed(7)], &[7], &at)).unwrap();
        assert_eq!((done.width, done.height, done.generation), (40, 30, 1));
        target.take(done.slot, 1, 0);
        let data = target.consume(done.slot, 1);
        let px = |x: u32, y: u32| {
            let i = ((y * 40 + x) * 4) as usize;
            [data[i], data[i + 1], data[i + 2], data[i + 3]]
        };
        assert_eq!(px(5, 3), [0x12, 0x34, 0xab, 0xff], "box ink near the top");
        assert_eq!(px(10, 10), [0; 4], "the hole");
        assert_eq!(px(1, 1), [0; 4], "outside, top left");
        assert_eq!(px(5, 28), [0; 4], "outside, bottom: rows run top down");
        let cpu = crate::rasterize(&[0., 0., 6., 0., 6., 8., 0., 8., 2., 2., 2., 6., 4., 6., 4., 2.], &[4, 4],
            0xff1234ab, 2., false).unwrap();
        for y in 0..u32::from(cpu.height) {
            for x in 0..u32::from(cpu.width) {
                let (sx, sy) = ((cpu.left + 4.) as i64 + i64::from(x), (cpu.top + 2.) as i64 + i64::from(y));
                if !(0..40).contains(&sx) || !(0..30).contains(&sy) {
                    continue;
                }
                let i = ((y * u32::from(cpu.width) + x) * 4) as usize;
                assert_eq!(px(sx as u32, sy as u32), cpu.pixels[i..i + 4], "GPU and CPU agree at {sx},{sy}");
            }
        }
    }

    #[test]
    fn thin_strokes_stay_whole_above_thousands_of_others() {
        let _gpu = crate::gpu::testing::shared();
        let Some(target) = open() else { return };
        const SIZE: (u32, u32) = (4096, 1024);
        const LINES: u32 = 1000;
        let run = |argb, n: u32| InkRun { argb, tint: None, outline_start: n, outline_count: 1, point_start: n * 8 };
        let slanted = |id: u64, count: u32, argb| TileInk {
            id,
            points: (0..count)
                .flat_map(|n| {
                    let top = (n * 37 % 700) as f32;
                    [0., top, 4096., top + 300., 4096., top + 301.5, 0., top + 1.5]
                })
                .collect(),
            counts: vec![4; count as usize],
            runs: (0..count).map(|n| run(argb, n)).collect(),
        };
        let cover = TileInk {
            id: 8,
            points: vec![0., 0., 4096., 0., 4096., 1024., 0., 1024.],
            counts: vec![4],
            runs: vec![run(0xffffffff, 0)],
        };
        let mut tiles: Vec<TileInk> = (1..=3).map(|id| slanted(id, LINES, 0xffd93025)).collect();
        tiles.extend([cover, slanted(9, 20, 0xff1e64e8)]);
        let draw = |generation, ids: &[u64]| {
            let at: Vec<Placement> =
                ids.iter().map(|&tile| flat(tile, None)).collect();
            let done = target.render(&frame(generation, SIZE, &tiles, ids, &at)).unwrap();
            target.take(done.slot, generation, 0);
            target.consume(done.slot, generation)
        };
        let (above, alone) = (draw(1, &[1, 2, 3, 8, 9]), draw(2, &[8, 9]));
        let off = above.as_chunks::<4>().0.iter().zip(alone.as_chunks::<4>().0).filter(|(a, b)| a != b).count();
        assert_eq!(off, 0, "pixels changed by the strokes hidden below");
    }

    #[test]
    fn a_split_frame_keeps_every_pen_stroke_with_its_highlighters() {
        let _gpu = crate::gpu::testing::shared();
        let Some(target) = open() else { return };
        const SIZE: (u32, u32) = (1000, 1000);
        const LINES: u32 = 340;
        const PEN: u32 = 0xff409020;
        const BAR: usize = 250;
        let bars = [
            (Tint::Darken, 0xff80ff40, 0xff409020),
            (Tint::Multiply, 0xffc08040, 0xff304808),
            (Tint::Normal, 0x80ffffff, 0xffa0c890),
        ];
        let run = |argb, tint, n: u32| InkRun { argb, tint, outline_start: n, outline_count: 1, point_start: n * 8 };
        let pens = TileInk {
            id: 1,
            points: (0..LINES)
                .flat_map(|n| {
                    let top = n as f32 * 2.5;
                    [0., top, 1000., top + 145., 1000., top + 146., 0., top + 1.]
                })
                .collect(),
            counts: vec![4; LINES as usize],
            runs: (0..LINES).map(|n| run(PEN, None, n)).collect(),
        };
        let glow = TileInk {
            id: 2,
            points: (1..=bars.len())
                .flat_map(|n| {
                    let (left, right) = ((n * BAR) as f32, ((n + 1) * BAR) as f32);
                    [left, 0., right, 0., right, 1000., left, 1000.]
                })
                .collect(),
            counts: vec![4; bars.len()],
            runs: (0..).zip(&bars).map(|(n, &(tint, argb, _))| run(argb, Some(tint), n)).collect(),
        };
        let wants: Vec<_> = [PEN].into_iter().chain(bars.map(|(.., want)| want))
            .map(|argb| crate::rasterize(&pens.points, &pens.counts, argb, 1., false).unwrap())
            .collect();
        let at = [1, 2].map(|tile| flat(tile, None));
        let tiles = [pens, glow];
        let mut split = super::super::ink::Tiles::default();
        for tile in &tiles {
            split.set(tile.id, &tile.points, &tile.counts, &tile.runs).unwrap();
        }
        let scenes = split.fill_scenes(SIZE.0, SIZE.1, &[], &at).unwrap().len();
        assert!(scenes > 1, "the frame must be split to prove anything");

        let done = target.render(&frame(1, SIZE, &tiles, &[1, 2], &at)).unwrap();
        target.take(done.slot, 1, 0);
        let data = target.consume(done.slot, 1);
        let mut off = [0; 4];
        for (i, got) in data.as_chunks::<4>().0.iter().enumerate() {
            let (x, y) = (i % SIZE.0 as usize, i / SIZE.0 as usize);
            let want = &wants[x / BAR];
            let (column, row) = (x as i64 - want.left as i64, y as i64 - want.top as i64);
            let inside = (0..i64::from(want.width)).contains(&column) && (0..i64::from(want.height)).contains(&row);
            let expect = if inside {
                want.pixels.as_chunks::<4>().0[row as usize * usize::from(want.width) + column as usize]
            } else {
                [0; 4]
            };
            off[x / BAR] += usize::from(got.iter().zip(expect).any(|(a, b)| a.abs_diff(b) > 2));
        }
        assert_eq!(off, [0; 4], "wrong pixels with no highlighter, darken, multiply and see-through, {scenes} scenes");
    }

    struct Sheet {
        rect: [f64; 4],
        paper: u32,
        ink: Vec<(u32, Option<Tint>, Vec<f32>)>,
    }

    const PEN: u32 = 0xff409020;
    const DARKEN: (u32, Option<Tint>) = (0xff80ff40, Some(Tint::Darken));
    const MULTIPLY: (u32, Option<Tint>) = (0xffc08040, Some(Tint::Multiply));
    const GLOW: (u32, Option<Tint>) = (0x60ffe060, Some(Tint::Normal));

    fn block(left: f32, top: f32, right: f32, bottom: f32) -> Vec<f32> {
        vec![left, top, right, top, right, bottom, left, bottom]
    }

    fn painted(size: (u32, u32), sheets: &[Sheet], whole: bool) -> Vec<[u8; 4]> {
        use crate::compose::{compose, Blend, Composition, Op};
        let fill = |argb| Op::Fill { argb, contours: 1, transform: [1., 0., 0., 1., 0., 0.] };
        let screen = block(0., 0., size.0 as f32, size.1 as f32);
        let (mut ops, mut points) = (vec![fill(0xffe0e4ea)], screen.clone());
        let ink = |ops: &mut Vec<Op>, points: &mut Vec<f32>, sheet: &Sheet, pens: bool| {
            for (argb, tint, outline) in sheet.ink.iter().filter(|(_, tint, _)| pens || tint.is_some()) {
                let mode = match tint {
                    Some(Tint::Darken) => Some(Blend::Darken),
                    Some(Tint::Multiply) => Some(Blend::Multiply),
                    _ => None,
                };
                ops.extend(mode.map(|mode| Op::Blend { mode }));
                ops.push(fill(*argb));
                ops.extend(mode.map(|_| Op::Pop));
                points.extend(outline);
            }
        };
        for sheet in sheets.iter().filter(|_| whole) {
            ops.push(Op::Opacity { alpha: 0.32 });
            ink(&mut ops, &mut points, sheet, true);
            ops.push(Op::Pop);
        }
        for sheet in sheets {
            ops.extend([Op::Clip { rect: sheet.rect, radius: 0. }, fill(sheet.paper)]);
            points.extend(&screen);
            ink(&mut ops, &mut points, sheet, whole);
            ops.push(Op::Pop);
        }
        let counts = vec![4; points.len() / 8];
        let (width, height) = (size.0 as u16, size.1 as u16);
        let drawing = Composition { width, height, ops: &ops, points: &points, counts: &counts };
        compose(&drawing, false).unwrap().pixels.as_chunks::<4>().0.to_vec()
    }

    fn wrong_pixels(size: (u32, u32), sheets: &[Sheet]) -> Option<(usize, Vec<(usize, usize)>)> {
        let _gpu = crate::gpu::testing::shared();
        let target = open()?;
        let (mut tiles, mut at) = (Vec::new(), Vec::new());
        for (page, sheet) in (0..).zip(sheets) {
            for ink in sheet.ink.chunks(1000) {
                let tile = tiles.len() as u64 + 1;
                tiles.push(TileInk {
                    id: tile,
                    points: ink.iter().flat_map(|(.., outline)| outline.clone()).collect(),
                    counts: vec![4; ink.len()],
                    runs: (0..).zip(ink)
                        .map(|(n, &(argb, tint, _))| {
                            InkRun { argb, tint, outline_start: n, outline_count: 1, point_start: n * 8 }
                        })
                        .collect(),
                });
                at.push(flat(tile, Some(page)));
            }
        }
        let ids: Vec<u64> = tiles.iter().map(|tile| tile.id).collect();
        let pages: Vec<[f64; 4]> = sheets.iter().map(|sheet| sheet.rect).collect();
        let mut alone = Tiles::default();
        for tile in &tiles {
            alone.set(tile.id, &tile.points, &tile.counts, &tile.runs).unwrap();
        }
        let scenes = alone.fill_scenes(size.0, size.1, &pages, &at).unwrap().len();
        let done = target.render(&Frame { pages: &pages, ..frame(1, size, &tiles, &ids, &at) }).unwrap();
        target.take(done.slot, 1, 0);
        let picture = target.consume(done.slot, 1);
        let (under, want) = (painted(size, sheets, false), painted(size, sheets, true));
        let off = |n: usize| {
            let ink = picture.as_chunks::<4>().0[n];
            (0..4).any(|c| {
                let shown = f64::from(ink[c]) + f64::from(under[n][c]) * f64::from(255 - ink[3]) / 255.;
                (shown - f64::from(want[n][c])).abs() > 4.
            })
        };
        let wrong = (0..want.len()).filter(|&n| off(n)).map(|n| (n % size.0 as usize, n / size.0 as usize)).collect();
        Some((scenes, wrong))
    }

    fn slants(count: u32, size: (f32, f32)) -> impl Iterator<Item = (u32, Option<Tint>, Vec<f32>)> {
        (0..count).map(move |n| {
            let top = (n * 37 % 800) as f32;
            let (left, right) = if n % 2 == 0 { (top, top + 145.) } else { (top + 145., top) };
            let argb = [PEN, 0xffd93025, 0xff1e64e8][n as usize % 3];
            (argb, None, vec![0., left, size.0, right, size.0, right + 2., 0., left + 2.])
        })
    }

    #[test]
    fn a_translucent_pen_between_tiles_tints_only_earlier_ink() {
        let mut ink = vec![(PEN, None, block(80., 0., 90., 10.)); 999];
        ink.push((0xff0000ff, None, block(0., 0., 10., 10.)));
        ink.push((0x80ff0000, Some(Tint::Normal), block(5., 0., 15., 10.)));
        ink.resize(2000, (PEN, None, block(80., 0., 90., 10.)));
        ink.push((0xff00ff00, None, block(12., 0., 22., 10.)));
        let sheet = Sheet { rect: [0., 0., 32., 16.], paper: 0xffffffff, ink };
        let Some((_, wrong)) = wrong_pixels((32, 16), &[sheet]) else { return };
        assert!(wrong.is_empty(), "{wrong:?}");
    }

    #[test]
    fn pages_clip_their_ink_and_show_the_rest_faintly() {
        let pen = |outline| (PEN, None, outline);
        let lit = |(argb, tint): (u32, Option<Tint>), outline| (argb, tint, outline);
        let light = Sheet {
            rect: [20., 10., 100., 60.],
            paper: 0xffffffff,
            ink: vec![
                pen(block(10., 20., 110., 26.)),
                pen(block(60., 5., 66., 90.)),
                lit(DARKEN, block(12., 15., 40., 50.)),
                lit(MULTIPLY, block(55., 18., 115., 75.)),
                pen(block(30., 40., 36., 72.)),
                pen(block(70., 30., 80., 34.)),
            ],
        };
        let dark = Sheet {
            rect: [20., 80., 100., 130.],
            paper: 0xff20242c,
            ink: vec![
                pen(block(5., 90., 70., 96.)),
                lit(GLOW, block(8., 85., 45., 125.)),
                pen(block(75., 62., 82., 120.)),
                lit(GLOW, block(72., 66., 110., 100.)),
            ],
        };
        let above = Sheet {
            rect: [20., -80., 100., -5.],
            paper: 0xffffffff,
            ink: vec![pen(block(84., -50., 96., 14.)), lit(MULTIPLY, block(80., -60., 90., 8.))],
        };
        let Some((scenes, wrong)) = wrong_pixels((120, 140), &[above, light, dark]) else { return };
        assert_eq!((scenes, wrong), (1, vec![]));
    }

    #[test]
    fn faint_ink_of_two_pages_shows_through_where_it_meets() {
        let sheet = |left: f64, argb, bar: Vec<f32>, under: Vec<f32>| Sheet {
            rect: [left, 0., left + 40., 60.],
            paper: 0xffffffff,
            ink: vec![(PEN, None, under), (argb, None, bar)],
        };
        let one = sheet(0., 0xffd93025, block(10., 20., 80., 30.), block(20., 15., 70., 25.));
        let two = sheet(60., 0xff1e64e8, block(30., 24., 90., 40.), block(35., 26., 65., 32.));
        let Some((scenes, wrong)) = wrong_pixels((100, 60), &[one, two]) else { return };
        assert_eq!((scenes, wrong), (1, vec![]));
    }

    fn check_split(rect: [f64; 4], count: u32) {
        let mut ink: Vec<_> = slants(count, (1000., 1000.)).collect();
        ink.push((MULTIPLY.0, MULTIPLY.1, block(40., 300., 500., 420.)));
        let page = Sheet { rect, paper: 0xffffffff, ink };
        let next = Sheet {
            rect: [20., 960., 80., 1000.],
            paper: 0xff20242c,
            ink: vec![(PEN, None, block(10., 100., 60., 980.))],
        };
        let Some((scenes, wrong)) = wrong_pixels((1000, 1000), &[page, next]) else { return };
        assert!(scenes > 1, "the picture must be split to prove anything");
        assert_eq!(wrong.len(), 0, "{scenes} scenes, first at {:?}", wrong.first());
    }

    #[test]
    fn a_picture_split_inside_a_page_keeps_its_clip() {
        check_split([100., 50., 900., 950.], 600);
    }

    #[test]
    fn a_picture_split_inside_faint_ink_keeps_its_tone() {
        check_split([450., 0., 550., 1000.], 950);
    }

    #[test]
    fn a_page_edge_between_pixels_is_soft() {
        let page = Sheet {
            rect: [10.4, 10.7, 50.3, 50.6],
            paper: 0xffffffff,
            ink: vec![(PEN, None, block(0., 20., 60., 30.)), (0xff1e64e8, None, block(20., 0., 30., 60.))],
        };
        let Some((_, wrong)) = wrong_pixels((60, 60), &[page]) else { return };
        let edge = |v: usize| [10, 50].contains(&v);
        let inner: Vec<_> = wrong.into_iter().filter(|&(x, y)| !edge(x) && !edge(y)).collect();
        assert_eq!(inner, vec![]);
    }

    #[test]
    fn a_tile_placed_twice_draws_both_instances_in_order_and_turned() {
        let Some(target) = open() else { return };
        let mut red = boxed(2);
        red.runs[0].argb = 0xffff0000;
        let quarter = std::f64::consts::FRAC_PI_2;
        let at = [
            Placement { tile: 7, scale: 2., angle: 0., dx: 4., dy: 2., page: None },
            Placement { tile: 7, scale: 2., angle: quarter, dx: 40., dy: 2., page: None },
            Placement { tile: 2, scale: 1., angle: 0., dx: 4., dy: 2., page: None },
        ];
        let done = target.render(&frame(1, (48, 24), &[boxed(7), red], &[7, 2], &at)).unwrap();
        target.take(done.slot, 1, 0);
        let data = target.consume(done.slot, 1);
        let px = |x: u32, y: u32| {
            let i = ((y * 48 + x) * 4) as usize;
            [data[i], data[i + 1], data[i + 2], data[i + 3]]
        };
        let blue = [0x12, 0x34, 0xab, 0xff];
        assert_eq!(px(5, 3), [0xff, 0, 0, 0xff], "the later tile covers the first instance");
        assert_eq!(px(13, 15), blue, "the first instance outside the later tile");
        assert_eq!(px(38, 3), blue, "turned a quarter clockwise about (40, 2), tile x runs down");
        assert_eq!(px(30, 7), [0; 4], "the turned instance keeps its hole");
        assert_eq!(px(24, 13), blue, "the turned instance's far corner");
        assert_eq!(px(42, 8), [0; 4], "nothing right of the turned origin");
    }

    #[test]
    fn frames_cycle_through_acquire_release_discard_and_resize() {
        let Some(target) = open() else { return };
        let at = [flat(1, None)];
        let first = target.render(&frame(1, (16, 16), &[boxed(1)], &[1], &at)).unwrap();
        let shared = target.acquire(first.slot as usize, 1, 0).unwrap();
        let fds = shared.fds.expect("a new image comes with its descriptors");
        assert!(fds.iter().all(|&fd| fd >= 0));
        for fd in fds {
            unsafe { libc_close(fd) };
        }
        assert_eq!(target.acquire(first.slot as usize, 1, shared.serial), Err(Refusal::Stale), "taken twice");
        target.consume(first.slot, 1);
        assert_eq!(target.state(first.slot), State::Free(Owed::Release));

        let mut serials = vec![shared.serial];
        for generation in 2..12 {
            let done = target.render(&frame(generation, (16, 16), &[], &[1], &at)).unwrap();
            if generation % 2 == 0 {
                target.ring(|r| r.discard(done.slot as usize, generation)).unwrap();
            } else {
                serials.push(target.take(done.slot, generation, *serials.last().unwrap()));
                target.consume(done.slot, generation);
            }
        }
        let late = target.render(&frame(20, (16, 16), &[], &[1], &at)).unwrap();
        let later = target.render(&frame(21, (16, 16), &[], &[1], &at)).unwrap();
        let _ = target.acquire(later.slot as usize, 21, 0).unwrap();
        assert_eq!(target.acquire(late.slot as usize, 20, 0), Err(Refusal::Stale), "late frames are refused");
        let _ = target.render(&frame(22, (16, 16), &[], &[1], &at)).unwrap();
        assert_eq!(target.render(&frame(23, (16, 16), &[], &[1], &at)), Err(Refusal::Busy));
        target.ring(|r| r.discard(late.slot as usize, 20)).unwrap();

        let resized = target.render(&frame(24, (32, 8), &[], &[1], &at)).unwrap();
        let shared = target.acquire(resized.slot as usize, 24, 0).unwrap();
        assert_eq!((shared.width, shared.height), (32, 8));
        assert!(!serials.contains(&shared.serial), "a resized image is a new image");
        for fd in shared.fds.into_iter().flatten() {
            unsafe { libc_close(fd) };
        }
        assert_eq!(target.render(&frame(25, (32, 8), &[], &[2], &at)), Err(Refusal::Invalid), "dropped tile");
        target.lose();
        assert_eq!(target.render(&frame(26, (32, 8), &[], &[1], &at)), Err(Refusal::Lost));
        assert_eq!(target.acquire(resized.slot as usize, 24, 0), Err(Refusal::Lost));
    }

    #[test]
    fn a_lost_device_refuses_every_call_and_a_new_target_draws_again() {
        use super::super::{acquire, close, discard, render};
        let opened = |what| match super::super::open() {
            Ok(info) => Some(info.id),
            Err(why) if std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() => panic!("no direct GPU {what}: {why}"),
            Err(_) => None,
        };
        let Some(id) = opened("at first") else { return };
        let at = [Placement { tile: 7, scale: 2., angle: 0., dx: 4., dy: 2., page: None }];
        let shown = render(id, &frame(1, (40, 30), &[boxed(7)], &[7], &at)).unwrap();
        super::super::target(id).unwrap().device.destroy();
        assert_eq!(render(id, &frame(2, (40, 30), &[], &[7], &at)), Err(Refusal::Lost));
        assert_eq!(acquire(id, shown.slot, 1, 0).err(), Some(Refusal::Lost));
        assert_eq!(discard(id, shown.slot, 1), Err(Refusal::Lost));
        close(id);
        assert_eq!(render(id, &frame(3, (40, 30), &[], &[7], &at)), Err(Refusal::Gone));

        let fresh = opened("after the loss").expect("a new device opens after the loss");
        let done = render(fresh, &frame(1, (40, 30), &[boxed(7)], &[7], &at)).unwrap();
        let target = super::super::target(fresh).unwrap();
        target.take(done.slot, 1, 0);
        let data = target.consume(done.slot, 1);
        let i = ((3 * 40 + 5) * 4) as usize;
        assert_eq!(data[i..i + 4], [0x12, 0x34, 0xab, 0xff], "the new target draws the ink it was sent");
        drop(target);
        close(fresh);
    }

    #[test]
    fn oversized_frame_is_refused_before_allocating_and_drop_releases_residency() {
        let Some(target) = open() else { return };
        let at = [flat(1, None)];
        let too_wide = target.info.limits.max_side + 1;
        assert_eq!(target.render(&frame(1, (too_wide, 16), &[boxed(1)], &[1], &at)), Err(Refusal::Invalid));
        assert_eq!(target.reserved_bytes.load(Ordering::Acquire), 0);
        assert!(target.gpu.lock().unwrap().images.iter().all(Option::is_none));

        let done = target.render(&frame(2, (32, 32), &[boxed(1)], &[1], &at)).unwrap();
        assert_eq!(done.width, 32);
        let expected = image_bytes(32, 32).unwrap() * 2;
        assert_eq!(target.reserved_bytes.load(Ordering::Acquire), expected);
        assert!(residency().lock().unwrap().bytes() >= expected);
        drop(target);
    }

    #[test]
    fn mixed_slot_shrink_and_busy_do_not_prematurely_credit_residency() {
        let Some(target) = open() else { return };
        let at = [flat(1, None)];
        let large = (128u32, 128u32);
        let small = (16u32, 16u32);
        let large_img = u64::from(large.0 * large.1 * 4);
        let small_img = u64::from(small.0 * small.1 * 4);

        let a = target.render(&frame(1, large, &[boxed(1)], &[1], &at)).unwrap();
        let b = target.render(&frame(2, large, &[], &[1], &at)).unwrap();
        let c = target.render(&frame(3, large, &[], &[1], &at)).unwrap();
        assert_eq!(target.reserved_bytes.load(Ordering::Acquire), large_img * 4);

        assert_eq!(target.render(&frame(4, small, &[], &[1], &at)), Err(Refusal::Busy));
        assert_eq!(target.reserved_bytes.load(Ordering::Acquire), large_img * 4);

        target.ring(|r| r.discard(a.slot as usize, 1)).unwrap();
        let shrunk = target.render(&frame(5, small, &[], &[1], &at)).unwrap();
        assert_eq!(shrunk.slot, a.slot);
        let expected_mixed = small_img + large_img * 2 + small_img;
        assert_eq!(target.reserved_bytes.load(Ordering::Acquire), expected_mixed);

        let _ = (b, c);
        drop(target);
    }

    #[test]
    fn multithreaded_render_owned_reuses_scene_and_bounds_rss() {
        use super::super::{close, discard, open as open_global, render_owned};
        let _gpu = crate::gpu::testing::exclusive();
        let info = match open_global() {
            Ok(info) => info,
            Err(why) if std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() => panic!("no direct GPU: {why}"),
            Err(_) => return,
        };
        let rss_kb = || -> u64 {
            std::fs::read_to_string("/proc/self/status")
                .ok()
                .and_then(|s| {
                    s.lines()
                        .find_map(|l| l.strip_prefix("VmRSS:"))
                        .and_then(|v| v.split_whitespace().next())
                        .and_then(|n| n.parse::<u64>().ok())
                })
                .unwrap_or(0)
        };
        let mut pts = Vec::new();
        let mut counts = Vec::new();
        for i in 0..350 {
            let x = (i % 25) as f32 * 20.0;
            let y = (i / 25) as f32 * 20.0;
            pts.extend_from_slice(&[x, y, x + 18.0, y, x + 18.0, y + 6.0, x, y + 6.0]);
            counts.push(4u32);
        }
        let mut changed = Vec::new();
        let mut keep = Vec::new();
        let mut places = Vec::new();
        for id in 1..=51u64 {
            changed.push(TileInk {
                id,
                points: pts.clone(),
                counts: counts.clone(),
                runs: vec![InkRun {
                    argb: 0xff112233,
                    tint: None,
                    outline_start: 0,
                    outline_count: counts.len() as u32,
                    point_start: 0,
                }],
            });
            keep.push(id);
            places.push(Placement {
                tile: id,
                scale: 1.0,
                angle: 0.0,
                dx: (id % 10) as f64 * 40.0,
                dy: (id / 10) as f64 * 40.0,
                page: None,
            });
        }
        let first = render_owned(info.id, 1, (1200, 800), changed, keep.clone(), vec![], places.clone()).unwrap();
        discard(info.id, first.slot, 1).unwrap();
        let before = rss_kb();

        let keep = Arc::new(keep);
        let places = Arc::new(places);
        let mut handles = Vec::new();
        for t in 0..16u64 {
            let keep = keep.clone();
            let places = places.clone();
            let id = info.id;
            handles.push(std::thread::spawn(move || {
                for k in 0..3u64 {
                    let g = 10 + t * 10 + k;
                    let (keep, places) = ((*keep).clone(), (*places).clone());
                    let done = render_owned(id, g, (1200, 800), vec![], keep, vec![], places).unwrap();
                    discard(id, done.slot, g).unwrap();
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        let after = rss_kb();
        let delta_mb = after.saturating_sub(before) as f64 / 1024.0;
        close(info.id);
        assert!(delta_mb < 12.0, "expected bounded RSS across 16 threads, delta={delta_mb:.1} MiB");
    }

    #[test]
    fn paired_targets_keep_a_reader_alive_across_resize_and_close() {
        use super::super::{close, discard, open as open_global, render_owned, target};
        let _gpu = crate::gpu::testing::exclusive();
        let canvas = match open_global() {
            Ok(info) => info.id,
            Err(why) if std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() => panic!("no direct GPU: {why}"),
            Err(_) => return,
        };
        let lift = open_global().unwrap().id;
        let draw = |id, generation, size| {
            render_owned(id, generation, size, vec![boxed(1)], vec![1], vec![], vec![flat(1, None)]).unwrap()
        };
        let reader = target(lift).unwrap();
        let weak = Arc::downgrade(&reader);
        let held = draw(lift, 1, (64, 64));
        reader.take(held.slot, 1, 0);
        for (generation, size) in [(1, (128, 96)), (2, (96, 128))] {
            let ready = draw(canvas, generation, size);
            discard(canvas, ready.slot, generation).unwrap();
        }
        let resized = draw(lift, 2, (96, 48));
        assert_ne!(held.slot, resized.slot);
        assert_eq!(reader.ring(|r| r.release(held.slot as usize, 2)), Err(Refusal::Stale));
        std::thread::spawn(move || close(lift)).join().unwrap();
        assert_eq!(discard(lift, resized.slot, 2), Err(Refusal::Gone));
        let pixels = reader.consume(held.slot, 1);
        assert_eq!(pixels.len(), 64 * 64 * 4);
        assert_eq!(pixels[0..4], [0x12, 0x34, 0xab, 0xff]);
        #[cfg(feature = "direct-probes")]
        {
            assert_eq!(reader.probe.presentation_lock.calls.load(Ordering::Relaxed), 1);
            assert_eq!(reader.probe.fence.calls.load(Ordering::Relaxed), 2);
            assert_eq!(reader.probe.peak_reserved_bytes.load(Ordering::Relaxed), (64 * 64 + 96 * 48 * 2) * 4);
        }
        drop(reader);
        assert!(weak.upgrade().is_none());
        let ready = draw(canvas, 3, (128, 96));
        discard(canvas, ready.slot, 3).unwrap();
        close(canvas);
    }

    #[test]
    fn close_completes_drop_before_returning_and_handles_concurrent_lifecycle() {
        use super::super::{close, discard, open as open_global, render_owned};
        let _gpu = crate::gpu::testing::exclusive();
        let info = match open_global() {
            Ok(info) => info,
            Err(why) if std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() => panic!("no direct GPU: {why}"),
            Err(_) => return,
        };
        let weak = Arc::downgrade(&super::super::target(info.id).unwrap());
        let at = vec![flat(1, None)];
        let done = render_owned(info.id, 1, (64, 64), vec![boxed(1)], vec![1], vec![], at.clone()).unwrap();
        discard(info.id, done.slot, 1).unwrap();
        assert_eq!(weak.strong_count(), 1);
        assert!(weak.upgrade().unwrap().reserved_bytes.load(Ordering::Acquire) > 0);

        close(info.id);
        assert_eq!(weak.strong_count(), 0);
        assert_eq!(render_owned(info.id, 2, (64, 64), vec![], vec![1], vec![], at.clone()), Err(Refusal::Gone));

        for round in 0..4u64 {
            let opened = open_global().unwrap();
            let id = opened.id;
            let round_weak = Arc::downgrade(&super::super::target(id).unwrap());
            let done = render_owned(id, 1, (64, 64), vec![boxed(1)], vec![1], vec![], at.clone()).unwrap();
            discard(id, done.slot, 1).unwrap();
            let at_t = at.clone();
            let h = std::thread::spawn(move || {
                for g in 2..=6u64 {
                    match render_owned(id, g, (64, 64), vec![], vec![1], vec![], at_t.clone()) {
                        Ok(d) => {
                            let _ = discard(id, d.slot, g);
                        }
                        Err(Refusal::Gone | Refusal::Lost | Refusal::Busy) => break,
                        Err(other) => panic!("unexpected refusal in round {round}: {other:?}"),
                    }
                }
            });
            if round % 2 == 1 {
                if let Ok(t) = super::super::target(id) {
                    t.lose();
                }
            }
            close(id);
            h.join().unwrap();
            assert_eq!(round_weak.strong_count(), 0);
        }
    }
}
