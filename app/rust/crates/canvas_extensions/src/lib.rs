mod contributions;
mod instance;
mod manifest;
mod text;
mod values;

pub use contributions::{Choice, Command, Contributions, Control, Panel};
pub use instance::{Call, Instance, Reply, Request, Switch};
pub use manifest::Manifest;

pub const API: u32 = 1;
pub const MAX_MANIFEST_BYTES: usize = 16 * 1024;
pub const MAX_SOURCE_BYTES: usize = 256 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Problem {
    Missing,
    Manifest,
    Api,
    Changed,
    Script,
    Time,
    Memory,
    Cancelled,
    Closed,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Fault {
    pub problem: Problem,
    pub message: String,
}

impl Fault {
    pub fn new(problem: Problem, message: impl Into<String>) -> Self {
        Self { problem, message: message.into() }
    }
}
