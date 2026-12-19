//! The application layer: one `Session` per open canvas, with its commands grouped as input, tools,
//! selection and clipboard, history, navigation, pages and images. It publishes the committed
//! document as a shared `DocumentSnapshot`; the bridge composes it with the frame path.

mod history;
pub mod images;
mod input;
pub mod navigation;
pub mod pages;
#[cfg(test)]
mod publication_tests;
pub mod readout;
mod selection;
mod session;

pub use history::{EmbedChange, UndoAction};
pub use input::{Tool, ERASER_RADIUS_PX};
pub use selection::{corners, Clip, Drag, SelectMode, Selecting, ROTATE_HANDLE_PX};
pub use session::{pages_margin_fraction, History, Interaction, SceneEvent, Session, Tools, View};
