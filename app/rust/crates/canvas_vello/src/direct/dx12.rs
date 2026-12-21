use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use vello_gpu::{RenderSize, RenderTargetConfig, Renderer, Resources};
use wgpu::hal::api::Dx12;
use windows::Win32::Foundation::{CloseHandle, DuplicateHandle, DUPLICATE_SAME_ACCESS, GENERIC_ALL, HANDLE};
use windows::Win32::Graphics::Direct3D12::{
    ID3D12Resource, D3D12_CPU_PAGE_PROPERTY_UNKNOWN, D3D12_HEAP_FLAG_SHARED, D3D12_HEAP_PROPERTIES,
    D3D12_HEAP_TYPE_DEFAULT, D3D12_MEMORY_POOL_UNKNOWN, D3D12_RESOURCE_DESC, D3D12_RESOURCE_DIMENSION_TEXTURE2D,
    D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET, D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS,
    D3D12_RESOURCE_STATE_COMMON, D3D12_TEXTURE_LAYOUT_UNKNOWN,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::System::Threading::GetCurrentProcess;
use windows_core::PCWSTR;

use super::ink::Tiles;
use super::ring::Ring;
use super::{image_bytes, residency, Frame, Limits, Refusal, Rendered, Shared, TargetInfo, TargetResidency, SLOTS};

const FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Bgra8Unorm;

struct SharedHandle(HANDLE);

unsafe impl Send for SharedHandle {}

impl Drop for SharedHandle {
    fn drop(&mut self) {
        if !self.0.is_invalid() {
            let _ = unsafe { CloseHandle(self.0) };
        }
    }
}

struct Image {
    serial: u64,
    width: u32,
    height: u32,
    handle: SharedHandle,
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
                *dst = image_bytes(img.width, img.height).unwrap_or(0);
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

pub struct Target {
    pub info: TargetInfo,
    device: wgpu::Device,
    queue: wgpu::Queue,
    gpu: Mutex<Gpu>,
    shares: Mutex<Shares>,
    lost: Arc<AtomicBool>,
    reserved_bytes: AtomicU64,
}

impl Target {
    pub fn open(id: u64) -> Result<Self, String> {
        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
            backends: wgpu::Backends::DX12,
            ..wgpu::InstanceDescriptor::new_without_display_handle()
        });
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            ..Default::default()
        }))
        .map_err(|e| format!("no DX12 adapter: {e}"))?;
        let adapter_info = adapter.get_info();
        if adapter_info.device_type == wgpu::DeviceType::Cpu {
            return Err(format!("{} is a software adapter", adapter_info.name));
        }
        let (device_uuid, device_local_bytes) = unsafe {
            let hal = adapter.as_hal::<Dx12>().ok_or("the adapter is not DX12")?;
            let desc = hal.raw_adapter().GetDesc1().map_err(|e| format!("DXGI GetDesc1 failed: {e}"))?;
            let mut uuid = [0u8; 16];
            uuid[0..4].copy_from_slice(&desc.AdapterLuid.LowPart.to_le_bytes());
            uuid[4..8].copy_from_slice(&desc.AdapterLuid.HighPart.to_le_bytes());
            (uuid, desc.DedicatedVideoMemory as u64)
        };
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor::default()))
            .map_err(|e| format!("cannot create DX12 device: {e}"))?;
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
            info: TargetInfo { id, adapter: adapter_info.name, device_uuid, driver_uuid: [0; 16], limits },
            device,
            queue,
            gpu: Mutex::new(Gpu {
                tiles: Tiles::default(),
                images: (0..SLOTS).map(|_| None).collect(),
                draw: None,
                residency: TargetResidency::default(),
                next_serial: 1,
            }),
            shares: Mutex::new(Shares { ring: Ring::new(SLOTS) }),
            lost,
            reserved_bytes: AtomicU64::new(0),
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
        let gpu = self.gpu.lock().map_err(|_| Refusal::Lost)?;
        let image = gpu.images.get(slot).and_then(Option::as_ref).ok_or(Refusal::Invalid)?;
        self.shares.lock().map_err(|_| Refusal::Lost)?.ring.acquire(slot, generation)?;
        let handle = if image.serial == known_serial {
            None
        } else {
            let dup = unsafe {
                let proc = GetCurrentProcess();
                let mut out = HANDLE::default();
                DuplicateHandle(proc, image.handle.0, proc, &mut out, 0, false, DUPLICATE_SAME_ACCESS)
                    .map_err(|_| Refusal::Lost)?;
                out
            };
            Some(dup.0 as usize)
        };
        Ok(Shared {
            serial: image.serial,
            width: image.width,
            height: image.height,
            memory_size: image_bytes(image.width, image.height).unwrap_or(0),
            handle,
        })
    }

    pub fn render(&self, frame: &Frame) -> Result<Rendered, Refusal> {
        self.live()?;
        if frame.width > self.info.limits.max_side || frame.height > self.info.limits.max_side {
            return Err(Refusal::Invalid);
        }
        let mut gpu = self.gpu.lock().map_err(|_| Refusal::Lost)?;
        for tile in frame.changed {
            gpu.tiles.set(tile.id, &tile.points, &tile.counts, &tile.runs)?;
        }
        gpu.tiles.keep(frame.keep);
        let scene = gpu.tiles.fill_scene(frame.width, frame.height, frame.placements)?;
        let (slot, owed) = match self.ring(|ring| ring.begin().ok_or(Refusal::Busy)) {
            Ok(pair) => pair,
            Err(refusal) => {
                gpu.tiles.recycle_scene(scene);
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
            gpu.tiles.recycle_scene(scene);
            self.shares.lock().map_err(|_| Refusal::Lost)?.ring.finish(slot, frame.generation, Err(owed));
            return Err(refusal);
        }
        self.reserved_bytes.store(gpu.residency.reserved(), Ordering::Release);
        let done = self.draw(&mut gpu, slot, size, &scene);
        gpu.tiles.recycle_scene(scene);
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

    fn draw(&self, gpu: &mut Gpu, slot: usize, size: (u32, u32), scene: &vello_gpu::Scene) -> Result<(), Refusal> {
        let old = gpu.images[slot].take_if(|img| (img.width, img.height) != size);
        if gpu.images[slot].is_none() {
            let serial = gpu.next_serial;
            gpu.next_serial += 1;
            match self.image(serial, size) {
                Ok(image) => gpu.images[slot] = Some(image),
                Err(refusal) => {
                    gpu.images[slot] = old;
                    return Err(refusal);
                }
            }
        }
        if gpu.draw.as_ref().is_none_or(|d| d.size != size) {
            let config = RenderTargetConfig { format: FORMAT, width: size.0 as u16, height: size.1 as u16 };
            let (renderer, resources) = Renderer::new(&self.device, &self.queue, &config);
            let depth = renderer.create_depth_texture_view(&RenderSize { width: config.width, height: config.height });
            gpu.draw = Some(Draw { renderer, resources, depth, size });
        }
        let image = gpu.images[slot].as_ref().expect("made above");
        let draw = gpu.draw.as_mut().expect("made above");
        let mut encoder = self.device.create_command_encoder(&Default::default());
        draw.renderer
            .render(
                scene,
                &mut draw.resources,
                &mut encoder,
                vello_gpu::RenderTarget { view: &image.view, depth_view: Some(&draw.depth) },
                &vello_gpu::TextureBindings::new(),
                Default::default(),
            )
            .map_err(|_| Refusal::Lost)?;
        encoder.transition_resources(
            std::iter::empty(),
            std::iter::once(wgpu::TextureTransition {
                texture: &image.texture,
                selector: None,
                state: wgpu::TextureUses::COPY_SRC,
            }),
        );
        let index = self.queue.submit([encoder.finish()]);
        let waited = self.device.poll(wgpu::PollType::Wait {
            submission_index: Some(index),
            timeout: Some(std::time::Duration::from_secs(5)),
        });
        drop(old);
        if waited.is_err() || self.lost.load(Ordering::Acquire) {
            return Err(Refusal::Lost);
        }
        Ok(())
    }

    fn image(&self, serial: u64, (width, height): (u32, u32)) -> Result<Image, Refusal> {
        let heap = D3D12_HEAP_PROPERTIES {
            Type: D3D12_HEAP_TYPE_DEFAULT,
            CPUPageProperty: D3D12_CPU_PAGE_PROPERTY_UNKNOWN,
            MemoryPoolPreference: D3D12_MEMORY_POOL_UNKNOWN,
            CreationNodeMask: 1,
            VisibleNodeMask: 1,
        };
        let desc = D3D12_RESOURCE_DESC {
            Dimension: D3D12_RESOURCE_DIMENSION_TEXTURE2D,
            Alignment: 0,
            Width: u64::from(width),
            Height: height,
            DepthOrArraySize: 1,
            MipLevels: 1,
            Format: DXGI_FORMAT_B8G8R8A8_UNORM,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Layout: D3D12_TEXTURE_LAYOUT_UNKNOWN,
            Flags: D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET | D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_ACCESS,
        };
        let (handle, texture, view) = unsafe {
            let hal = self.device.as_hal::<Dx12>().ok_or(Refusal::Lost)?;
            let raw = hal.raw_device();
            let mut resource: Option<ID3D12Resource> = None;
            raw.CreateCommittedResource(
                &heap,
                D3D12_HEAP_FLAG_SHARED,
                &desc,
                D3D12_RESOURCE_STATE_COMMON,
                None,
                &mut resource,
            )
            .map_err(|_| Refusal::Lost)?;
            let resource = resource.ok_or(Refusal::Lost)?;
            let shared = raw
                .CreateSharedHandle(&resource, None, GENERIC_ALL.0, PCWSTR::null())
                .map_err(|_| Refusal::Lost)?;
            let size = wgpu::Extent3d { width, height, depth_or_array_layers: 1 };
            let hal_tex = wgpu::hal::dx12::Device::texture_from_raw(
                resource,
                FORMAT,
                wgpu::TextureDimension::D2,
                size,
                1,
                1,
            );
            drop(hal);
            let texture = self.device.create_texture_from_hal::<Dx12>(
                hal_tex,
                &wgpu::TextureDescriptor {
                    label: Some("canvelis dx12 direct ink"),
                    size,
                    mip_level_count: 1,
                    sample_count: 1,
                    dimension: wgpu::TextureDimension::D2,
                    format: FORMAT,
                    usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING
                        | wgpu::TextureUsages::COPY_SRC,
                    view_formats: &[],
                },
                wgpu::TextureUses::UNINITIALIZED,
            );
            let view = texture.create_view(&Default::default());
            (SharedHandle(shared), texture, view)
        };
        Ok(Image { serial, width, height, handle, view, texture })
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
        let _ = self.device.poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: Some(std::time::Duration::from_secs(5)),
        });
    }
}
