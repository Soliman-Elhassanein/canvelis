use std::collections::HashSet;
use std::sync::Arc;

use canvas_model::asset::{ImageAsset, MAX_IMAGE_ASSETS, MAX_TOTAL_ASSET_BYTES};
use canvas_model::coords::{cell_scale, normalize_scale_to_camera, Camera, CanvasPos, NORMAL_MAX_MAG, NORMAL_MIN_MAG};
use canvas_model::document::{Document, DocumentRevision, DocumentSnapshot, Page, Space};
use canvas_model::embed::{Embed, EmbedContent, EmbedPlace};
use canvas_model::interaction::{DragState, InteractionSnapshot, LiveStroke};
use canvas_model::paper::{page_camera_for, page_rects, CoverKind, PaperSpec, SpaceKind, PX_PER_MM};
use canvas_model::scene::{Change, Scene};
use canvas_model::stroke::{Stroke, StrokeStyle, DEFAULT_HIGHLIGHTER_COLOR, HIGHLIGHTER_WIDTH_PX, PEN_WIDTH_PX};
use canvas_model::view::ViewState;

use crate::history::UndoAction;
use crate::images::IntakeItem;
use crate::input::Erasing;
use crate::navigation::{MinimapInkCache, MinimapSnapshot};
use crate::selection::{corners, Clip, Selecting};
use crate::{SelectMode, Tool};

const PAGES_MAX_MARGIN_FRAC: f64 = 0.20;
const PAGES_MIN_MARGIN_FRAC: f64 = 0.03;

pub fn pages_margin_fraction(scale: f64, min_mag: f64, max_mag: f64) -> f64 {
    if !scale.is_finite() || scale <= 0.0 || max_mag <= min_mag {
        return PAGES_MAX_MARGIN_FRAC;
    }
    let t = ((scale.ln() - min_mag.ln()) / (max_mag.ln() - min_mag.ln())).clamp(0.0, 1.0);
    PAGES_MAX_MARGIN_FRAC + (PAGES_MIN_MARGIN_FRAC - PAGES_MAX_MARGIN_FRAC) * t
}

/// What a session tells the frame path about scenes it must forget or repaint. The frame path takes
/// them with `Session::take_scene_events` before it reads its caches.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SceneEvent {
    /// The whole document was replaced; page ids may repeat in the new one.
    Replaced,
    PageRemoved(u64),
    PaperChanged(u64),
}

/// Camera and viewport, the view history and the minimap's state.
pub struct View {
    pub camera: Camera,
    pub viewport: [f64; 2],
    pub view_history: Vec<(Camera, bool)>,
    pub framed_embed_view: Option<Camera>,
    pub minimap_frozen: Option<(CanvasPos, i64, f64, [f64; 4])>,
    pub nav_rev: u64,
    pub minimap_content_rev: u64,
    pub minimap_ink_rev: u64,
    pub minimap_cache: Option<(u64, [u64; 3], MinimapSnapshot)>,
    pub minimap_ink_cache: Option<MinimapInkCache>,
    pub active_page_idx: usize,
    pub needs_initial_fit: bool,
}

/// The tool and the settings that shape the next stroke.
pub struct Tools {
    pub tool: Tool,
    /// The pen and the highlighter: color, then width in screen pixels when a stroke starts.
    pub pen: (u32, f32),
    pub highlighter: (u32, f32),
    pub smoothing: usize,
    pub prediction: bool,
    pub select_mode: SelectMode,
}

/// The gesture in progress and the selection.
pub struct Interaction {
    pub active: Option<(u64, Stroke)>,
    pub active_page_id: u64,
    pub erasing: Option<Erasing>,
    pub selecting: Option<Selecting>,
    pub selection: Arc<[(usize, usize)]>,
    pub selected_embeds: Vec<u32>,
    pub selection_page_id: u64,
    /// The floating embed being dragged and its place when the drag began.
    pub floating_drag: Option<(u32, EmbedPlace)>,
    pub(crate) drags: u64,
}

pub struct History {
    pub undo: Vec<UndoAction>,
    pub redo: Vec<UndoAction>,
    /// The last edit was a restyle that a merging restyle may extend.
    pub restyled: bool,
}

/// One open canvas and everything the user does to it. Every change to `document` ends in
/// `publish`, so `snapshot` is the committed document at its latest revision.
pub struct Session {
    pub document: Document,
    pub view: View,
    pub tools: Tools,
    pub interaction: Interaction,
    pub history: History,
    pub clipboard: Vec<Clip>,
    pub(crate) canvas_generation: u64,
    pub(crate) next_embed_id: u64,
    pub(crate) missing_asset_ids: HashSet<u32>,
    pub(crate) next_asset_id: u32,
    published: Arc<DocumentSnapshot>,
    pub(crate) scene_events: Vec<SceneEvent>,
    #[cfg(test)]
    pub(crate) publishes: u64,
}

impl Default for Session {
    fn default() -> Self {
        let mut session = Self {
            document: Document::default(),
            view: View {
                camera: Camera::default(),
                viewport: [0.0; 2],
                view_history: Vec::new(),
                framed_embed_view: None,
                minimap_frozen: None,
                nav_rev: 0,
                minimap_content_rev: 0,
                minimap_ink_rev: 0,
                minimap_cache: None,
                minimap_ink_cache: None,
                active_page_idx: 0,
                needs_initial_fit: false,
            },
            tools: Tools {
                tool: Tool::Draw,
                pen: (StrokeStyle::DEFAULT_PEN.color, PEN_WIDTH_PX),
                highlighter: (DEFAULT_HIGHLIGHTER_COLOR, HIGHLIGHTER_WIDTH_PX),
                smoothing: 0,
                prediction: false,
                select_mode: SelectMode::Lasso,
            },
            interaction: Interaction {
                active: None,
                active_page_id: 0,
                erasing: None,
                selecting: None,
                selection: Arc::default(),
                selected_embeds: Vec::new(),
                selection_page_id: 0,
                floating_drag: None,
                drags: 0,
            },
            history: History { undo: Vec::new(), redo: Vec::new(), restyled: false },
            clipboard: Vec::new(),
            canvas_generation: 0,
            next_embed_id: 1,
            missing_asset_ids: HashSet::new(),
            next_asset_id: 1,
            published: Arc::new(DocumentSnapshot {
                revision: DocumentRevision::next(),
                space_kind: SpaceKind::Infinite,
                infinite_zoom: true,
                scene: Scene::default(),
                default_paper: PaperSpec::default(),
                page_width_mm: 210.0,
                page_height_mm: 297.0,
                cover: CoverKind::None,
                pages: Vec::new(),
                floating_embeds: Vec::new(),
                assets: Vec::new(),
                bookmarks: Vec::new(),
            }),
            scene_events: Vec::new(),
            #[cfg(test)]
            publishes: 0,
        };
        session.publish();
        session
    }
}

pub(crate) fn page_rects_for(pages: &[Page]) -> Vec<[f64; 4]> {
    page_rects(pages.iter().map(|page| (page.width_mm, page.height_mm)))
}

pub(crate) fn move_slot<T>(vec: &mut Vec<T>, from: usize, to: usize) {
    let item = vec.remove(from);
    vec.insert(to, item);
}

pub(crate) fn embed_lists<'a>(space: &'a Space, floating: &'a [Embed]) -> impl Iterator<Item = (Option<u64>, &'a [Embed])> {
    let (infinite, pages) = match space {
        Space::Infinite { scene, .. } => (Some((Some(0_u64), scene.embeds.as_slice())), &[][..]),
        Space::Pages { pages, .. } => (None, pages.as_slice()),
    };
    infinite.into_iter().chain(pages.iter().map(|p| (Some(p.id), p.scene.embeds.as_slice())))
        .chain(std::iter::once((None, floating)))
}

pub(crate) fn collect_referenced_asset_ids(space: &Space, floating: &[Embed]) -> (HashSet<u32>, HashSet<u32>) {
    let mut ids = HashSet::new();
    match space {
        Space::Infinite { paper, .. } => {
            if let Some(id) = paper.image_asset_id {
                ids.insert(id);
            }
        }
        Space::Pages { default_paper, cover, pages, .. } => {
            if let Some(id) = default_paper.image_asset_id {
                ids.insert(id);
            }
            if let CoverKind::Image { asset_id } = cover {
                ids.insert(*asset_id);
            }
            for page in pages {
                if let Some(id) = page.paper.image_asset_id {
                    ids.insert(id);
                }
            }
        }
    }
    let images = embed_lists(space, floating).flat_map(|(_, list)| list).map(|e| {
        let EmbedContent::Image { asset_id } = e.content;
        asset_id
    }).collect();
    (ids, images)
}

impl Session {
    pub fn bump_nav(&mut self) {
        self.view.nav_rev = self.view.nav_rev.wrapping_add(1);
        self.view.minimap_content_rev = self.view.minimap_content_rev.wrapping_add(1);
        self.view.minimap_cache = None;
        self.view.minimap_ink_cache = None;
    }

    pub(crate) fn bump_camera_nav(&mut self) {
        self.view.nav_rev = self.view.nav_rev.wrapping_add(1);
        self.view.minimap_cache = None;
    }

    pub fn space_kind(&self) -> SpaceKind {
        match self.document.space {
            Space::Infinite { .. } => SpaceKind::Infinite,
            Space::Pages { .. } => SpaceKind::Pages,
        }
    }

    pub(crate) fn asset_id_set(&self) -> HashSet<u32> {
        self.document.assets.iter().map(|a| a.id).collect()
    }

    pub fn normal_zoom_bounds(&self) -> (f64, f64) {
        let min_mag = match &self.document.space {
            Space::Infinite { .. } => NORMAL_MIN_MAG,
            Space::Pages { page_width_mm, page_height_mm, pages, .. } => {
                let page = pages.get(self.view.active_page_idx);
                let w_px = page.map_or(*page_width_mm, |p| p.width_mm) * PX_PER_MM;
                let h_px = page.map_or(*page_height_mm, |p| p.height_mm) * PX_PER_MM;
                if self.view.viewport[0] > 0.0 && self.view.viewport[1] > 0.0 && w_px > 0.0 && h_px > 0.0 {
                    let fit_one = ((0.88 * self.view.viewport[0]) / w_px)
                        .min((0.88 * self.view.viewport[1]) / h_px)
                        .clamp(0.02, NORMAL_MIN_MAG);
                    NORMAL_MIN_MAG.min(fit_one)
                } else {
                    NORMAL_MIN_MAG
                }
            }
        };
        (min_mag, NORMAL_MAX_MAG)
    }

    pub(crate) fn clamp_pages_camera(&mut self) {
        if self.view.viewport[0] <= 0.0 || self.view.viewport[1] <= 0.0 {
            return;
        }
        let Space::Pages { pages, .. } = &self.document.space else { return; };
        if pages.is_empty() {
            return;
        }
        let rects = page_rects_for(pages);
        let scale = cell_scale(0, self.view.camera.view_level, self.view.camera.zoom);
        if !scale.is_finite() || scale <= 0.0 {
            return;
        }
        let vw = self.view.viewport[0];
        let vh = self.view.viewport[1];
        let max_half_w = rects.iter().map(|r| ((r[2] - r[0]) * 0.5).abs()).fold(0.0_f64, f64::max);
        let stack_top = rects.first().map_or(0.0, |r| r[1]);
        let stack_bottom = rects.last().map_or(0.0, |r| r[3]);
        let stack_center_y = (stack_top + stack_bottom) * 0.5;
        let stack_half_h = ((stack_bottom - stack_top) * 0.5).max(0.0);

        let cam = self.view.camera.pos.relative_to(&CanvasPos::default(), 0, 1.0);
        if !cam[0].is_finite() || !cam[1].is_finite() {
            return;
        }
        let (min_mag, max_mag) = self.normal_zoom_bounds();
        let margin_frac = pages_margin_fraction(scale, min_mag, max_mag);
        let margin_x = vw * margin_frac;
        let margin_y = vh * margin_frac;
        let max_x = (max_half_w - (vw * 0.5 - margin_x) / scale).max(0.0);
        let max_y = (stack_half_h - (vh * 0.5 - margin_y) / scale).max(0.0);
        let clamped_x = cam[0].clamp(-max_x, max_x);
        let clamped_y = cam[1].clamp(stack_center_y - max_y, stack_center_y + max_y);
        if (clamped_x - cam[0]).abs() > 1e-9 || (clamped_y - cam[1]).abs() > 1e-9 {
            self.view.camera = normalize_scale_to_camera([clamped_x, clamped_y], &CanvasPos::default(), 0, scale);
        }
    }

    pub(crate) fn clamp_camera_to_normal_zoom(&mut self) {
        let (min_mag, max_mag) = self.normal_zoom_bounds();
        let cur_mag = cell_scale(0, self.view.camera.view_level, self.view.camera.zoom);
        if !cur_mag.is_finite() || cur_mag <= 0.0 {
            self.view.camera = Camera::default();
            return;
        }
        let target_mag = cur_mag.clamp(min_mag, max_mag);
        if (target_mag - cur_mag).abs() > 1e-12 {
            let factor = target_mag / cur_mag;
            self.view.camera.zoom_at(
                self.view.viewport[0] / 2.0,
                self.view.viewport[1] / 2.0,
                factor,
                self.view.viewport[0],
                self.view.viewport[1],
            );
        }
    }

    pub(crate) fn check_paper_asset(&self, id: Option<u32>, len: usize) -> Result<(), String> {
        let (paper, _) = collect_referenced_asset_ids(&self.document.space, &self.document.floating_embeds);
        if len > canvas_model::asset::MAX_IMAGE_ASSET_BYTES {
            return Err("Images must be at most 4 MiB".into());
        }
        if id.is_some_and(|id| paper.contains(&id)) { return Ok(()); }
        if paper.len() >= MAX_IMAGE_ASSETS {
            return Err(format!("Maximum of {MAX_IMAGE_ASSETS} images reached"));
        }
        let total: usize = self.document.assets.iter().filter(|a| paper.contains(&a.id)).map(|a| a.bytes.len()).sum();
        if len > MAX_TOTAL_ASSET_BYTES.saturating_sub(total) {
            return Err("Total image size in this canvas is too large".into());
        }
        Ok(())
    }

    pub(crate) fn register_asset_internal(&mut self, item: &IntakeItem, paper: bool) -> Result<u32, String> {
        let mut matches = self.document.assets.iter().filter(|a| a.sha256 == item.sha256);
        let mut existing = matches.next();
        if matches.next().is_some() {
            let (papers, images) = collect_referenced_asset_ids(&self.document.space, &self.document.floating_embeds);
            let referenced = if paper { papers } else { images };
            existing = self.document.assets.iter().find(|a| a.sha256 == item.sha256 && referenced.contains(&a.id)).or(existing);
        }
        if paper {
            self.check_paper_asset(existing.map(|a| a.id), item.bytes.len())?;
        }
        if let Some(asset) = existing { return Ok(asset.id); }
        let id = self.allocate_asset_id();
        self.document.assets.push(ImageAsset {
            id, mime: item.mime, width_px: item.width_px, height_px: item.height_px,
            bytes: item.bytes.clone(), sha256: item.sha256,
        });
        Ok(id)
    }

    pub(crate) fn allocate_asset_id(&mut self) -> u32 {
        let mut id = self.next_asset_id;
        while self.document.assets.iter().any(|a| a.id == id) || self.missing_asset_ids.contains(&id)
        {
            id = id.wrapping_add(1).max(1);
        }
        self.next_asset_id = id.wrapping_add(1).max(1);
        id
    }

    pub fn infinite_scene(&self) -> &Scene {
        match &self.document.space {
            Space::Infinite { scene, .. } => scene,
            Space::Pages { .. } => panic!("expected Infinite space"),
        }
    }

    pub fn infinite_scene_mut(&mut self) -> &mut Scene {
        match &mut self.document.space {
            Space::Infinite { scene, .. } => scene,
            Space::Pages { .. } => panic!("expected Infinite space"),
        }
    }

    pub(crate) fn hit_page_at(&self, x: f64, y: f64) -> Option<(usize, u64, [f64; 4])> {
        let Space::Pages { pages, .. } = &self.document.space else { return None; };
        let rects = page_rects_for(pages);
        let origin_zero = CanvasPos::default();
        for (idx, (page, rect)) in pages.iter().zip(rects).enumerate() {
            let page_cam = page_camera_for(&self.view.camera, rect);
            let local = page_cam
                .screen_to_canvas(x, y, self.view.viewport[0], self.view.viewport[1])
                .relative_to(&origin_zero, 0, 1.0);
            let w_px = page.width_mm * PX_PER_MM;
            let h_px = page.height_mm * PX_PER_MM;
            if local[0].is_finite()
                && local[1].is_finite()
                && local[0] >= 0.0
                && local[0] <= w_px
                && local[1] >= 0.0
                && local[1] <= h_px
            {
                return Some((idx, page.id, rect));
            }
        }
        None
    }

    pub(crate) fn page_rect_by_id(&self, page_id: u64) -> Option<(usize, [f64; 4])> {
        let Space::Pages { pages, .. } = &self.document.space else { return None; };
        let rects = page_rects_for(pages);
        pages
            .iter()
            .zip(rects)
            .enumerate()
            .find(|(_, (p, _))| p.id == page_id)
            .map(|(idx, (_, rect))| (idx, rect))
    }

    pub fn page_camera_for_id(&self, page_id: u64) -> Option<Camera> {
        match &self.document.space {
            Space::Infinite { .. } => (page_id == 0).then(|| self.view.camera.clone()),
            Space::Pages { .. } => self
                .page_rect_by_id(page_id)
                .map(|(_, rect)| page_camera_for(&self.view.camera, rect)),
        }
    }

    /// Every document load or new canvas comes through here: page ids may repeat across
    /// documents, so the frame path drops every cached mesh.
    pub(crate) fn replace_space(&mut self, space: Space) {
        self.document.space = space;
        self.scene_events.clear();
        self.scene_events.push(SceneEvent::Replaced);
    }

    pub fn scene_by_id_mut(&mut self, page_id: u64) -> Option<&mut Scene> {
        match &mut self.document.space {
            Space::Infinite { scene, .. } => (page_id == 0).then_some(scene),
            Space::Pages { pages, .. } => pages.iter_mut().find(|p| p.id == page_id).map(|p| &mut p.scene),
        }
    }

    pub fn active_selection_context(&self) -> Option<(&Scene, Camera)> {
        match &self.document.space {
            Space::Infinite { scene, .. } => Some((scene, self.view.camera.clone())),
            Space::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                pages
                    .iter()
                    .zip(rects)
                    .find(|(p, _)| p.id == self.interaction.selection_page_id)
                    .map(|(p, rect)| (&p.scene, page_camera_for(&self.view.camera, rect)))
            }
        }
    }


    pub fn idle(&self) -> bool {
        self.interaction.active.is_none() && self.interaction.erasing.is_none() && self.interaction.selecting.is_none()
    }

    /// The committed document as a new snapshot. Live erase changes of a held gesture and the live
    /// rectangle of a dragged floating embed are left out, so a save during either keeps the
    /// document from before the gesture. Tiles and image bytes are shared with the live document.
    pub fn document_now(&self) -> DocumentSnapshot {
        self.document_with(true)
    }

    /// The document as frames show it: the published snapshot, or while an erase or a floating
    /// embed drag is held, the live document with that gesture's changes in it.
    pub fn live_snapshot(&self) -> Arc<DocumentSnapshot> {
        if self.interaction.erasing.is_none() && self.interaction.floating_drag.is_none() {
            return self.snapshot();
        }
        Arc::new(self.document_with(false))
    }

    fn document_with(&self, committed: bool) -> DocumentSnapshot {
        let pending = |page_id: u64, scene: &Scene| {
            let mut scene = scene.clone();
            if let Some(erasing) = self.interaction.erasing.as_ref().filter(|_| committed) {
                let changes: Vec<Change> =
                    erasing.changes.iter().filter(|(pid, _)| *pid == page_id).map(|(_, ch)| ch.clone()).collect();
                scene.apply_all(&changes, false);
            }
            scene
        };
        let (mut referenced, images) = collect_referenced_asset_ids(&self.document.space, &self.document.floating_embeds);
        referenced.extend(images);
        let assets: Vec<ImageAsset> = self.document.assets.iter().filter(|a| referenced.contains(&a.id)).cloned().collect();
        let (space_kind, scene, default_paper, page_width_mm, page_height_mm, cover, pages) = match &self.document.space {
            Space::Infinite { scene, paper } => {
                (SpaceKind::Infinite, pending(0, scene), paper.clone(), 210.0, 297.0, CoverKind::None, Vec::new())
            }
            Space::Pages { page_width_mm, page_height_mm, default_paper, cover, pages, .. } => {
                let pages = pages.iter().map(|p| Page {
                    id: p.id,
                    width_mm: p.width_mm,
                    height_mm: p.height_mm,
                    paper: p.paper.clone(),
                    scene: pending(p.id, &p.scene),
                }).collect();
                (SpaceKind::Pages, Scene::default(), default_paper.clone(), *page_width_mm, *page_height_mm, *cover, pages)
            }
        };
        let mut floating_embeds = self.document.floating_embeds.clone();
        if let Some((id, start)) = self.interaction.floating_drag.as_ref().filter(|_| committed) {
            if let Some(embed) = floating_embeds.iter_mut().find(|e| e.id == *id) {
                embed.place = start.clone();
            }
        }
        DocumentSnapshot {
            revision: DocumentRevision::next(),
            space_kind,
            infinite_zoom: self.document.infinite_zoom,
            scene,
            default_paper,
            page_width_mm,
            page_height_mm,
            cover,
            pages,
            floating_embeds,
            assets,
            bookmarks: self.document.bookmarks.clone(),
        }
    }

    /// Publishes the document after a change: one new revision, shared by every reader until the
    /// next change. Commands publish for themselves; code that edits `document` directly calls it.
    pub fn publish(&mut self) {
        self.published = Arc::new(self.document_now());
        #[cfg(test)]
        {
            self.publishes += 1;
        }
    }

    /// The committed document at its latest revision. Cloning it is one reference count.
    pub fn snapshot(&self) -> Arc<DocumentSnapshot> {
        Arc::clone(&self.published)
    }

    pub fn view(&self) -> ViewState {
        ViewState {
            camera: self.view.camera.clone(),
            viewport: self.view.viewport,
            nav_rev: self.view.nav_rev,
            space_kind: self.space_kind(),
            infinite_zoom: self.document.infinite_zoom,
            active_page: self.view.active_page_idx,
        }
    }

    pub fn interaction(&self) -> InteractionSnapshot {
        let (lasso, drag) = match &self.interaction.selecting {
            Some(Selecting::Lasso { points, .. }) => {
                let rectangle = self.tools.select_mode == SelectMode::Rectangle && points.len() > 1;
                (if rectangle { corners(points[0], points[points.len() - 1]).to_vec() } else { points.clone() }, None)
            }
            Some(Selecting::Drag { serial, kind, pivot, start, now, size, .. }) => {
                let (scale, angle, moved) = Self::drag_amount(*kind, *pivot, *start, *now, *size);
                (Vec::new(), Some(DragState { id: *serial, pivot: *pivot, scale, angle, moved }))
            }
            None => (Vec::new(), None),
        };
        let hidden = if drag.is_some() { Arc::clone(&self.interaction.selection) } else { Arc::default() };
        InteractionSnapshot {
            live: self.interaction.active.as_ref().map(|(_, stroke)| LiveStroke {
                stroke: stroke.clone(),
                page: self.interaction.active_page_id,
                prediction: self.tools.prediction,
            }),
            lasso,
            selection: Arc::clone(&self.interaction.selection),
            selected_embeds: self.interaction.selected_embeds.clone(),
            selection_page: self.interaction.selection_page_id,
            selection_box: self.selection_box().map(|(b, _)| b),
            drag,
            hidden,
        }
    }

    /// Makes the page nearest the middle of the screen the active one. Each frame of a paged canvas
    /// calls it, so page commands act on the page the user looks at.
    pub fn track_active_page(&mut self) {
        let Space::Pages { pages, .. } = &self.document.space else { return; };
        let [width, height] = self.view.viewport;
        let cam = &self.view.camera;
        let scale_0 = cell_scale(0, cam.view_level, cam.zoom);
        let origin_zero = CanvasPos::default();
        let center_y = height / 2.0;
        let mut closest = self.view.active_page_idx.min(pages.len().saturating_sub(1));
        let mut best_dist = f64::INFINITY;
        for (idx, (page, rect)) in pages.iter().zip(page_rects_for(pages)).enumerate() {
            let top = cam.canvas_to_screen(&origin_zero.shifted([rect[0], rect[1]]), width, height)[1];
            let bottom = top + (rect[3] - rect[1]) * scale_0;
            let dist = if top.is_finite() && bottom.is_finite() {
                if center_y < top {
                    top - center_y
                } else if center_y > bottom {
                    center_y - bottom
                } else {
                    0.0
                }
            } else {
                let middle = page_camera_for(cam, rect)
                    .screen_to_canvas(width / 2.0, center_y, width, height)
                    .relative_to(&origin_zero, 0, 1.0);
                if middle[1].is_finite() && middle[1] >= 0.0 && middle[1] <= page.height_mm * PX_PER_MM { 0.0 } else { f64::MAX }
            };
            if dist < best_dist {
                best_dist = dist;
                closest = idx;
            }
        }
        self.view.active_page_idx = closest;
    }

    /// Scene changes the frame path has not seen yet, oldest first.
    pub fn take_scene_events(&mut self) -> Vec<SceneEvent> {
        std::mem::take(&mut self.scene_events)
    }

    /// Replaces the canvas with a decoded document. History starts blank.
    pub fn load(&mut self, camera: Camera, document: DocumentSnapshot) {
        self.view.camera = camera;
        self.document.infinite_zoom = if document.space_kind == SpaceKind::Pages {
            false
        } else {
            document.infinite_zoom
        };
        self.canvas_generation = self.canvas_generation.wrapping_add(1);
        self.next_embed_id = document.all_embeds().map(|e| u64::from(e.id)).max().unwrap_or(0) + 1;
        self.missing_asset_ids = document.all_embeds().filter(|e| e.damaged).map(|e| {
            let EmbedContent::Image { asset_id } = e.content;
            asset_id
        }).collect();
        self.document.floating_embeds = document.floating_embeds;
        self.interaction.floating_drag = None;
        self.next_asset_id = document.assets.iter().map(|a| a.id).max().unwrap_or(0).saturating_add(1).max(1);
        self.document.assets = document.assets;
        self.view.active_page_idx = 0;
        self.view.needs_initial_fit = false;
        self.interaction.active = None;
        self.interaction.active_page_id = 0;
        self.interaction.erasing = None;
        self.interaction.selection = Arc::default();
        self.interaction.selected_embeds.clear();
        self.interaction.selection_page_id = 0;
        self.interaction.selecting = None;
        self.history.restyled = false;
        self.history.undo.clear();
        self.history.redo.clear();
        self.document.bookmarks = document.bookmarks;
        self.view.view_history.clear();
        self.view.framed_embed_view = None;
        self.view.minimap_frozen = None;

        match document.space_kind {
            SpaceKind::Infinite => {
                self.replace_space(Space::Infinite { scene: document.scene, paper: document.default_paper });
            }
            SpaceKind::Pages => {
                let max_page_id = document.pages.iter().map(|p| p.id).max().unwrap_or(0);
                self.replace_space(Space::Pages {
                    page_width_mm: document.page_width_mm,
                    page_height_mm: document.page_height_mm,
                    default_paper: document.default_paper,
                    cover: document.cover,
                    pages: document.pages,
                    next_page_id: max_page_id.saturating_add(1).max(1),
                });
                if self.view.viewport[0] > 0.0 && self.view.viewport[1] > 0.0 {
                    self.clamp_camera_to_normal_zoom();
                    self.clamp_pages_camera();
                }
            }
        }
        self.bump_nav();
        self.publish();
    }

}
