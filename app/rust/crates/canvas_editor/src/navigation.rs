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

#[derive(Clone, Debug, PartialEq)]
pub struct MinimapUpdate {
    pub rev: u64,
    pub ink_rev: u64,
    pub vp_left: f32,
    pub vp_top: f32,
    pub vp_right: f32,
    pub vp_bottom: f32,
    pub can_view_back: bool,
    pub ink_scale: f32,
    pub ink_dx: f32,
    pub ink_dy: f32,
    pub snapshot: Option<MinimapSnapshot>,
}

#[derive(Clone, Debug)]
pub struct MinimapInkCache {
    pub ink_rev: u64,
    pub content_rev: u64,
    pub key: [u64; 3],
    pub frozen: Option<(CanvasPos, i64, f64, [f64; 4])>,
    pub ref_origin: CanvasPos,
    pub ref_level: i64,
    pub ref_zoom: f64,
    pub content_raw: Option<[f64; 4]>,
    pub extent: [f64; 4],
    pub strokes: Vec<MinimapStroke>,
    pub pins: Vec<MinimapPin>,
    pub page_rects: Vec<MinimapPageRect>,
    pub has_ink: bool,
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
        self.bump_camera_nav();
    }

    /// Ignored during a select gesture, whose points are in screen pixels of the view it started in.
    pub fn pan(&mut self, dx: f64, dy: f64) {
        if self.interaction.selecting.is_none() {
            self.view.needs_initial_fit = false;
            self.view.camera.pan(dx, dy);
            self.clamp_pages_camera();
            self.bump_camera_nav();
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
        self.bump_camera_nav();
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
        self.bump_camera_nav();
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
        self.bump_camera_nav();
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
        self.bump_camera_nav();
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
        self.bump_camera_nav();
        true
    }

    pub fn can_view_back(&self) -> bool {
        !self.view.view_history.is_empty()
    }

    pub(crate) fn live_minimap_extent(&self, aspect: f64) -> (CanvasPos, i64, f64, [f64; 4]) {
        let (ref_origin, ref_level, ref_zoom, extent, _) = self.live_minimap_extent_with_content(aspect);
        (ref_origin, ref_level, ref_zoom, extent)
    }

    fn live_minimap_extent_with_content(&self, aspect: f64) -> (CanvasPos, i64, f64, [f64; 4], Option<[f64; 4]>) {
        let [vw, vh] = [self.view.viewport[0].max(1.0), self.view.viewport[1].max(1.0)];
        let safe_aspect = if aspect.is_finite() { aspect.clamp(0.25, 4.0) } else { 1.4 };
        let vis = [-vw / 2.0, -vh / 2.0, vw / 2.0, vh / 2.0];
        let (ref_origin, ref_level, ref_zoom, mut content_raw, vis_in_ref, min_w, min_h) = match &self.document.space {
            Space::Infinite { scene, .. } => {
                if let Some(c) =
                    scene.content_bounds(&self.view.camera.pos, self.view.camera.view_level, self.view.camera.zoom)
                {
                    (
                        self.view.camera.pos.clone(),
                        self.view.camera.view_level,
                        self.view.camera.zoom,
                        Some(c),
                        Some(vis),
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
                    (ink_origin, ink_level, 1.0, None, Some(box_raw), min_span * 0.25, min_span * 0.25)
                } else {
                    (self.view.camera.pos.clone(), self.view.camera.view_level, self.view.camera.zoom, None, Some(vis), vw, vh)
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
                let cam_box = if tl[0].is_finite() && tl[1].is_finite() && br[0].is_finite() && br[1].is_finite()
                    && (br[0] - tl[0]).abs() < 1e7 && (br[1] - tl[1]).abs() < 1e7
                {
                    Some([tl[0].min(br[0]), tl[1].min(br[1]), tl[0].max(br[0]), tl[1].max(br[1])])
                } else {
                    None
                };
                let span_w = (box_raw[2] - box_raw[0]).max(200.0);
                let span_h = (box_raw[3] - box_raw[1]).max(200.0);
                let has_pages = box_raw[0].is_finite() && box_raw[2].is_finite();
                (origin_zero, 0, 1.0, has_pages.then_some(box_raw), cam_box, span_w, span_h)
            }
        };

        let mut raw = match (content_raw, vis_in_ref) {
            (Some(c), Some(v)) => [c[0].min(v[0]), c[1].min(v[1]), c[2].max(v[2]), c[3].max(v[3])],
            (Some(c), None) => c,
            (None, Some(v)) => v,
            (None, None) => vis,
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
                if let Some(c) = &mut content_raw {
                    c[0] = c[0].min(d[0]);
                    c[1] = c[1].min(d[1]);
                    c[2] = c[2].max(d[0]);
                    c[3] = c[3].max(d[1]);
                }
            }
        }
        let reusable_raw = content_raw.filter(|c| {
            c[0].is_finite() && c[1].is_finite() && c[2].is_finite() && c[3].is_finite()
        });
        let cx = (raw[0] + raw[2]) / 2.0;
        let cy = (raw[1] + raw[3]) / 2.0;
        let mut ew = (raw[2] - raw[0]).max(min_w) * 1.12;
        let mut eh = (raw[3] - raw[1]).max(min_h) * 1.12;
        if ew / eh < safe_aspect {
            ew = eh * safe_aspect;
        } else {
            eh = ew / safe_aspect;
        }
        (ref_origin, ref_level, ref_zoom, [cx - ew / 2.0, cy - eh / 2.0, cx + ew / 2.0, cy + eh / 2.0], reusable_raw)
    }

    fn minimap_viewport_box(
        &self,
        ref_origin: &CanvasPos,
        ref_level: i64,
        ref_zoom: f64,
        extent: [f64; 4],
    ) -> ([f64; 2], [f64; 2], f32, f32, f32, f32) {
        let [vw, vh] = [self.view.viewport[0].max(1.0), self.view.viewport[1].max(1.0)];
        let ew = (extent[2] - extent[0]).max(1e-9);
        let eh = (extent[3] - extent[1]).max(1e-9);
        let tl = self.view.camera.screen_to_canvas(0.0, 0.0, vw, vh).relative_to(ref_origin, ref_level, ref_zoom);
        let br = self.view.camera.screen_to_canvas(vw, vh, vw, vh).relative_to(ref_origin, ref_level, ref_zoom);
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
        (tl, br, vp_left, vp_top, vp_right, vp_bottom)
    }

    pub fn minimap_update(&mut self, aspect: f64, known_ink_rev: u64) -> MinimapUpdate {
        let safe_aspect = if aspect.is_finite() { aspect.clamp(0.25, 4.0) } else { 1.4 };
        let key = [safe_aspect.to_bits(), self.view.viewport[0].to_bits(), self.view.viewport[1].to_bits()];

        if known_ink_rev != 0 {
            if let Some(cache) = &self.view.minimap_ink_cache {
                if cache.ink_rev == known_ink_rev
                    && cache.content_rev == self.view.minimap_content_rev
                    && cache.key == key
                    && cache.frozen == self.view.minimap_frozen
                {
                    let [vw, vh] = [self.view.viewport[0].max(1.0), self.view.viewport[1].max(1.0)];
                    let tl = self
                        .view
                        .camera
                        .screen_to_canvas(0.0, 0.0, vw, vh)
                        .relative_to(&cache.ref_origin, cache.ref_level, cache.ref_zoom);
                    let br = self
                        .view
                        .camera
                        .screen_to_canvas(vw, vh, vw, vh)
                        .relative_to(&cache.ref_origin, cache.ref_level, cache.ref_zoom);
                    let next_extent = if cache.frozen.is_some() {
                        Some(cache.extent)
                    } else if let Some(content_raw) = cache.content_raw {
                        if (self.view.camera.view_level as i128 - cache.ref_level as i128).abs()
                            <= MAX_MINIMAP_LEVEL_SPAN
                            && tl[0].is_finite()
                            && tl[1].is_finite()
                            && br[0].is_finite()
                            && br[1].is_finite()
                        {
                            let v_min_x = tl[0].min(br[0]);
                            let v_max_x = tl[0].max(br[0]);
                            let v_min_y = tl[1].min(br[1]);
                            let v_max_y = tl[1].max(br[1]);
                            let mut raw = content_raw;
                            let include_cam = match &self.document.space {
                                Space::Infinite { .. } => true,
                                Space::Pages { .. } => (br[0] - tl[0]).abs() < 1e7 && (br[1] - tl[1]).abs() < 1e7,
                            };
                            if include_cam {
                                raw[0] = raw[0].min(v_min_x);
                                raw[1] = raw[1].min(v_min_y);
                                raw[2] = raw[2].max(v_max_x);
                                raw[3] = raw[3].max(v_max_y);
                            }
                            let (min_w, min_h) = match &self.document.space {
                                Space::Infinite { .. } => (v_max_x - v_min_x, v_max_y - v_min_y),
                                Space::Pages { .. } => {
                                    ((raw[2] - raw[0]).max(200.0), (raw[3] - raw[1]).max(200.0))
                                }
                            };
                            let cx = (raw[0] + raw[2]) / 2.0;
                            let cy = (raw[1] + raw[3]) / 2.0;
                            let mut ew = (raw[2] - raw[0]).max(min_w) * 1.12;
                            let mut eh = (raw[3] - raw[1]).max(min_h) * 1.12;
                            if ew / eh < safe_aspect {
                                ew = eh * safe_aspect;
                            } else {
                                eh = ew / safe_aspect;
                            }
                            Some([cx - ew / 2.0, cy - eh / 2.0, cx + ew / 2.0, cy + eh / 2.0])
                        } else {
                            None
                        }
                    } else {
                        None
                    };

                    if let Some(new_extent) = next_extent {
                        let cw = cache.extent[2] - cache.extent[0];
                        let ch = cache.extent[3] - cache.extent[1];
                        let nw = (new_extent[2] - new_extent[0]).max(1e-9);
                        let nh = (new_extent[3] - new_extent[1]).max(1e-9);
                        let sx = cw / nw;
                        let sy = ch / nh;
                        let dx = (cache.extent[0] - new_extent[0]) / nw;
                        let dy = (cache.extent[1] - new_extent[1]) / nh;
                        let identity = (sx - 1.0).abs() <= 1e-6 && dx.abs() <= 1e-6 && dy.abs() <= 1e-6;
                        let pins_safe = identity
                            || (cache.pins.len() == self.document.bookmarks.len()
                                && cache.pins.iter().all(|p| {
                                    p.nx > 0.0 && p.nx < 1.0 && p.ny > 0.0 && p.ny < 1.0
                                }));
                        if pins_safe
                            && sx.is_finite()
                            && sy.is_finite()
                            && dx.is_finite()
                            && dy.is_finite()
                            && (sx - sy).abs() <= 1e-4 * sx.abs().max(1.0)
                            && (0.8..=1.25).contains(&sx)
                        {
                            let nx = |x: f64| (((x - new_extent[0]) / nw) as f32).clamp(0.0, 1.0);
                            let ny = |y: f64| (((y - new_extent[1]) / nh) as f32).clamp(0.0, 1.0);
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
                            let ink_scale = if (sx - 1.0).abs() <= 1e-6 { 1.0 } else { sx as f32 };
                            let ink_dx = if dx.abs() <= 1e-6 { 0.0 } else { dx as f32 };
                            let ink_dy = if dy.abs() <= 1e-6 { 0.0 } else { dy as f32 };
                            return MinimapUpdate {
                                rev: self.view.nav_rev,
                                ink_rev: cache.ink_rev,
                                vp_left,
                                vp_top,
                                vp_right,
                                vp_bottom,
                                can_view_back: self.can_view_back(),
                                ink_scale,
                                ink_dx,
                                ink_dy,
                                snapshot: None,
                            };
                        }
                    }
                }
            }
        }

        let (ref_origin, ref_level, ref_zoom, extent, content_raw) = match self.view.minimap_frozen.clone() {
            Some((o, l, z, e)) => (o, l, z, e, None),
            None => self.live_minimap_extent_with_content(safe_aspect),
        };
        let ew = (extent[2] - extent[0]).max(1e-9);
        let eh = (extent[3] - extent[1]).max(1e-9);
        let nx = |x: f64| (((x - extent[0]) / ew) as f32).clamp(0.0, 1.0);
        let ny = |y: f64| (((y - extent[1]) / eh) as f32).clamp(0.0, 1.0);
        let (_, _, vp_left, vp_top, vp_right, vp_bottom) =
            self.minimap_viewport_box(&ref_origin, ref_level, ref_zoom, extent);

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
        self.view.minimap_ink_rev = self.view.minimap_ink_rev.wrapping_add(1).max(1);
        let ink_rev = self.view.minimap_ink_rev;
        let can_view_back = self.can_view_back();
        let snapshot = MinimapSnapshot {
            rev: self.view.nav_rev,
            strokes: strokes.clone(),
            pins: pins.clone(),
            vp_left,
            vp_top,
            vp_right,
            vp_bottom,
            has_ink,
            can_view_back,
            page_rects: page_rects.clone(),
        };
        self.view.minimap_ink_cache = Some(MinimapInkCache {
            ink_rev,
            content_rev: self.view.minimap_content_rev,
            key,
            frozen: self.view.minimap_frozen.clone(),
            ref_origin,
            ref_level,
            ref_zoom,
            content_raw,
            extent,
            strokes,
            pins,
            page_rects,
            has_ink,
        });
        self.view.minimap_cache = Some((self.view.nav_rev, key, snapshot.clone()));
        MinimapUpdate {
            rev: self.view.nav_rev,
            ink_rev,
            vp_left,
            vp_top,
            vp_right,
            vp_bottom,
            can_view_back,
            ink_scale: 1.0,
            ink_dx: 0.0,
            ink_dy: 0.0,
            snapshot: Some(snapshot),
        }
    }

    pub fn minimap_snapshot(&mut self, aspect: f64) -> MinimapSnapshot {
        let safe_aspect = if aspect.is_finite() { aspect.clamp(0.25, 4.0) } else { 1.4 };
        let key = [safe_aspect.to_bits(), self.view.viewport[0].to_bits(), self.view.viewport[1].to_bits()];
        if let Some((rev, cached_key, snapshot)) = &self.view.minimap_cache {
            if *rev == self.view.nav_rev && *cached_key == key {
                return snapshot.clone();
            }
        }
        self.minimap_update(aspect, 0).snapshot.expect("known_ink_rev=0 always returns snapshot")
    }

    pub fn minimap_begin_navigation(&mut self, aspect: f64) {
        if self.interaction.selecting.is_some() {
            return;
        }
        self.view.needs_initial_fit = false;
        self.push_view_history();
        self.view.minimap_frozen = Some(self.live_minimap_extent(aspect));
        self.bump_camera_nav();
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
        self.bump_camera_nav();
    }

    pub fn minimap_end_navigation(&mut self) {
        if self.view.minimap_frozen.take().is_some() {
            self.bump_camera_nav();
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
            self.bump_camera_nav();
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::{CanvasConfig, CoverRequest};
    use crate::Tool;
    use canvas_model::paper::PaperSpec;

    fn uncached_snapshot(s: &mut Session, aspect: f64) -> MinimapSnapshot {
        let saved_ink = s.view.minimap_ink_cache.take();
        let saved_cache = s.view.minimap_cache.take();
        let snap = s.minimap_snapshot(aspect);
        s.view.minimap_ink_cache = saved_ink;
        s.view.minimap_cache = saved_cache;
        snap
    }

    #[test]
    fn minimap_update_reuses_ink_inside_bounds_and_invalidates_on_every_mutation() {
        let mut s = Session::default();
        s.set_viewport(1200.0, 800.0);
        s.load_scene(42, 2_000);
        s.zoom_at(600.0, 400.0, 1.5);

        let aspect = 168.0 / 120.0;
        let u0 = s.minimap_update(aspect, 0);
        assert!(u0.snapshot.is_some());
        let rev0 = u0.ink_rev;
        assert!(rev0 > 0);

        s.pan(12.0, -8.0);
        let u_pan = s.minimap_update(aspect, rev0);
        assert!(u_pan.snapshot.is_none(), "pan inside ink bounds omits redundant strokes");
        assert_eq!(u_pan.ink_rev, rev0);
        let ref_pan = uncached_snapshot(&mut s, aspect);
        assert!((u_pan.vp_left - ref_pan.vp_left).abs() < 1e-4);
        assert!((u_pan.vp_top - ref_pan.vp_top).abs() < 1e-4);
        assert!((u_pan.vp_right - ref_pan.vp_right).abs() < 1e-4);
        assert!((u_pan.vp_bottom - ref_pan.vp_bottom).abs() < 1e-4);

        s.zoom_at(600.0, 400.0, 1.15);
        let u_zoom = s.minimap_update(aspect, rev0);
        assert!(u_zoom.snapshot.is_none(), "zoom inside ink bounds omits redundant strokes");
        assert_eq!(u_zoom.ink_rev, rev0);
        let ref_zoom = uncached_snapshot(&mut s, aspect);
        assert!((u_zoom.vp_left - ref_zoom.vp_left).abs() < 1e-4);
        assert!((u_zoom.vp_right - ref_zoom.vp_right).abs() < 1e-4);

        s.minimap_begin_navigation(aspect);
        let u_begin = s.minimap_update(aspect, rev0);
        assert!(u_begin.snapshot.is_some());
        let rev_frozen = u_begin.ink_rev;
        s.minimap_jump_normalized(0.3, 0.4);
        let u_jump = s.minimap_update(aspect, rev_frozen);
        assert!(u_jump.snapshot.is_none(), "frozen minimap drag reuses ink");
        assert_eq!(u_jump.ink_rev, rev_frozen);
        s.minimap_end_navigation();
        let u_end = s.minimap_update(aspect, rev_frozen);
        assert!(u_end.snapshot.is_some(), "ending minimap drag refreshes extent");
        let mut rev = u_end.ink_rev;

        s.set_tool(Tool::Draw);
        s.pointer_down(1, 300.0, 300.0, None, 100);
        s.pointer_move(1, 420.0, 350.0, None, 200);
        s.pointer_up(1, 300);
        let u_draw = s.minimap_update(aspect, rev);
        assert!(u_draw.snapshot.is_some(), "drawing stroke invalidates minimap ink");
        assert_ne!(u_draw.ink_rev, rev);
        rev = u_draw.ink_rev;

        s.undo();
        let u_undo = s.minimap_update(aspect, rev);
        assert!(u_undo.snapshot.is_some(), "undo invalidates minimap ink");
        rev = u_undo.ink_rev;

        s.redo();
        let u_redo = s.minimap_update(aspect, rev);
        assert!(u_redo.snapshot.is_some(), "redo invalidates minimap ink");
        rev = u_redo.ink_rev;

        assert!(s.save_bookmark("Pin A".to_string()).is_none());
        let u_bm = s.minimap_update(aspect, rev);
        assert!(u_bm.snapshot.is_some(), "adding bookmark invalidates minimap ink");
        assert_eq!(u_bm.snapshot.as_ref().unwrap().pins.len(), 1);
        rev = u_bm.ink_rev;
        assert!(s.delete_bookmark(0));
        let u_bm_del = s.minimap_update(aspect, rev);
        assert!(u_bm_del.snapshot.is_some(), "deleting bookmark invalidates minimap ink");
        assert!(u_bm_del.snapshot.as_ref().unwrap().pins.is_empty());
        rev = u_bm_del.ink_rev;

        let u_aspect = s.minimap_update(1.0, rev);
        assert!(u_aspect.snapshot.is_some(), "aspect change invalidates minimap ink");
        rev = u_aspect.ink_rev;

        s.set_viewport(800.0, 600.0);
        let u_vp = s.minimap_update(1.0, rev);
        assert!(u_vp.snapshot.is_some(), "viewport change invalidates minimap ink");
        rev = u_vp.ink_rev;

        s.zoom_at(400.0, 300.0, 0.02);
        let u_out = s.minimap_update(1.0, rev);
        assert!(u_out.snapshot.is_some(), "zooming out past ink bounds rebuilds extent");
        rev = u_out.ink_rev;

        s.load_scene(99, 50);
        let u_reload = s.minimap_update(1.0, rev);
        assert!(u_reload.snapshot.is_some(), "document reload invalidates minimap ink");

        s.new_configured_canvas(CanvasConfig {
            space_kind: SpaceKind::Pages,
            infinite_zoom: false,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            default_paper: PaperSpec::default(),
            cover: CoverRequest { has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None },
            assets: Vec::new(),
        });
        let u_p0 = s.minimap_update(aspect, 0);
        assert!(u_p0.snapshot.is_some());
        let p_rev = u_p0.ink_rev;
        let dark = PaperSpec { paper_color: 0xFF1A_1A1A, ..PaperSpec::default() };
        assert!(s.set_paper(dark, true).is_none());
        let u_p1 = s.minimap_update(aspect, p_rev);
        assert!(u_p1.snapshot.is_some(), "page paper change invalidates minimap ink");
    }

    #[test]
    fn minimap_update_never_omits_offscreen_bookmark_after_pan() {
        let mut s = Session::default();
        s.set_viewport(1200.0, 800.0);
        s.load_scene(42, 200);
        let aspect = 168.0 / 120.0;

        s.pan(-5000.0, 0.0);
        assert!(s.save_bookmark("FarRight".to_string()).is_none());
        s.pan(5000.0, 0.0);

        let u0 = s.minimap_update(aspect, 0);
        let snap0 = u0.snapshot.expect("initial snapshot");
        assert!(snap0.pins.iter().any(|p| p.name == "FarRight"));
        let mut rev = u0.ink_rev;

        for _ in 0..5 {
            s.pan(-800.0, 0.0);
            let u = s.minimap_update(aspect, rev);
            let reference = uncached_snapshot(&mut s, aspect);
            assert!(reference.pins.iter().any(|p| p.name == "FarRight"));
            if let Some(full) = u.snapshot {
                assert_eq!(full.pins.len(), reference.pins.len());
                for (a, b) in full.pins.iter().zip(&reference.pins) {
                    assert_eq!(a.name, b.name);
                    assert!((a.nx - b.nx).abs() < 1e-3);
                    assert!((a.ny - b.ny).abs() < 1e-3);
                }
                rev = u.ink_rev;
            } else {
                let mapped: Vec<(String, f32, f32)> = snap0
                    .pins
                    .iter()
                    .map(|p| (p.name.clone(), (p.nx * u.ink_scale + u.ink_dx).clamp(0.0, 1.0), (p.ny * u.ink_scale + u.ink_dy).clamp(0.0, 1.0)))
                    .collect();
                assert_eq!(mapped.len(), reference.pins.len());
                for ((name, mx, my), r) in mapped.iter().zip(&reference.pins) {
                    assert_eq!(name, &r.name);
                    assert!((mx - r.nx).abs() < 1e-3, "pin {name} x mismatch: {mx} vs {}", r.nx);
                    assert!((my - r.ny).abs() < 1e-3, "pin {name} y mismatch: {my} vs {}", r.ny);
                }
            }
        }
    }
}
