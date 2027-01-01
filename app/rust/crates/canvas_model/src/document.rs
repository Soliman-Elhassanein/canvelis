use std::sync::atomic::{AtomicU64, Ordering};

use crate::asset::ImageAsset;
use crate::coords::CanvasPos;
use crate::embed::{valid_size, valid_window, Embed};
use crate::paper::{CoverKind, PaperSpec, SpaceKind};
use crate::scene::Scene;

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

#[derive(Clone, Debug, PartialEq)]
pub struct AssistantPin {
    pub page_id: u64,
    pub origin: CanvasPos,
    pub size: [f64; 2],
    pub logical_width: f64,
}

impl AssistantPin {
    pub fn is_valid(&self) -> bool {
        (-4000..=4000).contains(&self.origin.level)
            && self.origin.offset.iter().all(|v| (0.0..1.0).contains(v))
            && valid_size(self.size) && valid_window(self.logical_width, self.size)
            && (self.logical_width / self.size[0]).is_finite()
    }
}

#[derive(Clone)]
pub struct Page {
    pub id: u64,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpec,
    pub scene: Scene,
}

#[derive(Clone, Debug, PartialEq)]
pub struct LaserSample {
    pub key: u64,
    pub at: u64,
    pub phase: u8,
    pub page: u64,
    pub pos: CanvasPos,
}

#[derive(Clone)]
pub struct DocumentSnapshot {
    pub laser: std::sync::Arc<Vec<LaserSample>>,
    pub revision: DocumentRevision,
    pub space_kind: SpaceKind,
    pub infinite_zoom: bool,
    pub scene: Scene,
    pub default_paper: PaperSpec,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub cover: CoverKind,
    pub pages: Vec<Page>,
    pub floating_embeds: Vec<Embed>,
    pub assets: Vec<ImageAsset>,
    pub assistant_pin: Option<AssistantPin>,
    pub bookmarks: Vec<DocumentBookmark>,
}

impl DocumentSnapshot {
    pub fn all_embeds(&self) -> impl Iterator<Item = &Embed> {
        self.scene.embeds.iter().chain(self.pages.iter().flat_map(|p| &p.scene.embeds)).chain(&self.floating_embeds)
    }

    pub fn scenes_mut(&mut self) -> impl Iterator<Item = (u64, &mut Scene)> {
        std::iter::once((0, &mut self.scene)).chain(self.pages.iter_mut().map(|p| (p.id, &mut p.scene)))
    }
}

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

pub struct Document {
    pub space: Space,
    pub infinite_zoom: bool,
    pub assets: Vec<ImageAsset>,
    pub floating_embeds: Vec<Embed>,
    pub assistant_pin: Option<AssistantPin>,
    pub bookmarks: Vec<DocumentBookmark>,
}

impl Default for Document {
    fn default() -> Self {
        Self {
            space: Space::Infinite { scene: Scene::default(), paper: PaperSpec::default() },
            infinite_zoom: true,
            assets: Vec::new(),
            floating_embeds: Vec::new(),
            assistant_pin: None,
            bookmarks: Vec::new(),
        }
    }
}
