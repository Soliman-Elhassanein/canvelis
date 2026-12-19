//! Canvas setup and the page stack: new canvases, pages, paper, cover and infinite zoom.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use canvas_model::asset::{validate_image_params, ImageMime, MAX_IMAGE_ASSET_BYTES};
use canvas_model::coords::{cell_scale, normalize_scale_to_camera, Camera, CanvasPos};
use canvas_model::document::{DocumentBookmark, Page, Space};
use canvas_model::embed::MAX_EMBEDS;
use canvas_model::paper::{
    validate_paper, CoverKind, PaperPattern, PaperSpec, SpaceKind, MAX_BUILT_IN_COVER_DESIGN, MAX_CUSTOM_MARGIN_MM,
    MAX_CUSTOM_SPACING_MM, MAX_PAGES, MAX_PAGE_MM, MIN_CUSTOM_MARGIN_MM, MIN_CUSTOM_SPACING_MM, MIN_PAGE_MM,
    PX_PER_MM,
};
use canvas_model::scene::Scene;

use crate::history::UndoAction;
use crate::images::IntakeItem;
use crate::session::{move_slot, page_rects_for, SceneEvent, Session};

/// A cover choice as the user made it, before it is checked.
#[derive(Clone, Debug, PartialEq)]
pub struct CoverRequest {
    pub has_cover: bool,
    pub built_in_design: Option<u8>,
    pub show_title: bool,
    pub image_asset_id: Option<u32>,
    pub pdf_page_index: Option<u32>,
}

impl CoverRequest {
    pub fn kind(&self) -> Result<CoverKind, String> {
        if !self.has_cover {
            return Ok(CoverKind::None);
        }
        let populated = usize::from(self.built_in_design.is_some())
            + usize::from(self.image_asset_id.is_some())
            + usize::from(self.pdf_page_index.is_some());
        if populated != 1 {
            return Err("Choose exactly one cover source".to_string());
        }
        if let Some(design_id) = self.built_in_design {
            if design_id > MAX_BUILT_IN_COVER_DESIGN {
                return Err("Cover design is out of range".to_string());
            }
            return Ok(CoverKind::BuiltIn { design_id, show_title: self.show_title });
        }
        if let Some(asset_id) = self.image_asset_id {
            if asset_id == 0 {
                return Err("Cover image asset is missing".to_string());
            }
            return Ok(CoverKind::Image { asset_id });
        }
        if let Some(page_index) = self.pdf_page_index {
            return Ok(CoverKind::PdfPage { page_index });
        }
        Ok(CoverKind::None)
    }
}

#[derive(Clone, Debug)]
pub struct ImageAssetIn {
    pub id: u32,
    pub mime_is_jpeg: bool,
    pub width_px: u32,
    pub height_px: u32,
    pub bytes: Vec<u8>,
}

/// A new canvas as the user set it up; asset ids in the paper and cover refer to `assets`.
#[derive(Clone, Debug)]
pub struct CanvasConfig {
    pub space_kind: SpaceKind,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub infinite_zoom: bool,
    pub default_paper: PaperSpec,
    pub cover: CoverRequest,
    pub assets: Vec<ImageAssetIn>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SpaceInfo {
    pub space_kind: SpaceKind,
    pub infinite_zoom: bool,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub page_count: u32,
    pub active_page_index: u32,
    pub default_paper: PaperSpec,
    pub cover: CoverKind,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PageSummary {
    pub page_id: u64,
    pub page_number: u32,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpec,
}

fn sanitize_paper_against_assets(
    mut spec: PaperSpec,
    space_kind: SpaceKind,
    asset_map: &HashMap<u32, u32>,
    valid_assets: &HashSet<u32>,
) -> PaperSpec {
    spec.spacing_mm = if spec.spacing_mm.is_finite() {
        spec.spacing_mm.clamp(MIN_CUSTOM_SPACING_MM, MAX_CUSTOM_SPACING_MM)
    } else {
        8.0
    };
    spec.margin_mm = if spec.margin_mm.is_finite() {
        spec.margin_mm.clamp(MIN_CUSTOM_MARGIN_MM, MAX_CUSTOM_MARGIN_MM)
    } else {
        25.0
    };
    if spec.pattern == PaperPattern::CustomPattern
        && !matches!(spec.base_pattern, PaperPattern::Lined | PaperPattern::Grid | PaperPattern::Dotted)
    {
        spec.base_pattern = PaperPattern::Lined;
    }
    if spec.pattern == PaperPattern::CustomImage {
        spec.image_asset_id = spec.image_asset_id.and_then(|id| asset_map.get(&id).copied());
    } else {
        spec.image_asset_id = None;
    }
    if validate_paper(&spec, space_kind, valid_assets).is_err() {
        PaperSpec { paper_color: spec.paper_color, ..PaperSpec::default() }
    } else {
        spec
    }
}

impl Session {
    pub fn load_scene(&mut self, seed: u64, strokes: u32) {
        let mut scene = Scene::default();
        scene.load_scene(seed, strokes);
        self.view.camera = Camera::default();
        self.replace_space(Space::Infinite { scene, paper: PaperSpec::default() });
        self.document.infinite_zoom = true;
        self.canvas_generation = self.canvas_generation.wrapping_add(1);
        self.next_embed_id = 1;
        self.document.floating_embeds.clear();
        self.interaction.floating_drag = None;
        self.missing_asset_ids.clear();
        self.document.assets.clear();
        self.next_asset_id = 1;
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
        self.document.bookmarks.clear();
        self.view.view_history.clear();
        self.view.framed_embed_view = None;
        self.view.minimap_frozen = None;
        self.bump_nav();
        self.publish();
    }

    pub fn new_configured_canvas(&mut self, config: CanvasConfig) {
        self.view.camera = Camera::default();
        self.canvas_generation = self.canvas_generation.wrapping_add(1);
        self.next_embed_id = 1;
        self.document.floating_embeds.clear();
        self.interaction.floating_drag = None;
        self.missing_asset_ids.clear();
        self.document.assets.clear();
        self.next_asset_id = 1;
        self.replace_space(Space::Infinite { scene: Scene::default(), paper: PaperSpec::default() });
        let mut asset_map = HashMap::new();
        for item in config.assets {
            if let Ok(assigned) =
                self.register_image_asset(item.bytes, item.width_px, item.height_px, item.mime_is_jpeg)
            {
                asset_map.insert(item.id, assigned);
            }
        }
        let valid_assets = self.asset_id_set();
        let default_paper = sanitize_paper_against_assets(
            config.default_paper,
            config.space_kind,
            &asset_map,
            &valid_assets,
        );
        let w_mm = if config.page_width_mm.is_finite() {
            config.page_width_mm.clamp(MIN_PAGE_MM, MAX_PAGE_MM)
        } else {
            210.0
        };
        let h_mm = if config.page_height_mm.is_finite() {
            config.page_height_mm.clamp(MIN_PAGE_MM, MAX_PAGE_MM)
        } else {
            297.0
        };
        let cover = if config.space_kind == SpaceKind::Pages {
            let remapped = CoverRequest {
                image_asset_id: config
                    .cover
                    .image_asset_id
                    .and_then(|id| asset_map.get(&id).copied()),
                ..config.cover
            };
            remapped.kind().unwrap_or(CoverKind::None)
        } else {
            CoverKind::None
        };

        self.document.infinite_zoom = if config.space_kind == SpaceKind::Pages {
            false
        } else {
            config.infinite_zoom
        };
        self.view.active_page_idx = 0;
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
        self.document.bookmarks.clear();
        self.view.view_history.clear();
        self.view.framed_embed_view = None;
        self.view.minimap_frozen = None;

        match config.space_kind {
            SpaceKind::Infinite => {
                self.replace_space(Space::Infinite { scene: Scene::default(), paper: default_paper });
                self.view.needs_initial_fit = false;
            }
            SpaceKind::Pages => {
                let first_page = Page {
                    id: 1,
                    width_mm: w_mm,
                    height_mm: h_mm,
                    paper: default_paper.clone(),
                    scene: Scene::default(),
                };
                self.replace_space(Space::Pages {
                    page_width_mm: w_mm,
                    page_height_mm: h_mm,
                    default_paper,
                    cover,
                    pages: vec![first_page],
                    next_page_id: 2,
                });
                self.view.camera = Camera {
                    pos: CanvasPos::default().shifted([0.0, (h_mm * PX_PER_MM) / 2.0]),
                    view_level: 0,
                    zoom: 1.0,
                };
                self.view.needs_initial_fit = true;
                if self.view.viewport[0] > 0.0 && self.view.viewport[1] > 0.0 {
                    self.frame_page_internal(0, 1, false);
                    self.view.needs_initial_fit = false;
                }
            }
        }
        self.bump_nav();
        self.publish();
    }

    pub fn canvas_space_info(&self) -> SpaceInfo {
        match &self.document.space {
            Space::Infinite { paper, .. } => SpaceInfo {
                space_kind: SpaceKind::Infinite,
                infinite_zoom: self.document.infinite_zoom,
                page_width_mm: 210.0,
                page_height_mm: 297.0,
                page_count: 0,
                active_page_index: 0,
                default_paper: paper.clone(),
                cover: CoverKind::None,
            },
            Space::Pages {
                page_width_mm,
                page_height_mm,
                default_paper,
                cover,
                pages,
                ..
            } => SpaceInfo {
                space_kind: SpaceKind::Pages,
                infinite_zoom: self.document.infinite_zoom,
                page_width_mm: *page_width_mm,
                page_height_mm: *page_height_mm,
                page_count: pages.len() as u32,
                active_page_index: self.view.active_page_idx.min(pages.len().saturating_sub(1)) as u32,
                default_paper: pages
                    .get(self.view.active_page_idx)
                    .map_or_else(|| default_paper.clone(), |p| p.paper.clone()),
                cover: *cover,
            },
        }
    }

    pub fn list_pages(&self) -> Vec<PageSummary> {
        let Space::Pages { pages, .. } = &self.document.space else { return Vec::new(); };
        pages
            .iter()
            .enumerate()
            .map(|(i, p)| PageSummary {
                page_id: p.id,
                page_number: (i + 1) as u32,
                width_mm: p.width_mm,
                height_mm: p.height_mm,
                paper: p.paper.clone(),
            })
            .collect()
    }

    pub fn register_image_asset(
        &mut self,
        bytes: Vec<u8>,
        width_px: u32,
        height_px: u32,
        mime_is_jpeg: bool,
    ) -> Result<u32, String> {
        let mime = if mime_is_jpeg { ImageMime::Jpeg } else { ImageMime::Png };
        validate_image_params(&bytes, width_px, height_px, mime)?;
        if bytes.len() > MAX_IMAGE_ASSET_BYTES {
            return Err("Images must be at most 4 MiB".into());
        }
        self.register_asset_internal(&IntakeItem {
            sha256: canvas_model::asset::sha256(&bytes), bytes: bytes.into(), width_px, height_px, mime, name: String::new(),
        }, true)
    }

    pub fn image_asset_bytes(&self, asset_id: u32) -> Option<Vec<u8>> {
        self.document.assets.iter().find(|a| a.id == asset_id).map(|a| a.bytes.to_vec())
    }

    pub fn set_infinite_zoom(&mut self, enable: bool) -> Option<String> {
        if enable {
            if self.space_kind() == SpaceKind::Pages {
                return Some("Pages canvases use limited zoom (1/10× to 16×).".to_string());
            }
            if !self.document.infinite_zoom {
                self.document.infinite_zoom = true;
                self.bump_nav();
                self.publish();
            }
            return None;
        }
        if !self.document.infinite_zoom {
            return None;
        }
        let (min_mag, _) = self.normal_zoom_bounds();
        let blocked = match &self.document.space {
            Space::Infinite { scene, .. } => scene.has_ink_beyond_normal_zoom(None, min_mag),
            Space::Pages { pages, .. } => pages.iter().any(|page| {
                page.scene.has_ink_beyond_normal_zoom(
                    Some([page.width_mm * PX_PER_MM, page.height_mm * PX_PER_MM]),
                    min_mag,
                )
            }),
        };
        if blocked {
            return Some(
                "Some strokes were drawn beyond normal zoom (1/10× to 16×) and would become unreachable. Erase or remove those strokes before turning Infinite zoom off."
                    .to_string(),
            );
        }
        self.document.infinite_zoom = false;
        self.clamp_camera_to_normal_zoom();
        self.bump_nav();
        self.publish();
        None
    }

    pub fn set_paper(&mut self, spec: PaperSpec, all_pages: bool) -> Option<String> {
        if !self.idle() {
            return Some("Finish the active stroke first".to_string());
        }
        if let Some(asset) = self.document.assets.iter().find(|a| Some(a.id) == spec.image_asset_id) {
            if let Err(err) = self.check_paper_asset(Some(asset.id), asset.bytes.len()) { return Some(err); }
        }
        let valid_assets = self.asset_id_set();
        if let Err(err) = validate_paper(&spec, self.space_kind(), &valid_assets) {
            return Some(err);
        }
        match &mut self.document.space {
            Space::Infinite { paper, .. } => {
                if *paper == spec {
                    return None;
                }
                let prev = paper.clone();
                *paper = spec.clone();
                self.scene_events.push(SceneEvent::PaperChanged(0));
                self.record_action(UndoAction::Paper {
                    edits: vec![(0, prev, spec)],
                    default_change: None,
                });
            }
            Space::Pages { default_paper, pages, .. } => {
                let mut edits = Vec::new();
                if all_pages {
                    for page in pages.iter_mut() {
                        if page.paper != spec {
                            edits.push((page.id, page.paper.clone(), spec.clone()));
                            page.paper = spec.clone();
                            self.scene_events.push(SceneEvent::PaperChanged(page.id));
                        }
                    }
                    let def_change = if *default_paper != spec {
                        let old = default_paper.clone();
                        *default_paper = spec.clone();
                        Some((old, spec))
                    } else {
                        None
                    };
                    if edits.is_empty() && def_change.is_none() {
                        return None;
                    }
                    self.record_action(UndoAction::Paper { edits, default_change: def_change });
                } else {
                    let idx = self.view.active_page_idx.min(pages.len().saturating_sub(1));
                    let page = &mut pages[idx];
                    if page.paper == spec {
                        return None;
                    }
                    let prev = page.paper.clone();
                    page.paper = spec.clone();
                    self.scene_events.push(SceneEvent::PaperChanged(page.id));
                    edits.push((page.id, prev, spec));
                    self.record_action(UndoAction::Paper { edits, default_change: None });
                }
            }
        }
        None
    }

    pub fn set_cover(&mut self, cover: CoverRequest) -> Option<String> {
        if !self.idle() {
            return Some("Finish the active stroke first".to_string());
        }
        let kind = match cover.kind() {
            Ok(k) => k,
            Err(e) => return Some(e),
        };
        if let CoverKind::Image { asset_id } = kind {
            let Some(asset) = self.document.assets.iter().find(|a| a.id == asset_id) else {
                return Some("Selected cover image is missing".to_string());
            };
            if let Err(err) = self.check_paper_asset(Some(asset_id), asset.bytes.len()) { return Some(err); }
        }
        let Space::Pages { cover, .. } = &mut self.document.space else {
            return Some("Covers are available on Pages canvases only".to_string());
        };
        *cover = kind;
        self.bump_nav();
        self.publish();
        None
    }

    pub fn add_page(&mut self, after_active: bool) -> u32 {
        if !self.idle() {
            return self.view.active_page_idx as u32;
        }
        self.clear_selection();
        let Space::Pages {
            page_width_mm,
            page_height_mm,
            default_paper,
            pages,
            next_page_id,
            ..
        } = &mut self.document.space
        else {
            return 0;
        };
        if pages.len() >= MAX_PAGES {
            return self.view.active_page_idx.min(pages.len().saturating_sub(1)) as u32;
        }
        let cur_idx = self.view.active_page_idx.min(pages.len() - 1);
        let insert_idx = if after_active { cur_idx + 1 } else { pages.len() };
        let paper = pages
            .get(cur_idx)
            .map_or_else(|| default_paper.clone(), |p| p.paper.clone());
        let id = *next_page_id;
        *next_page_id = id.wrapping_add(1).max(1);
        pages.insert(
            insert_idx,
            Page {
                id,
                width_mm: *page_width_mm,
                height_mm: *page_height_mm,
                paper,
                scene: Scene::default(),
            },
        );
        self.record_action(UndoAction::PageInserted {
            index: insert_idx,
            slot: None,
            removed_bookmarks: Vec::new(),
        });
        self.view.active_page_idx = insert_idx;
        self.frame_page_internal(insert_idx, 0, true);
        insert_idx as u32
    }

    pub fn duplicate_page(&mut self, index: u32) -> bool {
        if !self.idle() {
            return false;
        }
        self.clear_selection();
        let Space::Pages { pages, next_page_id, .. } = &mut self.document.space else { return false; };
        let idx = index as usize;
        if idx >= pages.len() || pages.len() >= MAX_PAGES {
            return false;
        }
        let count = pages[idx].scene.embeds.len();
        if self.document.floating_embeds.len() + pages.iter().map(|p| p.scene.embeds.len()).sum::<usize>() + count > MAX_EMBEDS
            || self.next_embed_id + count as u64 > u64::from(u32::MAX) + 1
        {
            return false;
        }
        let mut cloned_scene = pages[idx].scene.reloaded();
        for e in &mut cloned_scene.embeds {
            e.id = self.next_embed_id as u32;
            self.next_embed_id += 1;
        }
        let id = *next_page_id;
        *next_page_id = id.wrapping_add(1).max(1);
        let cloned = Page {
            id,
            width_mm: pages[idx].width_mm,
            height_mm: pages[idx].height_mm,
            paper: pages[idx].paper.clone(),
            scene: cloned_scene,
        };
        let insert_idx = idx + 1;
        pages.insert(insert_idx, cloned);
        self.record_action(UndoAction::PageInserted {
            index: insert_idx,
            slot: None,
            removed_bookmarks: Vec::new(),
        });
        self.view.active_page_idx = insert_idx;
        self.frame_page_internal(insert_idx, 0, true);
        true
    }

    pub fn move_page(&mut self, from_index: u32, to_index: u32) -> bool {
        if !self.idle() {
            return false;
        }
        self.clear_selection();
        let Space::Pages { pages, .. } = &mut self.document.space else { return false; };
        let from = from_index as usize;
        let to = to_index as usize;
        if from >= pages.len() || to >= pages.len() || from == to {
            return false;
        }
        move_slot(pages, from, to);
        self.record_action(UndoAction::PageMoved { from, to });
        self.view.active_page_idx = to;
        self.frame_page_internal(to, 0, false);
        true
    }

    pub fn delete_page(&mut self, index: u32) -> Option<String> {
        if !self.idle() {
            return Some("Finish the active stroke first".to_string());
        }
        self.clear_selection();
        let (removed, new_len) = {
            let Space::Pages { pages, .. } = &mut self.document.space else {
                return Some("Infinite space has no pages to delete".to_string());
            };
            if pages.len() <= 1 {
                return Some("A canvas must keep at least one page".to_string());
            }
            let idx = index as usize;
            if idx >= pages.len() {
                return Some("Page not found".to_string());
            }
            let removed = pages.remove(idx);
            (removed, pages.len())
        };
        self.scene_events.push(SceneEvent::PageRemoved(removed.id));
        let idx = index as usize;
        let removed_bookmarks = self.remove_bookmarks_for_page(removed.id);
        self.record_action(UndoAction::PageDeleted {
            index: idx,
            slot: Some(removed),
            removed_bookmarks,
        });
        let target = idx.min(new_len - 1);
        self.view.active_page_idx = target;
        self.frame_page_internal(target, 0, false);
        None
    }

    pub(crate) fn remove_bookmarks_for_page(&mut self, page_id: u64) -> Vec<(usize, DocumentBookmark)> {
        let mut removed = Vec::new();
        let mut i = 0;
        let mut orig_idx = 0;
        while i < self.document.bookmarks.len() {
            if self.document.bookmarks[i].page_id == page_id {
                removed.push((orig_idx, self.document.bookmarks.remove(i)));
            } else {
                i += 1;
            }
            orig_idx += 1;
        }
        removed
    }

    pub(crate) fn restore_bookmarks(&mut self, entries: &[(usize, DocumentBookmark)]) {
        for (idx, bookmark) in entries {
            let at = (*idx).min(self.document.bookmarks.len());
            self.document.bookmarks.insert(at, bookmark.clone());
        }
    }

    pub fn jump_to_page(&mut self, index: u32, fit_mode: u8) -> bool {
        if self.interaction.selecting.is_some() {
            return false;
        }
        let Space::Pages { pages, .. } = &self.document.space else { return false; };
        let idx = index as usize;
        if idx >= pages.len() {
            return false;
        }
        self.view.needs_initial_fit = false;
        self.view.active_page_idx = idx;
        self.frame_page_internal(idx, fit_mode, true);
        true
    }

    pub(crate) fn frame_page_internal(&mut self, index: usize, fit_mode: u8, push_history: bool) {
        let Space::Pages { pages, .. } = &self.document.space else { return; };
        let Some(&rect) = page_rects_for(pages).get(index) else { return; };
        let vw = self.view.viewport[0].max(1.0);
        let vh = self.view.viewport[1].max(1.0);
        let page_w = (rect[2] - rect[0]).max(1.0);
        let page_h = (rect[3] - rect[1]).max(1.0);

        let cur_mag = cell_scale(0, self.view.camera.view_level, self.view.camera.zoom);
        let raw_scale = match fit_mode {
            1 => ((vw * 0.90) / page_w).min((vh * 0.90) / page_h),
            2 => (vw * 0.94) / page_w,
            _ => cur_mag,
        };
        let scale = if !self.document.infinite_zoom {
            let (min_mag, max_mag) = self.normal_zoom_bounds();
            raw_scale.clamp(min_mag, max_mag)
        } else {
            raw_scale.max(1e-12)
        };
        let cy = if page_h * scale <= vh || fit_mode == 1 {
            (rect[1] + rect[3]) / 2.0
        } else {
            (rect[1] + (vh / 2.0 - 24.0) / scale).min((rect[1] + rect[3]) / 2.0)
        };
        let target = normalize_scale_to_camera([0.0, cy], &CanvasPos::default(), 0, scale);
        if target != self.view.camera {
            if push_history {
                self.push_view_history();
            }
            self.view.camera = target;
        }
        self.view.active_page_idx = index;
        self.bump_nav();
    }
}
