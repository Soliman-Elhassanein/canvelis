mod assistant;
pub use assistant::{project_assistant_pin, AssistantProjection};
pub mod embeds;
mod history;
mod laser;
pub mod navigation;
pub mod pages;
#[cfg(test)]
mod publication_tests;
pub mod readout;
mod session;
mod tools;

pub use embeds::{Clip, ClipContent};
pub use history::{EmbedChange, UndoAction};
pub use session::{pages_margin_fraction, History, Recording, SceneEvent, Session, View};
pub use tools::{
    corners, Corner, Drag, EraserState, Interaction, PenState, SelectMode, SelectState, Selecting, Tool, Tools, ERASER_RADIUS_PX,
    ROTATE_HANDLE_PX,
};

#[cfg(test)]
mod ink_time_tests;
