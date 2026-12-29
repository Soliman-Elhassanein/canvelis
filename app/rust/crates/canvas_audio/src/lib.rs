use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

#[cfg(test)]
static DEVICE_TEST: std::sync::Mutex<()> = std::sync::Mutex::new(());
#[cfg(test)]
mod tests;

pub const SAMPLE_RATE: u32 = 48_000;
static INPUT: AtomicBool = AtomicBool::new(false);
static OUTPUT: AtomicBool = AtomicBool::new(false);
#[cfg(test)]
static INPUT_OPENS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    Busy,
    Unavailable,
    Overrun,
}

unsafe extern "C" {
    fn audio_open(capture: i32, silent: i32, rate: u32) -> *mut c_void;
    fn audio_stop(stream: *mut c_void);
    fn audio_free(stream: *mut c_void);
    fn audio_status(stream: *mut c_void) -> i32;
    fn audio_queued(stream: *mut c_void) -> u32;
    fn audio_read(stream: *mut c_void, output: *mut i16, count: u32) -> u32;
    fn audio_write(stream: *mut c_void, input: *const i16, count: u32) -> u32;
}

struct Device {
    raw: NonNull<c_void>,
    slot: Option<&'static AtomicBool>,
    transferred: u64,
}

impl Device {
    fn open(capture: bool) -> Result<Self, Error> {
        let slot = if capture { &INPUT } else { &OUTPUT };
        if slot.swap(true, Ordering::AcqRel) {
            return Err(Error::Busy);
        }
        #[cfg(test)]
        if capture {
            INPUT_OPENS.fetch_add(1, Ordering::Relaxed);
        }
        let raw = unsafe { audio_open(capture.into(), cfg!(any(test, feature = "silent")).into(), SAMPLE_RATE) };
        let Some(raw) = NonNull::new(raw) else {
            slot.store(false, Ordering::Release);
            return Err(Error::Unavailable);
        };
        Ok(Self { raw, slot: Some(slot), transferred: 0 })
    }

    fn queued(&self) -> u64 {
        unsafe { audio_queued(self.raw.as_ptr()).into() }
    }

    fn check(&mut self) -> Result<(), Error> {
        match unsafe { audio_status(self.raw.as_ptr()) } {
            1 => Ok(()),
            status => {
                self.stop();
                Err(if status < 0 { Error::Overrun } else { Error::Unavailable })
            }
        }
    }

    fn stop(&mut self) {
        if let Some(slot) = self.slot.take() {
            unsafe { audio_stop(self.raw.as_ptr()) };
            slot.store(false, Ordering::Release);
        }
    }
}

impl Drop for Device {
    fn drop(&mut self) {
        self.stop();
        unsafe { audio_free(self.raw.as_ptr()) };
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Record {
    Ask(u64),
    Started,
}

#[derive(Default)]
pub struct Microphone {
    granted: bool,
    pending: Option<u64>,
    input: Option<Device>,
}

pub fn next_audio_request() -> u64 {
    static REQUEST: AtomicU64 = AtomicU64::new(1);
    REQUEST.fetch_add(1, Ordering::Relaxed)
}

impl Microphone {
    pub fn press(&mut self) -> Result<Record, Error> {
        if self.granted {
            self.start()?;
            Ok(Record::Started)
        } else {
            let id = next_audio_request();
            self.pending = Some(id);
            Ok(Record::Ask(id))
        }
    }

    pub fn answer(&mut self, id: u64, allow: bool) -> Result<bool, Error> {
        if self.pending.take_if(|pending| *pending == id).is_none() || !allow {
            return Ok(false);
        }
        self.granted = true;
        self.start()
    }

    fn start(&mut self) -> Result<bool, Error> {
        self.input = Some(Device::open(true)?);
        Ok(true)
    }

    pub fn samples(&self) -> u64 {
        self.input.as_ref().map_or(0, |input| input.transferred + input.queued())
    }

    pub fn read(&mut self, output: &mut [i16]) -> Result<usize, Error> {
        let Some(input) = &mut self.input else { return Ok(0) };
        input.check()?;
        let count = output.len().min(SAMPLE_RATE as usize) as u32;
        let read = unsafe { audio_read(input.raw.as_ptr(), output.as_mut_ptr(), count) };
        input.transferred += u64::from(read);
        Ok(read as usize)
    }

    pub fn stop(&mut self) {
        self.pending = None;
        if let Some(input) = &mut self.input {
            input.stop();
        }
    }
}

pub struct Playback(Device);

impl Playback {
    pub fn open() -> Result<Self, Error> {
        Device::open(false).map(Self)
    }

    pub fn samples(&self) -> u64 {
        self.0.transferred - self.0.queued()
    }

    pub fn write(&mut self, input: &[i16]) -> Result<usize, Error> {
        self.0.check()?;
        let count = input.len().min(SAMPLE_RATE as usize) as u32;
        let written = unsafe { audio_write(self.0.raw.as_ptr(), input.as_ptr(), count) };
        self.0.transferred += u64::from(written);
        Ok(written as usize)
    }
}

#[cfg(test)]
mod file_tests;

mod file;
pub use file::{Reader, Writer};
