//! Navigation: pan and zoom, home and fit, view history, the minimap, bookmarks and the zoom
//! readout.

use canvas_model::coords::{cell_scale, normalize_scale_to_camera, Camera, CanvasPos, LEVEL_SCALE, NORMAL_MAX_MAG, NORMAL_MIN_MAG};
use canvas_model::document::{DocumentBookmark, Space};
use canvas_model::paper::SpaceKind;
use canvas_model::scene::{MinimapStroke, MAX_MINIMAP_LEVEL_SPAN, MAX_MINIMAP_POINTS};

use crate::readout;
use crate::session::{page_rects_for, Session};

pub const MAX_VIEW_HISTORY: usize = 20;

#[derive(Clone, Debug, PartialEq)]
pub struct MinimapPageRect {
    pub left: f32,
    pub top: f32,
    pub right: f32,
    pub bottom: f32,
    pub paper_color: u32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MinimapPin {
    pub bookmark_index: u32,
    pub name: String,
    pub nx: f32,
    pub ny: f32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MinimapSnapshot {
    pub rev: u64,
    pub strokes: Vec<MinimapStroke>,
    pub pins: Vec<MinimapPin>,
    pub vp_left: f32,
    pub vp_top: f32,
    pub vp_right: f32,
    pub vp_bottom: f32,
    pub has_ink: bool,
    pub can_view_back: bool,
    pub page_rects: Vec<MinimapPageRect>,
}

/// Read-only zoom state for the depth gauge. Bounds are `None` when Infinite zoom is on.
#[derive(Clone, Debug, PartialEq)]
pub struct ZoomGaugeOut {
    pub current_log10: f64,
    pub min_log10: Option<f64>,
    pub max_log10: Option<f64>,
    pub at_min: bool,
    pub bookmark_log10: Vec<f64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct BookmarkOut {
    pub index: u32,
    pub name: String,
    pub zoom_label: String,
}

fn validate_bookmark_name(name: &str, existing: &[DocumentBookmark], skip: Option<usize>) -> Result<String, String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err("Enter a bookmark name".to_string());
    }
    if trimmed.chars().count() > 80 || trimmed.len() > canvas_model::document::MAX_BOOKMARK_NAME_BYTES {
        return Err("Bookmark name is too long".to_string());
    }
    let lower = trimmed.to_lowercase();
    for (i, item) in existing.iter().enumerate() {
        if skip != Some(i) && item.name.to_lowercase() == lower {
            return Err("A bookmark with that name already exists".to_string());
        }
    }
    Ok(trimmed.to_string())
}

impl Session {
    /// The screen size, from every frame. A Pages canvas waiting for its first view is fitted once
    /// the size is known.
    pub fn set_viewport(&mut self, width: f64, height: f64) {
        if width.is_finite() && height.is_finite() && width >= 0.0 && height >= 0.0 {
            let next = [width, height];
            if next != self.view.viewport {
                self.view.viewport = next;
                if self.space_kind() == SpaceKind::Pages {
                    self.clamp_camera_to_normal_zoom();
                    self.clamp_pages_camera();
                }
                self.bump_nav();
            }
        }
        if self.view.needs_initial_fit && self.view.viewport[0] > 0.0 && self.view.viewport[1] > 0.0 {
            self.view.needs_initial_fit = false;
            if self.space_kind() == SpaceKind::Pages {
                self.frame_page_internal(0, 1, false);
            }
        }
    }

    pub(crate) fn push_view_history(&mut self) {
        if self.view.view_history.last().is_some_and(|(prev, _)| prev == &self.view.camera) {
            return;
        }
        if self.view.view_history.len() >= MAX_VIEW_HISTORY {
            self.view.view_history.remove(0);
        }
        let framed_embed = self.view.framed_embed_view.as_ref() == Some(&self.view.camera);
        self.view.view_history.push((self.view.camera.clone(), framed_embed));
        self.bump_nav();
    }

    /// Ignored during a select gesture, whose points are in screen pixels of the view it started in.
    pub fn pan(&mut self, dx: f64, dy: f64) {
        if self.interaction.selecting.is_none() {
            self.view.needs_initial_fit = false;
            self.view.camera.pan(dx, dy);
            self.clamp_pages_camera();
            self.bump_nav();
        }
    }

    pub fn zoom_at(&mut self, x: f64, y: f64, factor: f64) {
        self.zoom_view(x, y, factor, false);
    }

    pub fn zoom_step(&mut self, factor: f64) -> bool {
        self.zoom_view(self.view.viewport[0] / 2.0, self.view.viewport[1] / 2.0, factor, true)
    }

    pub fn set_zoom_log10(&mut self, target_log10: f64, keep_history: bool) -> bool {
        if self.interaction.selecting.is_some() || !target_log10.is_finite() {
            return false;
        }
        let clamped_log10 = if !self.document.infinite_zoom {
            let (abs_min, abs_max) = self.normal_zoom_bounds();
            target_log10.clamp(abs_min.log10(), abs_max.log10())
        } else {
            target_log10
        };
        let cur_log10 = self.magnification_log10();
        if (clamped_log10 - cur_log10).abs() <= 1e-6 {
            return false;
        }
        let target_log2 = clamped_log10 * std::f64::consts::LOG2_10;
        let raw_level = (target_log2 / 16.0).floor();
        if !raw_level.is_finite() {
            return false;
        }
        let mut target_level = raw_level.clamp(-4000.0, 4000.0) as i64;
        let mut target_zoom = (target_log2 - 16.0 * (target_level as f64)).exp2();
        if !target_zoom.is_finite() || target_zoom <= 0.0 {
            return false;
        }
        if target_zoom >= LEVEL_SCALE && target_level < 4000 {
            target_level += 1;
            target_zoom /= LEVEL_SCALE;
        } else if target_zoom < 1.0 && target_level > -4000 {
            target_level -= 1;
            target_zoom *= LEVEL_SCALE;
        }
        target_zoom = target_zoom.clamp(1.0, LEVEL_SCALE - 1e-9);
        self.view.needs_initial_fit = false;
        if keep_history {
            self.push_view_history();
        }
        self.view.camera.pos.refine(target_level);
        self.view.camera.view_level = target_level;
        self.view.camera.zoom = target_zoom;
        self.clamp_pages_camera();
        self.bump_nav();
        true
    }

    pub(crate) fn zoom_view(&mut self, x: f64, y: f64, factor: f64, keep_history: bool) -> bool {
        if self.interaction.selecting.is_some() || !factor.is_finite() || factor <= 0.0 {
            return false;
        }
        self.view.needs_initial_fit = false;
        let effective_factor = if !self.document.infinite_zoom {
            let (min_mag, max_mag) = self.normal_zoom_bounds();
            let cur_mag = cell_scale(0, self.view.camera.view_level, self.view.camera.zoom);
            if !cur_mag.is_finite() || cur_mag <= 0.0 {
                return false;
            }
            let target_mag = (cur_mag * factor).clamp(min_mag, max_mag);
            let clamped = target_mag / cur_mag;
            if (clamped - 1.0).abs() <= 1e-12 {
                return false;
            }
            clamped
        } else {
            factor
        };
        if keep_history {
            self.push_view_history();
        }
        self.view.camera.zoom_at(x, y, effective_factor, self.view.viewport[0], self.view.viewport[1]);
        self.clamp_pages_camera();
        self.bump_nav();
        true
    }

    pub fn navigation_revision(&self) -> u64 {
        self.view.nav_rev
    }

    pub fn home(&mut self) {
        if self.interaction.selecting.is_some() {
            return;
        }
        self.view.needs_initial_fit = false;
        if let Space::Pages { .. } = &self.document.space {
            self.frame_page_internal(0, 1, true);
            return;
        }
        let target = Camera::default();
        if target == self.view.camera {
            return;
        }
        self.push_view_history();
        self.view.camera = target;
        self.bump_nav();
    }

    pub fn fit_all(&mut self) {
        if self.interaction.selecting.is_some() {
            return;
        }
        self.view.needs_initial_fit = false;
        let vw = self.view.viewport[0].max(1.0);
        let vh = self.view.viewport[1].max(1.0);
        let target = match &self.document.space {
            Space::Infinite { scene, .. } => match scene.fit_bounds(&self.view.camera) {
                None => Camera::default(),
                Some((ref_origin, ref_level, bounds)) => {
                    let raw_w = bounds[2] - bounds[0];
                    let raw_h = bounds[3] - bounds[1];
                    let cx = (bounds[0] + bounds[2]) / 2.0;
                    let cy = (bounds[1] + bounds[3]) / 2.0;
                    let scale = if raw_w <= 1e-12 && raw_h <= 1e-12 {
                        1.0
                    } else {
                        ((vw * 0.88) / raw_w.max(1e-12)).min((vh * 0.88) / raw_h.max(1e-12))
                    };
                    let mut cam = normalize_scale_to_camera([cx, cy], &ref_origin, ref_level, scale);
                    if !self.document.infinite_zoom {
                        let (min_mag, max_mag) = self.normal_zoom_bounds();
                        let mag = cell_scale(0, cam.view_level, cam.zoom).clamp(min_mag, max_mag);
                        cam = normalize_scale_to_camera([cx, cy], &ref_origin, ref_level, mag);
                    }
                    cam
                }
            },
            Space::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                let mut bounds = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
                for rect in &rects {
                    bounds[0] = bounds[0].min(rect[0]);
                    bounds[1] = bounds[1].min(rect[1]);
                    bounds[2] = bounds[2].max(rect[2]);
                    bounds[3] = bounds[3].max(rect[3]);
                }
                let origin_zero = CanvasPos::default();
                for (page, rect) in pages.iter().zip(&rects) {
                    if let Some(c) = page.scene.content_bounds(
                        &origin_zero.shifted([-rect[0], -rect[1]]),
                        0,
                        1.0,
                    ) {
                        bounds[0] = bounds[0].min(c[0]);
                        bounds[1] = bounds[1].min(c[1]);
                        bounds[2] = bounds[2].max(c[2]);
                        bounds[3] = bounds[3].max(c[3]);
                    }
                }
                let raw_w = (bounds[2] - bounds[0]).max(1.0);
                let raw_h = (bounds[3] - bounds[1]).max(1.0);
                let mut scale = ((vw * 0.88) / raw_w).min((vh * 0.88) / raw_h);
                if !self.document.infinite_zoom {
                    let (min_mag, max_mag) = self.normal_zoom_bounds();
                    scale = scale.clamp(min_mag, max_mag);
                }
                normalize_scale_to_camera(
                    [(bounds[0] + bounds[2]) / 2.0, (bounds[1] + bounds[3]) / 2.0],
                    &CanvasPos::default(),
                    0,
                    scale,
                )
            }
        };
        if target == self.view.camera {
            return;
        }
        self.push_view_history();
        self.view.camera = target;
        self.bump_nav();
    }

    pub fn view_back(&mut self) -> bool {
        if self.interaction.selecting.is_some() {
            return false;
        }
        let Some((previous, framed_embed)) = self.view.view_history.pop() else { return false; };
        self.view.camera = previous;
        if !self.document.infinite_zoom {
            self.clamp_camera_to_normal_zoom();
        }
        if framed_embed {
            self.view.framed_embed_view = Some(self.view.camera.clone());
        } else {
            self.clamp_pages_camera();
        }
        self.bump_nav();
        true
    }

    pub fn can_view_back(&self) -> bool {
        !self.view.view_history.is_empty()
    }

    pub(crate) fn live_minimap_extent(&self, aspect: f64) -> (CanvasPos, i64, f64, [f64; 4]) {
        let [vw, vh] = [self.view.viewport[0].max(1.0), self.view.viewport[1].max(1.0)];
        let safe_aspect = if aspect.is_finite() { aspect.clamp(0.25, 4.0) } else { 1.4 };
        let vis = [-vw / 2.0, -vh / 2.0, vw / 2.0, vh / 2.0];
        let (ref_origin, ref_level, ref_zoom, mut raw, min_w, min_h) = match &self.document.space {
            Space::Infinite { scene, .. } => {
                if let Some(c) =
                    scene.content_bounds(&self.view.camera.pos, self.view.camera.view_level, self.view.camera.zoom)
                {
                    (
                        self.view.camera.pos.clone(),
                        self.view.camera.view_level,
                        self.view.camera.zoom,
                        [c[0].min(vis[0]), c[1].min(vis[1]), c[2].max(vis[2]), c[3].max(vis[3])],
                        vw,
                        vh,
                    )
                } else if let Some((ink_origin, ink_level)) =
                    scene.nearest_ink_frame(self.view.camera.view_level)
                {
                    let mut box_raw = scene
                        .content_bounds(&ink_origin, ink_level, 1.0)
                        .unwrap_or([-1.0, -1.0, 1.0, 1.0]);
                    let cam = self.view.camera.pos.relative_to(&ink_origin, ink_level, 1.0);
                    if cam[0].is_finite() && cam[1].is_finite() && cam[0].abs() <= 1e250 && cam[1].abs() <= 1e250 {
                        box_raw[0] = box_raw[0].min(cam[0]);
                        box_raw[1] = box_raw[1].min(cam[1]);
                        box_raw[2] = box_raw[2].max(cam[0]);
                        box_raw[3] = box_raw[3].max(cam[1]);
                    }
                    let min_span = (box_raw[2] - box_raw[0]).abs().max((box_raw[3] - box_raw[1]).abs()).max(1e-9);
                    (ink_origin, ink_level, 1.0, box_raw, min_span * 0.25, min_span * 0.25)
                } else {
                    (self.view.camera.pos.clone(), self.view.camera.view_level, self.view.camera.zoom, vis, vw, vh)
                }
            }
            Space::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                let mut box_raw = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
                let origin_zero = CanvasPos::default();
                for (page, rect) in pages.iter().zip(&rects) {
                    box_raw[0] = box_raw[0].min(rect[0]);
                    box_raw[1] = box_raw[1].min(rect[1]);
                    box_raw[2] = box_raw[2].max(rect[2]);
                    box_raw[3] = box_raw[3].max(rect[3]);
                    if let Some(c) = page.scene.content_bounds(&origin_zero.shifted([-rect[0], -rect[1]]), 0, 1.0) {
                        box_raw[0] = box_raw[0].min(c[0]);
                        box_raw[1] = box_raw[1].min(c[1]);
                        box_raw[2] = box_raw[2].max(c[2]);
                        box_raw[3] = box_raw[3].max(c[3]);
                    }
                }
                let tl = self.view.camera.screen_to_canvas(0.0, 0.0, vw, vh).relative_to(&origin_zero, 0, 1.0);
                let br = self.view.camera.screen_to_canvas(vw, vh, vw, vh).relative_to(&origin_zero, 0, 1.0);
                if tl[0].is_finite() && tl[1].is_finite() && br[0].is_finite() && br[1].is_finite()
                    && (br[0] - tl[0]).abs() < 1e7 && (br[1] - tl[1]).abs() < 1e7
                {
                    box_raw[0] = box_raw[0].min(tl[0].min(br[0]));
                    box_raw[1] = box_raw[1].min(tl[1].min(br[1]));
                    box_raw[2] = box_raw[2].max(tl[0].max(br[0]));
                    box_raw[3] = box_raw[3].max(tl[1].max(br[1]));
                }
                let span_w = (box_raw[2] - box_raw[0]).max(200.0);
                let span_h = (box_raw[3] - box_raw[1]).max(200.0);
                (origin_zero, 0, 1.0, box_raw, span_w, span_h)
            }
        };

        for bookmark in &self.document.bookmarks {
            let global_pos = match &self.document.space {
                Space::Infinite { .. } => bookmark.pos.clone(),
                Space::Pages { .. } => match self.page_rect_by_id(bookmark.page_id) {
                    Some((_, rect)) => bookmark.pos.shifted_from_level([rect[0], rect[1]], 0),
                    None => continue,
                },
            };
            if (global_pos.level as i128 - ref_level as i128).abs() > MAX_MINIMAP_LEVEL_SPAN {
                continue;
            }
            let d = global_pos.relative_to(&ref_origin, ref_level, ref_zoom);
            if d[0].is_finite() && d[1].is_finite() && d[0].abs() <= 1e250 && d[1].abs() <= 1e250 {
                raw[0] = raw[0].min(d[0]);
                raw[1] = raw[1].min(d[1]);
                raw[2] = raw[2].max(d[0]);
                raw[3] = raw[3].max(d[1]);
            }
        }
        let cx = (raw[0] + raw[2]) / 2.0;
        let cy = (raw[1] + raw[3]) / 2.0;
        let mut ew = (raw[2] - raw[0]).max(min_w) * 1.12;
        let mut eh = (raw[3] - raw[1]).max(min_h) * 1.12;
        if ew / eh < safe_aspect {
            ew = eh * safe_aspect;
        } else {
            eh = ew / safe_aspect;
        }
        (ref_origin, ref_level, ref_zoom, [cx - ew / 2.0, cy - eh / 2.0, cx + ew / 2.0, cy + eh / 2.0])
    }

    pub fn minimap_snapshot(&mut self, aspect: f64) -> MinimapSnapshot {
        let safe_aspect = if aspect.is_finite() { aspect.clamp(0.25, 4.0) } else { 1.4 };
        let key = [safe_aspect.to_bits(), self.view.viewport[0].to_bits(), self.view.viewport[1].to_bits()];
        if let Some((rev, cached_key, snapshot)) = &self.view.minimap_cache {
            if *rev == self.view.nav_rev && *cached_key == key {
                return snapshot.clone();
            }
        }
        let [vw, vh] = [self.view.viewport[0].max(1.0), self.view.viewport[1].max(1.0)];
        let (ref_origin, ref_level, ref_zoom, extent) = self
            .view
            .minimap_frozen
            .clone()
            .unwrap_or_else(|| self.live_minimap_extent(safe_aspect));
        let ew = (extent[2] - extent[0]).max(1e-9);
        let eh = (extent[3] - extent[1]).max(1e-9);
        let tl = self.view.camera.screen_to_canvas(0.0, 0.0, vw, vh).relative_to(&ref_origin, ref_level, ref_zoom);
        let br = self.view.camera.screen_to_canvas(vw, vh, vw, vh).relative_to(&ref_origin, ref_level, ref_zoom);
        let nx = |x: f64| (((x - extent[0]) / ew) as f32).clamp(0.0, 1.0);
        let ny = |y: f64| (((y - extent[1]) / eh) as f32).clamp(0.0, 1.0);
        let (vp_left, vp_right) = if tl[0].is_finite() && br[0].is_finite() {
            (nx(tl[0].min(br[0])), nx(tl[0].max(br[0])))
        } else {
            (0.0, 1.0)
        };
        let (vp_top, vp_bottom) = if tl[1].is_finite() && br[1].is_finite() {
            (ny(tl[1].min(br[1])), ny(tl[1].max(br[1])))
        } else {
            (0.0, 1.0)
        };

        let (strokes, has_ink, page_rects) = match &self.document.space {
            Space::Infinite { scene, .. } => (
                scene.minimap_strokes(&ref_origin, ref_level, ref_zoom, extent, MAX_MINIMAP_POINTS),
                scene.has_ink(),
                Vec::new(),
            ),
            Space::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                let per_page_budget = (MAX_MINIMAP_POINTS / pages.len().max(1)).max(32);
                let mut all_strokes = Vec::new();
                let mut any_ink = false;
                let mut mm_rects = Vec::with_capacity(pages.len());
                for (page, rect) in pages.iter().zip(rects) {
                    mm_rects.push(MinimapPageRect {
                        left: nx(rect[0]),
                        top: ny(rect[1]),
                        right: nx(rect[2]),
                        bottom: ny(rect[3]),
                        paper_color: page.paper.paper_color,
                    });
                    if page.scene.has_ink() {
                        any_ink = true;
                        let page_ref = ref_origin.shifted_from_level([-rect[0], -rect[1]], 0);
                        let local = page.scene.minimap_strokes(
                            &page_ref,
                            ref_level,
                            ref_zoom,
                            extent,
                            per_page_budget,
                        );
                        all_strokes.extend(local);
                    }
                }
                (all_strokes, any_ink, mm_rects)
            }
        };

        let mut pins = Vec::new();
        for (bookmark_index, bookmark) in self.document.bookmarks.iter().enumerate() {
            let global_pos = match &self.document.space {
                Space::Infinite { .. } => bookmark.pos.clone(),
                Space::Pages { .. } => match self.page_rect_by_id(bookmark.page_id) {
                    Some((_, rect)) => bookmark.pos.shifted_from_level([rect[0], rect[1]], 0),
                    None => continue,
                },
            };
            if (global_pos.level as i128 - ref_level as i128).abs() > MAX_MINIMAP_LEVEL_SPAN {
                continue;
            }
            let d = global_pos.relative_to(&ref_origin, ref_level, ref_zoom);
            if d[0].is_finite() && d[1].is_finite() && d[0].abs() <= 1e250 && d[1].abs() <= 1e250 {
                let px = (d[0] - extent[0]) / ew;
                let py = (d[1] - extent[1]) / eh;
                if (-0.05..=1.05).contains(&px) && (-0.05..=1.05).contains(&py) {
                    pins.push(MinimapPin {
                        bookmark_index: bookmark_index as u32,
                        name: bookmark.name.clone(),
                        nx: (px as f32).clamp(0.0, 1.0),
                        ny: (py as f32).clamp(0.0, 1.0),
                    });
                }
            }
        }
        let snapshot = MinimapSnapshot {
            rev: self.view.nav_rev,
            strokes,
            pins,
            vp_left,
            vp_top,
            vp_right,
            vp_bottom,
            has_ink,
            can_view_back: self.can_view_back(),
            page_rects,
        };
        self.view.minimap_cache = Some((self.view.nav_rev, key, snapshot.clone()));
        snapshot
    }

    pub fn minimap_begin_navigation(&mut self, aspect: f64) {
        if self.interaction.selecting.is_some() {
            return;
        }
        self.view.needs_initial_fit = false;
        self.push_view_history();
        self.view.minimap_frozen = Some(self.live_minimap_extent(aspect));
        self.bump_nav();
    }

    pub fn minimap_jump_normalized(&mut self, nx: f64, ny: f64) {
        if self.interaction.selecting.is_some() || !nx.is_finite() || !ny.is_finite() {
            return;
        }
        let (ref_origin, ref_level, ref_zoom, extent) = self
            .view
            .minimap_frozen
            .clone()
            .unwrap_or_else(|| self.live_minimap_extent(1.4));
        let x = extent[0] + nx.clamp(0.0, 1.0) * (extent[2] - extent[0]);
        let y = extent[1] + ny.clamp(0.0, 1.0) * (extent[3] - extent[1]);
        if !x.is_finite() || !y.is_finite() || !ref_zoom.is_finite() || ref_zoom <= 0.0 {
            return;
        }
        self.view.camera.pos = ref_origin
            .shifted_from_level([x / ref_zoom, y / ref_zoom], ref_level)
            .at_level(self.view.camera.view_level);
        self.clamp_pages_camera();
        self.bump_nav();
    }

    pub fn minimap_end_navigation(&mut self) {
        if self.view.minimap_frozen.take().is_some() {
            self.bump_nav();
        }
    }

    pub fn bookmarks(&self) -> Vec<BookmarkOut> {
        self.document.bookmarks
            .iter()
            .enumerate()
            .map(|(i, b)| BookmarkOut {
                index: i as u32,
                name: b.name.clone(),
                zoom_label: readout::zoom_readout(&Camera {
                    pos: b.pos.clone(),
                    view_level: b.view_level,
                    zoom: b.zoom,
                }),
            })
            .collect()
    }

    pub fn save_bookmark(&mut self, name: String) -> Option<String> {
        if self.document.bookmarks.len() >= canvas_model::document::MAX_BOOKMARKS {
            return Some("Bookmark limit reached".to_string());
        }
        let clean = match validate_bookmark_name(&name, &self.document.bookmarks, None) {
            Ok(clean) => clean,
            Err(error) => return Some(error),
        };
        let (page_id, pos) = match &self.document.space {
            Space::Infinite { .. } => (0, self.view.camera.pos.clone()),
            Space::Pages { pages, .. } => {
                let idx = self.view.active_page_idx.min(pages.len().saturating_sub(1));
                let rect = page_rects_for(pages)[idx];
                (pages[idx].id, self.view.camera.pos.shifted_from_level([-rect[0], -rect[1]], 0))
            }
        };
        self.document.bookmarks.push(DocumentBookmark {
            page_id,
            name: clean,
            pos,
            view_level: self.view.camera.view_level,
            zoom: self.view.camera.zoom,
        });
        self.bump_nav();
        self.publish();
        None
    }

    pub fn rename_bookmark(&mut self, index: u32, new_name: String) -> Option<String> {
        let idx = index as usize;
        if idx >= self.document.bookmarks.len() {
            return Some("Bookmark not found".to_string());
        }
        let clean = match validate_bookmark_name(&new_name, &self.document.bookmarks, Some(idx)) {
            Ok(clean) => clean,
            Err(error) => return Some(error),
        };
        self.document.bookmarks[idx].name = clean;
        self.bump_nav();
        self.publish();
        None
    }

    pub fn delete_bookmark(&mut self, index: u32) -> bool {
        let idx = index as usize;
        if idx >= self.document.bookmarks.len() {
            return false;
        }
        self.document.bookmarks.remove(idx);
        self.bump_nav();
        self.publish();
        true
    }

    pub fn jump_to_bookmark(&mut self, index: u32) -> bool {
        if self.interaction.selecting.is_some() {
            return false;
        }
        let Some(bookmark) = self.document.bookmarks.get(index as usize).cloned() else {
            return false;
        };
        self.view.needs_initial_fit = false;
        let global_pos = match &self.document.space {
            Space::Infinite { .. } => bookmark.pos,
            Space::Pages { .. } => {
                let Some((idx, rect)) = self.page_rect_by_id(bookmark.page_id) else {
                    return false;
                };
                self.view.active_page_idx = idx;
                bookmark.pos.shifted_from_level([rect[0], rect[1]], 0)
            }
        };
        let mut target = Camera {
            pos: global_pos,
            view_level: bookmark.view_level,
            zoom: bookmark.zoom,
        };
        if !self.document.infinite_zoom {
            let cur_target = target.clone();
            let (min_mag, max_mag) = self.normal_zoom_bounds();
            let mag = cell_scale(0, cur_target.view_level, cur_target.zoom).clamp(min_mag, max_mag);
            target = normalize_scale_to_camera([0.0, 0.0], &cur_target.pos, 0, mag);
        }
        if target != self.view.camera {
            self.push_view_history();
            self.view.camera = target;
            self.bump_nav();
        }
        true
    }

    pub fn new_canvas(&mut self) {
        self.load_scene(0, 0);
    }

    pub fn magnification_log10(&self) -> f64 {
        readout::magnification_log10(&self.view.camera)
    }

    pub fn zoom_readout(&self) -> String {
        readout::zoom_readout(&self.view.camera)
    }

    pub fn zoom_gauge(&self) -> ZoomGaugeOut {
        let current_log10 = self.magnification_log10();
        let (min_log10, max_log10, at_min) = if self.document.infinite_zoom {
            const MIN_ELEMENT_SPAN_LOG10: f64 = 0.602_059_991_327_962_4;
            let (lo, hi) = match &self.document.space {
                Space::Infinite { scene, .. } => match scene.element_zoom_bounds_log10() {
                    None => (NORMAL_MIN_MAG.log10(), NORMAL_MAX_MAG.log10()),
                    Some((raw_lo, raw_hi)) => {
                        if raw_hi - raw_lo < MIN_ELEMENT_SPAN_LOG10 {
                            let mid = (raw_lo + raw_hi) * 0.5;
                            (mid - MIN_ELEMENT_SPAN_LOG10 * 0.5, mid + MIN_ELEMENT_SPAN_LOG10 * 0.5)
                        } else {
                            (raw_lo, raw_hi)
                        }
                    }
                },
                Space::Pages { .. } => (NORMAL_MIN_MAG.log10(), NORMAL_MAX_MAG.log10()),
            };
            (lo, hi, false)
        } else {
            let (abs_min, abs_max) = self.normal_zoom_bounds();
            (abs_min.log10(), abs_max.log10(), current_log10 <= abs_min.log10() + 1e-6)
        };
        ZoomGaugeOut {
            current_log10,
            min_log10: Some(min_log10),
            max_log10: Some(max_log10),
            at_min,
            bookmark_log10: self
                .document
                .bookmarks
                .iter()
                .map(|b| {
                    readout::magnification_log10(&Camera {
                        pos: b.pos.clone(),
                        view_level: b.view_level,
                        zoom: b.zoom,
                    })
                })
                .collect(),
        }
    }

}
