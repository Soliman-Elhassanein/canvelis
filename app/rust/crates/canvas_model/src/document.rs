use std::sync::atomic::{AtomicU64, Ordering};

use crate::asset::ImageAsset;
use crate::coords::CanvasPos;
use crate::embed::Embed;
use crate::paper::{CoverKind, PaperSpec, SpaceKind};
use crate::scene::Scene;

/// Grows with every published snapshot, across loads, so a reader never takes an older
/// document for the current one.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DocumentRevision(u64);

static DOCUMENT_REVISIONS: AtomicU64 = AtomicU64::new(0);

impl DocumentRevision {
    pub fn next() -> Self {
        Self(DOCUMENT_REVISIONS.fetch_add(1, Ordering::Relaxed) + 1)
    }
}

pub const MAX_BOOKMARKS: usize = 256;
pub const MAX_BOOKMARK_NAME_BYTES: usize = 256;

#[derive(Clone, Debug, PartialEq)]
pub struct DocumentBookmark {
    pub page_id: u64,
    pub name: String,
    pub pos: CanvasPos,
    pub view_level: i64,
    pub zoom: f64,
}

#[derive(Clone)]
pub struct Page {
    pub id: u64,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpec,
    pub scene: Scene,
}

/// The document at one revision. It is shared as `Arc<DocumentSnapshot>` and never changed:
/// its scenes share every tile with the live document until an edit copies that tile, and
/// image bytes are shared, never copied.
#[derive(Clone)]
pub struct DocumentSnapshot {
    pub revision: DocumentRevision,
    pub space_kind: SpaceKind,
    pub infinite_zoom: bool,
    /// The infinite canvas; empty on a paged canvas.
    pub scene: Scene,
    pub default_paper: PaperSpec,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub cover: CoverKind,
    pub pages: Vec<Page>,
    pub floating_embeds: Vec<Embed>,
    pub assets: Vec<ImageAsset>,
    pub bookmarks: Vec<DocumentBookmark>,
}

impl DocumentSnapshot {
    pub fn all_embeds(&self) -> impl Iterator<Item = &Embed> {
        self.scene.embeds.iter().chain(self.pages.iter().flat_map(|p| &p.scene.embeds)).chain(&self.floating_embeds)
    }
}

/// The canvas space: one infinite scene, or a stack of pages.
pub enum Space {
    Infinite {
        scene: Scene,
        paper: PaperSpec,
    },
    Pages {
        page_width_mm: f64,
        page_height_mm: f64,
        default_paper: PaperSpec,
        cover: CoverKind,
        pages: Vec<Page>,
        next_page_id: u64,
    },
}

/// The live document a session edits. Readers take its published `DocumentSnapshot` instead.
pub struct Document {
    pub space: Space,
    pub infinite_zoom: bool,
    pub assets: Vec<ImageAsset>,
    pub floating_embeds: Vec<Embed>,
    pub bookmarks: Vec<DocumentBookmark>,
}

impl Default for Document {
    fn default() -> Self {
        Self {
            space: Space::Infinite { scene: Scene::default(), paper: PaperSpec::default() },
            infinite_zoom: true,
            assets: Vec::new(),
            floating_embeds: Vec::new(),
            bookmarks: Vec::new(),
        }
    }
}
