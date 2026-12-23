use std::sync::{Mutex, PoisonError};
use wgpu::{Backends, Instance, InstanceDescriptor};

static ONE_START_AT_A_TIME: Mutex<()> = Mutex::new(());

pub(crate) fn start(backends: Backends) -> Instance {
    let _turn = ONE_START_AT_A_TIME.lock().unwrap_or_else(PoisonError::into_inner);
    Instance::new(InstanceDescriptor { backends, ..InstanceDescriptor::new_without_display_handle() })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn instances_start_and_close_on_two_threads_at_once() {
        let open_and_close = |backends| {
            for _ in 0..12 {
                let instance = start(backends);
                let _ = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
                    power_preference: wgpu::PowerPreference::HighPerformance,
                    ..Default::default()
                }));
            }
        };
        std::thread::scope(|threads| {
            threads.spawn(|| open_and_close(Backends::VULKAN));
            threads.spawn(|| open_and_close(Backends::default()));
        });
    }
}
