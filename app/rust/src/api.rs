use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use sha2::{Digest, Sha256};
use crate::canvas_file::{
    self, CanvasHandle, CreateError, MovePathError, OpenError, RenameError, SaveOutcome,
};
use crate::coords::{cell_scale, Camera, CanvasPos, LEVEL_SCALE};
use crate::document::{
    self, CoverKind, DocumentBookmark, DocumentClass, DocumentMeta, DocumentPage, DocumentTile,
    ImageAsset, ImageMime, ParsedDocument, DEFAULT_LINE_COLOR, DEFAULT_PAPER_COLOR,
    MAX_IMAGE_ASSETS, MAX_PAGES, MAX_TOTAL_ASSET_BYTES, MAX_PAGE_MM, MIN_PAGE_MM, NORMAL_MAX_MAG,
    NORMAL_MIN_MAG, PAGE_GAP_PX, PX_PER_MM,
};
pub use crate::embed::FloatingState;
use crate::embed::{Embed, EmbedContent, EmbedPlace, image_name, MAX_EMBEDS, MAX_EMBED_BYTES, MAX_IMAGES_PER_ADD};
use crate::exact::{covered, drawn};
use crate::export::{
    self, ExportFormat, ExportGeometry, ExportRange, ExportSnapshotHandle, ExportSurvey, ExportUnit, Snapshot,
};
use crate::preview::{self, PreviewOut};
use crate::readout;
use crate::scene::{
    add_run, compute_infinite_pattern, large_enough, on_screen, Change, EraseMode, Scene,
    StrokeEdit, StyleRun, TileStroke, Transform, VisibleTile, MAX_MINIMAP_LEVEL_SPAN,
    MAX_MINIMAP_POINTS,
};
pub use crate::scene::{InfinitePatternFrame, MinimapStroke};
use crate::select::transformed;
use crate::stroke::{BrushKind, Mesh, Point, Stroke, StrokeStyle, DEFAULT_HIGHLIGHTER_COLOR,
    HIGHLIGHTER_WIDTH_PX, MAX_SMOOTHING, PEN_WIDTH_PX};

/// Eraser radius in logical pixels at the current view.
pub const ERASER_RADIUS_PX: f64 = 8.0;
/// A selection box is never drawn smaller than this, so its handles never overlap.
pub const SELECTION_MIN_PX: f64 = 96.0;
const HANDLE_REACH_PX: f64 = 48.0 / 2.0;
/// The rotate handle sits this far above the box's top edge.
pub const ROTATE_HANDLE_PX: f64 = 40.0;
const TAP_PX: f64 = 8.0;
const CLONE_SHIFT_PX: f64 = 24.0;
const PAGES_MAX_MARGIN_FRAC: f64 = 0.20;
const PAGES_MIN_MARGIN_FRAC: f64 = 0.03;

fn pages_margin_fraction(scale: f64, min_mag: f64, max_mag: f64) -> f64 {
    if !scale.is_finite() || scale <= 0.0 || max_mag <= min_mag {
        return PAGES_MAX_MARGIN_FRAC;
    }
    let t = ((scale.ln() - min_mag.ln()) / (max_mag.ln() - min_mag.ln())).clamp(0.0, 1.0);
    PAGES_MAX_MARGIN_FRAC + (PAGES_MIN_MARGIN_FRAC - PAGES_MAX_MARGIN_FRAC) * t
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SpaceKind {
    Infinite,
    Pages,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PaperPattern {
    Blank,
    Lined,
    Grid,
    Dotted,
    Cornell,
    Music,
    CustomPattern,
    CustomImage,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PaperSpecOut {
    pub pattern: PaperPattern,
    pub paper_color: u32,
    pub base_pattern: PaperPattern,
    pub spacing_mm: f32,
    pub margin_enabled: bool,
    pub margin_mm: f32,
    pub line_color: u32,
    pub image_asset_id: Option<u32>,
    pub image_cover_fit: bool,
}

impl Default for PaperSpecOut {
    fn default() -> Self {
        Self {
            pattern: PaperPattern::Blank,
            paper_color: DEFAULT_PAPER_COLOR,
            base_pattern: PaperPattern::Lined,
            spacing_mm: 8.0,
            margin_enabled: false,
            margin_mm: 25.0,
            line_color: DEFAULT_LINE_COLOR,
            image_asset_id: None,
            image_cover_fit: true,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct CoverSpecOut {
    pub has_cover: bool,
    pub built_in_design: Option<u8>,
    pub show_title: bool,
    pub image_asset_id: Option<u32>,
    pub pdf_page_index: Option<u32>,
}

impl CoverSpecOut {
    pub fn none() -> Self {
        Self {
            has_cover: false,
            built_in_design: None,
            show_title: false,
            image_asset_id: None,
            pdf_page_index: None,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct PageSummaryOut {
    pub page_id: u64,
    pub page_number: u32,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpecOut,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CanvasSpaceInfo {
    pub space_kind: SpaceKind,
    pub infinite_zoom: bool,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub page_count: u32,
    pub active_page_index: u32,
    pub default_paper: PaperSpecOut,
    pub cover: CoverSpecOut,
}

#[derive(Clone, Debug)]
pub struct ImageAssetIn {
    pub id: u32,
    pub mime_is_jpeg: bool,
    pub width_px: u32,
    pub height_px: u32,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Debug)]
pub struct NewCanvasConfig {
    pub space_kind: SpaceKind,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub infinite_zoom: bool,
    pub default_paper: PaperSpecOut,
    pub cover: CoverSpecOut,
    pub assets: Vec<ImageAssetIn>,
}

#[derive(Clone, Debug)]
pub struct EmbedFrame {
    pub id: u32,
    pub asset_id: u32,
    pub rect: Vec<f32>,
    pub damaged: bool,
    pub selected: bool,
}

/// Selected embed ids of one scene, and the live drag's pivot, scale and move.
type EmbedMarks = (u64, Vec<u32>, Option<([f64; 2], f64, [f64; 2])>);

fn pinned_frames(scene: &Scene, camera: &Camera, viewport: [f64; 2], pid: u64, marks: &EmbedMarks) -> Vec<EmbedFrame> {
    let (marked, ids, drag) = marks;
    scene.visible_embeds(camera, viewport).into_iter().map(|(embed, mut rect)| {
        let EmbedContent::Image { asset_id } = embed.content;
        let selected = *marked == pid && ids.contains(&embed.id);
        if let (true, Some((p, k, d))) = (selected, drag) {
            rect = [p[0] + k * (rect[0] - p[0]) + d[0], p[1] + k * (rect[1] - p[1]) + d[1], rect[2] * k, rect[3] * k];
        }
        EmbedFrame {
            id: embed.id, asset_id, damaged: embed.damaged, selected,
            rect: rect.map(|v| v.clamp(-1e30, 1e30) as f32).to_vec(),
        }
    }).collect()
}

#[derive(Clone, Debug)]
pub struct PageFrameOut {
    pub pinned_embeds: Vec<EmbedFrame>,
    pub page_id: u64,
    pub page_number: u32,
    pub rect_screen: Vec<f32>,
    pub paper: PaperSpecOut,
    pub tiles: Vec<VisibleTile>,
    pub active_mesh: Mesh,
    pub active_style: Option<StyleRun>,
    pub active_transform: Option<Transform>,
    pub selection: Option<SelectionOut>,
    pub has_overflow: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MinimapPageRect {
    pub left: f32,
    pub top: f32,
    pub right: f32,
    pub bottom: f32,
    pub paper_color: u32,
}

enum Clip {
    Ink { style: StrokeStyle, group: u32, points: Vec<Point> },
    Embed { source_id: u32, name: String, rect: [f64; 4], asset: Option<IntakeItem> },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tool {
    Draw,
    Highlight,
    ErasePart,
    EraseStroke,
    Select,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectMode {
    Lasso,
    Rectangle,
}

/// What the Select tool shows this frame.
#[derive(Clone, Debug)]
pub struct SelectionOut {
    /// Lasso or rectangle outline while selecting, as screen x,y pairs; empty otherwise.
    pub outline: Vec<f32>,
    /// The selection box (left, top, right, bottom) in screen pixels, padded to at least
    /// `SELECTION_MIN_PX`, before the live drag; empty when nothing is selected. Handles sit on its
    /// corners, its center (move) and `ROTATE_HANDLE_PX` above its top edge (rotate).
    pub bounds: Vec<f32>,
    /// The dragged strokes in pixels around `pivot`, sent on the first frame of a drag only.
    pub mesh: Option<Mesh>,
    pub styles: Option<Vec<StyleRun>>,
    /// During a drag, the box and mesh are painted with translate(pivot + moved) · rotate(angle) ·
    /// scale(scale) · translate(-pivot); `pivot` is empty when not dragging.
    pub pivot: Vec<f32>,
    pub scale: f32,
    pub angle: f32,
    pub moved: Vec<f32>,
    /// True when a pinned embed is selected: Dart hides the rotate handle.
    pub has_embed: bool,
    pub has_ink: bool,
}

#[derive(Clone, Debug)]
pub struct FrameOut {
    pub pinned_embeds: Vec<EmbedFrame>,
    /// Every floating embed in draw order, open or not.
    pub floating_embeds: Vec<FloatingEmbedOut>,
    pub tiles: Vec<VisibleTile>,
    pub active_mesh: Mesh,
    /// How to paint `active_mesh`, covering all of it; present whenever it is drawn.
    pub active_style: Option<StyleRun>,
    pub active_transform: Option<Transform>,
    pub active_tip: Option<ScreenPoint>,
    pub active_last: Option<ScreenPoint>,
    pub selection: Option<SelectionOut>,
    pub space_kind: SpaceKind,
    pub infinite_paper: Option<PaperSpecOut>,
    pub infinite_pattern: Option<InfinitePatternFrame>,
    pub pages: Vec<PageFrameOut>,
    pub active_page_index: u32,
    pub page_count: u32,
    pub last_page_bottom_y: Option<f32>,
}

#[derive(Clone, Copy, Debug)]
pub struct ScreenPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Clone, Debug)]
pub struct CheckResult {
    pub name: String,
    pub depth: String,
    pub error_px: f64,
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

const MAX_VIEW_HISTORY: usize = 20;

struct PageSlot {
    id: u64,
    width_mm: f64,
    height_mm: f64,
    paper: PaperSpecOut,
    scene: Scene,
}

enum SpaceData {
    Infinite {
        scene: Scene,
        paper: PaperSpecOut,
    },
    Pages {
        page_width_mm: f64,
        page_height_mm: f64,
        default_paper: PaperSpecOut,
        cover: CoverKind,
        pages: Vec<PageSlot>,
        next_page_id: u64,
    },
}

enum AddAt {
    Center,
    Point(f64, f64),
}

#[derive(Clone)]
#[flutter_rust_bridge::frb(opaque)]
pub struct AddTicket {
    canvas_generation: u64,
    target_page_id: Option<u64>,
    anchor: CanvasPos,
    view_level: i64,
    zoom: f64,
    viewport: [f64; 2],
    budget: AddBudget,
}

#[derive(Clone)]
pub struct AddBudget {
    pub embeds_left: u32,
    pub bytes_left: u32,
    pub hashes: Vec<Vec<u8>>,
}

#[derive(Clone)]
#[flutter_rust_bridge::frb(opaque)]
pub struct IntakeItem {
    pub(crate) bytes: std::sync::Arc<[u8]>,
    pub(crate) mime: ImageMime,
    pub(crate) width_px: u32,
    pub(crate) height_px: u32,
    pub(crate) name: String,
    pub(crate) sha256: [u8; 32],
}

#[derive(Debug, PartialEq, Eq)]
pub enum AddStatus { Added, Stale, Busy, Failed }

#[derive(Debug, PartialEq, Eq)]
pub enum SkipReason { NotImage, Damaged, TooLarge, Unreadable, OverTwenty, EmbedLimit, ByteLimit }

pub struct AddOutcome {
    pub status: AddStatus,
    pub added: Vec<u32>,
    pub skipped: Vec<(SkipReason, u32)>,
}

impl AddOutcome {
    fn empty(status: AddStatus) -> Self {
        Self { status, added: vec![], skipped: vec![] }
    }
}

impl Core {
    fn add_budget(&self) -> AddBudget {
        let (_, images) = collect_referenced_asset_ids(&self.space, &self.floating_embeds);
        let count = embed_lists(&self.space, &self.floating_embeds).map(|(_, list)| list.len()).sum::<usize>();
        let mut bytes_left = MAX_EMBED_BYTES;
        let mut hashes = Vec::new();
        for a in self.assets.iter().filter(|a| images.contains(&a.id)) {
            bytes_left -= a.bytes.len();
            hashes.push(a.sha256.to_vec());
        }
        AddBudget { embeds_left: (MAX_EMBEDS - count) as u32, bytes_left: bytes_left as u32, hashes }
    }

    fn nearest_page(&self, point: [f64; 2]) -> Option<u64> {
        let SpaceData::Pages { pages, .. } = &self.space else { return None; };
        let [w, h] = self.viewport;
        let [x, y] = self.camera.screen_to_canvas(point[0], point[1], w, h)
            .relative_to(&CanvasPos::default(), 0, 1.0);
        pages.iter().zip(page_rects_for(pages)).map(|(p, [l, t, r, b])| {
            (p.id, (x - x.clamp(l, r)).hypot(y - y.clamp(t, b)))
        }).min_by(|a, b| a.1.total_cmp(&b.1)).map(|(id, _)| id)
    }

    fn begin_add_images(&self, at: AddAt) -> AddTicket {
        let [w, h] = self.viewport;
        let point = match at {
            AddAt::Point(x, y) if x.is_finite() && y.is_finite() => [x, y],
            _ => [w / 2.0, h / 2.0],
        };
        let target_page_id = self.nearest_page(point);
        let camera = target_page_id.and_then(|id| self.page_camera_for_id(id)).unwrap_or_else(|| self.camera.clone());
        AddTicket {
            canvas_generation: self.canvas_generation,
            target_page_id,
            anchor: camera.screen_to_canvas(point[0], point[1], w, h).at_level(camera.view_level),
            view_level: camera.view_level,
            zoom: camera.zoom,
            viewport: self.viewport,
            budget: self.add_budget(),
        }
    }

    fn add_images(&mut self, ticket: &AddTicket, items: &[IntakeItem]) -> AddOutcome {
        if ticket.canvas_generation != self.canvas_generation { return AddOutcome::empty(AddStatus::Stale); }
        if !self.idle() { return AddOutcome::empty(AddStatus::Busy); }
        if !crate::embed::valid_size(ticket.viewport) || items.len() > MAX_IMAGES_PER_ADD
            || items.iter().any(|i| document::validate_image_params(&i.bytes, i.width_px, i.height_px, i.mime).is_err())
        {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let mut area = ticket.viewport.map(|v| v * 0.6);
        let mut page_size = None;
        let pid = if let Some(id) = ticket.target_page_id {
            let Some((idx, _)) = self.page_rect_by_id(id).or_else(|| {
                self.page_rect_by_id(self.nearest_page(self.viewport.map(|v| v / 2.0))?)
            }) else { return AddOutcome::empty(AddStatus::Failed); };
            let SpaceData::Pages { pages, .. } = &self.space else { return AddOutcome::empty(AddStatus::Failed); };
            let page = &pages[idx];
            let scale = cell_scale(0, ticket.view_level, ticket.zoom);
            let size = [page.width_mm, page.height_mm].map(|mm| mm * PX_PER_MM * scale);
            area = [area[0].min(size[0]), area[1].min(size[1])];
            page_size = Some(size);
            page.id
        } else { 0 };

        if !crate::embed::valid_size(area) || !ticket.zoom.is_finite() || ticket.zoom <= 0.0 {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let mut budget = self.add_budget();
        let mut accepted = Vec::new();
        let mut outcome = AddOutcome::empty(AddStatus::Added);
        let (mut over_count, mut over_bytes) = (0, 0);
        let mut width = 0.0_f64;
        let mut height = 0.0_f64;
        for item in items {
            if budget.embeds_left == 0 {
                over_count += 1;
                continue;
            }
            if !budget.hashes.iter().any(|h| h.as_slice() == item.sha256) {
                if item.bytes.len() > budget.bytes_left as usize {
                    over_bytes += 1;
                    continue;
                }
                budget.hashes.push(item.sha256.to_vec());
                budget.bytes_left -= item.bytes.len() as u32;
            }
            budget.embeds_left -= 1;
            let w = f64::from(item.width_px);
            let h = f64::from(item.height_px);
            let scale = (48.0 / w.max(h)).max(1.0);
            width += w * scale;
            height = height.max(h * scale);
            accepted.push((item, w * scale, h * scale));
        }
        if over_count > 0 { outcome.skipped.push((SkipReason::EmbedLimit, over_count)); }
        if over_bytes > 0 { outcome.skipped.push((SkipReason::ByteLimit, over_bytes)); }
        if accepted.is_empty() { return outcome; }
        if self.next_embed_id + accepted.len() as u64 > u64::from(u32::MAX) + 1 {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let scale = (area[0] / width).min(area[1] / height).min(1.0);
        let half = [width * scale / 2.0, height * scale / 2.0];
        let mut center = ticket.anchor.clone();
        if let Some(size) = page_size {
            let pos = center.relative_to(&CanvasPos::default(), ticket.view_level, ticket.zoom);
            let delta = std::array::from_fn(|i| {
                (pos[i].max(half[i]).min(size[i] - half[i]) - pos[i]) / ticket.zoom
            });
            center = center.shifted(delta);
        }
        let mut x = -half[0];
        let mut changes = vec![];
        for (item, w, h) in accepted {
            let asset_id = self.register_asset_internal(item, false).expect("validated embed image");
            let id = self.next_embed_id as u32;
            self.next_embed_id += 1;
            let size = [w * scale / ticket.zoom, h * scale / ticket.zoom];
            let origin = center.shifted([x / ticket.zoom, -size[1] / 2.0]);
            x += w * scale;
            let embed = Embed {
                id, name: image_name(&item.name, id), content: EmbedContent::Image { asset_id },
                place: EmbedPlace::Pinned { origin, size }, damaged: false,
            };
            let list = &mut self.scene_by_id_mut(pid).unwrap().embeds;
            changes.push(EmbedChange::Added(Some(pid), list.len(), embed.clone()));
            list.push(embed);
            outcome.added.push(id);
        }
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: changes });
        outcome
    }

    fn embed_list_mut(&mut self, scene: Option<u64>) -> &mut Vec<Embed> {
        match scene {
            Some(pid) => &mut self.scene_by_id_mut(pid).unwrap().embeds,
            None => &mut self.floating_embeds,
        }
    }

    fn apply_embed_change(&mut self, change: &EmbedChange, forward: bool) {
        match change {
            EmbedChange::Added(scene, index, e) | EmbedChange::Removed(scene, index, e) => {
                let list = self.embed_list_mut(*scene);
                if forward == matches!(change, EmbedChange::Added(..)) {
                    list.insert(*index, e.clone());
                } else {
                    list.remove(*index);
                }
            }
            EmbedChange::Placed { id, before, after, before_scene, after_scene, before_index, after_index } => {
                let (src, dst, index, place) = if forward {
                    (*before_scene, *after_scene, *after_index, after)
                } else {
                    (*after_scene, *before_scene, *before_index, before)
                };
                let list = self.embed_list_mut(src);
                let old = list.iter().position(|e| e.id == *id).unwrap();
                let mut e = list.remove(old);
                // Open, minimized and closed are not undo steps: a floating embed keeps its state, and
                // one coming back from the canvas opens.
                let kept = match e.place { EmbedPlace::Floating { state, .. } => state, _ => FloatingState::Open };
                e.place = place.clone();
                if let EmbedPlace::Floating { state, .. } = &mut e.place { *state = kept; }
                self.embed_list_mut(dst).insert(index, e);
            }
            EmbedChange::Reordered { scene, from, to, .. } => {
                let list = self.embed_list_mut(*scene);
                if forward { move_slot(list, *from, *to); } else { move_slot(list, *to, *from); }
            }
        }
    }

    /// Idle, and no floating embed is being dragged: undo, redo and embed edits wait for both.
    fn embeds_idle(&self) -> bool { self.idle() && self.floating_drag.is_none() }

    fn find_embed(&self, id: u32) -> Option<(Option<u64>, usize)> {
        embed_lists(&self.space, &self.floating_embeds)
            .find_map(|(scene, list)| list.iter().position(|e| e.id == id).map(|i| (scene, i)))
    }

    fn move_embed(&mut self, id: u32, (from, index): (Option<u64>, usize), to: Option<u64>, place: EmbedPlace) {
        let mut embed = self.embed_list_mut(from).remove(index);
        let before = std::mem::replace(&mut embed.place, place.clone());
        let list = self.embed_list_mut(to);
        let after_index = list.len();
        list.push(embed);
        self.selected_embeds.retain(|selected| *selected != id);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Placed {
            id, before, after: place, before_scene: from, after_scene: to, before_index: index, after_index,
        }] });
    }

    fn float_embed(&mut self, id: u32) -> bool {
        if !self.embeds_idle() { return false; }
        let Some(found @ (Some(pid), _)) = self.find_embed(id) else { return false; };
        let Some(cam) = self.page_camera_for_id(pid) else { return false; };
        let vp = self.viewport;
        let Some(scene) = self.scene_by_id_mut(pid) else { return false; };
        let Some(rect) = scene.embed_rects(&cam, vp).find(|(e, _)| e.id == id).map(|(_, r)| r) else {
            return false;
        };
        if !crate::embed::valid_size([rect[2], rect[3]]) { return false; }
        self.move_embed(id, found, None, EmbedPlace::Floating { rect, state: FloatingState::Open });
        true
    }

    /// Pins at the shown screen rectangle; on Pages, on the page under its center, or moved the
    /// shortest way onto the nearest page.
    fn pin_embed(&mut self, id: u32, [x, y, w, h]: [f64; 4]) -> bool {
        if !self.embeds_idle() || !x.is_finite() || !y.is_finite() || !crate::embed::valid_size([w, h]) {
            return false;
        }
        let Some(found @ (None, _)) = self.find_embed(id) else { return false; };
        let center = [x + w / 2.0, y + h / 2.0];
        let [vw, vh] = self.viewport;
        let (pid, shift) = match &self.space {
            SpaceData::Infinite { .. } => (0, [0.0; 2]),
            SpaceData::Pages { .. } => match self.hit_page_at(center[0], center[1]) {
                Some((_, pid, _)) => (pid, [0.0; 2]),
                None => {
                    let Some(pid) = self.nearest_page(center) else { return false; };
                    let Some((_, [l, t, r, b])) = self.page_rect_by_id(pid) else { return false; };
                    let c = self.camera.screen_to_canvas(center[0], center[1], vw, vh)
                        .relative_to(&CanvasPos::default(), 0, 1.0);
                    (pid, [c[0].clamp(l, r) - c[0], c[1].clamp(t, b) - c[1]])
                }
            },
        };
        let Some(cam) = self.page_camera_for_id(pid) else { return false; };
        if !shift.iter().all(|v| v.is_finite()) { return false; }
        let origin = cam.screen_to_canvas(x, y, vw, vh).shifted_from_level(shift, 0).at_level(cam.view_level);
        let size = [w / cam.zoom, h / cam.zoom];
        if !crate::embed::valid_size(size) { return false; }
        self.move_embed(id, found, Some(pid), EmbedPlace::Pinned { origin, size });
        true
    }

    /// A live drag changes the rectangle only; the commit records one undo step from where the
    /// drag began.
    fn move_floating_embed(&mut self, id: u32, rect: [f64; 4], commit: bool) -> bool {
        if !rect.iter().all(|v| v.is_finite()) || !crate::embed::valid_size([rect[2], rect[3]]) { return false; }
        let Some(index) = self.floating_embeds.iter().position(|e| e.id == id) else { return false; };
        let place = &mut self.floating_embeds[index].place;
        if !matches!(place, EmbedPlace::Floating { state: FloatingState::Open, .. }) { return false; }
        let start = match self.floating_drag.take() {
            Some((drag, before)) if drag == id => before,
            _ => place.clone(),
        };
        let EmbedPlace::Floating { rect: current, .. } = place else { return false; };
        *current = rect;
        if !commit {
            self.floating_drag = Some((id, start));
        } else if start != *place {
            let after = place.clone();
            self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Placed {
                id, before: start, after, before_scene: None, after_scene: None, before_index: index, after_index: index,
            }] });
        }
        self.bump_nav();
        true
    }

    /// Open, minimized or closed; no undo step. A drag on an embed that leaves the screen ends where
    /// it is, as one move.
    fn set_floating_embed_state(&mut self, id: u32, state: FloatingState) -> bool {
        let Some(index) = self.floating_embeds.iter().position(|e| e.id == id) else { return false; };
        let EmbedPlace::Floating { state: current, rect } = self.floating_embeds[index].place else { return false; };
        if current == state { return false; }
        if state != FloatingState::Open && matches!(self.floating_drag, Some((drag, _)) if drag == id) {
            self.move_floating_embed(id, rect, true);
        }
        let EmbedPlace::Floating { state: current, .. } = &mut self.floating_embeds[index].place else { return false; };
        *current = state;
        self.bump_nav();
        true
    }

    /// Moves a pinned embed among the embeds of its scene, or an open floating one among the open
    /// floating ones. Nothing else changes the order.
    fn reorder_embed(&mut self, id: u32, step: LayerStep) -> bool {
        if !self.embeds_idle() { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let list = self.embed_list_mut(scene);
        let group: Vec<usize> = (0..list.len()).filter(|&i| scene.is_some()
            || matches!(list[i].place, EmbedPlace::Floating { state: FloatingState::Open, .. })).collect();
        let Some(pos) = group.iter().position(|&i| i == index) else { return false; };
        let target = match step {
            LayerStep::Up => pos + 1,
            LayerStep::Down => pos.wrapping_sub(1),
            LayerStep::Top => group.len() - 1,
            LayerStep::Bottom => 0,
        };
        let Some(&to) = group.get(target).filter(|_| target != pos) else { return false; };
        move_slot(list, index, to);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Reordered {
            id, scene, from: index, to,
        }] });
        true
    }

    /// Floating first, then pinned by page; front to back in each group.
    fn list_embeds(&self) -> Vec<EmbedListItem> {
        let mut items = Vec::new();
        let groups = std::iter::once((None, None, self.floating_embeds.as_slice())).chain(
            embed_lists(&self.space, &[]).filter_map(|(scene, list)| scene.map(|_| list)).enumerate()
                .map(|(page, list)| (Some(page as u32), Some(()), list)));
        for (page, pinned, list) in groups {
            let open = |e: &Embed| pinned.is_some()
                || matches!(e.place, EmbedPlace::Floating { state: FloatingState::Open, .. });
            let count = list.iter().filter(|e| open(e)).count() as u32;
            let mut above = 0;
            for e in list.iter().rev() {
                let EmbedContent::Image { asset_id } = e.content;
                let state = match e.place {
                    EmbedPlace::Floating { state, .. } => Some(state),
                    EmbedPlace::Pinned { .. } => None,
                };
                let (layer_index, layer_count) = if open(e) { above += 1; (above - 1, count) } else { (0, 1) };
                items.push(EmbedListItem {
                    id: e.id, name: e.name.clone(), floating: state.is_some(),
                    page_index: page.filter(|_| matches!(self.space, SpaceData::Pages { .. })),
                    state, asset_id, damaged: e.damaged, layer_index, layer_count,
                });
            }
        }
        items
    }

    fn go_to_embed(&mut self, id: u32, width: f64, height: f64, offset: [f64; 2]) -> bool {
        if !self.embeds_idle() || ![width, height, offset[0], offset[1]].iter().all(|v| v.is_finite())
            || width <= 0.0 || height <= 0.0
        {
            return false;
        }
        let infinite_zoom = self.infinite_zoom;
        let Some((Some(page_id), index)) = self.find_embed(id) else { return false; };
        let EmbedPlace::Pinned { origin, size } = &self.embed_list_mut(Some(page_id))[index].place else {
            return false;
        };
        let mut scale = (width / size[0]).min(height / size[1]) * 0.85;
        if !infinite_zoom {
            let maximum = cell_scale(origin.level, 0, NORMAL_MAX_MAG);
            if maximum > 0.0 {
                scale = scale.min(maximum);
            }
        }
        let mut camera = normalize_scale_to_camera(size.map(|side| side / 2.0), origin, origin.level, scale);
        if let Some((index, [left, top, _, _])) = self.page_rect_by_id(page_id) {
            camera.pos = camera.pos.shifted_from_level([left, top], 0);
            self.active_page_idx = index;
        }
        camera.pan(offset[0], offset[1]);
        self.push_view_history();
        self.needs_initial_fit = false;
        self.camera = camera;
        self.framed_embed_view = Some(self.camera.clone());
        self.select_embeds(&[id]);
        true
    }

    fn clone_embed(&mut self, id: u32) -> Option<u32> {
        if !self.embeds_idle() || !self.can_add_embed_copies(1) { return None; }
        let (None, index) = self.find_embed(id)? else { return None; };
        let mut copy = self.floating_embeds[index].clone();
        let EmbedPlace::Floating { rect, .. } = &mut copy.place else { return None; };
        rect[0] += CLONE_SHIFT_PX;
        rect[1] += CLONE_SHIFT_PX;
        copy.id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let index = self.floating_embeds.len();
        self.floating_embeds.push(copy.clone());
        let id = copy.id;
        self.record_edit(vec![], vec![EmbedChange::Added(None, index, copy)]);
        Some(id)
    }

    fn can_add_embed_copies(&self, count: usize) -> bool {
        let current = embed_lists(&self.space, &self.floating_embeds).map(|(_, list)| list.len()).sum::<usize>();
        current + count <= MAX_EMBEDS && self.next_embed_id + count as u64 <= u64::from(u32::MAX) + 1
    }

    fn delete_embed(&mut self, id: u32) -> bool {
        if !self.embeds_idle() { return false; }
        let found = embed_lists(&self.space, &self.floating_embeds)
            .find_map(|(scene, list)| list.iter().position(|e| e.id == id).map(|i| (scene, i)));
        let Some((scene, index)) = found else { return false; };
        self.selected_embeds.retain(|selected| *selected != id);
        let embed = self.embed_list_mut(scene).remove(index);
        self.record_action(UndoAction::Edit {
            strokes: vec![], embeds: vec![EmbedChange::Removed(scene, index, embed)],
        });
        true
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn begin_add_images(at: Option<(f64, f64)>) -> AddTicket {
    let target = at.map_or(AddAt::Center, |(x, y)| AddAt::Point(x, y));
    core().lock().unwrap().begin_add_images(target)
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_budget(ticket: &AddTicket) -> AddBudget { ticket.budget.clone() }

#[flutter_rust_bridge::frb(sync)]
pub fn add_images(ticket: &AddTicket, items: Vec<IntakeItem>) -> AddOutcome {
    core().lock().unwrap().add_images(ticket, &items)
}

#[flutter_rust_bridge::frb(sync)]
pub fn delete_embed(id: u32) -> bool { core().lock().unwrap().delete_embed(id) }

#[flutter_rust_bridge::frb(sync)]
pub fn clone_embed(id: u32) -> Option<u32> { core().lock().unwrap().clone_embed(id) }

/// True while a stroke, erase or select gesture runs; `add_images` then returns `Busy`. Dart asks
/// first because a call to `add_images` consumes its items.
#[flutter_rust_bridge::frb(sync)]
pub fn gesture_active() -> bool { !core().lock().unwrap().idle() }

/// Selects the given pinned embeds, as after an add.
#[flutter_rust_bridge::frb(sync)]
pub fn select_embeds(ids: Vec<u32>) { core().lock().unwrap().select_embeds(&ids); }

#[flutter_rust_bridge::frb(mirror(FloatingState))]
pub enum _FloatingState { Open, Minimized, Closed }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LayerStep { Up, Down, Top, Bottom }

#[derive(Clone, Debug, PartialEq)]
pub struct FloatingEmbedOut {
    pub id: u32,
    pub asset_id: u32,
    pub name: String,
    /// Left, top, width and height in logical px, as the user chose it; Dart fits it to the area.
    pub rect: Vec<f64>,
    pub state: FloatingState,
    pub damaged: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct EmbedListItem {
    pub id: u32,
    pub name: String,
    pub floating: bool,
    pub page_index: Option<u32>,
    pub state: Option<FloatingState>,
    pub asset_id: u32,
    pub damaged: bool,
    /// Counted from the top of its group: open floating embeds, or the pinned ones of one scene.
    pub layer_index: u32,
    pub layer_count: u32,
}

/// Pinned → floating at its on-screen rectangle; one undo step.
#[flutter_rust_bridge::frb(sync)]
pub fn float_embed(id: u32) -> bool { core().lock().unwrap().float_embed(id) }

/// Floating → pinned at `shown` (left, top, width, height), the rectangle on screen; one undo step.
#[flutter_rust_bridge::frb(sync)]
pub fn pin_embed(id: u32, shown: Vec<f64>) -> bool {
    let Ok(shown) = <[f64; 4]>::try_from(shown) else { return false; };
    core().lock().unwrap().pin_embed(id, shown)
}

/// A live drag with `commit: false` (no undo); one undo step on commit.
#[flutter_rust_bridge::frb(sync)]
pub fn move_floating_embed(id: u32, rect: Vec<f64>, commit: bool) -> bool {
    let Ok(rect) = <[f64; 4]>::try_from(rect) else { return false; };
    core().lock().unwrap().move_floating_embed(id, rect, commit)
}

/// No undo step. Dart applies the one-open rule on phones by minimizing the others first.
#[flutter_rust_bridge::frb(sync)]
pub fn set_floating_embed_state(id: u32, state: FloatingState) -> bool {
    core().lock().unwrap().set_floating_embed_state(id, state)
}

/// False, with no undo step, when the embed cannot move further.
#[flutter_rust_bridge::frb(sync)]
pub fn reorder_embed(id: u32, step: LayerStep) -> bool { core().lock().unwrap().reorder_embed(id, step) }

/// Frames and selects a pinned embed, saving the previous view.
#[flutter_rust_bridge::frb(sync)]
pub fn go_to_embed(id: u32, width: f64, height: f64, offset: Option<(f64, f64)>) -> bool {
    let (dx, dy) = offset.unwrap_or_default();
    core().lock().unwrap().go_to_embed(id, width, height, [dx, dy])
}

#[flutter_rust_bridge::frb(sync)]
pub fn list_embeds() -> Vec<EmbedListItem> { core().lock().unwrap().list_embeds() }

/// Clean image without orientation tags. Composite partial frames at the offset
/// on the given transparent canvas before applying the EXIF orientation once.
pub struct DecodeImage {
    pub bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub offset_x: u32,
    pub offset_y: u32,
    pub orientation: u8,
    pub jpeg: bool,
    pub name: String,
}

/// Exactly one of item, needs_icc and needs_decode is populated on success.
/// Only a ready item contributes a hash and a byte cost to the add budget.
#[derive(Default)]
pub struct IntakeResult {
    pub item: Option<IntakeItem>,
    pub needs_icc: Option<Vec<u8>>,
    pub needs_decode: Option<DecodeImage>,
    pub sha256: Vec<u8>,
    pub cost: u32,
}

pub fn intake_file(path: String, budget_left: AddBudget, icc: Option<Vec<u8>>) -> Result<IntakeResult, SkipReason> {
    crate::intake::file(&path, &budget_left, icc.as_deref())
}

pub fn intake_bytes(bytes: Vec<u8>, budget_left: AddBudget, icc: Option<Vec<u8>>) -> Result<IntakeResult, SkipReason> {
    crate::intake::parse(&bytes, icc.as_deref(), String::new(), Some(&budget_left))
}

/// Supply raw RGBA for JPEG and Flutter's encoded PNG bytes otherwise.
pub fn finish_decoded(rgba: Vec<u8>, width: u32, height: u32, jpeg: bool, name: String, budget_left: AddBudget) -> Result<IntakeResult, SkipReason> {
    crate::intake::finish(rgba, width, height, jpeg, name, &budget_left)
}

pub fn fixture_image(bytes: Vec<u8>, width: u32, height: u32, jpeg: bool) -> Option<IntakeItem> {
    if !cfg!(debug_assertions) && option_env!("CANVELIS_EMBED_BENCH").is_none() {
        return None;
    }
    if !(1..=document::MAX_IMAGE_DIM_PX).contains(&width)
        || !(1..=document::MAX_IMAGE_DIM_PX).contains(&height)
        || bytes.is_empty() || bytes.len() > crate::embed::MAX_INPUT_BYTES {
        return None;
    }
    Some(IntakeItem {
        sha256: Sha256::digest(&bytes).into(), bytes: bytes.into(), width_px: width, height_px: height,
        mime: if jpeg { ImageMime::Jpeg } else { ImageMime::Png }, name: String::new(),
    })
}

pub enum EmbedChange {
    Added(Option<u64>, usize, Embed),
    Removed(Option<u64>, usize, Embed),
    Placed {
        id: u32, before: EmbedPlace, after: EmbedPlace,
        before_scene: Option<u64>, after_scene: Option<u64>,
        before_index: usize, after_index: usize,
    },
    Reordered { id: u32, scene: Option<u64>, from: usize, to: usize },
}

enum UndoAction {
    Edit { strokes: Vec<(u64, Change)>, embeds: Vec<EmbedChange> },
    Paper {
        edits: Vec<(u64, PaperSpecOut, PaperSpecOut)>,
        default_change: Option<(PaperSpecOut, PaperSpecOut)>,
    },
    PageInserted {
        index: usize,
        slot: Option<PageSlot>,
        removed_bookmarks: Vec<(usize, DocumentBookmark)>,
    },
    PageDeleted {
        index: usize,
        slot: Option<PageSlot>,
        removed_bookmarks: Vec<(usize, DocumentBookmark)>,
    },
    PageMoved {
        from: usize,
        to: usize,
    },
}

#[flutter_rust_bridge::frb(ignore)]
pub struct Core {
    pub camera: Camera,
    space: SpaceData,
    infinite_zoom: bool,
    assets: Vec<ImageAsset>,
    canvas_generation: u64,
    next_embed_id: u64,
    floating_embeds: Vec<Embed>,
    /// The floating embed being dragged and its place when the drag began.
    floating_drag: Option<(u32, EmbedPlace)>,
    missing_asset_ids: HashSet<u32>,
    next_asset_id: u32,
    active_page_idx: usize,
    needs_initial_fit: bool,
    active: Option<(u64, Stroke)>,
    active_page_id: u64,
    erasing: Option<Erasing>,
    tool: Tool,
    /// The pen and the highlighter: color, then width in screen pixels when a stroke starts.
    pen: (u32, f32),
    highlighter: (u32, f32),
    smoothing: usize,
    undo: Vec<UndoAction>,
    redo: Vec<UndoAction>,
    prediction: bool,
    active_mesh: Mesh,
    viewport: [f64; 2],
    select_mode: SelectMode,
    selection: Vec<(usize, usize)>,
    selected_embeds: Vec<u32>,
    selection_page_id: u64,
    selecting: Option<Selecting>,
    floating: Option<(Mesh, Vec<StyleRun>)>,
    clipboard: Vec<Clip>,
    restyled: bool,
    bookmarks: Vec<DocumentBookmark>,
    view_history: Vec<(Camera, bool)>,
    framed_embed_view: Option<Camera>,
    minimap_frozen: Option<(CanvasPos, i64, f64, [f64; 4])>,
    nav_rev: u64,
    minimap_cache: Option<(u64, [u64; 3], MinimapSnapshot)>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Drag { Move, Resize, Rotate }

enum Selecting {
    Lasso { id: u64, points: Vec<[f64; 2]>, target_page_id: Option<u64> },
    Drag { id: u64, kind: Drag, pivot: [f64; 2], start: [f64; 2], now: [f64; 2], size: f64 },
}

impl Selecting {
    fn id(&self) -> u64 { match self { Self::Lasso { id, .. } | Self::Drag { id, .. } => *id } }
}

fn corners(a: [f64; 2], b: [f64; 2]) -> [[f64; 2]; 4] { [a, [b[0], a[1]], b, [a[0], b[1]]] }

/// A pinned place scaled by `k` around the screen point `pivot`, then moved `d` screen px. The
/// origin is refined to the view's level first, so a small move keeps its precision when zoomed in.
fn moved_place(
    origin: &CanvasPos, size: [f64; 2], cam: &Camera, [w, h]: [f64; 2], pivot: [f64; 2], k: f64, d: [f64; 2],
) -> Option<EmbedPlace> {
    let level = origin.level.max(cam.view_level);
    let units = cell_scale(origin.level, level, 1.0);
    let origin = origin.at_level(level);
    let scale = cell_scale(level, cam.view_level, cam.zoom);
    let p = cam.canvas_to_screen(&origin, w, h);
    let delta: [f64; 2] = std::array::from_fn(|i| ((k - 1.0) * (p[i] - pivot[i]) + d[i]) / scale);
    let size = size.map(|side| side * units * k);
    (delta.iter().chain(&size).all(|v| v.is_finite()) && size.iter().all(|v| *v > 0.0))
        .then(|| EmbedPlace::Pinned { origin: origin.shifted(delta), size })
}

struct Erasing {
    id: u64,
    last: [f64; 2],
    mode: EraseMode,
    changes: Vec<(u64, Change)>,
}

type ActiveStrokeParts = (
    Mesh,
    Option<StyleRun>,
    Option<Transform>,
    Option<(ScreenPoint, ScreenPoint)>,
);

impl Default for Core {
    fn default() -> Self {
        Self {
            camera: Camera::default(),
            space: SpaceData::Infinite { scene: Scene::default(), paper: PaperSpecOut::default() },
            infinite_zoom: true,
            assets: Vec::new(),
            canvas_generation: 0,
            next_embed_id: 1,
            floating_embeds: vec![],
            floating_drag: None,
            missing_asset_ids: HashSet::new(),
            next_asset_id: 1,
            active_page_idx: 0,
            needs_initial_fit: false,
            active: None,
            active_page_id: 0,
            erasing: None,
            tool: Tool::Draw,
            pen: (StrokeStyle::DEFAULT_PEN.color, PEN_WIDTH_PX),
            highlighter: (DEFAULT_HIGHLIGHTER_COLOR, HIGHLIGHTER_WIDTH_PX),
            smoothing: 0,
            undo: Vec::new(),
            redo: Vec::new(),
            prediction: false,
            active_mesh: Mesh::default(),
            viewport: [0.0; 2],
            select_mode: SelectMode::Lasso,
            selection: Vec::new(),
            selected_embeds: Vec::new(),
            selection_page_id: 0,
            selecting: None,
            floating: None,
            clipboard: Vec::new(),
            restyled: false,
            bookmarks: Vec::new(),
            view_history: Vec::new(),
            framed_embed_view: None,
            minimap_frozen: None,
            nav_rev: 0,
            minimap_cache: None,
        }
    }
}

fn validate_bookmark_name(name: &str, existing: &[DocumentBookmark], skip: Option<usize>) -> Result<String, String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err("Enter a bookmark name".to_string());
    }
    if trimmed.chars().count() > 80 || trimmed.len() > document::MAX_BOOKMARK_NAME_BYTES {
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

fn brush(color: u32, width_px: f32, max_px: f32) -> Option<(u32, f32)> {
    width_px.is_finite().then(|| (color | 0xFF00_0000, width_px.clamp(1.0, max_px)))
}

fn page_rects_for(pages: &[PageSlot]) -> Vec<[f64; 4]> {
    page_rects(pages.iter().map(|page| (page.width_mm, page.height_mm)))
}

/// Each page's rectangle in level-0 pixels: stacked top down with the gap, centered on x = 0.
pub(crate) fn page_rects(sizes_mm: impl Iterator<Item = (f64, f64)>) -> Vec<[f64; 4]> {
    let mut rects = Vec::new();
    let mut y = 0.0;
    for (width_mm, height_mm) in sizes_mm {
        let w = width_mm * PX_PER_MM;
        let h = height_mm * PX_PER_MM;
        rects.push([-w / 2.0, y, w / 2.0, y + h]);
        y += h + PAGE_GAP_PX;
    }
    rects
}

pub(crate) fn page_camera_for(camera: &Camera, rect: [f64; 4]) -> Camera {
    Camera {
        pos: camera.pos.shifted_from_level([-rect[0], -rect[1]], 0),
        view_level: camera.view_level,
        zoom: camera.zoom,
    }
}

pub(crate) fn effective_spacing_mm(paper: &PaperSpecOut) -> f32 {
    match paper.pattern {
        PaperPattern::CustomPattern => paper.spacing_mm,
        _ => 8.0,
    }
}

pub(crate) fn normalize_scale_to_camera(
    center_world: [f64; 2],
    ref_origin: &CanvasPos,
    ref_level: i64,
    mut scale: f64,
) -> Camera {
    if !scale.is_finite() || scale <= 0.0 {
        scale = 1.0;
    }
    let mut level = ref_level;
    while scale >= LEVEL_SCALE {
        let Some(next) = level.checked_add(1).filter(|l| *l <= 4000) else { break; };
        level = next;
        scale /= LEVEL_SCALE;
    }
    while scale < 1.0 {
        let Some(prev) = level.checked_sub(1).filter(|l| *l >= -4000) else { break; };
        level = prev;
        scale *= LEVEL_SCALE;
    }
    let zoom = scale.clamp(1.0, LEVEL_SCALE - 1e-6);
    let pos = ref_origin.shifted_from_level(center_world, ref_level).at_level(level);
    Camera { pos, view_level: level, zoom }
}

fn move_slot<T>(vec: &mut Vec<T>, from: usize, to: usize) {
    let item = vec.remove(from);
    vec.insert(to, item);
}

fn embed_lists<'a>(space: &'a SpaceData, floating: &'a [Embed]) -> impl Iterator<Item = (Option<u64>, &'a [Embed])> {
    let (infinite, pages) = match space {
        SpaceData::Infinite { scene, .. } => (Some((Some(0_u64), scene.embeds.as_slice())), &[][..]),
        SpaceData::Pages { pages, .. } => (None, pages.as_slice()),
    };
    infinite.into_iter().chain(pages.iter().map(|p| (Some(p.id), p.scene.embeds.as_slice())))
        .chain(std::iter::once((None, floating)))
}

fn collect_referenced_asset_ids(space: &SpaceData, floating: &[Embed]) -> (HashSet<u32>, HashSet<u32>) {
    let mut ids = HashSet::new();
    match space {
        SpaceData::Infinite { paper, .. } => {
            if let Some(id) = paper.image_asset_id {
                ids.insert(id);
            }
        }
        SpaceData::Pages { default_paper, cover, pages, .. } => {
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

fn sanitize_paper_against_assets(
    mut spec: PaperSpecOut,
    space_kind: SpaceKind,
    asset_map: &HashMap<u32, u32>,
    valid_assets: &HashSet<u32>,
) -> PaperSpecOut {
    spec.spacing_mm = if spec.spacing_mm.is_finite() {
        spec.spacing_mm.clamp(document::MIN_CUSTOM_SPACING_MM, document::MAX_CUSTOM_SPACING_MM)
    } else {
        8.0
    };
    spec.margin_mm = if spec.margin_mm.is_finite() {
        spec.margin_mm.clamp(document::MIN_CUSTOM_MARGIN_MM, document::MAX_CUSTOM_MARGIN_MM)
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
    if document::validate_paper(&spec, space_kind, valid_assets).is_err() {
        PaperSpecOut { paper_color: spec.paper_color, ..PaperSpecOut::default() }
    } else {
        spec
    }
}

impl Core {
    fn bump_nav(&mut self) {
        self.nav_rev = self.nav_rev.wrapping_add(1);
        self.minimap_cache = None;
    }

    fn space_kind(&self) -> SpaceKind {
        match self.space {
            SpaceData::Infinite { .. } => SpaceKind::Infinite,
            SpaceData::Pages { .. } => SpaceKind::Pages,
        }
    }

    fn asset_id_set(&self) -> HashSet<u32> {
        self.assets.iter().map(|a| a.id).collect()
    }

    fn normal_zoom_bounds(&self) -> (f64, f64) {
        let min_mag = match &self.space {
            SpaceData::Infinite { .. } => NORMAL_MIN_MAG,
            SpaceData::Pages { page_width_mm, page_height_mm, pages, .. } => {
                let page = pages.get(self.active_page_idx);
                let w_px = page.map_or(*page_width_mm, |p| p.width_mm) * PX_PER_MM;
                let h_px = page.map_or(*page_height_mm, |p| p.height_mm) * PX_PER_MM;
                if self.viewport[0] > 0.0 && self.viewport[1] > 0.0 && w_px > 0.0 && h_px > 0.0 {
                    let fit_one = ((0.88 * self.viewport[0]) / w_px)
                        .min((0.88 * self.viewport[1]) / h_px)
                        .clamp(0.02, NORMAL_MIN_MAG);
                    NORMAL_MIN_MAG.min(fit_one)
                } else {
                    NORMAL_MIN_MAG
                }
            }
        };
        (min_mag, NORMAL_MAX_MAG)
    }

    fn clamp_pages_camera(&mut self) {
        if self.viewport[0] <= 0.0 || self.viewport[1] <= 0.0 {
            return;
        }
        let SpaceData::Pages { pages, .. } = &self.space else { return; };
        if pages.is_empty() {
            return;
        }
        let rects = page_rects_for(pages);
        let scale = cell_scale(0, self.camera.view_level, self.camera.zoom);
        if !scale.is_finite() || scale <= 0.0 {
            return;
        }
        let vw = self.viewport[0];
        let vh = self.viewport[1];
        let max_half_w = rects.iter().map(|r| ((r[2] - r[0]) * 0.5).abs()).fold(0.0_f64, f64::max);
        let stack_top = rects.first().map_or(0.0, |r| r[1]);
        let stack_bottom = rects.last().map_or(0.0, |r| r[3]);
        let stack_center_y = (stack_top + stack_bottom) * 0.5;
        let stack_half_h = ((stack_bottom - stack_top) * 0.5).max(0.0);

        let cam = self.camera.pos.relative_to(&CanvasPos::default(), 0, 1.0);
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
            self.camera = normalize_scale_to_camera([clamped_x, clamped_y], &CanvasPos::default(), 0, scale);
        }
    }

    fn clamp_camera_to_normal_zoom(&mut self) {
        let (min_mag, max_mag) = self.normal_zoom_bounds();
        let cur_mag = cell_scale(0, self.camera.view_level, self.camera.zoom);
        if !cur_mag.is_finite() || cur_mag <= 0.0 {
            self.camera = Camera::default();
            return;
        }
        let target_mag = cur_mag.clamp(min_mag, max_mag);
        if (target_mag - cur_mag).abs() > 1e-12 {
            let factor = target_mag / cur_mag;
            self.camera.zoom_at(
                self.viewport[0] / 2.0,
                self.viewport[1] / 2.0,
                factor,
                self.viewport[0],
                self.viewport[1],
            );
        }
    }

    fn check_paper_asset(&self, id: Option<u32>, len: usize) -> Result<(), String> {
        let (paper, _) = collect_referenced_asset_ids(&self.space, &self.floating_embeds);
        if len > document::MAX_IMAGE_ASSET_BYTES {
            return Err("Images must be at most 4 MiB".into());
        }
        if id.is_some_and(|id| paper.contains(&id)) { return Ok(()); }
        if paper.len() >= MAX_IMAGE_ASSETS {
            return Err(format!("Maximum of {MAX_IMAGE_ASSETS} images reached"));
        }
        let total: usize = self.assets.iter().filter(|a| paper.contains(&a.id)).map(|a| a.bytes.len()).sum();
        if len > MAX_TOTAL_ASSET_BYTES.saturating_sub(total) {
            return Err("Total image size in this canvas is too large".into());
        }
        Ok(())
    }

    fn register_asset_internal(&mut self, item: &IntakeItem, paper: bool) -> Result<u32, String> {
        let mut matches = self.assets.iter().filter(|a| a.sha256 == item.sha256);
        let mut existing = matches.next();
        if matches.next().is_some() {
            let (papers, images) = collect_referenced_asset_ids(&self.space, &self.floating_embeds);
            let referenced = if paper { papers } else { images };
            existing = self.assets.iter().find(|a| a.sha256 == item.sha256 && referenced.contains(&a.id)).or(existing);
        }
        if paper {
            self.check_paper_asset(existing.map(|a| a.id), item.bytes.len())?;
        }
        if let Some(asset) = existing { return Ok(asset.id); }
        let id = self.allocate_asset_id();
        self.assets.push(ImageAsset {
            id, mime: item.mime, width_px: item.width_px, height_px: item.height_px,
            bytes: item.bytes.clone(), sha256: item.sha256,
        });
        Ok(id)
    }

    fn allocate_asset_id(&mut self) -> u32 {
        let mut id = self.next_asset_id;
        while self.assets.iter().any(|a| a.id == id) || self.missing_asset_ids.contains(&id)
        {
            id = id.wrapping_add(1).max(1);
        }
        self.next_asset_id = id.wrapping_add(1).max(1);
        id
    }

    #[cfg(test)]
    pub(crate) fn infinite_scene(&self) -> &Scene {
        match &self.space {
            SpaceData::Infinite { scene, .. } => scene,
            SpaceData::Pages { .. } => panic!("expected Infinite space"),
        }
    }

    pub(crate) fn infinite_scene_mut(&mut self) -> &mut Scene {
        match &mut self.space {
            SpaceData::Infinite { scene, .. } => scene,
            SpaceData::Pages { .. } => panic!("expected Infinite space"),
        }
    }

    fn hit_page_at(&self, x: f64, y: f64) -> Option<(usize, u64, [f64; 4])> {
        let SpaceData::Pages { pages, .. } = &self.space else { return None; };
        let rects = page_rects_for(pages);
        let origin_zero = CanvasPos::default();
        for (idx, (page, rect)) in pages.iter().zip(rects).enumerate() {
            let page_cam = page_camera_for(&self.camera, rect);
            let local = page_cam
                .screen_to_canvas(x, y, self.viewport[0], self.viewport[1])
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

    fn page_rect_by_id(&self, page_id: u64) -> Option<(usize, [f64; 4])> {
        let SpaceData::Pages { pages, .. } = &self.space else { return None; };
        let rects = page_rects_for(pages);
        pages
            .iter()
            .zip(rects)
            .enumerate()
            .find(|(_, (p, _))| p.id == page_id)
            .map(|(idx, (_, rect))| (idx, rect))
    }

    fn page_camera_for_id(&self, page_id: u64) -> Option<Camera> {
        match &self.space {
            SpaceData::Infinite { .. } => (page_id == 0).then(|| self.camera.clone()),
            SpaceData::Pages { .. } => self
                .page_rect_by_id(page_id)
                .map(|(_, rect)| page_camera_for(&self.camera, rect)),
        }
    }

    fn scene_by_id_mut(&mut self, page_id: u64) -> Option<&mut Scene> {
        match &mut self.space {
            SpaceData::Infinite { scene, .. } => (page_id == 0).then_some(scene),
            SpaceData::Pages { pages, .. } => pages.iter_mut().find(|p| p.id == page_id).map(|p| &mut p.scene),
        }
    }

    fn active_selection_context(&self) -> Option<(&Scene, Camera)> {
        match &self.space {
            SpaceData::Infinite { scene, .. } => Some((scene, self.camera.clone())),
            SpaceData::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                pages
                    .iter()
                    .zip(rects)
                    .find(|(p, _)| p.id == self.selection_page_id)
                    .map(|(p, rect)| (&p.scene, page_camera_for(&self.camera, rect)))
            }
        }
    }

    fn for_each_scene_mut(&mut self, mut f: impl FnMut(u64, &mut Scene)) {
        match &mut self.space {
            SpaceData::Infinite { scene, .. } => f(0, scene),
            SpaceData::Pages { pages, .. } => {
                for page in pages {
                    f(page.id, &mut page.scene);
                }
            }
        }
    }

    pub fn load_scene(&mut self, seed: u64, strokes: u32) {
        let mut scene = Scene::default();
        scene.load_scene(seed, strokes);
        self.camera = Camera::default();
        self.space = SpaceData::Infinite { scene, paper: PaperSpecOut::default() };
        self.infinite_zoom = true;
        self.canvas_generation = self.canvas_generation.wrapping_add(1);
        self.next_embed_id = 1;
        self.floating_embeds.clear();
        self.floating_drag = None;
        self.missing_asset_ids.clear();
        self.assets.clear();
        self.next_asset_id = 1;
        self.active_page_idx = 0;
        self.needs_initial_fit = false;
        self.active = None;
        self.active_page_id = 0;
        self.erasing = None;
        self.selection.clear();
        self.selected_embeds.clear();
        self.selection_page_id = 0;
        self.selecting = None;
        self.floating = None;
        self.restyled = false;
        self.undo.clear();
        self.redo.clear();
        self.bookmarks.clear();
        self.view_history.clear();
        self.framed_embed_view = None;
        self.minimap_frozen = None;
        self.active_mesh.clear();
        self.bump_nav();
    }

    pub fn new_configured_canvas(&mut self, config: NewCanvasConfig) {
        self.camera = Camera::default();
        self.canvas_generation = self.canvas_generation.wrapping_add(1);
        self.next_embed_id = 1;
        self.floating_embeds.clear();
        self.floating_drag = None;
        self.missing_asset_ids.clear();
        self.assets.clear();
        self.next_asset_id = 1;
        self.space = SpaceData::Infinite { scene: Scene::default(), paper: PaperSpecOut::default() };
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
            let remapped = CoverSpecOut {
                image_asset_id: config
                    .cover
                    .image_asset_id
                    .and_then(|id| asset_map.get(&id).copied()),
                ..config.cover
            };
            CoverKind::from_out(&remapped).unwrap_or(CoverKind::None)
        } else {
            CoverKind::None
        };

        self.infinite_zoom = if config.space_kind == SpaceKind::Pages {
            false
        } else {
            config.infinite_zoom
        };
        self.active_page_idx = 0;
        self.active = None;
        self.active_page_id = 0;
        self.erasing = None;
        self.selection.clear();
        self.selected_embeds.clear();
        self.selection_page_id = 0;
        self.selecting = None;
        self.floating = None;
        self.restyled = false;
        self.undo.clear();
        self.redo.clear();
        self.bookmarks.clear();
        self.view_history.clear();
        self.framed_embed_view = None;
        self.minimap_frozen = None;
        self.active_mesh.clear();

        match config.space_kind {
            SpaceKind::Infinite => {
                self.space = SpaceData::Infinite { scene: Scene::default(), paper: default_paper };
                self.needs_initial_fit = false;
            }
            SpaceKind::Pages => {
                let first_page = PageSlot {
                    id: 1,
                    width_mm: w_mm,
                    height_mm: h_mm,
                    paper: default_paper.clone(),
                    scene: Scene::default(),
                };
                self.space = SpaceData::Pages {
                    page_width_mm: w_mm,
                    page_height_mm: h_mm,
                    default_paper,
                    cover,
                    pages: vec![first_page],
                    next_page_id: 2,
                };
                self.camera = Camera {
                    pos: CanvasPos::default().shifted([0.0, (h_mm * PX_PER_MM) / 2.0]),
                    view_level: 0,
                    zoom: 1.0,
                };
                self.needs_initial_fit = true;
                if self.viewport[0] > 0.0 && self.viewport[1] > 0.0 {
                    self.frame_page_internal(0, 1, false);
                    self.needs_initial_fit = false;
                }
            }
        }
        self.bump_nav();
    }

    pub fn canvas_space_info(&self) -> CanvasSpaceInfo {
        match &self.space {
            SpaceData::Infinite { paper, .. } => CanvasSpaceInfo {
                space_kind: SpaceKind::Infinite,
                infinite_zoom: self.infinite_zoom,
                page_width_mm: 210.0,
                page_height_mm: 297.0,
                page_count: 0,
                active_page_index: 0,
                default_paper: paper.clone(),
                cover: CoverSpecOut::none(),
            },
            SpaceData::Pages {
                page_width_mm,
                page_height_mm,
                default_paper,
                cover,
                pages,
                ..
            } => CanvasSpaceInfo {
                space_kind: SpaceKind::Pages,
                infinite_zoom: self.infinite_zoom,
                page_width_mm: *page_width_mm,
                page_height_mm: *page_height_mm,
                page_count: pages.len() as u32,
                active_page_index: self.active_page_idx.min(pages.len().saturating_sub(1)) as u32,
                default_paper: pages
                    .get(self.active_page_idx)
                    .map_or_else(|| default_paper.clone(), |p| p.paper.clone()),
                cover: cover.to_out(),
            },
        }
    }

    pub fn list_pages(&self) -> Vec<PageSummaryOut> {
        let SpaceData::Pages { pages, .. } = &self.space else { return Vec::new(); };
        pages
            .iter()
            .enumerate()
            .map(|(i, p)| PageSummaryOut {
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
        document::validate_image_params(&bytes, width_px, height_px, mime)?;
        if bytes.len() > document::MAX_IMAGE_ASSET_BYTES {
            return Err("Images must be at most 4 MiB".into());
        }
        self.register_asset_internal(&IntakeItem {
            sha256: Sha256::digest(&bytes).into(), bytes: bytes.into(), width_px, height_px, mime, name: String::new(),
        }, true)
    }

    pub fn image_asset_bytes(&self, asset_id: u32) -> Option<Vec<u8>> {
        self.assets.iter().find(|a| a.id == asset_id).map(|a| a.bytes.to_vec())
    }

    pub fn set_infinite_zoom(&mut self, enable: bool) -> Option<String> {
        if enable {
            if self.space_kind() == SpaceKind::Pages {
                return Some("Pages canvases use limited zoom (1/10× to 16×).".to_string());
            }
            if !self.infinite_zoom {
                self.infinite_zoom = true;
                self.bump_nav();
            }
            return None;
        }
        if !self.infinite_zoom {
            return None;
        }
        let (min_mag, _) = self.normal_zoom_bounds();
        let blocked = match &self.space {
            SpaceData::Infinite { scene, .. } => scene.has_ink_beyond_normal_zoom(None, min_mag),
            SpaceData::Pages { pages, .. } => pages.iter().any(|page| {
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
        self.infinite_zoom = false;
        self.clamp_camera_to_normal_zoom();
        self.bump_nav();
        None
    }

    pub fn set_paper(&mut self, spec: PaperSpecOut, all_pages: bool) -> Option<String> {
        if !self.idle() {
            return Some("Finish the active stroke first".to_string());
        }
        if let Some(asset) = self.assets.iter().find(|a| Some(a.id) == spec.image_asset_id) {
            if let Err(err) = self.check_paper_asset(Some(asset.id), asset.bytes.len()) { return Some(err); }
        }
        let valid_assets = self.asset_id_set();
        if let Err(err) = document::validate_paper(&spec, self.space_kind(), &valid_assets) {
            return Some(err);
        }
        match &mut self.space {
            SpaceData::Infinite { scene, paper } => {
                if *paper == spec {
                    return None;
                }
                let prev = paper.clone();
                *paper = spec.clone();
                scene.invalidate_tiles();
                self.record_action(UndoAction::Paper {
                    edits: vec![(0, prev, spec)],
                    default_change: None,
                });
            }
            SpaceData::Pages { default_paper, pages, .. } => {
                let mut edits = Vec::new();
                if all_pages {
                    for page in pages.iter_mut() {
                        if page.paper != spec {
                            edits.push((page.id, page.paper.clone(), spec.clone()));
                            page.paper = spec.clone();
                            page.scene.invalidate_tiles();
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
                    let idx = self.active_page_idx.min(pages.len().saturating_sub(1));
                    let page = &mut pages[idx];
                    if page.paper == spec {
                        return None;
                    }
                    let prev = page.paper.clone();
                    page.paper = spec.clone();
                    page.scene.invalidate_tiles();
                    edits.push((page.id, prev, spec));
                    self.record_action(UndoAction::Paper { edits, default_change: None });
                }
            }
        }
        None
    }

    pub fn set_cover(&mut self, cover_out: CoverSpecOut) -> Option<String> {
        if !self.idle() {
            return Some("Finish the active stroke first".to_string());
        }
        let kind = match CoverKind::from_out(&cover_out) {
            Ok(k) => k,
            Err(e) => return Some(e),
        };
        if let CoverKind::Image { asset_id } = kind {
            let Some(asset) = self.assets.iter().find(|a| a.id == asset_id) else {
                return Some("Selected cover image is missing".to_string());
            };
            if let Err(err) = self.check_paper_asset(Some(asset_id), asset.bytes.len()) { return Some(err); }
        }
        let SpaceData::Pages { cover, .. } = &mut self.space else {
            return Some("Covers are available on Pages canvases only".to_string());
        };
        *cover = kind;
        self.bump_nav();
        None
    }

    pub fn add_page(&mut self, after_active: bool) -> u32 {
        if !self.idle() {
            return self.active_page_idx as u32;
        }
        self.clear_selection();
        let SpaceData::Pages {
            page_width_mm,
            page_height_mm,
            default_paper,
            pages,
            next_page_id,
            ..
        } = &mut self.space
        else {
            return 0;
        };
        if pages.len() >= MAX_PAGES {
            return self.active_page_idx.min(pages.len().saturating_sub(1)) as u32;
        }
        let cur_idx = self.active_page_idx.min(pages.len() - 1);
        let insert_idx = if after_active { cur_idx + 1 } else { pages.len() };
        let paper = pages
            .get(cur_idx)
            .map_or_else(|| default_paper.clone(), |p| p.paper.clone());
        let id = *next_page_id;
        *next_page_id = id.wrapping_add(1).max(1);
        pages.insert(
            insert_idx,
            PageSlot {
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
        self.active_page_idx = insert_idx;
        self.frame_page_internal(insert_idx, 0, true);
        insert_idx as u32
    }

    pub fn duplicate_page(&mut self, index: u32) -> bool {
        if !self.idle() {
            return false;
        }
        self.clear_selection();
        let SpaceData::Pages { pages, next_page_id, .. } = &mut self.space else { return false; };
        let idx = index as usize;
        if idx >= pages.len() || pages.len() >= MAX_PAGES {
            return false;
        }
        let count = pages[idx].scene.embeds.len();
        if self.floating_embeds.len() + pages.iter().map(|p| p.scene.embeds.len()).sum::<usize>() + count > MAX_EMBEDS
            || self.next_embed_id + count as u64 > u64::from(u32::MAX) + 1
        {
            return false;
        }
        let mut cloned_scene = Scene::default();
        cloned_scene.load_document(pages[idx].scene.document());
        cloned_scene.embeds = pages[idx].scene.embeds.clone();
        for e in &mut cloned_scene.embeds {
            e.id = self.next_embed_id as u32;
            self.next_embed_id += 1;
        }
        let id = *next_page_id;
        *next_page_id = id.wrapping_add(1).max(1);
        let cloned = PageSlot {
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
        self.active_page_idx = insert_idx;
        self.frame_page_internal(insert_idx, 0, true);
        true
    }

    pub fn move_page(&mut self, from_index: u32, to_index: u32) -> bool {
        if !self.idle() {
            return false;
        }
        self.clear_selection();
        let SpaceData::Pages { pages, .. } = &mut self.space else { return false; };
        let from = from_index as usize;
        let to = to_index as usize;
        if from >= pages.len() || to >= pages.len() || from == to {
            return false;
        }
        move_slot(pages, from, to);
        self.record_action(UndoAction::PageMoved { from, to });
        self.active_page_idx = to;
        self.frame_page_internal(to, 0, false);
        true
    }

    pub fn delete_page(&mut self, index: u32) -> Option<String> {
        if !self.idle() {
            return Some("Finish the active stroke first".to_string());
        }
        self.clear_selection();
        let (removed, new_len) = {
            let SpaceData::Pages { pages, .. } = &mut self.space else {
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
        let idx = index as usize;
        let removed_bookmarks = self.remove_bookmarks_for_page(removed.id);
        self.record_action(UndoAction::PageDeleted {
            index: idx,
            slot: Some(removed),
            removed_bookmarks,
        });
        let target = idx.min(new_len - 1);
        self.active_page_idx = target;
        self.frame_page_internal(target, 0, false);
        None
    }

    fn remove_bookmarks_for_page(&mut self, page_id: u64) -> Vec<(usize, DocumentBookmark)> {
        let mut removed = Vec::new();
        let mut i = 0;
        let mut orig_idx = 0;
        while i < self.bookmarks.len() {
            if self.bookmarks[i].page_id == page_id {
                removed.push((orig_idx, self.bookmarks.remove(i)));
            } else {
                i += 1;
            }
            orig_idx += 1;
        }
        removed
    }

    fn restore_bookmarks(&mut self, entries: &[(usize, DocumentBookmark)]) {
        for (idx, bookmark) in entries {
            let at = (*idx).min(self.bookmarks.len());
            self.bookmarks.insert(at, bookmark.clone());
        }
    }

    pub fn jump_to_page(&mut self, index: u32, fit_mode: u8) -> bool {
        if self.selecting.is_some() {
            return false;
        }
        let SpaceData::Pages { pages, .. } = &self.space else { return false; };
        let idx = index as usize;
        if idx >= pages.len() {
            return false;
        }
        self.needs_initial_fit = false;
        self.active_page_idx = idx;
        self.frame_page_internal(idx, fit_mode, true);
        true
    }

    fn frame_page_internal(&mut self, index: usize, fit_mode: u8, push_history: bool) {
        let SpaceData::Pages { pages, .. } = &self.space else { return; };
        let Some(&rect) = page_rects_for(pages).get(index) else { return; };
        let vw = self.viewport[0].max(1.0);
        let vh = self.viewport[1].max(1.0);
        let page_w = (rect[2] - rect[0]).max(1.0);
        let page_h = (rect[3] - rect[1]).max(1.0);

        let cur_mag = cell_scale(0, self.camera.view_level, self.camera.zoom);
        let raw_scale = match fit_mode {
            1 => ((vw * 0.90) / page_w).min((vh * 0.90) / page_h),
            2 => (vw * 0.94) / page_w,
            _ => cur_mag,
        };
        let scale = if !self.infinite_zoom {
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
        if target != self.camera {
            if push_history {
                self.push_view_history();
            }
            self.camera = target;
        }
        self.active_page_idx = index;
        self.bump_nav();
    }

    pub fn invalidate_tiles(&mut self) {
        self.for_each_scene_mut(|_, s| s.invalidate_tiles());
    }

    pub fn defer_meshes(&mut self, tiles: Vec<u64>) {
        match &mut self.space {
            SpaceData::Infinite { scene, .. } => {
                scene.deferred = tiles.into_iter().collect();
            }
            SpaceData::Pages { pages, .. } => {
                for page in pages.iter_mut() {
                    page.scene.deferred.clear();
                }
                for composite in tiles {
                    let page_id = composite >> 32;
                    let local_id = composite & 0xFFFF_FFFF;
                    if page_id == 0 {
                        if let Some(first) = pages.first_mut() {
                            first.scene.deferred.insert(local_id);
                        }
                    } else if let Some(page) = pages.iter_mut().find(|p| (p.id & 0xFFFF_FFFF) == page_id) {
                        page.scene.deferred.insert(local_id);
                    }
                }
            }
        }
    }

    pub fn visible_tiles(&mut self) -> Vec<VisibleTile> {
        let mut tiles = Vec::new();
        match &mut self.space {
            SpaceData::Infinite { scene, .. } => {
                scene.frame(&self.camera, self.viewport[0], self.viewport[1], &mut tiles);
            }
            SpaceData::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                for (page, rect) in pages.iter_mut().zip(rects) {
                    let page_cam = page_camera_for(&self.camera, rect);
                    let mut page_tiles = Vec::new();
                    page.scene.frame(&page_cam, self.viewport[0], self.viewport[1], &mut page_tiles);
                    let prefix = (page.id & 0xFFFF_FFFF) << 32;
                    for mut tile in page_tiles {
                        tile.id = prefix | (tile.id & 0xFFFF_FFFF);
                        tiles.push(tile);
                    }
                }
            }
        }
        tiles
    }

    pub fn pointer_down(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() || !self.idle() {
            return;
        }
        self.needs_initial_fit = false;
        let (kind, (color, width_px)) = match self.tool {
            Tool::Draw => (BrushKind::Pen, self.pen),
            Tool::Highlight => (BrushKind::Highlight, self.highlighter),
            Tool::ErasePart => return self.start_erase(id, x, y, EraseMode::Part),
            Tool::EraseStroke => return self.start_erase(id, x, y, EraseMode::Stroke),
            Tool::Select => return self.start_select(id, [x, y]),
        };

        let (page_id, page_cam) = match &self.space {
            SpaceData::Infinite { .. } => (0_u64, self.camera.clone()),
            SpaceData::Pages { .. } => {
                let Some((idx, pid, rect)) = self.hit_page_at(x, y) else {
                    return;
                };
                self.active_page_idx = idx;
                self.bump_nav();
                (pid, page_camera_for(&self.camera, rect))
            }
        };

        let anchor = page_cam
            .screen_to_canvas(x, y, self.viewport[0], self.viewport[1])
            .at_level(page_cam.view_level);
        let mut stroke = Stroke::new(anchor, (f64::from(width_px) / page_cam.zoom) as f32, page_cam.zoom)
            .styled(StrokeStyle { kind, color })
            .smoothed(self.smoothing);
        stroke.push(0.0, 0.0, pressure, t_us);
        self.active = Some((id, stroke));
        self.active_page_id = page_id;
    }

    pub fn pointer_move(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() {
            return;
        }
        match &mut self.selecting {
            Some(Selecting::Lasso { id: owner, points, .. }) if *owner == id => {
                if self.select_mode == SelectMode::Rectangle {
                    points.truncate(1);
                }
                points.push([x, y]);
                return;
            }
            Some(Selecting::Drag { id: owner, now, .. }) if *owner == id => {
                *now = [x, y];
                return;
            }
            _ => {}
        }
        if self.erasing.as_ref().is_some_and(|erasing| erasing.id == id) {
            self.erase_to(x, y);
            return;
        }
        if self.active.as_ref().is_some_and(|(active_id, _)| *active_id == id) {
            let Some(page_cam) = self.page_camera_for_id(self.active_page_id) else { return; };
            let (_, stroke) = self.active.as_mut().unwrap();
            let screen_anchor = page_cam.canvas_to_screen(&stroke.anchor, self.viewport[0], self.viewport[1]);
            let scale = cell_scale(stroke.anchor.level, page_cam.view_level, page_cam.zoom);
            stroke.push(
                ((x - screen_anchor[0]) / scale) as f32,
                ((y - screen_anchor[1]) / scale) as f32,
                pressure,
                t_us,
            );
        }
    }

    pub fn pointer_up(&mut self, id: u64, _t_us: u64) {
        if self.active.as_ref().is_some_and(|(active_id, _)| *active_id == id)
            || self.erasing.as_ref().is_some_and(|erasing| erasing.id == id)
            || self.selecting.as_ref().is_some_and(|selecting| selecting.id() == id)
        {
            self.finish_stroke();
        }
    }

    fn start_erase(&mut self, id: u64, x: f64, y: f64, mode: EraseMode) {
        self.erasing = Some(Erasing { id, last: [x, y], mode, changes: Vec::new() });
        self.erase_to(x, y);
    }

    fn erase_to(&mut self, x: f64, y: f64) {
        let Some(erasing) = &mut self.erasing else { return; };
        let before = erasing.changes.len();
        let sweep = [erasing.last, [x, y]];
        let mode = erasing.mode;
        match &mut self.space {
            SpaceData::Infinite { scene, .. } => {
                let mut local = Vec::new();
                scene.erase(&self.camera, self.viewport, sweep, ERASER_RADIUS_PX, mode, &mut local);
                for ch in local {
                    erasing.changes.push((0, ch));
                }
            }
            SpaceData::Pages { pages, .. } => {
                let rects = page_rects_for(pages);
                for (page, rect) in pages.iter_mut().zip(rects) {
                    let page_cam = page_camera_for(&self.camera, rect);
                    let mut local = Vec::new();
                    page.scene.erase(&page_cam, self.viewport, sweep, ERASER_RADIUS_PX, mode, &mut local);
                    for ch in local {
                        erasing.changes.push((page.id, ch));
                    }
                }
            }
        }
        let changed = erasing.changes.len() != before;
        erasing.last = [x, y];
        if changed {
            self.bump_nav();
        }
    }

    /// Ends the current draw or erase gesture and records it as one edit.
    pub fn finish_stroke(&mut self) {
        if let Some(selecting) = self.selecting.take() {
            return self.finish_select(selecting);
        }
        let changes: Vec<(u64, Change)> = match (self.active.take(), self.erasing.take()) {
            (Some((_, stroke)), _) => {
                let page_id = self.active_page_id;
                self.active_page_id = 0;
                self.scene_by_id_mut(page_id)
                    .and_then(|scene| scene.add(stroke))
                    .map(|ch| vec![(page_id, ch)])
                    .unwrap_or_default()
            }
            (None, Some(erasing)) => erasing.changes,
            (None, None) => Vec::new(),
        };
        if !changes.is_empty() {
            self.record_strokes(changes);
        }
        self.active_mesh.clear();
    }

    /// Drops the current gesture: live ink disappears and erased ink comes back.
    pub fn cancel_stroke(&mut self) {
        if self.selecting.take().is_some() {
            let pid = self.selection_page_id;
            let sel = std::mem::take(&mut self.selection);
            if let Some(scene) = self.scene_by_id_mut(pid) {
                scene.set_hidden(&sel, false);
            }
            self.selection = sel;
            self.floating = None;
            self.bump_nav();
        }
        self.active = None;
        self.active_page_id = 0;
        if let Some(erasing) = self.erasing.take() {
            let empty = erasing.changes.is_empty();
            self.apply_stroke_changes(&erasing.changes, false);
            if !empty {
                self.bump_nav();
            }
        }
        self.active_mesh.clear();
    }

    /// Any tool but Select clears the selection.
    pub fn set_tool(&mut self, tool: Tool) {
        if tool != Tool::Select {
            self.clear_selection();
        }
        self.tool = tool;
    }

    /// Pen color (made opaque) and width in pixels, from the next stroke.
    pub fn set_pen_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 64.0) {
            self.pen = style;
        }
    }

    /// Highlighter color (made opaque) and width in pixels, from the next stroke.
    pub fn set_highlighter_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 96.0) {
            self.highlighter = style;
        }
    }

    /// Smoothing strength from 0 (off) to 1; it applies from the next stroke.
    pub fn set_smoothing(&mut self, strength: f64) {
        if strength.is_finite() {
            self.smoothing = (strength.clamp(0.0, 1.0) * MAX_SMOOTHING as f64).round() as usize;
        }
    }

    fn idle(&self) -> bool {
        self.active.is_none() && self.erasing.is_none() && self.selecting.is_none()
    }
    pub fn can_undo(&self) -> bool { self.embeds_idle() && !self.undo.is_empty() }
    pub fn can_redo(&self) -> bool { self.embeds_idle() && !self.redo.is_empty() }

    fn apply_stroke_changes(&mut self, changes: &[(u64, Change)], forward: bool) {
        let mut by_page: HashMap<u64, Vec<Change>> = HashMap::new();
        for (pid, ch) in changes {
            by_page.entry(*pid).or_default().push(ch.clone());
        }
        for (pid, list) in by_page {
            if let Some(scene) = self.scene_by_id_mut(pid) {
                scene.apply_all(&list, forward);
            }
        }
    }

    fn apply_undo_action(&mut self, action: &mut UndoAction, forward: bool) {
        match action {
            UndoAction::Edit { strokes, embeds } => {
                self.apply_stroke_changes(strokes, forward);
                if forward {
                    for change in embeds.iter() { self.apply_embed_change(change, true); }
                } else {
                    for change in embeds.iter().rev() { self.apply_embed_change(change, false); }
                }
            }
            UndoAction::Paper { edits, default_change } => {
                for (pid, before, after) in edits.iter() {
                    let target = if forward { after } else { before };
                    match &mut self.space {
                        SpaceData::Infinite { scene, paper } if *pid == 0 => {
                            *paper = target.clone();
                            scene.invalidate_tiles();
                        }
                        SpaceData::Pages { pages, .. } => {
                            if let Some(page) = pages.iter_mut().find(|p| p.id == *pid) {
                                page.paper = target.clone();
                                page.scene.invalidate_tiles();
                            }
                        }
                        _ => {}
                    }
                }
                if let (Some((before, after)), SpaceData::Pages { default_paper, .. }) =
                    (default_change.as_ref(), &mut self.space)
                {
                    *default_paper = if forward { after.clone() } else { before.clone() };
                }
            }
            UndoAction::PageInserted { index, slot, removed_bookmarks } => {
                if forward {
                    let taken = slot.take().expect("slot missing on redo insert");
                    let at = {
                        let SpaceData::Pages { pages, .. } = &mut self.space else { return; };
                        let at = (*index).min(pages.len());
                        pages.insert(at, taken);
                        at
                    };
                    let restored_bm = std::mem::take(removed_bookmarks);
                    self.restore_bookmarks(&restored_bm);
                    self.active_page_idx = at;
                    self.frame_page_internal(at, 0, false);
                } else {
                    let removed_and_len = {
                        let SpaceData::Pages { pages, .. } = &mut self.space else { return; };
                        (*index < pages.len()).then(|| (pages.remove(*index), pages.len()))
                    };
                    if let Some((removed, new_len)) = removed_and_len {
                        *removed_bookmarks = self.remove_bookmarks_for_page(removed.id);
                        *slot = Some(removed);
                        let target = (*index).min(new_len.saturating_sub(1));
                        self.active_page_idx = target;
                        self.frame_page_internal(target, 0, false);
                    }
                }
            }
            UndoAction::PageDeleted { index, slot, removed_bookmarks } => {
                if forward {
                    let removed_and_len = {
                        let SpaceData::Pages { pages, .. } = &mut self.space else { return; };
                        (*index < pages.len() && pages.len() > 1)
                            .then(|| (pages.remove(*index), pages.len()))
                    };
                    if let Some((removed, new_len)) = removed_and_len {
                        *removed_bookmarks = self.remove_bookmarks_for_page(removed.id);
                        *slot = Some(removed);
                        let target = (*index).min(new_len - 1);
                        self.active_page_idx = target;
                        self.frame_page_internal(target, 0, false);
                    }
                } else {
                    let restored = slot.take().expect("slot missing on undo delete");
                    let at = if let SpaceData::Pages { pages, .. } = &mut self.space {
                        let at = (*index).min(pages.len());
                        pages.insert(at, restored);
                        at
                    } else {
                        return;
                    };
                    let restored_bm = std::mem::take(removed_bookmarks);
                    self.restore_bookmarks(&restored_bm);
                    self.active_page_idx = at;
                    self.frame_page_internal(at, 0, false);
                }
            }
            UndoAction::PageMoved { from, to } => {
                let (src, dst) = if forward { (*from, *to) } else { (*to, *from) };
                if let SpaceData::Pages { pages, .. } = &mut self.space {
                    if src < pages.len() && dst < pages.len() && src != dst {
                        move_slot(pages, src, dst);
                        self.active_page_idx = dst;
                        self.frame_page_internal(dst, 0, false);
                    }
                }
            }
        }
    }

    /// Reverts the last edit. Ignored while a gesture is in progress.
    pub fn undo(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        self.clear_selection();
        if let Some(mut action) = self.undo.pop() {
            self.apply_undo_action(&mut action, false);
            self.redo.push(action);
            self.bump_nav();
        }
    }

    /// Reapplies the last undone edit. Ignored while a gesture is in progress.
    pub fn redo(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        self.clear_selection();
        if let Some(mut action) = self.redo.pop() {
            self.apply_undo_action(&mut action, true);
            self.undo.push(action);
            self.bump_nav();
        }
    }

    fn push_view_history(&mut self) {
        if self.view_history.last().is_some_and(|(prev, _)| prev == &self.camera) {
            return;
        }
        if self.view_history.len() >= MAX_VIEW_HISTORY {
            self.view_history.remove(0);
        }
        let framed_embed = self.framed_embed_view.as_ref() == Some(&self.camera);
        self.view_history.push((self.camera.clone(), framed_embed));
        self.bump_nav();
    }

    /// Ignored during a select gesture, whose points are in screen pixels of the view it started in.
    pub fn pan(&mut self, dx: f64, dy: f64) {
        if self.selecting.is_none() {
            self.needs_initial_fit = false;
            self.camera.pan(dx, dy);
            self.clamp_pages_camera();
            self.bump_nav();
        }
    }

    pub fn zoom_at(&mut self, x: f64, y: f64, factor: f64) {
        self.zoom_view(x, y, factor, false);
    }

    pub fn zoom_step(&mut self, factor: f64) -> bool {
        self.zoom_view(self.viewport[0] / 2.0, self.viewport[1] / 2.0, factor, true)
    }

    pub fn set_zoom_log10(&mut self, target_log10: f64, keep_history: bool) -> bool {
        if self.selecting.is_some() || !target_log10.is_finite() {
            return false;
        }
        let clamped_log10 = if !self.infinite_zoom {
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
        self.needs_initial_fit = false;
        if keep_history {
            self.push_view_history();
        }
        self.camera.pos.refine(target_level);
        self.camera.view_level = target_level;
        self.camera.zoom = target_zoom;
        self.clamp_pages_camera();
        self.bump_nav();
        true
    }

    fn zoom_view(&mut self, x: f64, y: f64, factor: f64, keep_history: bool) -> bool {
        if self.selecting.is_some() || !factor.is_finite() || factor <= 0.0 {
            return false;
        }
        self.needs_initial_fit = false;
        let effective_factor = if !self.infinite_zoom {
            let (min_mag, max_mag) = self.normal_zoom_bounds();
            let cur_mag = cell_scale(0, self.camera.view_level, self.camera.zoom);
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
        self.camera.zoom_at(x, y, effective_factor, self.viewport[0], self.viewport[1]);
        self.clamp_pages_camera();
        self.bump_nav();
        true
    }

    pub fn navigation_revision(&self) -> u64 {
        self.nav_rev
    }

    pub fn home(&mut self) {
        if self.selecting.is_some() {
            return;
        }
        self.needs_initial_fit = false;
        if let SpaceData::Pages { .. } = &self.space {
            self.frame_page_internal(0, 1, true);
            return;
        }
        let target = Camera::default();
        if target == self.camera {
            return;
        }
        self.push_view_history();
        self.camera = target;
        self.bump_nav();
    }

    pub fn fit_all(&mut self) {
        if self.selecting.is_some() {
            return;
        }
        self.needs_initial_fit = false;
        let vw = self.viewport[0].max(1.0);
        let vh = self.viewport[1].max(1.0);
        let target = match &self.space {
            SpaceData::Infinite { scene, .. } => match scene.fit_bounds(&self.camera) {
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
                    if !self.infinite_zoom {
                        let (min_mag, max_mag) = self.normal_zoom_bounds();
                        let mag = cell_scale(0, cam.view_level, cam.zoom).clamp(min_mag, max_mag);
                        cam = normalize_scale_to_camera([cx, cy], &ref_origin, ref_level, mag);
                    }
                    cam
                }
            },
            SpaceData::Pages { pages, .. } => {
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
                if !self.infinite_zoom {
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
        if target == self.camera {
            return;
        }
        self.push_view_history();
        self.camera = target;
        self.bump_nav();
    }

    pub fn view_back(&mut self) -> bool {
        if self.selecting.is_some() {
            return false;
        }
        let Some((previous, framed_embed)) = self.view_history.pop() else { return false; };
        self.camera = previous;
        if !self.infinite_zoom {
            self.clamp_camera_to_normal_zoom();
        }
        if framed_embed {
            self.framed_embed_view = Some(self.camera.clone());
        } else {
            self.clamp_pages_camera();
        }
        self.bump_nav();
        true
    }

    pub fn can_view_back(&self) -> bool {
        !self.view_history.is_empty()
    }

    fn live_minimap_extent(&self, aspect: f64) -> (CanvasPos, i64, f64, [f64; 4]) {
        let [vw, vh] = [self.viewport[0].max(1.0), self.viewport[1].max(1.0)];
        let safe_aspect = if aspect.is_finite() { aspect.clamp(0.25, 4.0) } else { 1.4 };
        let vis = [-vw / 2.0, -vh / 2.0, vw / 2.0, vh / 2.0];
        let (ref_origin, ref_level, ref_zoom, mut raw, min_w, min_h) = match &self.space {
            SpaceData::Infinite { scene, .. } => {
                if let Some(c) =
                    scene.content_bounds(&self.camera.pos, self.camera.view_level, self.camera.zoom)
                {
                    (
                        self.camera.pos.clone(),
                        self.camera.view_level,
                        self.camera.zoom,
                        [c[0].min(vis[0]), c[1].min(vis[1]), c[2].max(vis[2]), c[3].max(vis[3])],
                        vw,
                        vh,
                    )
                } else if let Some((ink_origin, ink_level)) =
                    scene.nearest_ink_frame(self.camera.view_level)
                {
                    let mut box_raw = scene
                        .content_bounds(&ink_origin, ink_level, 1.0)
                        .unwrap_or([-1.0, -1.0, 1.0, 1.0]);
                    let cam = self.camera.pos.relative_to(&ink_origin, ink_level, 1.0);
                    if cam[0].is_finite() && cam[1].is_finite() && cam[0].abs() <= 1e250 && cam[1].abs() <= 1e250 {
                        box_raw[0] = box_raw[0].min(cam[0]);
                        box_raw[1] = box_raw[1].min(cam[1]);
                        box_raw[2] = box_raw[2].max(cam[0]);
                        box_raw[3] = box_raw[3].max(cam[1]);
                    }
                    let min_span = (box_raw[2] - box_raw[0]).abs().max((box_raw[3] - box_raw[1]).abs()).max(1e-9);
                    (ink_origin, ink_level, 1.0, box_raw, min_span * 0.25, min_span * 0.25)
                } else {
                    (self.camera.pos.clone(), self.camera.view_level, self.camera.zoom, vis, vw, vh)
                }
            }
            SpaceData::Pages { pages, .. } => {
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
                let tl = self.camera.screen_to_canvas(0.0, 0.0, vw, vh).relative_to(&origin_zero, 0, 1.0);
                let br = self.camera.screen_to_canvas(vw, vh, vw, vh).relative_to(&origin_zero, 0, 1.0);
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

        for bookmark in &self.bookmarks {
            let global_pos = match &self.space {
                SpaceData::Infinite { .. } => bookmark.pos.clone(),
                SpaceData::Pages { .. } => match self.page_rect_by_id(bookmark.page_id) {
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
        let key = [safe_aspect.to_bits(), self.viewport[0].to_bits(), self.viewport[1].to_bits()];
        if let Some((rev, cached_key, snapshot)) = &self.minimap_cache {
            if *rev == self.nav_rev && *cached_key == key {
                return snapshot.clone();
            }
        }
        let [vw, vh] = [self.viewport[0].max(1.0), self.viewport[1].max(1.0)];
        let (ref_origin, ref_level, ref_zoom, extent) = self
            .minimap_frozen
            .clone()
            .unwrap_or_else(|| self.live_minimap_extent(safe_aspect));
        let ew = (extent[2] - extent[0]).max(1e-9);
        let eh = (extent[3] - extent[1]).max(1e-9);
        let tl = self.camera.screen_to_canvas(0.0, 0.0, vw, vh).relative_to(&ref_origin, ref_level, ref_zoom);
        let br = self.camera.screen_to_canvas(vw, vh, vw, vh).relative_to(&ref_origin, ref_level, ref_zoom);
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

        let (strokes, has_ink, page_rects) = match &self.space {
            SpaceData::Infinite { scene, .. } => (
                scene.minimap_strokes(&ref_origin, ref_level, ref_zoom, extent, MAX_MINIMAP_POINTS),
                scene.has_ink(),
                Vec::new(),
            ),
            SpaceData::Pages { pages, .. } => {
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
        for (bookmark_index, bookmark) in self.bookmarks.iter().enumerate() {
            let global_pos = match &self.space {
                SpaceData::Infinite { .. } => bookmark.pos.clone(),
                SpaceData::Pages { .. } => match self.page_rect_by_id(bookmark.page_id) {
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
            rev: self.nav_rev,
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
        self.minimap_cache = Some((self.nav_rev, key, snapshot.clone()));
        snapshot
    }

    pub fn minimap_begin_navigation(&mut self, aspect: f64) {
        if self.selecting.is_some() {
            return;
        }
        self.needs_initial_fit = false;
        self.push_view_history();
        self.minimap_frozen = Some(self.live_minimap_extent(aspect));
        self.bump_nav();
    }

    pub fn minimap_jump_normalized(&mut self, nx: f64, ny: f64) {
        if self.selecting.is_some() || !nx.is_finite() || !ny.is_finite() {
            return;
        }
        let (ref_origin, ref_level, ref_zoom, extent) = self
            .minimap_frozen
            .clone()
            .unwrap_or_else(|| self.live_minimap_extent(1.4));
        let x = extent[0] + nx.clamp(0.0, 1.0) * (extent[2] - extent[0]);
        let y = extent[1] + ny.clamp(0.0, 1.0) * (extent[3] - extent[1]);
        if !x.is_finite() || !y.is_finite() || !ref_zoom.is_finite() || ref_zoom <= 0.0 {
            return;
        }
        self.camera.pos = ref_origin
            .shifted_from_level([x / ref_zoom, y / ref_zoom], ref_level)
            .at_level(self.camera.view_level);
        self.clamp_pages_camera();
        self.bump_nav();
    }

    pub fn minimap_end_navigation(&mut self) {
        if self.minimap_frozen.take().is_some() {
            self.bump_nav();
        }
    }

    pub fn bookmarks(&self) -> Vec<BookmarkOut> {
        self.bookmarks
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
        if self.bookmarks.len() >= document::MAX_BOOKMARKS {
            return Some("Bookmark limit reached".to_string());
        }
        let clean = match validate_bookmark_name(&name, &self.bookmarks, None) {
            Ok(clean) => clean,
            Err(error) => return Some(error),
        };
        let (page_id, pos) = match &self.space {
            SpaceData::Infinite { .. } => (0, self.camera.pos.clone()),
            SpaceData::Pages { pages, .. } => {
                let idx = self.active_page_idx.min(pages.len().saturating_sub(1));
                let rect = page_rects_for(pages)[idx];
                (pages[idx].id, self.camera.pos.shifted_from_level([-rect[0], -rect[1]], 0))
            }
        };
        self.bookmarks.push(DocumentBookmark {
            page_id,
            name: clean,
            pos,
            view_level: self.camera.view_level,
            zoom: self.camera.zoom,
        });
        self.bump_nav();
        None
    }

    pub fn rename_bookmark(&mut self, index: u32, new_name: String) -> Option<String> {
        let idx = index as usize;
        if idx >= self.bookmarks.len() {
            return Some("Bookmark not found".to_string());
        }
        let clean = match validate_bookmark_name(&new_name, &self.bookmarks, Some(idx)) {
            Ok(clean) => clean,
            Err(error) => return Some(error),
        };
        self.bookmarks[idx].name = clean;
        self.bump_nav();
        None
    }

    pub fn delete_bookmark(&mut self, index: u32) -> bool {
        let idx = index as usize;
        if idx >= self.bookmarks.len() {
            return false;
        }
        self.bookmarks.remove(idx);
        self.bump_nav();
        true
    }

    pub fn jump_to_bookmark(&mut self, index: u32) -> bool {
        if self.selecting.is_some() {
            return false;
        }
        let Some(bookmark) = self.bookmarks.get(index as usize).cloned() else {
            return false;
        };
        self.needs_initial_fit = false;
        let global_pos = match &self.space {
            SpaceData::Infinite { .. } => bookmark.pos,
            SpaceData::Pages { .. } => {
                let Some((idx, rect)) = self.page_rect_by_id(bookmark.page_id) else {
                    return false;
                };
                self.active_page_idx = idx;
                bookmark.pos.shifted_from_level([rect[0], rect[1]], 0)
            }
        };
        let mut target = Camera {
            pos: global_pos,
            view_level: bookmark.view_level,
            zoom: bookmark.zoom,
        };
        if !self.infinite_zoom {
            let cur_target = target.clone();
            let (min_mag, max_mag) = self.normal_zoom_bounds();
            let mag = cell_scale(0, cur_target.view_level, cur_target.zoom).clamp(min_mag, max_mag);
            target = normalize_scale_to_camera([0.0, 0.0], &cur_target.pos, 0, mag);
        }
        if target != self.camera {
            self.push_view_history();
            self.camera = target;
            self.bump_nav();
        }
        true
    }

    pub fn new_canvas(&mut self) {
        self.load_scene(0, 0);
    }

    pub fn magnification_log10(&self) -> f64 {
        readout::magnification_log10(&self.camera)
    }

    pub fn zoom_readout(&self) -> String {
        readout::zoom_readout(&self.camera)
    }

    pub fn zoom_gauge(&self) -> ZoomGaugeOut {
        let current_log10 = self.magnification_log10();
        let (min_log10, max_log10, at_min) = if self.infinite_zoom {
            const MIN_ELEMENT_SPAN_LOG10: f64 = 0.602_059_991_327_962_4;
            let (lo, hi) = match &self.space {
                SpaceData::Infinite { scene, .. } => match scene.element_zoom_bounds_log10() {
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
                SpaceData::Pages { .. } => (NORMAL_MIN_MAG.log10(), NORMAL_MAX_MAG.log10()),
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

    pub fn set_prediction(&mut self, on: bool) {
        self.prediction = on;
    }

    fn scene_tiles_for_save(&self, page_id: u64, scene: &Scene) -> Vec<DocumentTile> {
        let Some(erasing) = &self.erasing else {
            return scene.document();
        };
        let page_changes: Vec<Change> = erasing
            .changes
            .iter()
            .filter(|(pid, _)| *pid == page_id)
            .map(|(_, ch)| ch.clone())
            .collect();
        if page_changes.is_empty() {
            scene.document()
        } else {
            scene.document_reverting(&page_changes)
        }
    }

    pub(crate) fn snapshot_for_save(
        &self,
    ) -> (Vec<DocumentTile>, Camera, Vec<DocumentBookmark>, DocumentMeta) {
        let (mut referenced, images) = collect_referenced_asset_ids(&self.space, &self.floating_embeds);
        referenced.extend(images);
        let assets: Vec<ImageAsset> = self
            .assets
            .iter()
            .filter(|a| referenced.contains(&a.id))
            .cloned()
            .collect();
        match &self.space {
            SpaceData::Infinite { scene, paper } => {
                let tiles = self.scene_tiles_for_save(0, scene);
                let meta = DocumentMeta {
                    embeds: scene.embeds.clone(),
                    floating_embeds: self.floating_embeds.clone(),
                    space_kind: SpaceKind::Infinite,
                    infinite_zoom: self.infinite_zoom,
                    default_paper: paper.clone(),
                    page_width_mm: 210.0,
                    page_height_mm: 297.0,
                    cover: CoverKind::None,
                    assets,
                    pages: Vec::new(),
                };
                (tiles, self.camera.clone(), self.bookmarks.clone(), meta)
            }
            SpaceData::Pages {
                page_width_mm,
                page_height_mm,
                default_paper,
                cover,
                pages,
                ..
            } => {
                let doc_pages = pages
                    .iter()
                    .map(|p| DocumentPage {
                        embeds: p.scene.embeds.clone(),
                        id: p.id,
                        width_mm: p.width_mm,
                        height_mm: p.height_mm,
                        paper: p.paper.clone(),
                        tiles: self.scene_tiles_for_save(p.id, &p.scene),
                    })
                    .collect();
                let meta = DocumentMeta {
                    embeds: vec![],
                    floating_embeds: self.floating_embeds.clone(),
                    space_kind: SpaceKind::Pages,
                    infinite_zoom: self.infinite_zoom,
                    default_paper: default_paper.clone(),
                    page_width_mm: *page_width_mm,
                    page_height_mm: *page_height_mm,
                    cover: *cover,
                    assets,
                    pages: doc_pages,
                };
                (Vec::new(), self.camera.clone(), self.bookmarks.clone(), meta)
            }
        }
    }

    /// Encodes the committed ink, overlap order, view, canvas id, bookmarks, and pages/paper into file bytes.
    pub fn save_document(&self, canvas_id: &[u8]) -> Result<Vec<u8>, String> {
        let (tiles, camera, bookmarks, meta) = self.snapshot_for_save();
        document::serialize(&tiles, &camera, canvas_id, &bookmarks, &meta)
    }

    /// The canvas for an export: the same snapshot a save takes, plus the view.
    pub(crate) fn export_snapshot(&self, viewport_w: f64, viewport_h: f64) -> ExportSnapshotHandle {
        let (tiles, camera, _, meta) = self.snapshot_for_save();
        let viewport = [viewport_w, viewport_h].map(|v| if v.is_finite() && v > 0.0 { v } else { 0.0 });
        ExportSnapshotHandle::new(Snapshot { tiles, camera, viewport, meta })
    }

    /// Decodes file bytes and replaces the canvas with them. History starts blank; a rejected file changes nothing.
    pub fn open_document(&mut self, bytes: &[u8]) -> Result<Vec<u8>, String> {
        let ParsedDocument { canvas_id, camera, tiles, bookmarks, meta } = document::parse(bytes)?;
        self.open_decoded(camera, tiles, bookmarks, meta);
        Ok(canvas_id)
    }

    pub(crate) fn open_decoded(
        &mut self,
        camera: Camera,
        tiles: Vec<DocumentTile>,
        bookmarks: Vec<DocumentBookmark>,
        meta: DocumentMeta,
    ) {
        self.camera = camera;
        self.infinite_zoom = if meta.space_kind == SpaceKind::Pages {
            false
        } else {
            meta.infinite_zoom
        };
        self.canvas_generation = self.canvas_generation.wrapping_add(1);
        self.next_embed_id = meta.all_embeds().map(|e| u64::from(e.id)).max().unwrap_or(0) + 1;
        self.missing_asset_ids = meta.all_embeds().filter(|e| e.damaged).map(|e| {
            let EmbedContent::Image { asset_id } = e.content;
            asset_id
        }).collect();
        self.floating_embeds = meta.floating_embeds;
        self.floating_drag = None;
        self.next_asset_id = meta.assets.iter().map(|a| a.id).max().unwrap_or(0).saturating_add(1).max(1);
        self.assets = meta.assets;
        self.active_page_idx = 0;
        self.needs_initial_fit = false;
        self.active = None;
        self.active_page_id = 0;
        self.erasing = None;
        self.selection.clear();
        self.selected_embeds.clear();
        self.selection_page_id = 0;
        self.selecting = None;
        self.floating = None;
        self.restyled = false;
        self.undo.clear();
        self.redo.clear();
        self.bookmarks = bookmarks;
        self.view_history.clear();
        self.framed_embed_view = None;
        self.minimap_frozen = None;
        self.active_mesh.clear();

        match meta.space_kind {
            SpaceKind::Infinite => {
                let mut scene = Scene::default();
                scene.load_document(tiles);
                scene.embeds = meta.embeds;
                self.space = SpaceData::Infinite { scene, paper: meta.default_paper };
            }
            SpaceKind::Pages => {
                let mut max_page_id = 0_u64;
                let pages = meta
                    .pages
                    .into_iter()
                    .map(|p| {
                        max_page_id = max_page_id.max(p.id);
                        let mut scene = Scene::default();
                        scene.load_document(p.tiles);
                        scene.embeds = p.embeds;
                        PageSlot {
                            id: p.id,
                            width_mm: p.width_mm,
                            height_mm: p.height_mm,
                            paper: p.paper,
                            scene,
                        }
                    })
                    .collect();
                self.space = SpaceData::Pages {
                    page_width_mm: meta.page_width_mm,
                    page_height_mm: meta.page_height_mm,
                    default_paper: meta.default_paper,
                    cover: meta.cover,
                    pages,
                    next_page_id: max_page_id.saturating_add(1).max(1),
                };
                if self.viewport[0] > 0.0 && self.viewport[1] > 0.0 {
                    self.clamp_camera_to_normal_zoom();
                    self.clamp_pages_camera();
                }
            }
        }
        self.bump_nav();
    }

    fn active_stroke_frame(
        &mut self,
        cam: &Camera,
        width: f64,
        height: f64,
        frame_interval_us: u64,
    ) -> ActiveStrokeParts {
        self.active_mesh.clear();
        let active_transform = self.active.as_ref().and_then(|(_, stroke)| {
            let scale = cell_scale(stroke.anchor.level, cam.view_level, cam.zoom);
            if !large_enough(stroke.bounds, scale) {
                return None;
            }
            let offset = cam.canvas_to_screen(&stroke.anchor, width, height);
            if !on_screen(stroke.bounds, offset, scale, width, height) {
                return None;
            }
            let transform = Transform::new(scale, offset)?;
            stroke.mesh(&mut self.active_mesh, self.prediction.then_some(frame_interval_us));
            Some(transform)
        });
        let active_mesh = self.active_mesh.clone();
        let active_style = self
            .active
            .as_ref()
            .filter(|_| active_transform.is_some())
            .and_then(|(_, stroke)| {
                let mut runs = Vec::with_capacity(1);
                add_run(&mut runs, &active_mesh, stroke.style, false, crate::stroke::Mesh::default().mark());
                runs.pop()
            });
        let positions = self.active.as_ref().and_then(|(_, stroke)| {
            let last = *stroke.points().last()?;
            let tip = self
                .prediction
                .then(|| stroke.prediction(frame_interval_us))
                .flatten()
                .unwrap_or(last);
            let scale = cell_scale(stroke.anchor.level, cam.view_level, cam.zoom);
            let offset = cam.canvas_to_screen(&stroke.anchor, width, height);
            let screen = |p: crate::stroke::Point| ScreenPoint {
                x: p.x as f64 * scale + offset[0],
                y: p.y as f64 * scale + offset[1],
            };
            Some((screen(tip), screen(last)))
        });
        (active_mesh, active_style, active_transform, positions)
    }

    pub fn frame(&mut self, width: f64, height: f64, frame_interval_us: u64) -> FrameOut {
        if width.is_finite() && height.is_finite() && width >= 0.0 && height >= 0.0 {
            let next = [width, height];
            if next != self.viewport {
                self.viewport = next;
                if self.space_kind() == SpaceKind::Pages {
                    self.clamp_camera_to_normal_zoom();
                    self.clamp_pages_camera();
                }
                self.bump_nav();
            }
        }
        if self.needs_initial_fit && self.viewport[0] > 0.0 && self.viewport[1] > 0.0 {
            self.needs_initial_fit = false;
            if self.space_kind() == SpaceKind::Pages {
                self.frame_page_internal(0, 1, false);
            }
        }
        let [width, height] = self.viewport;
        let drag = match &self.selecting {
            Some(Selecting::Drag { kind, pivot, start, now, size, .. }) => {
                let (k, _, d) = Self::drag_amount(*kind, *pivot, *start, *now, *size);
                Some((*pivot, k, d))
            }
            _ => None,
        };
        let marks: EmbedMarks = (self.selection_page_id, self.selected_embeds.clone(), drag);

        match self.space_kind() {
            SpaceKind::Infinite => {
                let mut tiles = Vec::new();
                let pinned_embeds;
                let paper_opt;
                let pattern_opt;
                {
                    let SpaceData::Infinite { scene, paper } = &mut self.space else { unreachable!(); };
                    scene.frame(&self.camera, width, height, &mut tiles);
                    pinned_embeds = pinned_frames(scene, &self.camera, self.viewport, 0, &marks);
                    paper_opt = Some(paper.clone());
                    pattern_opt = (paper.pattern != PaperPattern::Blank).then(|| {
                        compute_infinite_pattern(&self.camera, [width, height], effective_spacing_mm(paper))
                    });
                }
                let cam = self.camera.clone();
                let (active_mesh, active_style, active_transform, positions) =
                    self.active_stroke_frame(&cam, width, height, frame_interval_us);
                let selection = self.selection_out();
                FrameOut {
                    pinned_embeds,
                    floating_embeds: self.floating_frames(),
                    tiles,
                    active_mesh,
                    active_style,
                    active_transform,
                    active_tip: positions.map(|p| p.0),
                    active_last: positions.map(|p| p.1),
                    selection,
                    space_kind: SpaceKind::Infinite,
                    infinite_paper: paper_opt,
                    infinite_pattern: pattern_opt,
                    pages: Vec::new(),
                    active_page_index: 0,
                    page_count: 0,
                    last_page_bottom_y: None,
                }
            }
            SpaceKind::Pages => {
                let active_pos = if let Some((_, stroke)) = &self.active {
                    let active_pid = self.active_page_id;
                    self.page_camera_for_id(active_pid).and_then(|page_cam| {
                        let last = *stroke.points().last()?;
                        let tip = self
                            .prediction
                            .then(|| stroke.prediction(frame_interval_us))
                            .flatten()
                            .unwrap_or(last);
                        let scale = cell_scale(stroke.anchor.level, page_cam.view_level, page_cam.zoom);
                        let offset = page_cam.canvas_to_screen(&stroke.anchor, width, height);
                        let screen = |p: crate::stroke::Point| ScreenPoint {
                            x: p.x as f64 * scale + offset[0],
                            y: p.y as f64 * scale + offset[1],
                        };
                        Some((screen(tip), screen(last)))
                    })
                } else {
                    None
                };

                let (page_entries, active_page_index, page_count, last_page_bottom_y) = {
                    let cam = self.camera.clone();
                    let active_stroke = self.active.as_ref().map(|(_, s)| s);
                    let active_pid = self.active_page_id;
                    let prediction = self.prediction;
                    let mut active_mesh_ref = &mut self.active_mesh;

                    let SpaceData::Pages { pages, .. } = &mut self.space else { unreachable!(); };
                    let rects = page_rects_for(pages);
                    let count = pages.len() as u32;
                    let scale_0 = cell_scale(0, cam.view_level, cam.zoom);
                    let origin_zero = CanvasPos::default();

                    let center_y = height / 2.0;
                    let mut closest_idx = self.active_page_idx.min(pages.len().saturating_sub(1));
                    let mut best_dist = f64::INFINITY;
                    let mut visible_pages = Vec::new();
                    let mut last_bottom: Option<f32> = None;

                    for (idx, (page, rect)) in pages.iter_mut().zip(&rects).enumerate() {
                        let page_cam = page_camera_for(&cam, *rect);
                        let w_px = page.width_mm * PX_PER_MM;
                        let h_px = page.height_mm * PX_PER_MM;
                        let tl = cam.canvas_to_screen(&origin_zero.shifted([rect[0], rect[1]]), width, height);
                        let w_screen = (rect[2] - rect[0]) * scale_0;
                        let h_screen = (rect[3] - rect[1]) * scale_0;
                        let br = [tl[0] + w_screen, tl[1] + h_screen];
                        if idx + 1 == count as usize && br[1].is_finite() {
                            last_bottom = Some(br[1].clamp(-1e9, 1e9) as f32);
                        }
                        let dist = if tl[1].is_finite() && br[1].is_finite() {
                            if center_y < tl[1] {
                                tl[1] - center_y
                            } else if center_y > br[1] {
                                center_y - br[1]
                            } else {
                                0.0
                            }
                        } else {
                            let vp_c = page_cam.screen_to_canvas(width / 2.0, center_y, width, height)
                                .relative_to(&origin_zero, 0, 1.0);
                            if vp_c[1].is_finite() && vp_c[1] >= 0.0 && vp_c[1] <= h_px { 0.0 } else { f64::MAX }
                        };
                        if dist < best_dist {
                            best_dist = dist;
                            closest_idx = idx;
                        }
                        let margin = 48.0;
                        let normal_visible = [tl[0], tl[1], br[0], br[1]].iter().all(|v| v.is_finite())
                            && br[0] >= -margin
                            && tl[0] <= width + margin
                            && br[1] >= -margin
                            && tl[1] <= height + margin;
                        let vp_tl = page_cam
                            .screen_to_canvas(-margin, -margin, width, height)
                            .relative_to(&origin_zero, 0, 1.0);
                        let vp_br = page_cam
                            .screen_to_canvas(width + margin, height + margin, width, height)
                            .relative_to(&origin_zero, 0, 1.0);
                        let inverse_visible = [vp_tl[0], vp_tl[1], vp_br[0], vp_br[1]].iter().all(|v| v.is_finite())
                            && vp_br[0] >= 0.0
                            && vp_tl[0] <= w_px
                            && vp_br[1] >= 0.0
                            && vp_tl[1] <= h_px;
                        let pinned_embeds = pinned_frames(&page.scene, &page_cam, [width, height], page.id, &marks);
                        if !normal_visible && !inverse_visible && pinned_embeds.is_empty() {
                            continue;
                        }
                        let screen_bound = |v: f64, fallback: f64| {
                            if v.is_finite() { v.clamp(-1e6, width.max(height) + 1e6) as f32 } else { fallback as f32 }
                        };
                        let clamp_rect = if [tl[0], tl[1], br[0], br[1]].iter().all(|v| v.is_finite() && v.abs() < 1e18) {
                            vec![tl[0] as f32, tl[1] as f32, br[0] as f32, br[1] as f32]
                        } else {
                            vec![
                                screen_bound(tl[0], -1e6),
                                screen_bound(tl[1], -1e6),
                                screen_bound(br[0], width + 1e6),
                                screen_bound(br[1], height + 1e6),
                            ]
                        };
                        let mut page_tiles = Vec::new();
                        page.scene.frame(&page_cam, width, height, &mut page_tiles);
                        let prefix = (page.id & 0xFFFF_FFFF) << 32;
                        for tile in &mut page_tiles {
                            tile.id = prefix | (tile.id & 0xFFFF_FFFF);
                        }
                        let mut has_overflow = page.scene.has_overflow_beyond_rect(w_px, h_px);

                        let (p_mesh, p_style, p_transform) = if active_pid == page.id {
                            if let Some(stroke) = active_stroke {
                                active_mesh_ref.clear();
                                let s_scale = cell_scale(stroke.anchor.level, page_cam.view_level, page_cam.zoom);
                                let s_offset = page_cam.canvas_to_screen(&stroke.anchor, width, height);
                                let a_origin = stroke.anchor.relative_to(&origin_zero, 0, 1.0);
                                let a_scale0 = cell_scale(stroke.anchor.level, 0, 1.0);
                                if !a_scale0.is_finite()
                                    || a_origin[0] + f64::from(stroke.bounds[0]) * a_scale0 < 0.0
                                    || a_origin[1] + f64::from(stroke.bounds[1]) * a_scale0 < 0.0
                                    || a_origin[0] + f64::from(stroke.bounds[2]) * a_scale0 > w_px
                                    || a_origin[1] + f64::from(stroke.bounds[3]) * a_scale0 > h_px
                                {
                                    has_overflow = true;
                                }
                                let tf = if large_enough(stroke.bounds, s_scale)
                                    && on_screen(stroke.bounds, s_offset, s_scale, width, height)
                                {
                                    Transform::new(s_scale, s_offset).inspect(|_| {
                                        stroke.mesh(active_mesh_ref, prediction.then_some(frame_interval_us));
                                    })
                                } else {
                                    None
                                };
                                let mesh = active_mesh_ref.clone();
                                let style = tf.and_then(|_| {
                                    let mut runs = Vec::with_capacity(1);
                                    add_run(&mut runs, &mesh, stroke.style, false, crate::stroke::Mesh::default().mark());
                                    runs.pop()
                                });
                                (mesh, style, tf)
                            } else {
                                (Mesh::default(), None, None)
                            }
                        } else {
                            (Mesh::default(), None, None)
                        };

                        has_overflow |= pinned_embeds.iter().any(|e| {
                            let (x, y, w, h) = (e.rect[0], e.rect[1], e.rect[2], e.rect[3]);
                            x < clamp_rect[0] || y < clamp_rect[1]
                                || x + w > clamp_rect[2] || y + h > clamp_rect[3]
                        });
                        visible_pages.push(PageFrameOut {
                            pinned_embeds,
                            page_id: page.id,
                            page_number: (idx + 1) as u32,
                            rect_screen: clamp_rect,
                            paper: page.paper.clone(),
                            tiles: page_tiles,
                            active_mesh: p_mesh,
                            active_style: p_style,
                            active_transform: p_transform,
                            selection: None,
                            has_overflow,
                        });
                    }
                    self.active_page_idx = closest_idx;
                    let _ = &mut active_mesh_ref;
                    (visible_pages, closest_idx as u32, count, last_bottom)
                };

                let selection = self.selection_out();
                FrameOut {
                    pinned_embeds: vec![],
                    floating_embeds: self.floating_frames(),
                    tiles: Vec::new(),
                    active_mesh: Mesh::default(),
                    active_style: None,
                    active_transform: None,
                    active_tip: active_pos.map(|p| p.0),
                    active_last: active_pos.map(|p| p.1),
                    selection,
                    space_kind: SpaceKind::Pages,
                    infinite_paper: None,
                    infinite_pattern: None,
                    pages: page_entries,
                    active_page_index,
                    page_count,
                    last_page_bottom_y,
                }
            }
        }
    }

    fn floating_frames(&self) -> Vec<FloatingEmbedOut> {
        self.floating_embeds.iter().filter_map(|e| {
            let EmbedPlace::Floating { rect, state } = e.place else { return None; };
            let EmbedContent::Image { asset_id } = e.content;
            Some(FloatingEmbedOut { id: e.id, asset_id, name: e.name.clone(), rect: rect.to_vec(), state, damaged: e.damaged })
        }).collect()
    }

    pub fn set_select_mode(&mut self, mode: SelectMode) { self.select_mode = mode; }

    pub fn selection_count(&self) -> u32 { (self.selection.len() + self.selected_embeds.len()) as u32 }

    pub fn can_paste(&self) -> bool { !self.clipboard.is_empty() }

    pub fn clear_selection(&mut self) {
        self.restyled = false;
        self.selecting = None;
        if !self.selected_embeds.is_empty() {
            self.selected_embeds.clear();
            self.bump_nav();
        }
        if !self.selection.is_empty() {
            let sel = std::mem::take(&mut self.selection);
            let pid = self.selection_page_id;
            if let Some(scene) = self.scene_by_id_mut(pid) {
                scene.set_hidden(&sel, false);
            }
            self.selection_page_id = 0;
            self.bump_nav();
        }
        self.floating = None;
    }

    fn record_strokes(&mut self, changes: Vec<(u64, Change)>) {
        if changes.is_empty() {
            self.restyled = false;
            return;
        }
        self.record_action(UndoAction::Edit { strokes: changes, embeds: vec![] });
    }

    fn record_action(&mut self, action: UndoAction) {
        self.restyled = false;
        self.undo.push(action);
        self.redo.clear();
        self.bump_nav();
    }

    /// Selects pinned embeds of one scene, as after an add; ids in other scenes are left out.
    pub fn select_embeds(&mut self, ids: &[u32]) {
        if !self.idle() {
            return;
        }
        self.clear_selection();
        let Some((Some(pid), list)) = embed_lists(&self.space, &[])
            .find(|(_, list)| list.iter().any(|e| ids.contains(&e.id)))
        else { return; };
        self.selected_embeds = list.iter().filter(|e| ids.contains(&e.id)).map(|e| e.id).collect();
        self.selection_page_id = pid;
        self.bump_nav();
    }

    /// The selected pinned embeds with their exact screen rectangles.
    fn selected_embed_rects(&self) -> Vec<(u32, [f64; 4])> {
        if self.selected_embeds.is_empty() {
            return vec![];
        }
        let Some((scene, cam)) = self.active_selection_context() else { return vec![]; };
        scene.embed_rects(&cam, self.viewport)
            .filter(|(e, _)| self.selected_embeds.contains(&e.id))
            .map(|(e, r)| (e.id, r)).collect()
    }

    /// The selection box and its unpadded size. A box with an embed is its exact outline, so the
    /// corner handles sit on the picture's corners.
    fn selection_box(&self) -> Option<([f64; 4], [f64; 2])> {
        if self.selection.is_empty() && self.selected_embeds.is_empty() {
            return None;
        }
        let (scene, cam) = self.active_selection_context()?;
        let mut b = if self.selection.is_empty() {
            [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY]
        } else {
            scene.screen_bounds(&cam, self.viewport, &self.selection)
        };
        let rects = self.selected_embed_rects();
        for (_, [x, y, w, h]) in &rects {
            b = [b[0].min(*x), b[1].min(*y), b[2].max(x + w), b[3].max(y + h)];
        }
        if !b.iter().all(|v| v.is_finite()) {
            return None;
        }
        let size = [b[2] - b[0], b[3] - b[1]];
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        let least = if rects.is_empty() { SELECTION_MIN_PX } else { 0.0 };
        let half = size.map(|s| s.max(least) / 2.0);
        Some(([c[0] - half[0], c[1] - half[1], c[0] + half[0], c[1] + half[1]], size))
    }

    fn start_select(&mut self, id: u64, at: [f64; 2]) {
        if let Some((b, size)) = self.selection_box() {
            let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
            let near = |h: [f64; 2]| (at[0] - h[0]).abs() <= HANDLE_REACH_PX && (at[1] - h[1]).abs() <= HANDLE_REACH_PX;
            let corners = [[b[0], b[1]], [b[2], b[1]], [b[2], b[3]], [b[0], b[3]]];
            let grab = if self.selected_embeds.is_empty() && near([c[0], b[1] - ROTATE_HANDLE_PX]) {
                Some((Drag::Rotate, c))
            } else if let Some(i) = (0..4).find(|&i| near(corners[i])) {
                Some((Drag::Resize, corners[(i + 2) % 4]))
            } else if near(c) || (at[0] >= b[0] && at[0] <= b[2] && at[1] >= b[1] && at[1] <= b[3]) {
                Some((Drag::Move, c))
            } else {
                None
            };
            if let Some((kind, pivot)) = grab {
                let pid = self.selection_page_id;
                let sel = self.selection.clone();
                let vp = self.viewport;
                if let Some(cam) = self.page_camera_for_id(pid) {
                    if let Some(scene) = self.scene_by_id_mut(pid) {
                        scene.set_hidden(&sel, true);
                        let strokes = scene.screen_strokes(&cam, vp, &sel, pivot);
                        let (mut mesh, mut runs) = (Mesh::default(), Vec::new());
                        let mut last_group = None;
                        for stroke in strokes {
                            let mark = mesh.mark();
                            mesh.append_points(&stroke.points, [0.0; 2]);
                            add_run(
                                &mut runs,
                                &mesh,
                                stroke.style,
                                last_group == Some(stroke.group),
                                mark,
                            );
                            last_group = Some(stroke.group);
                        }
                        self.floating = Some((mesh, runs));
                        self.selecting =
                            Some(Selecting::Drag { id, kind, pivot, start: at, now: at, size: size[0].max(size[1]) });
                        self.bump_nav();
                        return;
                    }
                }
            }
        }
        let target_page_id = match &self.space {
            SpaceData::Infinite { .. } => Some(0),
            SpaceData::Pages { .. } => self.hit_page_at(at[0], at[1]).map(|(_, pid, _)| pid),
        };
        self.selecting = Some(Selecting::Lasso { id, points: vec![at], target_page_id });
    }

    fn drag_amount(kind: Drag, pivot: [f64; 2], start: [f64; 2], now: [f64; 2], size: f64) -> (f64, f64, [f64; 2]) {
        let from = [start[0] - pivot[0], start[1] - pivot[1]];
        let to = [now[0] - pivot[0], now[1] - pivot[1]];
        match kind {
            Drag::Move => (1.0, 0.0, [now[0] - start[0], now[1] - start[1]]),
            Drag::Resize => {
                let k = to[0].hypot(to[1]) / from[0].hypot(from[1]);
                let smallest = if size > 0.0 { (4.0 / size).min(1.0) } else { 1.0 };
                (if k.is_finite() { k.max(smallest) } else { 1.0 }, 0.0, [0.0; 2])
            }
            Drag::Rotate => (1.0, to[1].atan2(to[0]) - from[1].atan2(from[0]), [0.0; 2]),
        }
    }

    fn finish_select(&mut self, selecting: Selecting) {
        match selecting {
            Selecting::Lasso { points, target_page_id, .. } => {
                let start = points[0];
                let tap = points.iter().all(|p| (p[0] - start[0]).hypot(p[1] - start[1]) < TAP_PX);
                self.clear_selection();
                let poly = if self.select_mode == SelectMode::Rectangle {
                    corners(start, *points.last().unwrap()).to_vec()
                } else {
                    points
                };
                let viewport = self.viewport;
                let hits = |scene: &Scene, cam: &Camera| {
                    if tap {
                        let ink: Vec<_> = scene.pick_at(cam, viewport, start, TAP_PX).into_iter().collect();
                        let embeds = if ink.is_empty() {
                            scene.embed_at(cam, viewport, start).into_iter().collect()
                        } else {
                            vec![]
                        };
                        (ink, embeds)
                    } else {
                        let ink = scene.select(cam, viewport, &poly);
                        let embeds = scene.embed_rects(cam, viewport)
                            .filter(|(_, rect)| crate::embed::lasso_picks(&poly, *rect))
                            .map(|(embed, _)| embed.id)
                            .collect();
                        (ink, embeds)
                    }
                };
                let picked = match &self.space {
                    SpaceData::Infinite { scene, .. } => Some((0, hits(scene, &self.camera))),
                    SpaceData::Pages { pages, .. } => pages.iter().zip(page_rects_for(pages))
                        .filter(|(page, _)| target_page_id.is_none_or(|pid| page.id == pid))
                        .find_map(|(page, rect)| {
                            let picked = hits(&page.scene, &page_camera_for(&self.camera, rect));
                            (!picked.0.is_empty() || !picked.1.is_empty()).then_some((page.id, picked))
                        }),
                };
                if let Some((pid, (ink, embeds))) = picked {
                    self.selection_page_id = pid;
                    self.selection = ink;
                    self.selected_embeds = embeds;
                    self.bump_nav();
                }
            }
            Selecting::Drag { kind, pivot, start, now, size, .. } => {
                let pid = self.selection_page_id;
                let sel = self.selection.clone();
                if let Some(scene) = self.scene_by_id_mut(pid) {
                    scene.set_hidden(&sel, false);
                }
                self.bump_nav();
                self.floating = None;
                let (k, theta, d) = Self::drag_amount(kind, pivot, start, now, size);
                self.transform_selection(pivot, k, theta, d);
            }
        }
    }

    fn transform_selection(&mut self, pivot: [f64; 2], k: f64, theta: f64, d: [f64; 2]) {
        if !k.is_finite() || k <= 0.0 || (theta != 0.0 && !self.selected_embeds.is_empty())
            || (k == 1.0 && theta == 0.0 && d == [0.0; 2])
        {
            return;
        }
        let pid = self.selection_page_id;
        let sel = self.selection.clone();
        let ids = self.selected_embeds.clone();
        let vp = self.viewport;
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let mut placed = Vec::new();
        for (index, e) in scene.embeds.iter_mut().enumerate() {
            let EmbedPlace::Pinned { origin, size } = &e.place else { continue; };
            if !ids.contains(&e.id) {
                continue;
            }
            if let Some(after) = moved_place(origin, *size, &cam, vp, pivot, k, d) {
                let before = std::mem::replace(&mut e.place, after.clone());
                placed.push(EmbedChange::Placed {
                    id: e.id, before, after, before_scene: Some(pid), after_scene: Some(pid),
                    before_index: index, after_index: index,
                });
            }
        }
        let changes = scene.edit(&cam, vp, &sel, pivot, |s, scale, pu| {
            let (offset, points) = transformed(s.offset, &s.points, pu, k, theta, [d[0] / scale, d[1] / scale]);
            if !offset.iter().all(|v| v.is_finite())
                || points
                    .as_ref()
                    .is_some_and(|ps| ps.iter().any(|p| !p.x.is_finite() || !p.y.is_finite() || !p.width.is_finite()))
            {
                return StrokeEdit::Keep;
            }
            let drawn_zoom = if s.drawn_zoom > 0.0 && k.is_finite() && k > 0.0 {
                let scaled = (f64::from(s.drawn_zoom) / k) as f32;
                if scaled.is_finite() && scaled > 0.0 { scaled } else { s.drawn_zoom }
            } else {
                s.drawn_zoom
            };
            StrokeEdit::Replace(TileStroke::new(
                s.style,
                s.group,
                points.unwrap_or_else(|| s.points.clone()),
                offset,
                drawn_zoom,
            ))
        });
        let strokes: Vec<_> = changes.into_iter().map(|c| (pid, c)).collect();
        self.record_edit(strokes, placed);
    }

    fn record_edit(&mut self, strokes: Vec<(u64, Change)>, embeds: Vec<EmbedChange>) {
        if embeds.is_empty() {
            return self.record_strokes(strokes);
        }
        self.record_action(UndoAction::Edit { strokes, embeds });
    }

    /// Moves the selection by screen pixels, as one undo step (arrow keys).
    pub fn nudge_selection(&mut self, dx: f64, dy: f64) {
        if self.embeds_idle() && dx.is_finite() && dy.is_finite() {
            self.transform_selection([0.0; 2], 1.0, 0.0, [dx, dy]);
        }
    }

    pub fn resize_selection_step(&mut self, px: f64) {
        if !self.embeds_idle() || !px.is_finite() || px == 0.0 { return; }
        let Some((bounds, [w, h])) = self.selection_box() else { return; };
        let side = w.max(h);
        if side > 0.0 {
            let pivot = [(bounds[0] + bounds[2] - w) / 2.0, (bounds[1] + bounds[3] - h) / 2.0];
            self.transform_selection(pivot, (side + px).max(4.0) / side, 0.0, [0.0; 2]);
        }
    }

    pub fn delete_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let pid = self.selection_page_id;
        let sel = self.selection.clone();
        let vp = self.viewport;
        let ids = std::mem::take(&mut self.selected_embeds);
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let mut removed = Vec::new();
        for index in (0..scene.embeds.len()).rev() {
            if ids.contains(&scene.embeds[index].id) {
                removed.push(EmbedChange::Removed(Some(pid), index, scene.embeds.remove(index)));
            }
        }
        let changes = scene.edit(&cam, vp, &sel, [0.0; 2], |_, _, _| StrokeEdit::Delete);
        let wrapped = changes.into_iter().map(|c| (pid, c)).collect();
        self.record_edit(wrapped, removed);
        self.selection.clear();
        self.selection_page_id = 0;
    }

    fn copied(&self) -> (Vec<Clip>, Vec<(usize, usize)>, [f64; 2]) {
        let Some((scene, cam)) = self.active_selection_context() else {
            return (vec![], vec![], [0.0; 2]);
        };
        let Some((b, [w, h])) = self.selection_box() else { return (vec![], vec![], [0.0; 2]); };
        let at = [(b[0] + b[2] - w) / 2.0, (b[1] + b[3] - h) / 2.0];
        let (copied, mut clips): (Vec<_>, Vec<_>) = scene
            .screen_strokes(&cam, self.viewport, &self.selection, at)
            .into_iter()
            .map(|s| (s.tile_index, Clip::Ink { style: s.style, group: s.group, points: s.points }))
            .unzip();
        clips.extend(scene.embed_rects(&cam, self.viewport)
            .filter(|(e, [_, _, w, h])| self.selected_embeds.contains(&e.id) && crate::embed::valid_size([*w, *h]))
            .map(|(e, [x, y, w, h])| self.embed_clip(e, [x - at[0], y - at[1], w, h])));
        (clips, copied, at)
    }

    fn copy_floating_embed(&mut self, id: u32, cut: bool) -> bool {
        if !self.embeds_idle() {
            return false;
        }
        let Some(embed) = self.floating_embeds.iter().find(|embed| embed.id == id) else {
            return false;
        };
        let EmbedPlace::Floating { rect: [_, _, width, height], state: FloatingState::Open } = embed.place else {
            return false;
        };
        let clip = self.embed_clip(embed, [0.0, 0.0, width, height]);
        if cut && !self.delete_embed(id) {
            return false;
        }
        self.clipboard = vec![clip];
        true
    }

    fn embed_clip(&self, embed: &Embed, rect: [f64; 4]) -> Clip {
        let EmbedContent::Image { asset_id } = embed.content;
        let asset = self.assets.iter().find(|a| a.id == asset_id && !embed.damaged).map(|a| IntakeItem {
            bytes: a.bytes.clone(), mime: a.mime, width_px: a.width_px, height_px: a.height_px,
            name: embed.name.clone(), sha256: a.sha256,
        });
        Clip::Embed { source_id: embed.id, name: embed.name.clone(), rect, asset }
    }

    pub fn copy_selection(&mut self) -> bool {
        let (clips, _, _) = self.copied();
        if clips.is_empty() { return false; }
        self.clipboard = clips;
        true
    }

    /// Copies, then deletes only what was copied, so strokes too small to copy are never lost.
    pub fn cut_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let (clips, copied, _) = self.copied();
        if clips.is_empty() {
            return;
        }
        self.selected_embeds.retain(|id| clips.iter().any(|clip|
            matches!(clip, Clip::Embed { source_id, .. } if source_id == id)));
        self.clipboard = clips;
        self.selection = copied;
        self.delete_selection();
    }

    pub fn clone_selection(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        let pid = self.selection_page_id;
        let (clips, _, at) = self.copied();
        self.paste_clips(&clips, [at[0] + CLONE_SHIFT_PX, at[1] + CLONE_SHIFT_PX], Some(pid));
    }

    /// Pastes the clipboard with its box's top-left corner at screen point (x, y).
    pub fn paste(&mut self, x: f64, y: f64) {
        if !self.embeds_idle() || !x.is_finite() || !y.is_finite() {
            return;
        }
        let target_pid = match &self.space {
            SpaceData::Infinite { .. } => Some(0),
            SpaceData::Pages { pages, .. } => self
                .hit_page_at(x, y)
                .map(|(_, pid, _)| pid)
                .or_else(|| pages.get(self.active_page_idx.min(pages.len().saturating_sub(1))).map(|p| p.id)),
        };
        let clips = std::mem::take(&mut self.clipboard);
        self.paste_clips(&clips, [x, y], target_pid);
        self.clipboard = clips;
    }

    fn paste_clips(&mut self, clips: &[Clip], at: [f64; 2], target_page_id: Option<u64>) {
        if clips.is_empty() { return; }
        let Some(pid) = target_page_id else { return; };
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let [w, h] = self.viewport;
        let mut places = Vec::new();
        for clip in clips {
            let Clip::Embed { name, rect: [x, y, width, height], asset, .. } = clip else { continue; };
            let point = [at[0] + x, at[1] + y];
            let size = [width / cam.zoom, height / cam.zoom];
            if !point.iter().all(|v| v.is_finite()) || !crate::embed::valid_size(size) { return; }
            let origin = cam.screen_to_canvas(point[0], point[1], w, h).at_level(cam.view_level);
            places.push((name, EmbedPlace::Pinned { origin, size }, asset));
        }
        if !places.is_empty() {
            if !self.can_add_embed_copies(places.len()) { return; }
            let budget = self.add_budget();
            let mut hashes: HashSet<_> = budget.hashes.into_iter().collect();
            let bytes: usize = places.iter().filter_map(|(_, _, asset)| asset.as_ref())
                .filter(|a| hashes.insert(a.sha256.to_vec())).map(|a| a.bytes.len()).sum();
            if bytes > budget.bytes_left as usize { return; }
        }
        self.clear_selection();
        let mut added = Vec::new();
        for (name, place, asset) in places {
            let asset_id = if let Some(asset) = asset {
                self.register_asset_internal(asset, false).expect("validated clipboard image")
            } else {
                let id = self.allocate_asset_id();
                self.missing_asset_ids.insert(id);
                id
            };
            let id = self.next_embed_id as u32;
            self.next_embed_id += 1;
            let embed = Embed {
                id, name: name.clone(), place, content: EmbedContent::Image { asset_id }, damaged: asset.is_none(),
            };
            let list = self.embed_list_mut(Some(pid));
            added.push(EmbedChange::Added(Some(pid), list.len(), embed.clone()));
            list.push(embed);
            self.selected_embeds.push(id);
        }
        let anchor = cam.screen_to_canvas(at[0], at[1], w, h).at_level(cam.view_level);
        let zoom = cam.zoom as f32;
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let mut groups = HashMap::new();
        let mut changes = Vec::new();
        let mut sel = Vec::new();
        for clip in clips {
            let Clip::Ink { style, group, points } = clip else { continue; };
            let group = *groups.entry(*group).or_insert_with(|| scene.new_group());
            let points = points.iter()
                .map(|p| Point { x: p.x / zoom, y: p.y / zoom, width: p.width / zoom })
                .collect();
            let change = scene.insert(&anchor, *style, group, zoom, points);
            sel.push(change.tile_index());
            changes.push((pid, change));
        }
        self.selection = sel;
        self.selection_page_id = pid;
        self.record_edit(changes, added);
    }

    /// Recolors or resizes the width of selected strokes of one kind only.
    pub fn restyle_selection(&mut self, highlighter: bool, color: Option<u32>, width_px: Option<f32>, merge: bool) {
        if !self.idle() {
            return;
        }
        let kind = if highlighter { BrushKind::Highlight } else { BrushKind::Pen };
        let color = color.map(|c| c | 0xFF00_0000);
        let width_px = width_px.filter(|w| w.is_finite() && *w > 0.0);
        let pid = self.selection_page_id;
        let sel = self.selection.clone();
        let vp = self.viewport;
        let Some(cam) = self.page_camera_for_id(pid) else { return; };
        let Some(scene) = self.scene_by_id_mut(pid) else { return; };
        let changes = scene.edit(&cam, vp, &sel, [0.0; 2], |s, scale, _| {
            if s.style.kind != kind {
                return StrokeEdit::Keep;
            }
            let style = StrokeStyle { kind, color: color.unwrap_or(s.style.color) };
            let widest = s.points.iter().map(|p| p.width).fold(0.0f32, f32::max);
            let factor = width_px.map_or(1.0, |w| (f64::from(w) / scale) as f32 / widest);
            let resize = factor.is_finite() && factor != 1.0;
            if style == s.style && !resize {
                return StrokeEdit::Keep;
            }
            let points = if resize {
                s.points.iter().map(|p| Point { width: p.width * factor, ..*p }).collect()
            } else {
                s.points.clone()
            };
            StrokeEdit::Replace(TileStroke::new(style, s.group, points, s.offset, s.drawn_zoom))
        });
        if changes.is_empty() {
            return;
        }
        let wrapped: Vec<(u64, Change)> = changes.into_iter().map(|c| (pid, c)).collect();
        match self.undo.last_mut() {
            Some(UndoAction::Edit { strokes: last, embeds }) if merge && self.restyled && embeds.is_empty() => {
                last.extend(wrapped);
                self.redo.clear();
                self.bump_nav();
            }
            _ => self.record_strokes(wrapped),
        }
        self.restyled = true;
    }

    fn selection_out(&mut self) -> Option<SelectionOut> {
        let outline = match &self.selecting {
            Some(Selecting::Lasso { points, .. }) => {
                let rectangle = self.select_mode == SelectMode::Rectangle && points.len() > 1;
                let shape = if rectangle {
                    corners(points[0], *points.last().unwrap()).to_vec()
                } else {
                    points.clone()
                };
                shape.iter().flat_map(|p| [p[0] as f32, p[1] as f32]).collect()
            }
            _ => Vec::new(),
        };
        let bounds: Vec<f32> = self.selection_box().map(|(b, _)| b.map(|v| v as f32).to_vec()).unwrap_or_default();
        if outline.is_empty() && bounds.is_empty() {
            return None;
        }
        let (pivot, scale, angle, moved) = match &self.selecting {
            Some(Selecting::Drag { kind, pivot, start, now, size, .. }) => {
                let (k, theta, d) = Self::drag_amount(*kind, *pivot, *start, *now, *size);
                (
                    vec![pivot[0] as f32, pivot[1] as f32],
                    k as f32,
                    theta as f32,
                    vec![d[0] as f32, d[1] as f32],
                )
            }
            _ => (Vec::new(), 1.0, 0.0, Vec::new()),
        };
        let (mesh, styles) = self.floating.take().map_or((None, None), |(m, r)| (Some(m), Some(r)));
        let has_embed = !self.selected_embeds.is_empty();
        let has_ink = !self.selection.is_empty();
        Some(SelectionOut { outline, bounds, mesh, styles, pivot, scale, angle, moved, has_embed, has_ink })
    }
}

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

fn core() -> &'static Mutex<Core> {
    static CORE: OnceLock<Mutex<Core>> = OnceLock::new();
    CORE.get_or_init(|| Mutex::new(Core::default()))
}

#[flutter_rust_bridge::frb(sync)]
pub fn load_scene(seed: u64, strokes: u32) { core().lock().unwrap().load_scene(seed, strokes); }
#[flutter_rust_bridge::frb(sync)]
pub fn new_configured_canvas(config: NewCanvasConfig) { core().lock().unwrap().new_configured_canvas(config); }
#[flutter_rust_bridge::frb(sync)]
pub fn canvas_space_info() -> CanvasSpaceInfo { core().lock().unwrap().canvas_space_info() }
#[flutter_rust_bridge::frb(sync)]
pub fn list_pages() -> Vec<PageSummaryOut> { core().lock().unwrap().list_pages() }
#[flutter_rust_bridge::frb(sync)]
pub fn register_image_asset(
    bytes: Vec<u8>,
    width_px: u32,
    height_px: u32,
    mime_is_jpeg: bool,
) -> Result<u32, String> {
    core().lock().unwrap().register_image_asset(bytes, width_px, height_px, mime_is_jpeg)
}
#[flutter_rust_bridge::frb(sync)]
pub fn image_asset_bytes(asset_id: u32) -> Option<Vec<u8>> { core().lock().unwrap().image_asset_bytes(asset_id) }
#[flutter_rust_bridge::frb(sync)]
pub fn set_infinite_zoom(enable: bool) -> Option<String> { core().lock().unwrap().set_infinite_zoom(enable) }
#[flutter_rust_bridge::frb(sync)]
pub fn set_paper(spec: PaperSpecOut, all_pages: bool) -> Option<String> {
    core().lock().unwrap().set_paper(spec, all_pages)
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_cover(cover: CoverSpecOut) -> Option<String> { core().lock().unwrap().set_cover(cover) }
#[flutter_rust_bridge::frb(sync)]
pub fn add_page(after_active: bool) -> u32 { core().lock().unwrap().add_page(after_active) }
#[flutter_rust_bridge::frb(sync)]
pub fn duplicate_page(index: u32) -> bool { core().lock().unwrap().duplicate_page(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn move_page(from_index: u32, to_index: u32) -> bool { core().lock().unwrap().move_page(from_index, to_index) }
#[flutter_rust_bridge::frb(sync)]
pub fn delete_page(index: u32) -> Option<String> { core().lock().unwrap().delete_page(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn jump_to_page(index: u32, fit_mode: u8) -> bool { core().lock().unwrap().jump_to_page(index, fit_mode) }
#[flutter_rust_bridge::frb(sync)]
pub fn invalidate_tiles() { core().lock().unwrap().invalidate_tiles(); }
/// Committed meshes for these tiles are not built until they leave the set.
#[flutter_rust_bridge::frb(sync)]
pub fn defer_meshes(tiles: Vec<u64>) { core().lock().unwrap().defer_meshes(tiles); }
/// The visible tiles at the last frame's camera and viewport, with any meshes not yet sent.
#[flutter_rust_bridge::frb(sync)]
pub fn visible_tiles() -> Vec<VisibleTile> { core().lock().unwrap().visible_tiles() }
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_down(id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
    core().lock().unwrap().pointer_down(id, x, y, pressure, t_us);
}
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_move(id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
    core().lock().unwrap().pointer_move(id, x, y, pressure, t_us);
}
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_up(id: u64, t_us: u64) { core().lock().unwrap().pointer_up(id, t_us); }
#[flutter_rust_bridge::frb(sync)]
pub fn finish_stroke() { core().lock().unwrap().finish_stroke(); }
#[flutter_rust_bridge::frb(sync)]
pub fn cancel_stroke() { core().lock().unwrap().cancel_stroke(); }
#[flutter_rust_bridge::frb(sync)]
pub fn pan(dx: f64, dy: f64) { core().lock().unwrap().pan(dx, dy); }
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_at(x: f64, y: f64, factor: f64) { core().lock().unwrap().zoom_at(x, y, factor); }

#[flutter_rust_bridge::frb(sync)]
pub fn zoom_step(factor: f64) -> bool { core().lock().unwrap().zoom_step(factor) }
#[flutter_rust_bridge::frb(sync)]
pub fn set_zoom_log10(target_log10: f64, keep_history: bool) -> bool {
    core().lock().unwrap().set_zoom_log10(target_log10, keep_history)
}
#[flutter_rust_bridge::frb(sync)]
pub fn home() { core().lock().unwrap().home(); }
#[flutter_rust_bridge::frb(sync)]
pub fn fit_all() { core().lock().unwrap().fit_all(); }
#[flutter_rust_bridge::frb(sync)]
pub fn view_back() -> bool { core().lock().unwrap().view_back() }
#[flutter_rust_bridge::frb(sync)]
pub fn can_view_back() -> bool { core().lock().unwrap().can_view_back() }
#[flutter_rust_bridge::frb(sync)]
pub fn navigation_revision() -> u64 { core().lock().unwrap().navigation_revision() }
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_snapshot(aspect: f64) -> MinimapSnapshot {
    core().lock().unwrap().minimap_snapshot(aspect)
}
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_begin_navigation(aspect: f64) {
    core().lock().unwrap().minimap_begin_navigation(aspect);
}
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_jump_normalized(nx: f64, ny: f64) {
    core().lock().unwrap().minimap_jump_normalized(nx, ny);
}
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_end_navigation() { core().lock().unwrap().minimap_end_navigation(); }
#[flutter_rust_bridge::frb(sync)]
pub fn bookmarks() -> Vec<BookmarkOut> { core().lock().unwrap().bookmarks() }
#[flutter_rust_bridge::frb(sync)]
pub fn save_bookmark(name: String) -> Option<String> {
    core().lock().unwrap().save_bookmark(name)
}
#[flutter_rust_bridge::frb(sync)]
pub fn rename_bookmark(index: u32, new_name: String) -> Option<String> {
    core().lock().unwrap().rename_bookmark(index, new_name)
}
#[flutter_rust_bridge::frb(sync)]
pub fn delete_bookmark(index: u32) -> bool { core().lock().unwrap().delete_bookmark(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn jump_to_bookmark(index: u32) -> bool { core().lock().unwrap().jump_to_bookmark(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn new_canvas() { core().lock().unwrap().new_canvas(); }
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_readout() -> String { core().lock().unwrap().zoom_readout() }
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_gauge() -> ZoomGaugeOut { core().lock().unwrap().zoom_gauge() }
#[flutter_rust_bridge::frb(sync)]
pub fn set_prediction(on: bool) { core().lock().unwrap().set_prediction(on); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_tool(tool: Tool) { core().lock().unwrap().set_tool(tool); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_pen_style(color: u32, width_px: f32) { core().lock().unwrap().set_pen_style(color, width_px); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_highlighter_style(color: u32, width_px: f32) {
    core().lock().unwrap().set_highlighter_style(color, width_px);
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_smoothing(strength: f64) { core().lock().unwrap().set_smoothing(strength); }
#[flutter_rust_bridge::frb(sync)]
pub fn undo() { core().lock().unwrap().undo(); }
#[flutter_rust_bridge::frb(sync)]
pub fn redo() { core().lock().unwrap().redo(); }
#[flutter_rust_bridge::frb(sync)]
pub fn can_undo() -> bool { core().lock().unwrap().can_undo() }
#[flutter_rust_bridge::frb(sync)]
pub fn can_redo() -> bool { core().lock().unwrap().can_redo() }
#[flutter_rust_bridge::frb(sync)]
pub fn set_select_mode(mode: SelectMode) { core().lock().unwrap().set_select_mode(mode); }

#[flutter_rust_bridge::frb(sync)]
pub fn clear_selection() { core().lock().unwrap().clear_selection(); }

#[flutter_rust_bridge::frb(sync)]
pub fn selection_count() -> u32 { core().lock().unwrap().selection_count() }

#[flutter_rust_bridge::frb(sync)]
pub fn can_paste() -> bool { core().lock().unwrap().can_paste() }

#[flutter_rust_bridge::frb(sync)]
pub fn delete_selection() { core().lock().unwrap().delete_selection(); }

#[flutter_rust_bridge::frb(sync)]
pub fn cut_selection() { core().lock().unwrap().cut_selection(); }

#[flutter_rust_bridge::frb(sync)]
pub fn copy_selection() -> bool { core().lock().unwrap().copy_selection() }

#[flutter_rust_bridge::frb(sync)]
pub fn copy_floating_embed(id: u32, cut: bool) -> bool {
    core().lock().unwrap().copy_floating_embed(id, cut)
}

#[flutter_rust_bridge::frb(sync)]
pub fn clone_selection() { core().lock().unwrap().clone_selection(); }

#[flutter_rust_bridge::frb(sync)]
pub fn paste(x: f64, y: f64) { core().lock().unwrap().paste(x, y); }

#[flutter_rust_bridge::frb(sync)]
pub fn nudge_selection(dx: f64, dy: f64) { core().lock().unwrap().nudge_selection(dx, dy); }

#[flutter_rust_bridge::frb(sync)]
pub fn resize_selection_step(px: f64) { core().lock().unwrap().resize_selection_step(px); }

#[flutter_rust_bridge::frb(sync)]
pub fn restyle_selection(highlighter: bool, color: Option<u32>, width_px: Option<f32>, merge: bool) {
    core().lock().unwrap().restyle_selection(highlighter, color, width_px, merge);
}

#[flutter_rust_bridge::frb(sync)]
pub fn frame(width: f64, height: f64, frame_interval_us: u64) -> FrameOut {
    core().lock().unwrap().frame(width, height, frame_interval_us)
}

/// Encodes the committed ink, overlap order, view, canvas id, bookmarks, and pages/paper into file bytes.
/// The core is locked only for the shared snapshot, so drawing can continue while it runs.
pub fn save_document(canvas_id: Vec<u8>) -> Result<Vec<u8>, String> {
    let (tiles, camera, bookmarks, meta) = {
        let core = core().lock().unwrap();
        core.snapshot_for_save()
    };
    document::serialize(&tiles, &camera, &canvas_id, &bookmarks, &meta)
}

/// Takes the canvas and view for an export under the core lock; later edits do not change it.
#[flutter_rust_bridge::frb(sync)]
pub fn export_snapshot(viewport_w: f64, viewport_h: f64) -> ExportSnapshotHandle {
    core().lock().unwrap().export_snapshot(viewport_w, viewport_h)
}

/// What the Export sheet shows for a range and format: ink, deep ink and the image size.
/// `png_cap_px` is the most pixels an image may hold on this device. Runs without the core lock.
pub fn export_survey(
    snapshot: &ExportSnapshotHandle,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    format: ExportFormat,
    png_cap_px: u32,
) -> ExportSurvey {
    export::export_survey_of(snapshot, range, page_from, page_to, format, png_cap_px)
}

/// Pages, paper and ink of a range in export units, deep ink left out. Runs without the core lock.
pub fn export_geometry(
    snapshot: &ExportSnapshotHandle,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> ExportGeometry {
    export::export_geometry_of(snapshot, range, page_from, page_to, unit)
}

/// Decodes saved file bytes and makes them the current canvas, returning the canvas id.
/// A rejected file is reported and leaves the current canvas untouched.
pub fn open_document(bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    let ParsedDocument { canvas_id, camera, tiles, bookmarks, meta } = document::parse(&bytes)?;
    core().lock().unwrap().open_decoded(camera, tiles, bookmarks, meta);
    Ok(canvas_id)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpenStatus {
    Ok,
    NotFound,
    Denied,
    Other,
}

#[derive(Clone, Debug)]
pub struct OpenFileOut {
    pub status: OpenStatus,
    pub bytes: Vec<u8>,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CreateStatus {
    Ok,
    Exists,
    Unsupported,
    Failed,
}

#[derive(Clone, Debug)]
pub struct CreateFileOut {
    pub status: CreateStatus,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SaveStatus {
    Saved,
    Gone,
    Replaced,
    Modified,
    ReadOnly,
    Conflict,
    Unsupported,
    Failed,
}

#[derive(Clone, Debug)]
pub struct SaveFileOut {
    pub status: SaveStatus,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RenameStatus {
    Ok,
    Taken,
    Invalid,
    Unsupported,
    Failed,
}

#[derive(Clone, Debug)]
pub struct RenameFileOut {
    pub status: RenameStatus,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

pub fn canvas_file_open(path: String) -> OpenFileOut {
    match canvas_file::open(Path::new(&path)) {
        Ok(opened) => OpenFileOut {
            status: OpenStatus::Ok,
            bytes: opened.bytes,
            handle: Some(opened.handle),
            message: None,
        },
        Err(OpenError::NotFound) => OpenFileOut {
            status: OpenStatus::NotFound,
            bytes: Vec::new(),
            handle: None,
            message: None,
        },
        Err(OpenError::Denied) => OpenFileOut {
            status: OpenStatus::Denied,
            bytes: Vec::new(),
            handle: None,
            message: Some("permission denied".into()),
        },
        Err(OpenError::Other(msg)) => OpenFileOut {
            status: OpenStatus::Other,
            bytes: Vec::new(),
            handle: None,
            message: Some(msg),
        },
    }
}

#[flutter_rust_bridge::frb(opaque)]
pub enum SaveTarget {
    Create { path: String, journal_dir: String },
    Save { handle: CanvasHandle, journal_dir: String },
    Path { path: String },
}

#[flutter_rust_bridge::frb(sync)]
pub fn create_target(path: String, journal_dir: String) -> SaveTarget {
    SaveTarget::Create { path, journal_dir }
}

#[flutter_rust_bridge::frb(sync)]
pub fn save_target(handle: CanvasHandle, journal_dir: String) -> SaveTarget {
    SaveTarget::Save { handle, journal_dir }
}

#[flutter_rust_bridge::frb(sync)]
pub fn path_target(path: String) -> SaveTarget {
    SaveTarget::Path { path }
}

pub fn save_canvas(target: SaveTarget, canvas_id: Vec<u8>) -> SaveFileOut {
    let failed = |message| SaveFileOut { status: SaveStatus::Failed, handle: None, message: Some(message) };
    let bytes = match save_document(canvas_id) {
        Ok(bytes) => bytes,
        Err(message) => return failed(message),
    };
    match target {
        SaveTarget::Create { path, journal_dir } => {
            let created = canvas_file_create(path, bytes, journal_dir);
            let status = match created.status {
                CreateStatus::Ok => SaveStatus::Saved,
                CreateStatus::Exists => SaveStatus::Replaced,
                CreateStatus::Unsupported => SaveStatus::Unsupported,
                CreateStatus::Failed => SaveStatus::Failed,
            };
            SaveFileOut { status, handle: created.handle, message: created.message }
        }
        SaveTarget::Save { handle, journal_dir } => canvas_file_save(handle, bytes, journal_dir),
        SaveTarget::Path { path } => match canvas_file::save_path(Path::new(&path), &bytes) {
            Ok(()) => SaveFileOut { status: SaveStatus::Saved, handle: None, message: None },
            Err(err) => failed(err.to_string()),
        },
    }
}

pub fn canvas_file_create(path: String, bytes: Vec<u8>, journal_dir: String) -> CreateFileOut {
    match canvas_file::create(Path::new(&path), &bytes, Path::new(&journal_dir)) {
        Ok(handle) => CreateFileOut {
            status: CreateStatus::Ok,
            handle: Some(handle),
            message: None,
        },
        Err(CreateError::Exists) => CreateFileOut {
            status: CreateStatus::Exists,
            handle: None,
            message: None,
        },
        Err(CreateError::Unsupported) => CreateFileOut {
            status: CreateStatus::Unsupported,
            handle: None,
            message: None,
        },
        Err(CreateError::Failed(msg)) => CreateFileOut {
            status: CreateStatus::Failed,
            handle: None,
            message: Some(msg),
        },
    }
}

pub fn canvas_file_save(handle: CanvasHandle, bytes: Vec<u8>, journal_dir: String) -> SaveFileOut {
    match canvas_file::save(&handle, &bytes, Path::new(&journal_dir)) {
        SaveOutcome::Saved(updated) => SaveFileOut {
            status: SaveStatus::Saved,
            handle: Some(updated),
            message: None,
        },
        SaveOutcome::Gone => SaveFileOut { status: SaveStatus::Gone, handle: None, message: None },
        SaveOutcome::Replaced => SaveFileOut { status: SaveStatus::Replaced, handle: None, message: None },
        SaveOutcome::Modified => SaveFileOut { status: SaveStatus::Modified, handle: None, message: None },
        SaveOutcome::ReadOnly => SaveFileOut { status: SaveStatus::ReadOnly, handle: None, message: None },
        SaveOutcome::Conflict => SaveFileOut { status: SaveStatus::Conflict, handle: None, message: None },
        SaveOutcome::Unsupported => SaveFileOut { status: SaveStatus::Unsupported, handle: None, message: None },
        SaveOutcome::Failed(msg) => SaveFileOut {
            status: SaveStatus::Failed,
            handle: None,
            message: Some(msg),
        },
    }
}

fn rename_out(res: Result<CanvasHandle, RenameError>) -> RenameFileOut {
    match res {
        Ok(updated) => RenameFileOut {
            status: RenameStatus::Ok,
            handle: Some(updated),
            message: None,
        },
        Err(RenameError::Taken) => RenameFileOut { status: RenameStatus::Taken, handle: None, message: None },
        Err(RenameError::Invalid) => RenameFileOut { status: RenameStatus::Invalid, handle: None, message: None },
        Err(RenameError::Unsupported) => RenameFileOut { status: RenameStatus::Unsupported, handle: None, message: None },
        Err(RenameError::Failed(msg)) => RenameFileOut {
            status: RenameStatus::Failed,
            handle: None,
            message: Some(msg),
        },
    }
}

pub fn canvas_file_rename(handle: CanvasHandle, new_name: String) -> RenameFileOut {
    rename_out(canvas_file::rename(&handle, &new_name))
}

/// True when `signature` (a `.minisig` file's text) signs exactly `data` with the release key.
#[flutter_rust_bridge::frb(sync)]
pub fn update_verify_signature(data: Vec<u8>, signature: String) -> bool {
    crate::update::verify_signature(&data, &signature)
}

/// Test builds only: verify with another key. Always false unless the core is built with the
/// `update-test` feature, which release builds never enable.
#[flutter_rust_bridge::frb(sync)]
pub fn update_verify_signature_with_key(public_key: String, data: Vec<u8>, signature: String) -> bool {
    cfg!(feature = "update-test") && crate::update::verify_signature_with_key(&public_key, &data, &signature)
}

/// True when the file at `path` has exactly `size` bytes and SHA-256 `sha256`. Runs off the UI thread.
pub fn update_verify_file(path: String, size: u64, sha256: String) -> bool {
    crate::update::verify_file(&path, size, &sha256)
}

pub fn canvas_file_recover(journal_dir: String) -> Vec<String> {
    canvas_file::recover(Path::new(&journal_dir))
}

pub fn canvas_file_rename_path(path: String, new_name: String) -> RenameFileOut {
    rename_out(canvas_file::rename_path(Path::new(&path), &new_name))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MovePathStatus {
    Ok,
    Exists,
    NotFound,
    Unsupported,
    Failed,
}

#[derive(Clone, Debug)]
pub struct MovePathOut {
    pub status: MovePathStatus,
    pub message: Option<String>,
}

pub fn canvas_file_move_noreplace(from: String, to: String) -> MovePathOut {
    match canvas_file::move_noreplace_path(Path::new(&from), Path::new(&to)) {
        Ok(()) => MovePathOut { status: MovePathStatus::Ok, message: None },
        Err(MovePathError::Exists) => MovePathOut { status: MovePathStatus::Exists, message: None },
        Err(MovePathError::NotFound) => MovePathOut { status: MovePathStatus::NotFound, message: None },
        Err(MovePathError::Unsupported) => {
            MovePathOut { status: MovePathStatus::Unsupported, message: None }
        }
        Err(MovePathError::Failed(msg)) => {
            MovePathOut { status: MovePathStatus::Failed, message: Some(msg) }
        }
    }
}

pub fn replace_canvas_id(bytes: Vec<u8>, new_id: Vec<u8>) -> Option<Vec<u8>> {
    document::replace_canvas_id(&bytes, &new_id)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileClass {
    Readable,
    Corrupt,
    NewerVersion,
}

pub fn inspect_canvas_bytes(bytes: Vec<u8>) -> FileClass {
    match document::classify(&bytes) {
        DocumentClass::Readable => FileClass::Readable,
        DocumentClass::Corrupt => FileClass::Corrupt,
        DocumentClass::NewerVersion => FileClass::NewerVersion,
    }
}

pub fn preview_strokes(bytes: Vec<u8>, max_points: u32) -> PreviewOut {
    preview::preview_strokes(&bytes, max_points)
}


#[flutter_rust_bridge::frb(sync)]
pub fn deep_zoom_checks() -> Vec<CheckResult> {
    fn distance(actual: [f64; 2], expected: [f64; 2]) -> f64 {
        let error = (actual[0] - expected[0]).hypot(actual[1] - expected[1]);
        if error.is_finite() { error } else { f64::INFINITY }
    }

    fn draw(core: &mut Core, id: u64, points: [[f64; 2]; 2]) {
        core.pointer_down(id, points[0][0], points[0][1], None, 0);
        core.pointer_move(id, points[1][0], points[1][1], None, 10_000);
        core.pointer_up(id, 20_000);
    }

    fn stroke_error(triangles: &[[[f64; 2]; 3]], expected: [[f64; 2]; 2]) -> f64 {
        let length = distance(expected[1], expected[0]);
        let dir = [(expected[1][0] - expected[0][0]) / length, (expected[1][1] - expected[0][1]) / length];
        let normal = [-dir[1], dir[0]];
        let extent = |from: [f64; 2], axis: [f64; 2]| {
            let hits: Vec<f64> = (-500..=500).map(|i| i as f64 * 0.01)
                .filter(|t| covered(triangles, [from[0] + axis[0] * t, from[1] + axis[1] * t])).collect();
            (hits.first().copied(), hits.last().copied())
        };
        let mut error: f64 = 0.0;
        for (i, point) in expected.into_iter().enumerate() {
            let (Some(low), Some(high)) = extent(point, normal) else { return f64::INFINITY; };
            let half = (high - low) / 2.0;
            let outward = if i == 0 { [-dir[0], -dir[1]] } else { dir };
            let (_, Some(cap)) = extent(point, outward) else { return f64::INFINITY; };
            error = error.max(((low + high) / 2.0).hypot(cap - half));
        }
        error
    }

    let mut results = Vec::with_capacity(9);
    for (depth, factor) in [("1", 1.0), ("1e50", 1e50), ("1e100", 1e100)] {
        let mut check = Core::default();
        check.frame(1000.0, 800.0, 16_667);
        check.pan(-231.25, 77.5);
        check.zoom_at(500.0, 400.0, factor);
        let points = [[271.25, 583.75], [291.25, 573.75]];
        draw(&mut check, 1, points);
        let mut cache = HashMap::new();
        let frame = check.frame(1000.0, 800.0, 16_667);
        results.push(CheckResult {
            name: "draw".into(), depth: depth.into(),
            error_px: stroke_error(&drawn(&frame.tiles, &mut cache), points),
        });
        check.pan(73.5, -91.25);
        let frame = check.frame(1000.0, 800.0, 16_667);
        results.push(CheckResult {
            name: "pan".into(), depth: depth.into(),
            error_px: stroke_error(&drawn(&frame.tiles, &mut cache), points.map(|p| [p[0] + 73.5, p[1] - 91.25])),
        });

        let boundary_factor = 65000.0 / check.camera.zoom;
        check.zoom_at(500.0, 400.0, boundary_factor);
        *check.infinite_scene_mut() = Scene::default();
        let center = [620.0, 310.0];
        let anchor = check.camera.screen_to_canvas(center[0], center[1], 1000.0, 800.0);
        let coarse = [[580.0, 340.0], [600.0, 340.0]];
        draw(&mut check, 2, coarse);
        let mut cache = HashMap::new();
        let frame = check.frame(1000.0, 800.0, 16_667);
        let mut error = stroke_error(&drawn(&frame.tiles, &mut cache), coarse);
        check.zoom_at(center[0], center[1], 1.02);
        error = error.max(distance(check.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
        let fine = [[650.0, 350.0], [670.0, 350.0]];
        draw(&mut check, 3, fine);
        let frame = check.frame(1000.0, 800.0, 16_667);
        let triangles = drawn(&frame.tiles, &mut cache);
        error = error.max(stroke_error(&triangles,
            coarse.map(|p| [center[0] + (p[0] - center[0]) * 1.02, center[1] + (p[1] - center[1]) * 1.02])));
        error = error.max(stroke_error(&triangles, fine));
        check.zoom_at(center[0], center[1], 1.0 / 1.02);
        error = error.max(distance(check.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
        let frame = check.frame(1000.0, 800.0, 16_667);
        let triangles = drawn(&frame.tiles, &mut cache);
        error = error.max(stroke_error(&triangles, coarse));
        error = error.max(stroke_error(&triangles,
            fine.map(|p| [center[0] + (p[0] - center[0]) / 1.02, center[1] + (p[1] - center[1]) / 1.02])));
        results.push(CheckResult { name: "level_cross".into(), depth: depth.into(), error_px: error });
    }
    results
}

#[cfg(test)]
mod tests {
    use super::*;

    fn selection_canvas(with_ink: bool) -> Core {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 0);
        let bytes = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
        let item = IntakeItem {
            bytes: bytes.as_slice().into(), mime: ImageMime::Png, width_px: 64, height_px: 48,
            name: "picture".into(), sha256: Sha256::digest(bytes).into(),
        };
        let ticket = core.begin_add_images(AddAt::Center);
        assert_eq!(core.add_images(&ticket, &[item]).added, [1]);
        if with_ink {
            selection_tests::gesture(&mut core, &[[480.0, 400.0], [520.0, 400.0]]);
        }
        core.set_tool(Tool::Select);
        core
    }

    fn select_picture_and_ink(core: &mut Core) {
        selection_tests::lasso(core, 430.0, 340.0, 570.0, 460.0);
        assert_eq!(core.selection_count(), 2);
    }

    fn near_screen(actual: [f64; 4], expected: [f64; 4]) {
        assert!(actual.into_iter().zip(expected).all(|(a, b)| (a - b).abs() < 0.01),
            "{actual:?} != {expected:?}");
    }

    #[test]
    fn lasso_and_rectangle_select_at_half_the_picture_area() {
        for mode in [SelectMode::Lasso, SelectMode::Rectangle] {
            let mut core = selection_canvas(false);
            core.set_select_mode(mode);
            let history = core.undo.len();
            for (right, count) in [(499.0, 0), (500.0, 1), (501.0, 1)] {
                core.clear_selection();
                if mode == SelectMode::Lasso {
                    selection_tests::lasso(&mut core, 460.0, 370.0, right, 430.0);
                } else {
                    selection_tests::gesture(&mut core, &[[460.0, 370.0], [right, 430.0]]);
                }
                assert_eq!(core.selection_count(), count);
            }
            assert_eq!(core.undo.len(), history);
        }
    }

    #[test]
    fn mixed_drag_resize_nudge_and_restyle_use_joint_history() {
        let mut core = selection_canvas(true);
        select_picture_and_ink(&mut core);
        let original_embed = core.infinite_scene().embeds[0].clone();
        let original_ink = core.infinite_scene().snapshot();
        let ink_bounds = |core: &Core| core.infinite_scene().screen_bounds(&core.camera, core.viewport, &core.selection);
        let original_ink_bounds = ink_bounds(&core);
        let history = core.undo.len();
        let original_bounds = [468.0, 376.0, 532.0, 424.0];

        core.transform_selection([500.0, 400.0], 1.0, 0.5, [0.0; 2]);
        assert_eq!(core.undo.len(), history, "rotation refuses the whole mixed selection");
        assert_eq!(core.infinite_scene().snapshot(), original_ink);
        near_screen(core.selection_box().unwrap().0, original_bounds);
        let rotate = [500.0, original_bounds[1] - ROTATE_HANDLE_PX];
        core.start_select(9, rotate);
        assert!(matches!(core.selecting, Some(Selecting::Lasso { .. })));
        core.cancel_stroke();
        selection_tests::gesture(&mut core, &[[500.0, 400.0], [520.0, 435.0]]);
        near_screen(core.selection_box().unwrap().0, [488.0, 411.0, 552.0, 459.0]);
        near_screen(ink_bounds(&core), [
            original_ink_bounds[0] + 20.0, original_ink_bounds[1] + 35.0,
            original_ink_bounds[2] + 20.0, original_ink_bounds[3] + 35.0,
        ]);
        core.nudge_selection(1.0, -10.0);
        near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 553.0, 449.0]);
        let nudged_ink = ink_bounds(&core);
        selection_tests::gesture(&mut core, &[[553.0, 449.0], [617.0, 497.0]]);
        near_screen(ink_bounds(&core), std::array::from_fn(|i| {
            let anchor = [489.0, 401.0][i % 2];
            anchor + (nudged_ink[i] - anchor) * 2.0
        }));
        near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 617.0, 497.0]);
        core.resize_selection_step(10.0);
        near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 627.0, 504.5]);
        core.resize_selection_step(-10.0);
        near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 617.0, 497.0]);
        let moved_embed = core.infinite_scene().embeds[0].clone();
        let moved_ink = core.infinite_scene().snapshot();
        core.restyle_selection(false, Some(0xAA5500), Some(6.0), false);
        assert_ne!(core.infinite_scene().snapshot(), moved_ink);
        assert_eq!(core.infinite_scene().embeds[0], moved_embed);
        core.resize_selection_step(-200.0);
        near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 493.0, 404.0]);
        assert_eq!(core.undo.len(), history + 7);
        core.undo();
        assert_eq!(core.infinite_scene().embeds[0], moved_embed);
        core.undo();
        assert_eq!(core.infinite_scene().snapshot(), moved_ink);
        for _ in 0..5 { core.undo(); }
        assert_eq!(core.infinite_scene().embeds[0], original_embed);
        assert_eq!(core.infinite_scene().snapshot(), original_ink);
    }

    #[test]
    fn mixed_clone_cut_delete_and_cross_canvas_paste_undo_together() {
        let mut core = selection_canvas(true);
        select_picture_and_ink(&mut core);
        let original_embed = core.infinite_scene().embeds[0].clone();
        let original_ink = core.infinite_scene().snapshot();
        let history = core.undo.len();
        core.clone_selection();
        assert_eq!(core.selection_count(), 2);
        assert_eq!(core.infinite_scene().embeds.len(), 2);
        assert_eq!(core.infinite_scene().snapshot().len(), 2);
        near_screen(core.selection_box().unwrap().0, [492.0, 400.0, 556.0, 448.0]);
        assert_eq!(core.assets.len(), 1, "clone shares the image asset");
        assert!(!core.can_paste());
        assert_eq!(core.undo.len(), history + 1);
        core.undo();
        assert_eq!(core.selection_count(), 0);
        assert_eq!(core.infinite_scene().embeds.as_slice(), std::slice::from_ref(&original_embed));
        assert_eq!(core.infinite_scene().snapshot(), original_ink);

        select_picture_and_ink(&mut core);
        assert!(core.copy_selection());
        assert_eq!(core.undo.len(), history);
        assert_eq!(core.clipboard.len(), 2);
        core.cut_selection();
        assert_eq!(core.undo.len(), history + 1);
        assert!(core.infinite_scene().embeds.is_empty());
        assert!(core.infinite_scene().snapshot().is_empty());
        core.undo();
        assert_eq!(core.infinite_scene().embeds, [original_embed]);
        assert_eq!(core.infinite_scene().snapshot(), original_ink);
        assert!(!core.copy_selection());
        assert!(core.can_paste());

        select_picture_and_ink(&mut core);
        core.copy_selection();
        let destination = Core::default().save_document(&[2; 16]).unwrap();
        core.open_document(&destination).unwrap();
        core.frame(1000.0, 800.0, 0);
        assert!(core.assets.is_empty(), "the source asset table was destroyed");
        core.paste(200.0, 300.0);
        assert_eq!(core.selection_count(), 2);
        assert_eq!(core.infinite_scene().snapshot().len(), 1);
        assert_eq!(core.infinite_scene().embeds.len(), 1);
        let pasted = core.infinite_scene().embeds[0].clone();
        let frame = core.frame(1000.0, 800.0, 0);
        assert!(frame.floating_embeds.is_empty());
        assert_eq!(frame.pinned_embeds[0].rect, [200.0, 300.0, 64.0, 48.0]);
        let Clip::Embed { asset: Some(item), .. } = &core.clipboard[1] else { panic!("image clipboard"); };
        assert!(std::sync::Arc::ptr_eq(&core.assets[0].bytes, &item.bytes));
        assert_eq!(core.undo.len(), 1);
        core.delete_selection();
        assert_eq!(core.undo.len(), 2);
        assert!(core.infinite_scene().embeds.is_empty());
        assert!(core.infinite_scene().snapshot().is_empty());
        core.undo();
        assert_eq!(core.infinite_scene().embeds, [pasted]);
        assert_eq!(core.infinite_scene().snapshot().len(), 1);
        core.undo();
        assert!(core.infinite_scene().embeds.is_empty());
        assert!(core.infinite_scene().snapshot().is_empty());
    }

    #[test]
    fn a_mixed_clone_at_the_embed_limit_leaves_the_whole_selection_unchanged() {
        let mut core = selection_canvas(true);
        select_picture_and_ink(&mut core);
        assert!(core.float_embed(1));
        for id in 1..MAX_EMBEDS as u32 {
            assert_eq!(core.clone_embed(id), Some(id + 1));
        }
        let rect = [468.0, 376.0, 64.0, 48.0];
        assert!(core.pin_embed(1, rect));
        core.clear_selection();
        select_picture_and_ink(&mut core);
        let history = core.undo.len();
        let original = core.infinite_scene().snapshot();
        core.clone_selection();
        assert_eq!(core.undo.len(), history);
        assert_eq!(core.selection_count(), 2);
        assert_eq!(core.infinite_scene().snapshot(), original);
        assert_eq!(core.infinite_scene().embeds.len(), 1);
        assert_eq!(core.clone_embed(2), None);
    }

    #[test]
    fn floating_clone_and_delete_preserve_mode_and_geometry_through_undo() {
        let mut core = selection_canvas(false);
        assert!(core.float_embed(1));
        let original = core.floating_embeds[0].clone();
        let history = core.undo.len();
        let copy = core.clone_embed(1).unwrap();
        assert_ne!(copy, original.id);
        assert_eq!(core.floating_embeds[0], original);
        assert_eq!(core.floating_embeds[1].place,
            EmbedPlace::Floating { rect: [492.0, 400.0, 64.0, 48.0], state: FloatingState::Open });
        assert_eq!(core.undo.len(), history + 1);
        assert!(core.set_floating_embed_state(copy, FloatingState::Minimized));
        let removed = core.floating_embeds[1].clone();
        assert!(core.delete_embed(copy));
        assert_eq!(core.undo.len(), history + 2);
        core.undo();
        assert_eq!(core.floating_embeds[1], removed);
        core.undo();
        assert_eq!(core.floating_embeds, [original]);
        core.redo();
        assert_eq!(core.floating_embeds[1].id, copy);
        assert_eq!(core.assets.len(), 1);
    }

    #[test]
    fn inverse_navigation_preserves_crossing_strokes_at_all_checkpoints() {
        let mut core = Core::default();
        let [width, height] = [1000.0, 800.0];
        let [x, y] = [573.25, 331.75];
        let endpoints = [[430.0, 380.0], [570.0, 420.0],
            [460.0, 450.0], [540.0, 350.0]];
        core.frame(width, height, 16_667);
        for (index, pair) in endpoints.as_chunks::<2>().0.iter().enumerate() {
            let id = index as u64;
            core.pointer_down(id, pair[0][0], pair[0][1], None, 0);
            core.pointer_move(id, pair[1][0], pair[1][1], None, 10_000);
            core.pointer_up(id, 20_000);
        }
        let mut cache = HashMap::new();
        let reference = drawn(&core.frame(width, height, 16_667).tiles, &mut cache);
        assert!(!reference.is_empty());
        let mut max_error: f64 = 0.0;
        for (step, count) in [(0.1_f64, 1), (1e-5, 10), (1e5, 10), (1e5, 20)] {
            for _ in 0..10 {
                let anchor = core.camera.screen_to_canvas(x, y, width, height);
                for _ in 0..count { core.zoom_at(x, y, step); }
                let at_depth = core.camera.canvas_to_screen(&anchor, width, height);
                assert!((at_depth[0] - x).hypot(at_depth[1] - y) <= 0.5);
                core.pan(64.25, -32.5);
                core.frame(width, height, 16_667);
                core.pan(-64.25, 32.5);
                for _ in 0..count { core.zoom_at(x, y, 1.0 / step); }
                let returned = drawn(&core.frame(width, height, 16_667).tiles, &mut cache);
                assert_eq!(reference.len(), returned.len());
                for (before, after) in reference.iter().flatten().zip(returned.iter().flatten()) {
                    let error = (before[0] - after[0]).hypot(before[1] - after[1]);
                    assert!(error.is_finite());
                    max_error = max_error.max(error);
                }
            }
        }
        eprintln!("maximum return error: {max_error} px");
        assert!(max_error <= 0.5);
        for step in [1e-5_f64, 1e5] {
            let mut camera = Camera::default();
            for _ in 0..21 { camera.zoom_at(x, y, step, width, height); }
            assert!((camera.view_level as f64 * 16.0 + camera.zoom.log2()
                - 21.0 * step.log2()).abs() <= 1e-9);
        }
    }

    #[test]
    fn cancel_drops_live_ink_without_committing_it() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.pointer_down(1, 500.0, 400.0, None, 0);
        core.pointer_move(1, 510.0, 400.0, None, 10);
        assert!(core.frame(1000.0, 800.0, 16_667).active_last.is_some());
        core.cancel_stroke();
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.tiles.is_empty());
        assert!(frame.active_mesh.indices.is_empty());
        assert!(frame.active_tip.is_none());
        assert!(frame.active_last.is_none());
    }

    #[test]
    fn invalidating_tiles_resends_every_visible_mesh_once() {
        let mut core = Core::default();
        core.load_scene(42, 10_000);
        let initial = core.frame(1000.0, 800.0, 16_667);
        assert!(initial.tiles.len() > 1);
        assert!(initial.tiles.iter().all(|tile| tile.changed_mesh.is_some()));
        assert!(core.frame(1000.0, 800.0, 16_667).tiles.iter()
            .all(|tile| tile.changed_mesh.is_none()));
        core.invalidate_tiles();
        let refreshed = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(refreshed.tiles.len(), initial.tiles.len());
        for (actual, expected) in refreshed.tiles.iter().zip(&initial.tiles) {
            assert_eq!(actual.id, expected.id);
            assert_eq!(actual.transform, expected.transform);
            assert_eq!(actual.changed_mesh, expected.changed_mesh);
        }
        assert!(core.frame(1000.0, 800.0, 16_667).tiles.iter()
            .all(|tile| tile.changed_mesh.is_none()));
    }

    #[test]
    fn loading_a_scene_restores_its_visible_tiles_after_zoom_and_pan() {
        let mut core = Core::default();
        core.load_scene(42, 100);
        let initial = core.frame(1000.0, 800.0, 16_667);
        assert!(!initial.tiles.is_empty());
        core.pan(10_000.0, -10_000.0);
        core.zoom_at(500.0, 400.0, 1e100);
        assert!(core.frame(1000.0, 800.0, 16_667).tiles.is_empty());
        core.load_scene(42, 100);
        let reloaded = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(reloaded.tiles.len(), initial.tiles.len());
        for (actual, expected) in reloaded.tiles.iter().zip(&initial.tiles) {
            assert_eq!(actual.id, expected.id);
            assert_eq!(actual.transform, expected.transform);
            assert_eq!(actual.changed_mesh, expected.changed_mesh);
        }
    }

    #[test]
    fn deep_zoom_checks_report_all_nine_errors_within_half_a_pixel() {
        let results = deep_zoom_checks();
        assert_eq!(results.len(), 9);
        for depth in ["1", "1e50", "1e100"] {
            for name in ["draw", "pan", "level_cross"] {
                let checks: Vec<_> = results.iter().filter(|r| r.depth == depth && r.name == name).collect();
                assert_eq!(checks.len(), 1, "{name} at {depth}");
                let error = checks[0].error_px;
                assert!(error.is_finite() && (0.0..=0.5).contains(&error), "{name} at {depth}: {error} px");
            }
        }
    }

    #[test]
    fn deep_zoom_checks_leave_the_live_core_untouched() {
        let live = core().lock().unwrap();
        let camera = live.camera.clone();
        let viewport = live.viewport;
        let prediction = live.prediction;
        let active = live.active.as_ref().map(|(id, stroke)| (*id, stroke.anchor.clone(), stroke.points().to_vec()));
        let vertices = live.active_mesh.vertices.clone();
        let indices = live.active_mesh.indices.clone();
        assert_eq!(deep_zoom_checks().len(), 9);
        assert_eq!(live.camera.pos, camera.pos);
        assert_eq!(live.camera.view_level, camera.view_level);
        assert_eq!(live.camera.zoom, camera.zoom);
        assert_eq!(live.viewport, viewport);
        assert_eq!(live.prediction, prediction);
        assert_eq!(live.active.as_ref().map(|(id, stroke)| (*id, stroke.anchor.clone(), stroke.points().to_vec())), active);
        assert_eq!(live.active_mesh.vertices, vertices);
        assert_eq!(live.active_mesh.indices, indices);
    }

    #[test]
    fn increasing_deep_stroke_counts_produce_no_drawing_work_at_one_x() {
        for factor in [1e50, 1e100] {
            for count in [1, 100, 10_000] {
                let mut scene = Scene::default();
                let mut camera = Camera::default();
                camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
                for i in 0..count {
                    let anchor = camera.screen_to_canvas(100.0 + (i % 500) as f64, 300.0, 1000.0, 800.0)
                        .at_level(camera.view_level);
                    let mut stroke = Stroke::new(anchor, (f64::from(PEN_WIDTH_PX) / camera.zoom) as f32, camera.zoom);
                    stroke.push(0.0, 0.0, None, 0);
                    stroke.push((20.0 / camera.zoom) as f32, 0.0, None, 10_000);
                    scene.add(stroke);
                }
                let mut tiles = Vec::new();
                scene.frame(&camera, 1000.0, 800.0, &mut tiles);
                assert!(!tiles.is_empty(), "{count} strokes at {factor}x must first be drawable");
                camera.zoom_at(500.0, 400.0, 1.0 / factor, 1000.0, 800.0);
                for _ in 0..2 {
                    scene.frame(&camera, 1000.0, 800.0, &mut tiles);
                    assert!(tiles.is_empty(), "{count} hidden strokes from {factor}x returned drawing work at 1x");
                }
            }
        }
    }

    #[test]
    fn synchronous_api_keeps_samples_and_finishes_on_background() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.pointer_down(1, 500.0, 400.0, None, 0);
        core.pointer_down(2, 900.0, 700.0, None, 1);
        core.pointer_move(2, 900.0, 700.0, None, 2);
        for i in 1..1000 { core.pointer_move(1, 500.0 + i as f64 / 10.0, 400.0, Some(0.5), i * 100); }
        core.set_prediction(true);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(frame.active_mesh.indices.len(), 1000 * 6 + 54);
        assert_eq!(core.active.as_ref().unwrap().1.points().len(), 1000);
        core.pointer_up(2, 100_000);
        assert!(core.active.is_some());
        core.finish_stroke();
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.active_mesh.indices.is_empty());
        assert!(frame.active_transform.is_none());
        assert_eq!(frame.tiles[0].changed_mesh.as_ref().unwrap().indices.len(), 999 * 6 + 54);
        assert!(core.frame(1000.0, 800.0, 16_667).tiles[0].changed_mesh.is_none());
    }

    #[test]
    fn api_drawing_and_pan_land_at_all_depths() {
        for zoom in [1.0, 1e50, 1e100] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.zoom_at(500.0, 400.0, zoom);
            core.pointer_down(7, 620.0, 310.0, None, 0);
            core.pointer_move(7, 640.0, 330.0, None, 10_000);
            core.pointer_up(7, 20_000);
            core.pan(10.0, -20.0);
            let frame = core.frame(1000.0, 800.0, 16_667);
            let tile = &frame.tiles[0];
            let mesh = tile.changed_mesh.as_ref().unwrap();
            let midpoint = [(mesh.vertices[0] + mesh.vertices[2]) / 2.0, (mesh.vertices[1] + mesh.vertices[3]) / 2.0];
            let x = midpoint[0] * tile.transform.scale + tile.transform.translate_x;
            let y = midpoint[1] * tile.transform.scale + tile.transform.translate_y;
            assert!((x - 630.0).abs() <= 0.5, "{zoom}: {x}");
            assert!((y - 290.0).abs() <= 0.5, "{zoom}: {y}");
        }
    }

    #[test]
    fn free_functions_expose_the_same_synchronous_contract() {
        load_scene(42, 0);
        frame(1000.0, 800.0, 16_667);
        set_prediction(false);
        pointer_down(1, 500.0, 400.0, None, 0);
        pointer_move(1, 520.0, 400.0, None, 10_000);
        pointer_up(1, 20_000);
        pan(1.0, 2.0);
        zoom_at(500.0, 400.0, 2.0);
        assert_eq!(frame(1000.0, 800.0, 16_667).tiles.len(), 1);
        finish_stroke();
    }

    #[test]
    fn active_stroke_is_culled_after_zooming_out() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.zoom_at(500.0, 400.0, 1e100);
        core.pointer_down(1, 500.0, 400.0, None, 0);
        core.pointer_move(1, 520.0, 400.0, None, 10);
        core.zoom_at(500.0, 400.0, 1e-100);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.active_mesh.vertices.is_empty());
        assert!(frame.active_transform.is_none());
    }

    #[test]
    fn prediction_uses_the_shell_frame_interval() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 8_333);
        core.pointer_down(1, 400.0, 400.0, None, 0);
        for i in 1..=30u64 { core.pointer_move(1, 400.0 + 4.0 * i as f64, 400.0, None, i * 4_000); }
        core.set_prediction(true);
        for interval in [0, 4_167, 8_333, 16_667, 33_333] {
            let frame = core.frame(1000.0, 800.0, interval);
            let expected = 520.0 + interval as f64 / 1_000.0;
            let tip = frame.active_tip.unwrap().x;
            assert!((tip - expected).abs() < 0.1, "{interval}: {tip} != {expected}");
            let max_x = frame.active_mesh.vertices.as_chunks::<2>().0.iter()
                .map(|point| point[0]).fold(f32::NEG_INFINITY, f32::max);
            assert!((f64::from(max_x) - (tip - 400.0) - 1.5).abs() < 0.1);
            assert_eq!(core.active.as_ref().unwrap().1.points().len(), 31);
        }
        core.set_prediction(false);
        assert_eq!(core.frame(1000.0, 800.0, 8_333).active_tip.unwrap().x, 520.0);
    }

    fn draw(core: &mut Core, id: u64, points: &[[f64; 2]], pressure: Option<f32>) {
        core.pointer_down(id, points[0][0], points[0][1], pressure, 0);
        for (i, p) in points.iter().enumerate().skip(1) {
            core.pointer_move(id, p[0], p[1], pressure, i as u64 * 4_000);
        }
        core.pointer_up(id, points.len() as u64 * 4_000);
    }

    fn committed(core: &Core) -> Vec<(usize, [f32; 2], Vec<crate::stroke::Point>, StrokeStyle)> {
        core.infinite_scene().snapshot()
    }

    fn noisy_line(seed: u64) -> Vec<[f64; 2]> {
        let mut state = seed;
        (0..=100).map(|i| {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            let noise = ((state >> 33) as f64 / (1u64 << 31) as f64 - 0.5) * 3.0;
            [300.0 + i as f64 * 4.0, 400.0 + noise]
        }).collect()
    }

    #[test]
    fn higher_pressure_plateaus_draw_wider_and_no_pressure_is_constant() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.pointer_down(1, 100.0, 400.0, Some(0.2), 0);
        for (i, pressure) in [0.2_f32, 0.4, 0.6, 0.8, 1.0].into_iter().enumerate() {
            for step in 0..10 {
                let x = 100.0 + (i * 10 + step) as f64 * 5.0;
                core.pointer_move(1, x, 400.0, Some(pressure), (i * 10 + step) as u64 * 4_000);
            }
        }
        core.pointer_up(1, 1_000_000);
        let widths: Vec<f32> = committed(&core)[0].2.iter().map(|p| p.width).collect();
        let plateaus: Vec<f32> = (0..5).map(|i| widths[i * 10 + 5]).collect();
        assert!(plateaus.windows(2).all(|pair| pair[1] > pair[0]), "{plateaus:?}");
        draw(&mut core, 2, &noisy_line(1), None);
        assert!(committed(&core)[1].2.iter().all(|p| p.width == PEN_WIDTH_PX));
    }

    #[test]
    fn endpoints_stay_within_half_a_pixel_with_and_without_smoothing() {
        for strength in [0.0, 0.5, 1.0] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.set_smoothing(strength);
            let input = noisy_line(7);
            draw(&mut core, 1, &input, None);
            let points = &committed(&core)[0].2;
            let start = core.camera.canvas_to_screen(&core.camera.screen_to_canvas(input[0][0], input[0][1], 1000.0, 800.0), 1000.0, 800.0);
            for (point, expected) in [(points[0], input[0]), (*points.last().unwrap(), *input.last().unwrap())] {
                let x = start[0] + f64::from(point.x);
                let y = start[1] + f64::from(point.y);
                assert!((x - expected[0]).hypot(y - expected[1]) <= 0.5, "{strength}: {x},{y} vs {expected:?}");
            }
        }
    }

    #[test]
    fn smoothing_straightens_a_noisy_line_and_prediction_never_changes_committed_ink() {
        let deviation = |strength: f64| {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.set_smoothing(strength);
            draw(&mut core, 1, &noisy_line(3), None);
            let points = &committed(&core)[0].2;
            let mean = points.iter().map(|p| f64::from(p.y)).sum::<f64>() / points.len() as f64;
            (points.iter().map(|p| (f64::from(p.y) - mean).powi(2)).sum::<f64>() / points.len() as f64).sqrt()
        };
        let [off, half, full] = [0.0, 0.5, 1.0].map(deviation);
        assert!(half < off * 0.7 && full < half, "off {off}, half {half}, full {full}");

        for strength in [0.0, 0.5] {
            let ink = |prediction: bool| {
                let mut core = Core::default();
                core.frame(1000.0, 800.0, 16_667);
                core.set_smoothing(strength);
                core.set_prediction(prediction);
                let input = noisy_line(9);
                core.pointer_down(1, input[0][0], input[0][1], Some(0.5), 0);
                for (i, p) in input.iter().enumerate().skip(1) {
                    core.pointer_move(1, p[0], p[1], Some(0.5), i as u64 * 4_000);
                    core.frame(1000.0, 800.0, 16_667);
                }
                core.pointer_up(1, 1_000_000);
                committed(&core)
            };
            assert_eq!(ink(true), ink(false));
        }
    }

    #[test]
    fn the_final_live_frame_matches_the_committed_smoothed_stroke() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.5);
        let input = noisy_line(5);
        core.pointer_down(1, input[0][0], input[0][1], None, 0);
        for (i, p) in input.iter().enumerate().skip(1) { core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000); }
        let live = core.active.as_ref().unwrap().1.points().to_vec();
        core.pointer_up(1, 1_000_000);
        assert_eq!(committed(&core)[0].2, live);
    }

    fn crossing(core: &mut Core) {
        core.frame(1000.0, 800.0, 16_667);
        draw(core, 1, &[[300.0, 400.0], [500.0, 400.0], [700.0, 400.0]], None);
        draw(core, 2, &[[500.0, 300.0], [500.0, 500.0]], None);
        draw(core, 3, &[[300.0, 600.0], [700.0, 600.0]], None);
    }

    #[test]
    fn partial_erase_splits_in_place_and_keeps_the_rest_untouched() {
        let mut core = Core::default();
        crossing(&mut core);
        let before = committed(&core);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 4, &[[400.0, 380.0], [400.0, 420.0]], None);
        let after = committed(&core);
        assert_eq!(after.len(), 4);
        assert_eq!(after[0].2[0], before[0].2[0]);
        assert_eq!(after[1].2.last(), before[0].2.last());
        assert_eq!(after[1].2[1..], before[0].2[1..]);
        assert_eq!(after[2..], before[1..], "later strokes keep geometry and order");
        let gap = after[1].2[0].x - after[0].2.last().unwrap().x;
        assert!((gap - (2.0 * ERASER_RADIUS_PX as f32 + PEN_WIDTH_PX)).abs() < 1e-3, "{gap}");
        assert!(core.can_undo());
        core.undo();
        assert_eq!(committed(&core), before);
        core.redo();
        assert_eq!(committed(&core), after);
    }

    #[test]
    fn whole_stroke_erase_removes_only_hit_strokes() {
        let mut core = Core::default();
        crossing(&mut core);
        let before = committed(&core);
        core.set_tool(Tool::EraseStroke);
        draw(&mut core, 4, &[[500.0, 350.0], [500.0, 360.0]], None);
        assert_eq!(committed(&core), vec![before[0].clone(), before[2].clone()]);
        core.undo();
        assert_eq!(committed(&core), before);
    }

    #[test]
    fn empty_erases_cancels_and_navigation_leave_history_alone() {
        let mut core = Core::default();
        crossing(&mut core);
        core.undo();
        let before = committed(&core);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 4, &[[100.0, 100.0], [150.0, 120.0]], None);
        core.pan(30.0, -20.0);
        core.zoom_at(500.0, 400.0, 1e50);
        core.zoom_at(500.0, 400.0, 1e-50);
        core.pan(-30.0, 20.0);
        core.pointer_down(5, 300.0, 380.0, None, 0);
        core.pointer_move(5, 700.0, 420.0, None, 10);
        assert!(committed(&core) != before, "erasing shows while the gesture runs");
        assert!(!core.can_undo() && !core.can_redo(), "history waits for the gesture to end");
        core.undo();
        core.cancel_stroke();
        assert_eq!(committed(&core), before);
        assert_eq!((core.undo.len(), core.redo.len()), (2, 1));
        core.set_tool(Tool::Draw);
        core.pointer_down(6, 10.0, 10.0, None, 0);
        core.cancel_stroke();
        assert_eq!((core.undo.len(), core.redo.len()), (2, 1));
        core.redo();
        assert_eq!(committed(&core).len(), 3);
        core.undo();
        draw(&mut core, 7, &[[100.0, 700.0], [200.0, 700.0]], None);
        assert!(core.redo.is_empty(), "a new edit clears redo");
        assert!(!core.can_redo());
    }

    #[test]
    fn thirty_mixed_edits_undo_and_redo_to_every_state() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.25);
        let mut state = 42_u64;
        let mut random = || {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (state >> 33) as f64 / (1u64 << 31) as f64
        };
        let mut states = vec![committed(&core)];
        for edit in 0..30 {
            let tool = if edit < 6 || random() < 0.6 { Tool::Draw }
                else if random() < 0.5 { Tool::ErasePart } else { Tool::EraseStroke };
            core.set_tool(tool);
            loop {
                let start = [200.0 + random() * 600.0, 200.0 + random() * 400.0];
                let path: Vec<[f64; 2]> = (0..12).map(|i| [start[0] + i as f64 * 12.0, start[1] + (i as f64 * 0.7).sin() * 30.0]).collect();
                let pressure = (tool == Tool::Draw).then(|| 0.3 + random() as f32 * 0.7);
                let edits = core.undo.len();
                draw(&mut core, edit, &path, pressure);
                if core.undo.len() > edits { break; }
            }
            states.push(committed(&core));
            if edit % 7 == 3 { core.pan(15.0, -9.0); core.zoom_at(400.0, 300.0, 1.5); core.zoom_at(400.0, 300.0, 1.0 / 1.5); core.pan(-15.0, 9.0); }
        }
        assert_eq!(core.undo.len(), 30);
        for expected in states.iter().rev().skip(1) {
            core.undo();
            assert_eq!(&committed(&core), expected);
        }
        assert!(!core.can_undo());
        for expected in states.iter().skip(1) {
            core.redo();
            assert_eq!(&committed(&core), expected);
        }
        assert!(!core.can_redo());
    }

    #[test]
    fn erasing_lands_on_the_drawn_ink_at_every_depth() {
        for zoom in [1.0, 1e50, 1e100] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.zoom_at(500.0, 400.0, zoom);
            draw(&mut core, 1, &[[400.0, 400.0], [600.0, 400.0]], None);
            core.pan(13.0, 7.0);
            core.set_tool(Tool::ErasePart);
            draw(&mut core, 2, &[[400.0, 450.0], [450.0, 450.0]], None);
            assert_eq!(committed(&core).len(), 1, "{zoom}: a miss below the line");
            draw(&mut core, 3, &[[513.0, 380.0], [513.0, 420.0]], None);
            let pieces = committed(&core);
            assert_eq!(pieces.len(), 2, "{zoom}");
            let frame = core.frame(1000.0, 800.0, 16_667);
            let mut cache = HashMap::new();
            let triangles = drawn(&frame.tiles, &mut cache);
            assert!(!covered(&triangles, [513.0, 407.0]), "{zoom}: ink left under the eraser");
            assert!(covered(&triangles, [500.0, 407.0]) && covered(&triangles, [526.0, 407.0]), "{zoom}: ink missing beside the eraser");
            core.undo();
            let frame = core.frame(1000.0, 800.0, 16_667);
            assert!(covered(&drawn(&frame.tiles, &mut cache), [513.0, 407.0]), "{zoom}: undo restores the ink");
        }
    }

    #[test]
    fn ink_too_small_to_see_is_not_erased() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        draw(&mut core, 1, &[[500.0, 400.0], [510.0, 400.0]], None);
        core.zoom_at(500.0, 400.0, 1e-3);
        core.set_tool(Tool::EraseStroke);
        draw(&mut core, 2, &[[499.0, 400.0], [501.0, 400.0]], None);
        assert_eq!(committed(&core).len(), 1);
        assert!(core.undo.len() == 1);
    }

    #[test]
    fn loading_a_scene_starts_a_blank_history() {
        let mut core = Core::default();
        crossing(&mut core);
        core.undo();
        core.load_scene(0, 0);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.tiles.is_empty() && !core.can_undo() && !core.can_redo());
    }

    #[test]
    fn a_saved_canvas_reopens_with_the_same_ink_order_and_view() {
        let id = [7_u8; 16];
        let mut core = Core::default();
        crossing(&mut core);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 4, &[[400.0, 380.0], [400.0, 420.0]], None);
        core.undo();
        core.redo();
        core.pan(-123.5, 77.25);
        core.zoom_at(500.0, 400.0, 1.5);
        let before = committed(&core);
        let camera = core.camera.clone();
        let bytes = core.save_document(&id).unwrap();
        let mut resumed = Core::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(resumed.camera, camera);
        assert_eq!(committed(&resumed), before);
        assert!(!resumed.can_undo() && !resumed.can_redo());
        core.set_tool(Tool::Draw);
        draw(&mut core, 9, &[[300.0, 650.0], [310.0, 650.0]], None);
        draw(&mut resumed, 9, &[[300.0, 650.0], [310.0, 650.0]], None);
        assert_eq!(committed(&resumed), committed(&core), "the next stroke lands as without a restart");
    }

    #[test]
    fn deep_zoom_and_distant_ink_round_trip_exactly() {
        let id = [1_u8; 16];
        for factor in [1e50, 1e100] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.zoom_at(500.0, 400.0, factor);
            draw(&mut core, 1, &[[620.0, 310.0], [640.0, 330.0]], None);
            core.pan(20.0, -30.0);
            draw(&mut core, 2, &[[20_000.0, -40_000.0], [20_020.0, -40_020.0]], None);
            let before = committed(&core);
            let bytes = core.save_document(&id).unwrap();
            let mut resumed = Core::default();
            assert_eq!(resumed.open_document(&bytes).unwrap(), id);
            assert_eq!(committed(&resumed), before, "{factor}");
            let mut cache = HashMap::new();
            let original = drawn(&core.frame(1000.0, 800.0, 16_667).tiles, &mut cache);
            let reopened = drawn(&resumed.frame(1000.0, 800.0, 16_667).tiles, &mut cache);
            assert_eq!(reopened, original, "{factor}");
        }
    }

    #[test]
    fn pen_and_highlighter_styles_reach_live_and_saved_ink() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_pen_style(0x00D9_3025, 8.0);
        core.set_highlighter_style(0xFF38_BDF8, 500.0);
        core.set_tool(Tool::Highlight);
        core.pointer_down(1, 100.0, 100.0, Some(0.2), 0);
        core.pointer_move(1, 300.0, 100.0, Some(0.2), 10_000);
        let live = core.frame(1000.0, 800.0, 16_667).active_style.unwrap();
        assert_eq!((live.color, live.is_highlighter), (0xFF38_BDF8, true));
        assert!((live.bounds[3] - live.bounds[1] - 96.0).abs() < 0.01, "{:?}", live.bounds);
        core.pointer_up(1, 20_000);
        assert!(core.frame(1000.0, 800.0, 16_667).active_style.is_none());
        core.set_tool(Tool::Draw);
        draw(&mut core, 2, &[[100.0, 300.0], [300.0, 300.0]], Some(0.5));
        let ink = committed(&core);
        assert_eq!(ink.iter().map(|s| s.3).collect::<Vec<_>>(), [
            StrokeStyle { kind: BrushKind::Highlight, color: 0xFF38_BDF8 },
            StrokeStyle { kind: BrushKind::Pen, color: 0xFFD9_3025 },
        ]);
        assert!(ink[0].2.iter().all(|p| p.width == 96.0), "highlighter ignores pressure");
        assert!(ink[1].2.iter().all(|p| p.width == 4.0), "pen follows pressure");

        let mut reopened = Core::default();
        reopened.set_pen_style(0xFF1E_64E8, 3.0);
        reopened.open_document(&core.save_document(&[4_u8; 16]).unwrap()).unwrap();
        assert_eq!(committed(&reopened), ink);
        assert_eq!(reopened.pen, (0xFF1E_64E8, 3.0), "opening a canvas keeps the chosen pen");
        reopened.undo();
        assert_eq!(committed(&reopened), ink, "a reopened canvas has no history");

        core.undo();
        assert_eq!(committed(&core), ink[..1]);
        core.redo();
        assert_eq!(committed(&core), ink);
        core.set_pen_style(0xFF00_0000, f32::NAN);
        assert_eq!(core.pen, (0xFFD9_3025, 8.0));
        core.set_pen_style(0xFF00_0000, 0.1);
        assert_eq!(core.pen, (0xFF00_0000, 1.0));
    }

    #[test]
    fn a_full_tile_round_trips_and_keeps_filling_the_next_tile() {
        let id = [2_u8; 16];
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        for index in 0..513 {
            let x = 100.0 + index as f64 * 0.1;
            draw(&mut core, index + 1, &[[x, 300.0], [x + 1.0, 300.0]], None);
        }
        let before = committed(&core);
        assert_eq!(before.iter().filter(|(tile, ..)| *tile == 0).count(), 512);
        assert_eq!(before.last().unwrap().0, 1);
        let bytes = core.save_document(&id).unwrap();
        let mut resumed = Core::default();
        resumed.open_document(&bytes).unwrap();
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(committed(&resumed), before);
        draw(&mut core, 600, &[[110.0, 320.0], [111.0, 320.0]], None);
        draw(&mut resumed, 600, &[[110.0, 320.0], [111.0, 320.0]], None);
        assert_eq!(committed(&resumed).last().unwrap().0, 1);
        assert_eq!(committed(&resumed), committed(&core));
    }

    #[test]
    fn a_hundred_thousand_stroke_canvas_round_trips() {
        let id = [3_u8; 16];
        let mut core = Core::default();
        core.load_scene(42, 100_000);
        core.pan(17.5, -21.25);
        let camera = core.camera.clone();
        let bytes = core.save_document(&id).unwrap();
        assert!(bytes.len() > 1_000_000, "{}", bytes.len());
        let mut resumed = Core::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        assert_eq!(resumed.camera, camera);
        assert_eq!(committed(&resumed), committed(&core));
    }

    #[test]
    fn a_save_during_a_held_or_cancelled_erase_restores_the_pre_gesture_ink() {
        let id = [4_u8; 16];
        for cancelled in [false, true] {
            let mut core = Core::default();
            crossing(&mut core);
            let before = committed(&core);
            core.set_tool(Tool::ErasePart);
            core.pointer_down(4, 400.0, 380.0, None, 0);
            for i in 0..20 {
                core.pointer_move(4, 400.0 + i as f64 * 16.0, 420.0, None, i * 100);
            }
            let erasing = core.erasing.as_ref().unwrap();
            assert!(!erasing.changes.is_empty(), "the live gesture has erased ink");
            let bytes = core.save_document(&id).unwrap();
            if cancelled {
                core.cancel_stroke();
                assert_eq!(committed(&core), before, "the cancel restores the ink");
            }
            let mut resumed = Core::default();
            assert_eq!(resumed.open_document(&bytes).unwrap(), id);
            resumed.frame(1000.0, 800.0, 16_667);
            assert_eq!(committed(&resumed), before,
                "the file saved mid-gesture reopens with the pre-gesture ink");
        }
    }

    #[test]
    fn a_save_after_a_completed_erase_persists_the_erased_ink() {
        let id = [8_u8; 16];
        let mut core = Core::default();
        crossing(&mut core);
        core.set_tool(Tool::EraseStroke);
        core.pointer_down(4, 500.0, 350.0, None, 0);
        core.pointer_move(4, 500.0, 360.0, None, 10_000);
        core.pointer_up(4, 20_000);
        assert!(!core.erasing.is_some() && core.can_undo());
        let erased = committed(&core);
        let bytes = core.save_document(&id).unwrap();
        core.cancel_stroke();
        let mut resumed = Core::default();
        resumed.open_document(&bytes).unwrap();
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(committed(&resumed), erased, "the completed erase is in the reopened canvas");
        assert!(!resumed.can_undo() && !resumed.can_redo(), "history starts blank after a reopen");
    }

    #[test]
    fn an_unreadable_file_is_rejected_and_leaves_the_canvas_untouched() {
        let mut core = Core::default();
        crossing(&mut core);
        let before = committed(&core);
        let camera = core.camera.clone();
        for bytes in [&b""[..], b"CNVL", b"XXXX00000000000000000000000"] {
            assert!(core.open_document(bytes).is_err(), "{bytes:?}");
        }
        assert_eq!(committed(&core), before);
        assert_eq!(core.camera, camera);
        assert!(core.can_undo());
    }

    #[test]
    fn home_returns_from_ten_views_without_touching_history() {
        let mut core = Core::default();
        let [w, h] = [1000.0, 800.0];
        core.frame(w, h, 16_667);
        core.pointer_down(1, 450.0, 400.0, None, 0);
        core.pointer_move(1, 550.0, 400.0, None, 1000);
        core.pointer_up(1, 2000);
        core.pointer_down(2, 500.0, 350.0, None, 3000);
        core.pointer_move(2, 500.0, 450.0, None, 4000);
        core.pointer_up(2, 5000);
        core.undo();
        assert!(core.can_undo() && core.can_redo());
        let before_ink = committed(&core);
        let origin = crate::coords::CanvasPos::default();

        let views: [(f64, f64, f64); 10] = [
            (0.0, 0.0, 1.0),
            (1e9, -5e8, 1.0),
            (-1e9, 1e9, 1e-10),
            (250.0, -400.0, 1e10),
            (-1e6 * w, 1e6 * h, 1e100),
            (1e6 * w, -1e6 * h, 1e-10),
            (123.5, 456.25, 999.96),
            (-88.0, 77.0, 1.0 / 1200.0),
            (0.0, 1e8, 1e50),
            (5e8, -5e8, 1e100),
        ];
        for (idx, (dx, dy, zoom)) in views.into_iter().enumerate() {
            core.pan(dx, dy);
            core.zoom_at(w / 2.0, h / 2.0, zoom);
            core.home();
            assert_eq!(core.camera, Camera::default(), "view {idx}");
            assert_eq!(core.zoom_readout(), "1×");
            let center = core.camera.canvas_to_screen(&origin, w, h);
            assert!((center[0] - w / 2.0).hypot(center[1] - h / 2.0) == 0.0, "view {idx}");
            assert!(core.can_undo() && core.can_redo());
            assert_eq!(committed(&core), before_ink);
        }

        core.new_canvas();
        assert!(committed(&core).is_empty());
        assert!(!core.can_undo() && !core.can_redo());
    }

    #[test]
    fn single_byte_corrupted_documents_never_panic_on_open_or_draw() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        draw(&mut core, 1, &[[100.0, 100.0], [200.0, 200.0]], None);
        let bytes = core.save_document(&[7_u8; 16]).unwrap();

        for idx in 0..bytes.len() {
            for value in [0x00_u8, 0x01, 0x02, 0x7F, 0x80, 0xFF] {
                let mut mutated = bytes.clone();
                mutated[idx] = value;
                let mut reader_core = Core::default();
                if reader_core.open_document(&mutated).is_ok() {
                    reader_core.frame(1000.0, 800.0, 16_667);
                    reader_core.pointer_down(1, 200.0, 200.0, None, 0);
                    reader_core.pointer_move(1, 260.0, 220.0, None, 1000);
                    reader_core.pointer_up(1, 2000);
                }
            }
        }
    }

    #[test]
    fn duplicate_endpoint_before_pointer_up_does_not_shift_smoothed_stroke() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.5);
        let input = noisy_line(5);
        core.pointer_down(1, input[0][0], input[0][1], None, 0);
        for (i, p) in input.iter().enumerate().skip(1) {
            core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000);
        }
        let live_points = core.active.as_ref().unwrap().1.points().to_vec();
        let live_indices = core.frame(1000.0, 800.0, 16_667).active_mesh.indices.len();

        let last = *input.last().unwrap();
        core.pointer_move(1, last[0], last[1], None, input.len() as u64 * 4_000);
        core.pointer_up(1, input.len() as u64 * 4_000);

        let committed_indices: usize = core.frame(1000.0, 800.0, 16_667).tiles.iter()
            .filter_map(|tile| tile.changed_mesh.as_ref())
            .map(|mesh| mesh.indices.len())
            .sum();
        assert_eq!(committed(&core)[0].2, live_points);
        assert_eq!(committed_indices, live_indices);
    }
}

#[cfg(test)]
mod selection_tests {
    use super::*;

    pub(super) const W: f64 = 1000.0;
    pub(super) const H: f64 = 800.0;

    pub(super) fn gesture(core: &mut Core, points: &[[f64; 2]]) {
        core.pointer_down(9, points[0][0], points[0][1], None, 0);
        for (i, p) in points.iter().enumerate().skip(1) { core.pointer_move(9, p[0], p[1], None, i as u64 * 4_000); }
        core.pointer_up(9, points.len() as u64 * 4_000);
    }

    fn three_lines() -> Core {
        let mut core = Core::default();
        core.frame(W, H, 0);
        for y in [300.0, 400.0, 500.0] { gesture(&mut core, &[[400.0, y], [500.0, y], [600.0, y]]); }
        core.set_tool(Tool::Select);
        core
    }

    pub(super) fn lasso(core: &mut Core, l: f64, t: f64, r: f64, b: f64) {
        gesture(core, &[[l, t], [r, t], [r, b], [l, b], [l, t + 1.0]]);
    }

    fn bounds(core: &Core) -> [f64; 4] {
        core.infinite_scene().screen_bounds(&core.camera, core.viewport, &core.selection)
    }

    fn near(a: [f64; 4], b: [f64; 4]) {
        assert!(a.iter().zip(b).all(|(a, b)| (a - b).abs() < 0.01), "{a:?} != {b:?}");
    }

    #[test]
    fn lasso_picks_one_line_and_a_drag_moves_it_as_one_undo_step() {
        let mut core = three_lines();
        let before = core.infinite_scene().snapshot();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        assert_eq!(core.selection_count(), 1);
        let old = bounds(&core);
        gesture(&mut core, &[[500.0, 400.0], [500.0, 500.0], [500.0, 600.0]]);
        near(bounds(&core), [old[0], old[1] + 200.0, old[2], old[3] + 200.0]);
        let moved = core.infinite_scene().snapshot();
        assert_eq!(core.undo.len(), 4, "three lines and one move");
        core.undo();
        assert_eq!(core.selection_count(), 0, "undo clears the selection");
        assert_eq!(core.infinite_scene().snapshot(), before);
        core.redo();
        assert_eq!(core.infinite_scene().snapshot(), moved);
        let bytes = core.save_document(&[1; 16]).unwrap();
        let mut reopened = Core::default();
        reopened.open_document(&bytes).unwrap();
        assert_eq!(reopened.infinite_scene().snapshot(), moved);
    }

    #[test]
    fn rectangle_tap_and_delete() {
        let mut core = three_lines();
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[380.0, 280.0], [500.0, 350.0], [620.0, 420.0]]);
        assert_eq!(core.selection_count(), 2);
        let before = core.infinite_scene().snapshot();
        core.delete_selection();
        assert_eq!(core.infinite_scene().snapshot().len(), 1);
        assert_eq!(core.selection_count(), 0);
        core.undo();
        assert_eq!(core.infinite_scene().snapshot(), before);
        gesture(&mut core, &[[450.0, 502.0]]);
        assert_eq!(core.selection_count(), 1);
        near(bounds(&core), [398.5, 498.5, 601.5, 501.5]);
        gesture(&mut core, &[[450.0, 700.0]]);
        assert_eq!(core.selection_count(), 0, "a tap on empty canvas clears");
        lasso(&mut core, 700.0, 100.0, 900.0, 200.0);
        assert_eq!(core.selection_count(), 0);
        assert_eq!(core.undo.len(), 3, "selecting adds no undo step");
    }

    #[test]
    fn a_save_during_a_drag_keeps_the_ink_where_it_was() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let before = core.infinite_scene().snapshot();
        core.pointer_down(9, 500.0, 400.0, None, 0);
        core.pointer_move(9, 500.0, 650.0, None, 4_000);
        let frame = core.frame(W, H, 0);
        let selection = frame.selection.unwrap();
        assert!(selection.mesh.is_some_and(|m| !m.indices.is_empty()), "the first drag frame sends the strokes");
        assert_eq!(selection.moved, [0.0, 250.0]);
        assert!(core.frame(W, H, 0).selection.unwrap().mesh.is_none(), "and only once");
        let bytes = core.save_document(&[1; 16]).unwrap();
        let mut saved = Core::default();
        saved.open_document(&bytes).unwrap();
        assert_eq!(saved.infinite_scene().snapshot(), before);
        core.cancel_stroke();
        assert_eq!(core.infinite_scene().snapshot(), before);
        assert_eq!(core.infinite_scene().document().iter().map(|t| t.strokes.len()).sum::<usize>(), 3);
    }

    #[test]
    fn strokes_from_far_apart_zoom_levels_move_together() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e6);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e-6);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 520.0);
        assert_eq!(core.selection_count(), 2, "the stroke too small to see is still selected");
        let tiny = vec![*core.selection.iter().max().unwrap()];
        let before = core.infinite_scene().screen_bounds(&core.camera, core.viewport, &tiny);
        gesture(&mut core, &[[500.0, 400.0], [600.0, 400.0]]);
        let after = core.infinite_scene().screen_bounds(&core.camera, core.viewport, &tiny);
        near(after, [before[0] + 100.0, before[1], before[2] + 100.0, before[3]]);
    }

    #[test]
    fn a_corner_doubles_size_and_width_and_the_rotate_handle_turns_it() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        let (b, _) = core.selection_box().unwrap();
        let old = bounds(&core);
        gesture(&mut core, &[[b[2], b[3]], [2.0 * b[2] - b[0], 2.0 * b[3] - b[1]]]);
        let new = bounds(&core);
        near([new[2] - new[0], new[3] - new[1], 0.0, 0.0], [2.0 * (old[2] - old[0]), 2.0 * (old[3] - old[1]), 0.0, 0.0]);
        core.undo();
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        let (b, _) = core.selection_box().unwrap();
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        let r = b[1] - ROTATE_HANDLE_PX;
        gesture(&mut core, &[[c[0], r], [c[0] + (c[1] - r), c[1]]]);
        let turned = bounds(&core);
        near(turned, [c[0] - 1.5, c[1] - 101.5, c[0] + 1.5, c[1] + 101.5]);
    }

    #[test]
    fn clone_cut_and_paste_make_independent_strokes() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let original = bounds(&core);
        core.clone_selection();
        assert_eq!(core.infinite_scene().snapshot().len(), 4);
        near(bounds(&core), original.map(|v| v + 24.0));
        assert!(!core.can_paste(), "clone leaves the clipboard alone");
        core.set_tool(Tool::EraseStroke);
        gesture(&mut core, &[[550.0, 424.0]]);
        assert_eq!(core.infinite_scene().snapshot().len(), 3, "erasing the clone");
        core.set_tool(Tool::Select);
        assert!(core.infinite_scene().pick_at(&core.camera, core.viewport, [550.0, 400.0], 8.0).is_some(), "the original stays");

        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        core.cut_selection();
        assert_eq!(core.infinite_scene().snapshot().len(), 2);
        assert!(core.can_paste());
        let bytes = core.save_document(&[1; 16]).unwrap();
        core.open_document(&bytes).unwrap();
        core.set_tool(Tool::Select);
        core.paste(100.0, 100.0);
        core.paste(100.0, 600.0);
        assert_eq!(core.infinite_scene().snapshot().len(), 4, "the clipboard survives opening a canvas and pastes twice");
        near(bounds(&core), [100.0, 600.0, 100.0 + original[2] - original[0], 600.0 + original[3] - original[1]]);
    }

    #[test]
    fn review_fixes_thin_resize_cut_and_merge_and_zoom() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let before = core.infinite_scene().snapshot();
        let (b, _) = core.selection_box().unwrap();
        gesture(&mut core, &[[b[2], b[3]], [b[2], b[3]]]);
        assert_eq!(core.infinite_scene().snapshot(), before, "pressing a corner of a thin line without moving changes nothing");
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        gesture(&mut core, &[[b[2], b[3]], [c[0] + (b[2] - c[0]) / 2.0, c[1] + (b[3] - c[1]) / 2.0]]);
        let shrunk = bounds(&core);
        assert!(shrunk[2] - shrunk[0] < 203.0, "a thin line can shrink: {shrunk:?}");

        core.pan(20.0, 0.0);
        core.pointer_down(9, c[0] + 20.0, c[1], None, 0);
        core.pointer_move(9, c[0] + 70.0, c[1], None, 1);
        let camera = core.camera.clone();
        core.zoom_at(500.0, 400.0, 2.0);
        core.pan(10.0, 0.0);
        core.home();
        assert_eq!(core.camera, camera, "no zoom, pan or home during a drag");
        core.pointer_up(9, 2);
        core.home();

        core.restyle_selection(false, Some(0xD93025), None, false);
        core.clear_selection();
        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        let steps = core.undo.len();
        core.restyle_selection(false, Some(0x1E64E8), None, true);
        assert_eq!(core.undo.len(), steps + 1, "a new selection never merges into an old restyle");
    }

    #[test]
    fn cut_keeps_strokes_too_small_to_copy() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e6);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e-6);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 520.0);
        assert_eq!(core.selection_count(), 2);
        core.cut_selection();
        assert_eq!(core.infinite_scene().snapshot().len(), 1, "the tiny stroke that could not be copied stays");
        assert_eq!(core.clipboard.len(), 1);
    }

    #[test]
    fn restyle_changes_one_kind_and_not_the_tool() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        core.set_pen_style(0x1E64E8, 3.0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.set_tool(Tool::Highlight);
        gesture(&mut core, &[[400.0, 450.0], [600.0, 450.0]]);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 480.0);
        assert_eq!(core.selection_count(), 2);
        let before = core.infinite_scene().snapshot();
        core.restyle_selection(false, Some(0xD93025), Some(6.0), false);
        let after = core.infinite_scene().snapshot();
        assert_eq!(after[0].3, StrokeStyle { kind: BrushKind::Pen, color: 0xFFD9_3025 });
        assert!(after[0].2.iter().all(|p| (p.width - 6.0).abs() < 1e-4));
        assert_eq!(after[1], before[1], "the highlighter is untouched");
        core.restyle_selection(true, Some(0x34C759), None, false);
        assert_eq!(core.infinite_scene().snapshot()[1].3.color, 0xFF34_C759);
        core.restyle_selection(false, None, Some(6.0), false);
        assert_eq!(core.undo.len(), 4, "a no-op restyle adds no undo step");
        assert_eq!(core.pen, (0xFF1E_64E8, 3.0), "the pen keeps its own color and width");
        core.undo();
        core.undo();
        assert_eq!(core.infinite_scene().snapshot(), before);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 480.0);
        for (i, width) in [4.0, 5.0, 6.0].into_iter().enumerate() {
            core.restyle_selection(false, None, Some(width), i > 0);
        }
        assert_eq!(core.undo.len(), 3, "a slider drag is one undo step");
        core.undo();
        assert_eq!(core.infinite_scene().snapshot(), before);
    }

    #[test]
    fn fit_all_view_history_and_navigation_keep_ink_undo_intact() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        core.pan(400.0, 300.0);
        assert!(!core.can_view_back());
        core.fit_all();
        assert_eq!(core.camera, Camera::default(), "empty canvas fits to Home");
        assert!(core.can_view_back());
        assert!(core.view_back());
        assert!(!core.can_view_back());
        core.home();
        assert_eq!(core.view_history.len(), 1);
        core.home();
        assert_eq!(core.view_history.len(), 1, "no-op home from Home pushes no view history");
        core.load_scene(0, 0);
        core.frame(W, H, 0);
        core.home();
        assert!(!core.can_view_back(), "home from initial Home pushes no view history");

        core.home();
        core.set_pen_style(0x1E64E8, 4.0);
        gesture(&mut core, &[[100.0, 120.0], [220.0, 120.0]]);
        let rev_before_restyle = core.navigation_revision();
        core.set_tool(Tool::Select);
        core.pointer_down(99, 160.0, 120.0, None, 10_000);
        core.pointer_up(99, 12_000);
        core.restyle_selection(false, Some(0x188038), None, false);
        core.restyle_selection(false, Some(0xD93025), None, true);
        assert!(core.navigation_revision() > rev_before_restyle);
        assert!(
            core.minimap_snapshot(168.0 / 120.0).strokes.iter().any(|s| s.color == 0xFFD9_3025),
            "merged restyle invalidates minimap cache cleanly",
        );
        core.undo();
        core.clear_selection();
        core.set_tool(Tool::Draw);
        core.pan(-1200.0, -900.0);
        core.set_pen_style(0xD93025, 4.0);
        gesture(&mut core, &[[700.0, 620.0], [880.0, 620.0]]);
        let ink_undo = core.undo.len();
        assert_eq!(ink_undo, 2);

        for i in 0..25 {
            core.pan(50.0 + i as f64, 10.0);
            core.fit_all();
        }
        assert_eq!(core.view_history.len(), MAX_VIEW_HISTORY, "view history caps cleanly at 20");
        assert_eq!(core.undo.len(), ink_undo, "navigation never changes drawing undo");
        let snapshot = core.minimap_snapshot(168.0 / 120.0);
        assert!(snapshot.has_ink);
        assert!(snapshot.can_view_back);
        assert!(snapshot.strokes.iter().any(|s| s.color == 0xFF1E_64E8));
        assert!(snapshot.strokes.iter().any(|s| s.color == 0xFFD9_3025));

        core.fit_all();
        assert_eq!(core.undo.len(), ink_undo);
        let far_camera = core.camera.clone();
        core.minimap_begin_navigation(168.0 / 120.0);
        let frozen = core.minimap_frozen.clone().unwrap();
        core.minimap_jump_normalized(0.02, 0.02);
        assert_eq!(core.minimap_frozen, Some(frozen), "drag extent stays frozen across moves");
        core.minimap_jump_normalized(0.8, 0.8);
        core.minimap_end_navigation();
        assert!(core.minimap_frozen.is_none());
        assert!(core.view_back());
        assert_eq!(core.camera, far_camera, "one slide gesture records a single back step");
    }

    #[test]
    fn bookmarks_persist_validate_and_center_across_screen_sizes() {
        let mut core = Core::default();
        core.frame(1440.0, 900.0, 0);
        core.set_pen_style(0x188038, 3.0);
        gesture(&mut core, &[[620.0, 400.0], [820.0, 400.0]]);
        core.zoom_at(720.0, 450.0, 4.0);
        core.pan(-140.0, 85.0);
        let target_pos = core.camera.pos.clone();
        let target_level = core.camera.view_level;
        let target_zoom = core.camera.zoom;

        assert!(core.save_bookmark("   ".to_string()).is_some());
        assert!(core.save_bookmark("  Lecture 1  ".to_string()).is_none());
        assert!(core.save_bookmark("lecture 1".to_string()).is_some());
        assert_eq!(core.bookmarks()[0].name, "Lecture 1");
        assert!(core.rename_bookmark(0, "Formulas".to_string()).is_none());
        let id = [17_u8; 16];
        let bytes = core.save_document(&id).unwrap();

        let mut reopened = Core::default();
        assert_eq!(reopened.open_document(&bytes).unwrap(), id);
        assert!(!reopened.can_view_back());
        reopened.frame(375.0, 740.0, 0);
        reopened.home();
        assert!(reopened.jump_to_bookmark(0));
        assert_eq!(reopened.camera.pos, target_pos);
        assert_eq!(reopened.camera.view_level, target_level);
        assert_eq!(reopened.camera.zoom, target_zoom);
        let screen = reopened.camera.canvas_to_screen(&target_pos, 375.0, 740.0);
        near([screen[0], screen[1], 0.0, 0.0], [187.5, 370.0, 0.0, 0.0]);

        let snap = reopened.minimap_snapshot(140.0 / 100.0);
        assert_eq!(snap.pins.len(), 1);
        assert_eq!(snap.pins[0].name, "Formulas");
        reopened.fit_all();
        assert!(
            reopened.minimap_snapshot(140.0 / 100.0).pins.iter().any(|p| p.name == "Formulas"),
            "bookmark pin stays within minimap extent even after Fit all frames ink elsewhere",
        );
        assert!(reopened.delete_bookmark(0));
        assert!(reopened.bookmarks().is_empty());
        assert!(!reopened.delete_bookmark(0));
    }

    #[test]
    fn minimap_is_continuous_across_level_boundary_and_draws_real_curves() {
        let mut core = Core::default();
        core.frame(1440.0, 900.0, 0);
        core.set_pen_style(0xD93025, 4.0);
        gesture(&mut core, &[[400.0, 300.0], [700.0, 300.0], [700.0, 500.0]]);

        let above = core.minimap_snapshot(1.4);
        assert_eq!(above.strokes.len(), 1);
        assert_eq!(above.strokes[0].points.len(), 6, "L-shape polyline keeps all 3 vertices");
        let w_above = above.vp_right - above.vp_left;

        core.zoom_at(720.0, 450.0, 1.0 / 1.02);
        let below_tiny = core.minimap_snapshot(1.4);
        assert_eq!(core.camera.view_level, -1);
        let w_below_tiny = below_tiny.vp_right - below_tiny.vp_left;
        assert!(
            (w_below_tiny - w_above).abs() < 0.03,
            "viewport rect must not jump across 1.0x boundary: above={w_above}, below={w_below_tiny}",
        );
        assert_eq!(below_tiny.strokes[0].points.len(), 6);

        core.home();
        core.zoom_at(720.0, 450.0, 1.0 / 1.5);
        assert_eq!(core.camera.view_level, -1);
        let out_1_5x = core.minimap_snapshot(1.4);
        let stroke_span_x = out_1_5x.strokes[0].points[2] - out_1_5x.strokes[0].points[0];
        assert!(stroke_span_x > 0.12, "stroke must stay full-scale at -1.5x, got span {stroke_span_x}");
        let vp_w = out_1_5x.vp_right - out_1_5x.vp_left;
        assert!(vp_w > 0.7, "viewport rect covers wide fraction at -1.5x, got {vp_w}");

        let before = core.camera.pos.clone();
        core.minimap_begin_navigation(1.4);
        core.minimap_jump_normalized(0.15, 0.25);
        core.minimap_end_navigation();
        let moved = core.camera.pos.relative_to(&before, core.camera.view_level, core.camera.zoom);
        assert!(moved[0].hypot(moved[1]) > 50.0, "minimap navigation works smoothly at -1.5x: {moved:?}");

        gesture(&mut core, &[[200.0, 200.0], [500.0, 200.0]]);
        core.fit_all();
        assert!(core.zoom_readout() != "1/1.5×" || core.camera.pos != before);
    }

    #[test]
    fn minimap_keeps_drawings_visible_across_deep_zoom_levels() {
        let mut core = Core::default();
        core.frame(1440.0, 900.0, 0);
        core.zoom_at(720.0, 450.0, 1.0 / 1.5);
        core.set_pen_style(0xD93025, 4.0);
        gesture(&mut core, &[[400.0, 300.0], [700.0, 300.0], [700.0, 500.0]]);

        core.home();
        core.set_pen_style(0x1E64E8, 3.0);
        gesture(&mut core, &[[710.0, 440.0], [712.0, 440.0]]);

        for (view_level, zoom) in [(1, 6560.0), (2, 2328.0), (6, 100.0), (104, 10.0)] {
            core.camera.view_level = view_level;
            core.camera.zoom = zoom;
            core.bump_nav();
            let snap = core.minimap_snapshot(1.4);
            assert!(snap.has_ink);
            assert_eq!(
                snap.strokes.len(),
                2,
                "drawings from level -1 and 0 must both stay visible at view_level={view_level}",
            );
            assert_eq!(snap.strokes[0].points.len(), 6);
            assert!(snap.strokes[0].points.iter().all(|v| v.is_finite()));
            assert!(snap.vp_left.is_finite() && snap.vp_right.is_finite());
        }

        core.camera.view_level = 2;
        core.camera.zoom = 2328.0;
        core.bump_nav();
        let pre_jump = core.camera.pos.clone();
        core.minimap_begin_navigation(1.4);
        core.minimap_jump_normalized(0.2, 0.2);
        core.minimap_end_navigation();
        assert_ne!(core.camera.pos, pre_jump);
    }
}

#[cfg(test)]
mod pages_paper_tests {
    use super::selection_tests::{gesture, lasso, H, W};
    use super::*;

    fn tiny_png() -> Vec<u8> {
        vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1]
    }

    fn tiny_jpeg() -> Vec<u8> {
        vec![0xFF, 0xD8, 0xFF, 0xE0, 0, 16, b'J', b'F', b'I', b'F']
    }

    fn a4_pages_core(infinite_zoom: bool) -> Core {
        let mut core = Core::default();
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        core.frame(1000.0, 1200.0, 16_667);
        core
    }

    fn stroke_points(core: &mut Core, id: u64, pts: &[[f64; 2]]) {
        core.pointer_down(id, pts[0][0], pts[0][1], None, 0);
        for (i, p) in pts.iter().enumerate().skip(1) {
            core.pointer_move(id, p[0], p[1], None, i as u64 * 4_000);
        }
        core.pointer_up(id, pts.len() as u64 * 4_000);
    }

    #[test]
    fn configured_canvas_initial_fit_empty_desk_and_faint_overflow() {
        let mut core = a4_pages_core(false);
        let info = core.canvas_space_info();
        assert_eq!(info.space_kind, SpaceKind::Pages);
        assert!(!info.infinite_zoom);
        assert_eq!(info.page_count, 1);

        let frame = core.frame(1000.0, 1200.0, 16_667);
        assert_eq!(frame.pages.len(), 1);
        let r = &frame.pages[0].rect_screen;
        assert!(r[0] > 40.0 && r[2] < 960.0 && r[1] > 30.0 && r[3] < 1170.0, "{r:?}");
        assert!(!frame.pages[0].has_overflow);
        assert!(frame.last_page_bottom_y.is_some());

        stroke_points(&mut core, 1, &[[r[0] as f64 - 25.0, 400.0], [r[2] as f64 - 10.0, 400.0]]);
        assert!(!core.can_undo());
        assert!(!core.minimap_snapshot(1.4).has_ink);

        let cx = f64::from((r[0] + r[2]) * 0.5);
        let cy = f64::from((r[1] + r[3]) * 0.5);
        stroke_points(&mut core, 2, &[[cx - 30.0, cy], [cx + 30.0, cy]]);
        assert!(!core.frame(1000.0, 1200.0, 16_667).pages[0].has_overflow);

        stroke_points(&mut core, 3, &[[f64::from(r[2]) - 15.0, cy], [f64::from(r[2]) + 40.0, cy]]);
        let after = core.frame(1000.0, 1200.0, 16_667);
        assert!(after.pages[0].has_overflow);
        assert!(after.pages[0].tiles.len() == 1);
    }

    #[test]
    fn normal_zoom_bounds_and_deep_zoom_turn_off_guard() {
        let mut a1_phone = Core::default();
        a1_phone.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 594.0,
            page_height_mm: 841.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        let a1_fit = a1_phone.frame(375.0, 740.0, 16_667);
        assert!(a1_fit.pages[0].rect_screen[0] >= 0.0 && a1_fit.pages[0].rect_screen[2] <= 375.0);

        let mut phone = Core::default();
        phone.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 2000.0,
            page_height_mm: 2000.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        phone.frame(375.0, 740.0, 16_667);
        phone.zoom_at(187.5, 370.0, 1e-6);
        let (min_mag, _) = phone.normal_zoom_bounds();
        assert!(min_mag < 0.06, "2000 mm sheet on phone needs wider zoom-out floor, got {min_mag}");
        let zoomed_out_mag = cell_scale(0, phone.camera.view_level, phone.camera.zoom);
        assert!((zoomed_out_mag - min_mag).abs() < 1e-4);

        phone.zoom_at(187.5, 370.0, 1e6);
        let zoomed_in_mag = cell_scale(0, phone.camera.view_level, phone.camera.zoom);
        assert!((zoomed_in_mag - 16.0).abs() < 1e-4, "max normal zoom clamps at 16x, got {zoomed_in_mag}");

        assert!(phone.set_infinite_zoom(true).is_some());
        assert!(!phone.canvas_space_info().infinite_zoom);

        let mut inf = Core::default();
        inf.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Infinite,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        inf.frame(375.0, 740.0, 16_667);
        assert!(inf.set_infinite_zoom(true).is_none());
        inf.zoom_at(187.5, 370.0, 100_000.0);
        assert!(cell_scale(0, inf.camera.view_level, inf.camera.zoom) > 4_000.0);
        stroke_points(&mut inf, 10, &[[180.0, 370.0], [195.0, 370.0]]);
        assert!(inf.set_infinite_zoom(false).is_some());
        assert!(inf.canvas_space_info().infinite_zoom);

        inf.undo();
        assert!(inf.set_infinite_zoom(false).is_none());
        assert!(!inf.canvas_space_info().infinite_zoom);
        let clamped = cell_scale(0, inf.camera.view_level, inf.camera.zoom);
        assert!(clamped <= 16.0 + 1e-6);
    }

    #[test]
    fn pages_mode_keeps_pages_centered_on_pan_and_zoom_and_caps_zoom() {
        let mut core = a4_pages_core(true);
        assert!(!core.canvas_space_info().infinite_zoom, "Pages forces limited zoom");
        assert!(core.set_infinite_zoom(true).is_some());

        core.frame(1200.0, 900.0, 16_667);
        core.pan(500.0, 0.0);
        let after_right = core.frame(1200.0, 900.0, 16_667);
        let cx_right = (after_right.pages[0].rect_screen[0] + after_right.pages[0].rect_screen[2]) * 0.5;
        assert!((cx_right - 600.0).abs() < 1.0, "fit-page horizontal pan keeps page centered: {cx_right}");

        core.pan(-900.0, 0.0);
        let after_left = core.frame(1200.0, 900.0, 16_667);
        let cx_left = (after_left.pages[0].rect_screen[0] + after_left.pages[0].rect_screen[2]) * 0.5;
        assert!((cx_left - 600.0).abs() < 1.0, "left pan keeps page centered: {cx_left}");

        let (min_mag, max_mag) = core.normal_zoom_bounds();
        let cur_before_2x = cell_scale(0, core.camera.view_level, core.camera.zoom);
        core.zoom_at(600.0, 450.0, 2.0 / cur_before_2x);
        let frac_2x = pages_margin_fraction(2.0, min_mag, max_mag);
        let exp_2x_x = (1200.0 * frac_2x) as f32;
        let exp_2x_y = (900.0 * frac_2x) as f32;
        assert!(exp_2x_x > 10.0 && exp_2x_x <= 240.0 + 0.5);
        assert!(exp_2x_y > 10.0 && exp_2x_y <= 180.0 + 0.5);

        core.pan(20_000.0, 20_000.0);
        let tl_2x_frame = core.frame(1200.0, 900.0, 16_667);
        let tl_2x = &tl_2x_frame.pages[0].rect_screen;
        assert!((tl_2x[0] - exp_2x_x).abs() < 1.5, "2x left margin: got {}, want {exp_2x_x}", tl_2x[0]);
        assert!((tl_2x[1] - exp_2x_y).abs() < 1.5, "2x top margin: got {}, want {exp_2x_y}", tl_2x[1]);

        core.pan(-40_000.0, -40_000.0);
        let br_2x_frame = core.frame(1200.0, 900.0, 16_667);
        let br_2x = &br_2x_frame.pages[0].rect_screen;
        assert!(((1200.0 - br_2x[2]) - exp_2x_x).abs() < 1.5, "2x right margin: got {}, want {exp_2x_x}", 1200.0 - br_2x[2]);
        assert!(((900.0 - br_2x[3]) - exp_2x_y).abs() < 1.5, "2x bottom margin: got {}, want {exp_2x_y}", 900.0 - br_2x[3]);

        for _ in 0..8 {
            core.zoom_at(980.0, 120.0, 1.5);
        }
        let cur_in = cell_scale(0, core.camera.view_level, core.camera.zoom);
        assert!((cur_in - max_mag).abs() < 1e-4, "max zoom caps at {max_mag}, got {cur_in}");
        assert!(!core.zoom_step(1.5), "zoom_step stops at max limit");

        let frac_16x = pages_margin_fraction(max_mag, min_mag, max_mag);
        let exp_16x_x = (1200.0 * frac_16x) as f32;
        let exp_16x_y = (900.0 * frac_16x) as f32;
        assert!(exp_16x_x > 1.0 && exp_16x_x < exp_2x_x - 10.0);
        assert!(exp_16x_y > 1.0 && exp_16x_y < exp_2x_y - 10.0);

        core.pan(20_000.0, 20_000.0);
        let tl_16x_frame = core.frame(1200.0, 900.0, 16_667);
        let tl_16x = &tl_16x_frame.pages[0].rect_screen;
        assert!((tl_16x[0] - exp_16x_x).abs() < 1.5, "16x left margin: got {}, want {exp_16x_x}", tl_16x[0]);
        assert!((tl_16x[1] - exp_16x_y).abs() < 1.5, "16x top margin: got {}, want {exp_16x_y}", tl_16x[1]);

        core.pan(-40_000.0, -40_000.0);
        let br_16x_frame = core.frame(1200.0, 900.0, 16_667);
        let br_16x = &br_16x_frame.pages[0].rect_screen;
        assert!(((1200.0 - br_16x[2]) - exp_16x_x).abs() < 1.5, "16x right margin: got {}, want {exp_16x_x}", 1200.0 - br_16x[2]);
        assert!(((900.0 - br_16x[3]) - exp_16x_y).abs() < 1.5, "16x bottom margin: got {}, want {exp_16x_y}", 900.0 - br_16x[3]);

        for _ in 0..20 {
            core.zoom_at(100.0, 820.0, 0.7);
        }
        let cur_out = cell_scale(0, core.camera.view_level, core.camera.zoom);
        assert!((cur_out - min_mag).abs() < 1e-4, "min zoom caps at {min_mag}, got {cur_out}");
        assert!(!core.zoom_step(0.7), "zoom_step stops at min limit");
        let recentered_frame = core.frame(1200.0, 900.0, 16_667);
        let recentered = &recentered_frame.pages[0].rect_screen;
        let recentered_x = (recentered[0] + recentered[2]) * 0.5;
        assert!((recentered_x - 600.0).abs() < 1.0, "zooming out recenters horizontally: {recentered_x}");
        let recentered_y = (recentered[1] + recentered[3]) * 0.5;
        assert!((recentered_y - 450.0).abs() < 1.0, "zooming out recenters vertically: {recentered_y}");

        for _ in 0..8 {
            core.add_page(true);
        }
        core.zoom_at(600.0, 450.0, 0.01);
        core.pan(0.0, 20_000.0);
        let tall_top_frame = core.frame(1200.0, 900.0, 16_667);
        let tall_top = tall_top_frame.pages.first().unwrap().rect_screen[1];
        assert!(tall_top > 170.0 && tall_top <= 900.0 * 0.20 + 1.5, "min-zoom tall top margin caps at 20%: {tall_top}");
        core.pan(0.0, -40_000.0);
        let tall_bot_frame = core.frame(1200.0, 900.0, 16_667);
        let tall_bot_margin = 900.0 - tall_bot_frame.pages.last().unwrap().rect_screen[3];
        assert!(
            tall_bot_margin > 170.0 && tall_bot_margin <= 900.0 * 0.20 + 1.5,
            "min-zoom tall bottom margin caps at 20%: {tall_bot_margin}"
        );
    }

    #[test]
    fn zoom_gauge_reports_bounds_floor_and_bookmarks_without_moving() {
        let mut core = a4_pages_core(false);
        core.frame(375.0, 740.0, 16_667);
        let rev = core.navigation_revision();
        let gauge = core.zoom_gauge();
        assert_eq!(core.navigation_revision(), rev, "zoom_gauge is read-only");
        let (min_mag, max_mag) = core.normal_zoom_bounds();
        assert_eq!(gauge.min_log10, Some(min_mag.log10()));
        assert_eq!(gauge.max_log10, Some(max_mag.log10()));
        assert!((gauge.current_log10 - core.magnification_log10()).abs() < 1e-12);

        core.zoom_at(187.5, 370.0, 1e-6);
        assert!(core.zoom_gauge().at_min, "at_min once zoom_at clamps to the floor");
        core.zoom_at(187.5, 370.0, 1.01);
        assert!(!core.zoom_gauge().at_min, "just above the floor is not at_min");

        assert!(core.save_bookmark("Near".to_string()).is_none());
        core.zoom_at(187.5, 370.0, 8.0);
        assert!(core.save_bookmark("Close".to_string()).is_none());
        let gauge = core.zoom_gauge();
        assert_eq!(gauge.bookmark_log10.len(), core.bookmarks().len());
        assert!(gauge.bookmark_log10[1] > gauge.bookmark_log10[0]);

        let mut open_core = Core::default();
        open_core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Infinite,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        assert!(open_core.set_infinite_zoom(true).is_none());
        let open = open_core.zoom_gauge();
        assert_eq!(open.min_log10, Some(NORMAL_MIN_MAG.log10()));
        assert_eq!(open.max_log10, Some(NORMAL_MAX_MAG.log10()));
        assert!(!open.at_min);
    }

    #[test]
    fn infinite_zoom_gauge_tracks_drawn_elements_and_shrinks_on_delete() {
        let mut core = Core::default();
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Infinite,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: true,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        core.frame(1000.0, 800.0, 16_667);

        let empty = core.zoom_gauge();
        assert_eq!(empty.min_log10, Some(NORMAL_MIN_MAG.log10()));
        assert_eq!(empty.max_log10, Some(NORMAL_MAX_MAG.log10()));
        assert!(!empty.at_min);

        stroke_points(&mut core, 1, &[[460.0, 400.0], [540.0, 400.0]]);
        assert!(core.set_zoom_log10(4.0_f64.log10(), true));
        stroke_points(&mut core, 2, &[[460.0, 400.0], [540.0, 400.0]]);
        let two = core.zoom_gauge();
        assert!((two.min_log10.unwrap() - 0.0).abs() < 1e-4, "min {two:?}");
        assert!((two.max_log10.unwrap() - 4.0_f64.log10()).abs() < 1e-4, "max {two:?}");

        assert!(core.set_zoom_log10(500.0_f64.log10(), true));
        assert!((core.zoom_gauge().max_log10.unwrap() - 4.0_f64.log10()).abs() < 1e-4);

        stroke_points(&mut core, 3, &[[460.0, 400.0], [540.0, 400.0]]);
        let after_deep = core.zoom_gauge();
        assert!((after_deep.max_log10.unwrap() - 500.0_f64.log10()).abs() < 1e-4);

        assert!(core.set_zoom_log10(0.01_f64.log10(), true));
        stroke_points(&mut core, 4, &[[460.0, 400.0], [540.0, 400.0]]);
        let after_wide = core.zoom_gauge();
        assert!((after_wide.min_log10.unwrap() - (-2.0)).abs() < 1e-4);

        assert!(core.set_zoom_log10(5000.0_f64.log10(), false));
        let scrolled_away = core.zoom_gauge();
        assert!((scrolled_away.min_log10.unwrap() - (-2.0)).abs() < 1e-4);
        assert!((scrolled_away.max_log10.unwrap() - 500.0_f64.log10()).abs() < 1e-4);
        assert!(!scrolled_away.at_min);

        core.undo();
        assert!((core.zoom_gauge().min_log10.unwrap() - 0.0).abs() < 1e-4);
        assert!((core.zoom_gauge().max_log10.unwrap() - 500.0_f64.log10()).abs() < 1e-4);

        core.undo();
        assert!((core.zoom_gauge().max_log10.unwrap() - 4.0_f64.log10()).abs() < 1e-4);

        core.undo();
        core.undo();
        let back_empty = core.zoom_gauge();
        assert_eq!(back_empty.min_log10, Some(NORMAL_MIN_MAG.log10()));
        assert_eq!(back_empty.max_log10, Some(NORMAL_MAX_MAG.log10()));
    }

    #[test]
    fn limited_zoom_uses_fixed_bounds_and_clamps_gauge_scrub() {
        let mut core = Core::default();
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Infinite,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        core.frame(1000.0, 800.0, 16_667);

        let g1 = core.zoom_gauge();
        assert!((g1.min_log10.unwrap() - NORMAL_MIN_MAG.log10()).abs() < 1e-9);
        assert!((g1.max_log10.unwrap() - NORMAL_MAX_MAG.log10()).abs() < 1e-9);
        assert!(!g1.at_min);

        assert!(core.set_zoom_log10(-3.0, false));
        let at_abs_min = core.zoom_gauge();
        assert!((at_abs_min.current_log10 - NORMAL_MIN_MAG.log10()).abs() < 1e-6);
        assert!(at_abs_min.at_min);

        assert!(core.set_zoom_log10(3.0, true));
        let at_abs_max = core.zoom_gauge();
        assert!((at_abs_max.current_log10 - NORMAL_MAX_MAG.log10()).abs() < 1e-6);
        assert!(!at_abs_max.at_min);
    }

    #[test]
    fn set_zoom_log10_handles_extreme_ranges_without_camera_drift() {
        let mut core = Core::default();
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Infinite,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: true,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        core.frame(1000.0, 800.0, 16_667);
        assert!(core.set_zoom_log10(40.0, false));
        core.pan(-123.5, 47.25);
        let anchor_pos = core.camera.pos.clone();

        assert!(core.set_zoom_log10(-20.0, true));
        assert!((core.magnification_log10() - (-20.0)).abs() < 1e-4);
        assert!(core.can_view_back());

        assert!(core.set_zoom_log10(40.0, false));
        assert!((core.magnification_log10() - 40.0).abs() < 1e-4);
        assert_eq!(core.camera.pos.relative_to(&anchor_pos, 0, 1.0), [0.0, 0.0]);
    }

    #[test]
    fn paper_customization_image_deduplication_cover_and_undo() {
        let mut core = a4_pages_core(false);
        assert_eq!(core.add_page(true), 1);

        let img_id = core.register_image_asset(tiny_png(), 64, 64, false).unwrap();
        let dup_id = core.register_image_asset(tiny_png(), 64, 64, false).unwrap();
        assert_eq!(img_id, dup_id, "identical image bytes reuse one asset id");
        assert!(core.register_image_asset(b"bad".to_vec(), 10, 10, false).is_err());

        let jpg_id = core.register_image_asset(tiny_jpeg(), 100, 140, true).unwrap();
        assert!(core.set_cover(CoverSpecOut {
            has_cover: true,
            built_in_design: None,
            show_title: false,
            image_asset_id: Some(jpg_id),
            pdf_page_index: None,
        })
        .is_none());

        let custom = PaperSpecOut {
            pattern: PaperPattern::CustomImage,
            paper_color: 0xFF23_262E,
            image_asset_id: Some(img_id),
            image_cover_fit: true,
            ..PaperSpecOut::default()
        };
        assert!(core.set_paper(custom.clone(), false).is_none());
        assert_eq!(core.list_pages()[0].paper, PaperSpecOut::default());
        assert_eq!(core.list_pages()[1].paper, custom);

        core.undo();
        assert_eq!(core.list_pages()[1].paper, PaperSpecOut::default());
        core.redo();
        assert_eq!(core.list_pages()[1].paper, custom);

        assert!(core.set_paper(custom.clone(), true).is_none());
        let saved = core.save_document(&[21_u8; 16]).unwrap();
        let mut reopened = Core::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(reopened.list_pages().len(), 2);
        assert!(reopened.list_pages().iter().all(|p| p.paper == custom));
        assert_eq!(reopened.image_asset_bytes(img_id).as_deref(), Some(tiny_png().as_slice()));
        assert_eq!(reopened.canvas_space_info().cover.image_asset_id, Some(jpg_id));
    }

    #[test]
    fn save_snapshots_share_image_bytes_and_reopened_assets_deduplicate() {
        let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
        let mut core = a4_pages_core(false);
        let id = core.register_image_asset(png.to_vec(), 64, 48, false).unwrap();
        let paper = PaperSpecOut {
            pattern: PaperPattern::CustomImage,
            image_asset_id: Some(id),
            ..PaperSpecOut::default()
        };
        assert!(core.set_paper(paper, true).is_none());
        let (_, _, _, snapshot) = core.snapshot_for_save();
        assert!(std::sync::Arc::ptr_eq(&core.assets[0].bytes, &snapshot.assets[0].bytes));

        let canvas_id = [21; 16];
        let saved = core.save_document(&canvas_id).unwrap();
        let mut reopened = Core::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(reopened.register_image_asset(png.to_vec(), 64, 48, false).unwrap(), id);
        assert_eq!(reopened.assets.len(), 1);
        assert_eq!(reopened.save_document(&canvas_id).unwrap(), saved);
    }

    #[test]
    fn a_copy_with_a_new_id_keeps_pages_paper_assets_bookmarks_and_ink_on_three_levels() {
        let mut core = a4_pages_core(false);
        assert_eq!(core.add_page(true), 1);
        let image = core.register_image_asset(tiny_png(), 64, 64, false).unwrap();
        let cover = core.register_image_asset(tiny_jpeg(), 100, 140, true).unwrap();
        assert!(core.set_cover(CoverSpecOut {
            has_cover: true,
            built_in_design: None,
            show_title: true,
            image_asset_id: Some(cover),
            pdf_page_index: None,
        }).is_none());
        let custom = PaperSpecOut {
            pattern: PaperPattern::CustomImage,
            paper_color: 0xFF23_262E,
            image_asset_id: Some(image),
            image_cover_fit: true,
            ..PaperSpecOut::default()
        };
        assert!(core.set_paper(custom.clone(), false).is_none());

        for (id, zoom) in [(1, 0.25), (2, 16.0)] {
            core.jump_to_page(0, 1);
            let r = core.frame(1000.0, 1200.0, 16_667).pages[0].rect_screen.clone();
            let c = [f64::from((r[0] + r[2]) * 0.5), f64::from((r[1] + r[3]) * 0.5)];
            core.zoom_at(c[0], c[1], zoom);
            let r_after = core.frame(1000.0, 1200.0, 16_667).pages[0].rect_screen.clone();
            let p = [f64::from((r_after[0] + r_after[2]) * 0.5), f64::from((r_after[1] + r_after[3]) * 0.5)];
            stroke_points(&mut core, id, &[[p[0] - 30.0, p[1]], [p[0], p[1] + 10.0], [p[0] + 30.0, p[1]]]);
        }
        assert!(core.save_bookmark("Close".to_string()).is_none());

        let page_ink = |core: &Core| {
            let SpaceData::Pages { pages, .. } = &core.space else {
                panic!("expected a page canvas");
            };
            pages.iter().map(|page| {
                let levels: Vec<_> = page.scene.document().iter().map(|tile| tile.origin.level).collect();
                (levels, page.scene.snapshot())
            }).collect::<Vec<_>>()
        };
        let ink = page_ink(&core);
        let mut levels = ink[0].0.clone();
        levels.sort_unstable();
        levels.dedup();
        assert_eq!(levels.len(), 2, "Pages ink across two levels: {levels:?}");
        assert_eq!(ink[0].1.len(), 2);
        let pages = core.list_pages();
        let info = core.canvas_space_info();
        let bookmarks = core.bookmarks();
        let original_id = [7_u8; 16];
        let original = core.save_document(&original_id).unwrap();

        let copy_id = [9_u8; 16];
        let copy = core.save_document(&copy_id).unwrap();
        assert_eq!(page_ink(&core), ink, "exporting leaves the open canvas as it was");
        assert_eq!(core.save_document(&original_id).unwrap(), original, "and its saved bytes too");
        assert_eq!(
            crate::document::replace_canvas_id(&copy, &original_id).as_deref(),
            Some(original.as_slice()),
            "the copy differs from the canvas only in its ID",
        );

        let mut reopened = Core::default();
        assert_eq!(reopened.open_document(&copy).unwrap(), copy_id);
        assert_eq!(page_ink(&reopened), ink);
        assert_eq!(reopened.list_pages(), pages);
        assert_eq!(reopened.list_pages()[1].paper, custom);
        assert_eq!(reopened.canvas_space_info(), info);
        assert_eq!(reopened.bookmarks(), bookmarks);
        assert_eq!(reopened.image_asset_bytes(image).as_deref(), Some(tiny_png().as_slice()));
        assert_eq!(reopened.image_asset_bytes(cover).as_deref(), Some(tiny_jpeg().as_slice()));

        let mut deep = Core::default();
        deep.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Infinite,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: true,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        deep.frame(1000.0, 1200.0, 16_667);
        for (id, zoom) in [(1, 1.0), (2, 1e6), (3, 1e5)] {
            deep.zoom_at(500.0, 600.0, zoom);
            stroke_points(&mut deep, id, &[[470.0, 600.0], [530.0, 600.0]]);
        }
        let deep_orig_id = [11_u8; 16];
        let deep_copy_id = [12_u8; 16];
        let deep_copy = deep.save_document(&deep_copy_id).unwrap();
        assert_eq!(
            crate::document::replace_canvas_id(&deep_copy, &deep_orig_id).as_deref(),
            Some(deep.save_document(&deep_orig_id).unwrap().as_slice()),
        );
        let mut deep_reopened = Core::default();
        assert_eq!(deep_reopened.open_document(&deep_copy).unwrap(), deep_copy_id);
        let SpaceData::Infinite { scene, .. } = &deep_reopened.space else { panic!("expected infinite"); };
        let mut deep_levels: Vec<_> = scene.document().iter().map(|tile| tile.origin.level).collect();
        deep_levels.sort_unstable();
        deep_levels.dedup();
        assert_eq!(deep_levels.len(), 3, "infinite ink preserves all three levels: {deep_levels:?}");
    }

    #[test]
    fn page_crud_undo_bookmarks_and_last_page_guard() {
        let mut core = a4_pages_core(false);
        assert!(core.delete_page(0).is_some(), "cannot delete last remaining page");

        let r1 = core.frame(1000.0, 1200.0, 16_667).pages[0].rect_screen.clone();
        let p1_center = [f64::from((r1[0] + r1[2]) * 0.5), f64::from((r1[1] + r1[3]) * 0.5)];
        stroke_points(&mut core, 1, &[[p1_center[0] - 20.0, p1_center[1]], [p1_center[0] + 20.0, p1_center[1]]]);

        assert_eq!(core.add_page(true), 1);
        core.jump_to_page(1, 1);
        core.set_pen_style(0xFFD9_3025, 4.0);
        let r2 = core.frame(1000.0, 1200.0, 16_667).pages.iter().find(|p| p.page_number == 2).unwrap().rect_screen.clone();
        stroke_points(
            &mut core,
            2,
            &[
                [f64::from((r2[0] + r2[2]) * 0.5) - 25.0, f64::from((r2[1] + r2[3]) * 0.5)],
                [f64::from((r2[0] + r2[2]) * 0.5) + 25.0, f64::from((r2[1] + r2[3]) * 0.5)],
            ],
        );
        assert!(core.save_bookmark("Red Sheet".to_string()).is_none());

        assert!(core.duplicate_page(1));
        assert_eq!(core.list_pages().len(), 3);
        let red_bm_page_id = core.list_pages()[1].page_id;

        assert!(core.move_page(1, 0));
        assert_eq!(core.list_pages()[0].page_id, red_bm_page_id);
        core.jump_to_page(2, 1);
        assert!(core.jump_to_bookmark(0));
        assert_eq!(core.canvas_space_info().active_page_index, 0);

        assert!(core.delete_page(0).is_none());
        assert_eq!(core.list_pages().len(), 2);
        assert!(core.bookmarks().is_empty());

        core.undo();
        assert_eq!(core.list_pages().len(), 3);
        assert_eq!(core.list_pages()[0].page_id, red_bm_page_id);
        assert_eq!(core.bookmarks().len(), 1);

        let snap = core.minimap_snapshot(1.4);
        assert_eq!(snap.page_rects.len(), 3);
        assert_eq!(snap.pins.len(), 1);
    }

    #[test]
    fn infinite_space_emits_adaptive_pattern_frame_and_supports_home_fit() {
        let mut core = Core::default();
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Infinite,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: true,
            default_paper: PaperSpecOut {
                pattern: PaperPattern::Dotted,
                spacing_mm: 10.0,
                ..PaperSpecOut::default()
            },
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        let f1 = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(f1.space_kind, SpaceKind::Infinite);
        assert!(f1.pages.is_empty());
        assert!(f1.last_page_bottom_y.is_none());
        assert!(f1.infinite_pattern.is_some());

        core.zoom_at(500.0, 400.0, 1e80);
        let f2 = core.frame(1000.0, 800.0, 16_667);
        let p = f2.infinite_pattern.unwrap();
        assert!((72.0..288.0).contains(&p.coarse_spacing_px));
        assert!((18.0..72.0).contains(&p.fine_spacing_px));
    }

    fn image_canvas() -> Core {
        let mut core = Core::default();
        core.frame(W, H, 0);
        add_centered(&mut core, &[clean_item()]);
        core.set_tool(Tool::Select);
        core.clear_selection();
        core
    }

    fn image_frame(core: &mut Core) -> EmbedFrame {
        core.frame(W, H, 0).pinned_embeds.remove(0)
    }

    #[test]
    fn pen_writes_over_image_and_ink_wins_tap() {
        let mut core = image_canvas();
        let before = image_frame(&mut core).rect;
        core.set_tool(Tool::Draw);
        gesture(&mut core, &[[480.,400.],[500.,400.],[520.,400.]]);
        assert!(core.infinite_scene().has_ink());
        assert!(!image_frame(&mut core).selected);
        assert_eq!(image_frame(&mut core).rect, before);
        core.set_tool(Tool::Select);
        gesture(&mut core, &[[500.,400.]]);
        assert_eq!(core.selection_count(), 1);
        assert!(!image_frame(&mut core).selected);
    }

    #[test]
    fn only_a_selected_image_moves_and_undo_restores_it() {
        let mut core = image_canvas();
        let before = image_frame(&mut core).rect;
        core.pointer_down(9, 500.,400., None, 0);
        core.pointer_move(9, 560.,420., None, 4000);
        assert!(matches!(core.selecting, Some(Selecting::Lasso { .. })));
        core.pointer_up(9,8000);
        assert_eq!(image_frame(&mut core).rect, before);
        gesture(&mut core, &[[500.,400.]]);
        assert!(image_frame(&mut core).selected);
        gesture(&mut core, &[[500.,400.],[520.,410.],[560.,420.]]);
        assert_eq!(image_frame(&mut core).rect,[before[0]+60.,before[1]+20.,before[2],before[3]]);
        core.undo();
        assert_eq!(image_frame(&mut core).rect, before);
    }

    #[test]
    fn image_corners_scale_around_opposite_corner_in_one_edit() {
        for (sx,sy) in [(0.,0.),(1.,0.),(1.,1.),(0.,1.)] {
            for factor in [2.,0.01] {
                let mut core = image_canvas();
                gesture(&mut core, &[[500.,400.]]);
                let before = image_frame(&mut core).rect;
                let [x,y,w,h] = std::array::from_fn(|i| f64::from(before[i]));
                let (px,py) = (x+(1.-sx)*w,y+(1.-sy)*h);
                let point = |f:f64| [px+(2.*sx-1.)*w*f,py+(2.*sy-1.)*h*f];
                gesture(&mut core, &[point(1.),point(0.8),point(factor)]);
                let after = image_frame(&mut core).rect;
                let [l,t,a,b] = std::array::from_fn(|i| f64::from(after[i]));
                assert!((a-(w*factor).max(4.)).abs()<0.1 && (a/b-w/h).abs()<0.01);
                assert!((l+(1.-sx)*a-px).abs()<0.1 && (t+(1.-sy)*b-py).abs()<0.1);
                core.undo();
                assert_eq!(image_frame(&mut core).rect,before);
            }
        }
    }

    #[test]
    fn added_images_select_drag_live_and_delete_in_one_step() {
        for mut core in [image_canvas(), a4_pages_core(false)] {
            core.set_tool(Tool::Select);
            if core.space_kind() == SpaceKind::Pages {
                core.frame(W, H, 0);
                add_centered(&mut core, &[clean_item()]);
            }
            let id = core.frame(W, H, 0).pages.first().map_or_else(
                || image_frame(&mut core).id, |p| p.pinned_embeds[0].id);
            core.select_embeds(&[id, 999]);
            let frame = core.frame(W, H, 0);
            let selection = frame.selection.unwrap();
            assert!(selection.has_embed && core.selection_count() == 1);
            let [x, y, w, h] = frame.pages.first().map_or_else(|| frame.pinned_embeds[0].rect.clone(),
                |p| p.pinned_embeds[0].rect.clone())[..] else { unreachable!() };
            for (a, b) in selection.bounds.iter().zip([x, y, x + w, y + h]) { assert!((a - b).abs() < 1e-3); }
            let center = [f64::from(x + w / 2.0), f64::from(y + h / 2.0)];
            core.pointer_down(9, center[0], center[1], None, 0);
            core.pointer_move(9, center[0] + 30.0, center[1], None, 4000);
            let live = core.frame(W, H, 0);
            let moved = live.pages.first().map_or_else(|| live.pinned_embeds[0].clone(), |p| p.pinned_embeds[0].clone());
            assert!(moved.selected && (moved.rect[0] - x - 30.0).abs() < 1e-3);
            core.cancel_stroke();
            core.delete_selection();
            assert_eq!(core.selection_count(), 0);
            let gone = core.frame(W, H, 0);
            assert!(gone.pinned_embeds.is_empty() && gone.pages.iter().all(|p| p.pinned_embeds.is_empty()));
            core.undo();
            let back = core.frame(W, H, 0);
            assert_eq!(back.pinned_embeds.len() + back.pages.iter().map(|p| p.pinned_embeds.len()).sum::<usize>(), 1);
            core.select_embeds(&[id]);
            assert!(core.delete_embed(id));
            assert_eq!(core.selection_count(), 0);
        }
    }

    fn clean_item() -> IntakeItem {
        let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
        IntakeItem {
            bytes: png.as_slice().into(), width_px: 64, height_px: 48,
            mime: ImageMime::Png, name: "photo.png".into(), sha256: Sha256::digest(png).into(),
        }
    }

    fn sized_item(len: usize) -> IntakeItem {
        let mut bytes = tiny_png();
        bytes.resize(len, 0);
        IntakeItem { sha256: Sha256::digest(&bytes).into(), bytes: bytes.into(), ..clean_item() }
    }

    fn add_centered(core: &mut Core, items: &[IntakeItem]) -> AddOutcome {
        let ticket = core.begin_add_images(AddAt::Center);
        core.add_images(&ticket, items)
    }

    #[test]
    fn pinned_embed_frames_keep_draw_order_damage_and_page_overflow() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        let ids = add_centered(&mut core, &[clean_item(), clean_item()]).added;
        core.infinite_scene_mut().embeds[1].damaged = true;
        let frame = core.frame(W, H, 0);
        assert_eq!(frame.pinned_embeds.iter().map(|e| e.id).collect::<Vec<_>>(), ids);
        assert!(!frame.pinned_embeds[0].damaged);
        assert!(frame.pinned_embeds[1].damaged);
        assert_eq!(frame.pinned_embeds[0].asset_id, frame.pinned_embeds[1].asset_id);
        assert!(frame.pinned_embeds[0].rect[0] < frame.pinned_embeds[1].rect[0]);

        let mut pages = a4_pages_core(false);
        let id = add_centered(&mut pages, &[clean_item()]).added[0];
        let frame = pages.frame(1000.0, 1200.0, 0);
        assert!(frame.pinned_embeds.is_empty());
        let page = &frame.pages[0];
        assert_eq!(page.pinned_embeds[0].id, id);
        assert!(!page.has_overflow);
        pages.embed_list_mut(Some(page.page_id))[0].place = EmbedPlace::Pinned {
            origin: CanvasPos::default().shifted([-10.0, 40.0]), size: [64.0, 48.0],
        };
        let frame = pages.frame(1000.0, 1200.0, 0);
        let page = &frame.pages[0];
        assert!(page.has_overflow);
        assert!(page.pinned_embeds[0].rect[0] < page.rect_screen[0]);
    }

    #[test]
    fn closed_five_mib_image_survives_without_pinned_frames() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        add_centered(&mut core, &[sized_item(5 * 1024 * 1024)]);
        let mut closed = core.infinite_scene_mut().embeds.pop().unwrap();
        closed.place = EmbedPlace::Floating {
            rect: [10.0, 15.0, 64.0, 48.0], state: crate::embed::FloatingState::Closed,
        };
        core.floating_embeds.push(closed.clone());
        let bytes = core.save_document(&[7; 16]).unwrap();
        core.new_canvas();
        core.open_document(&bytes).unwrap();
        assert_eq!(core.floating_embeds, [closed]);
        assert_eq!(core.assets[0].bytes.len(), 5 * 1024 * 1024);
        assert!(core.frame(W, H, 0).pinned_embeds.is_empty());
    }

    #[test]
    fn add_ticket_is_atomic_across_strokes_pan_zoom_and_replacement() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        let ticket = core.begin_add_images(AddAt::Point(100.0, 120.0));
        let camera = core.camera.clone();
        let mut invalid = clean_item();
        invalid.width_px = 0;
        assert_eq!(core.add_images(&ticket, &[clean_item(), invalid]).status, AddStatus::Failed);
        assert!(core.assets.is_empty() && core.undo.is_empty());
        core.pan(40.0, 60.0);
        core.zoom_at(300.0, 200.0, 5.0);
        core.pointer_down(1, 300.0, 300.0, None, 0);
        assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Busy);
        assert!(core.assets.is_empty() && core.undo.is_empty());
        core.pointer_move(1, 390.0, 300.0, None, 4000);
        core.pointer_up(1, 8000);
        assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Added);
        let EmbedPlace::Pinned { origin, size } = &core.infinite_scene().embeds[0].place else { panic!() };
        assert_eq!(camera.canvas_to_screen(origin, W, H), [68.0, 96.0]);
        assert_eq!(*size, [64.0, 48.0]);
        core.undo();
        assert!(core.infinite_scene().embeds.is_empty() && core.infinite_scene().has_ink());
        let saved = core.save_document(&[2; 16]).unwrap();
        core.open_document(&saved).unwrap();
        assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Stale);
        let ticket = core.begin_add_images(AddAt::Center);
        core.new_canvas();
        assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Stale);
        assert!(core.assets.is_empty() && core.undo.is_empty());
    }

    #[test]
    fn pages_keep_pinned_images_by_id_and_leave_closed_images_alone() {
        let mut core = a4_pages_core(false);
        let ticket = core.begin_add_images(AddAt::Center);
        let pid = ticket.target_page_id.unwrap();
        core.add_page(true);
        assert!(core.move_page(0, 1));
        let added = core.add_images(&ticket, &[clean_item(), sized_item(100)]);
        assert_eq!(added.added.len(), 2);
        let mut closed = core.embed_list_mut(Some(pid)).pop().unwrap();
        closed.place = EmbedPlace::Floating {
            rect: [10.0, 15.0, 64.0, 48.0], state: crate::embed::FloatingState::Closed,
        };
        core.floating_embeds.push(closed.clone());
        let original = core.embed_list_mut(Some(pid))[0].clone();
        let saved = core.save_document(&[5; 16]).unwrap();
        core.open_document(&saved).unwrap();
        assert_eq!(core.assets.len(), 2);
        assert_eq!(core.floating_embeds, [closed.clone()]);
        assert!(core.duplicate_page(1));
        let duplicate = core.snapshot_for_save().3.pages[2].embeds[0].clone();
        assert_ne!(duplicate.id, original.id);
        assert_eq!(duplicate.content, original.content);
        core.undo();
        assert_eq!(core.list_pages().len(), 2);
        core.redo();
        assert!(core.move_page(1, 0));
        assert_eq!(core.snapshot_for_save().3.pages[0].embeds.as_slice(), std::slice::from_ref(&original));
        core.undo();
        assert_eq!(core.snapshot_for_save().3.pages[1].embeds.as_slice(), std::slice::from_ref(&original));
        core.redo();
        assert!(core.jump_to_page(0, 0));
        let pending = core.begin_add_images(AddAt::Center);
        assert_eq!(pending.target_page_id, Some(pid));
        assert!(core.delete_page(0).is_none());
        assert!(core.scene_by_id_mut(pid).is_none());
        core.undo();
        assert_eq!(core.embed_list_mut(Some(pid)).as_slice(), &[original]);
        core.redo();
        let fallback = core.begin_add_images(AddAt::Center).target_page_id;
        let added = core.add_images(&pending, &[clean_item()]);
        assert_eq!(core.embed_list_mut(fallback).last().unwrap().id, added.added[0]);
        assert_eq!(core.floating_embeds, [closed]);
    }

    #[test]
    fn add_rechecks_each_image_and_undo_restores_full_budget() {
        const MB: usize = 1 << 20;
        let x = clean_item();
        let d = sized_item(MB);
        let items = [sized_item(2 * MB), sized_item(5 * MB), x.clone(), d.clone(), sized_item(MB / 2), d];
        let mut core = Core::default();
        core.frame(W, H, 0);
        let ticket = core.begin_add_images(AddAt::Center);
        let large = sized_item(97 * MB - x.bytes.len());
        add_centered(&mut core, &[large, x.clone()]);
        for _ in 0..9 { add_centered(&mut core, &vec![x.clone(); 20]); }
        add_centered(&mut core, &vec![x.clone(); 8]);
        let before = core.infinite_scene().embeds.clone();
        assert_eq!(before.len(), 190);
        let result = core.add_images(&ticket, &items);
        assert_eq!(result.skipped, [(SkipReason::ByteLimit, 2)]);
        assert_eq!(result.added.len(), 4);
        assert_eq!(core.add_budget().bytes_left, 0);
        let after = core.infinite_scene().embeds.clone();
        assert_eq!(after[191].content, before[1].content);
        assert_eq!(after[192].content, after[193].content);
        assert_eq!(core.assets.len(), 4);
        core.undo();
        assert_eq!(core.infinite_scene().embeds, before);
        core.redo();
        assert_eq!(core.infinite_scene().embeds, after);
        core.undo();
        add_centered(&mut core, &vec![x; 9]);
        let result = core.add_images(&ticket, &items);
        assert_eq!(result.added.len(), 1);
        assert_eq!(result.skipped, [(SkipReason::EmbedLimit, 5)]);
        assert_eq!(core.add_budget().bytes_left, MB as u32);
        let history = core.undo.len();
        assert!(core.add_images(&ticket, &items).added.is_empty());
        assert_eq!(core.undo.len(), history);
    }

    #[test]
    fn paper_and_embeds_share_storage_but_have_separate_limits() {
        let mut core = a4_pages_core(false);
        let item = clean_item();
        let id = core.register_image_asset(item.bytes.to_vec(), 64, 48, false).unwrap();
        let paper = PaperSpecOut {
            pattern: PaperPattern::CustomImage, image_asset_id: Some(id), ..PaperSpecOut::default()
        };
        assert!(core.set_paper(paper, true).is_none());
        add_centered(&mut core, &[item.clone(), sized_item(MAX_TOTAL_ASSET_BYTES)]);
        assert_eq!(core.assets.len(), 2);
        assert_eq!(core.snapshot_for_save().3.pages[0].embeds[0].content, EmbedContent::Image { asset_id: id });
        for len in 20..100 {
            core.register_image_asset(sized_item(len).bytes.to_vec(), 64, 48, false).unwrap();
        }
        assert_eq!(core.snapshot_for_save().3.assets.len(), 2);
        assert_eq!(core.register_image_asset(item.bytes.to_vec(), 64, 48, false).unwrap(), id);
    }

    #[test]
    fn drawing_and_erasing_leave_images_and_delete_history_intact() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        let id = add_centered(&mut core, &[clean_item()]).added[0];
        let before = core.infinite_scene().embeds.clone();
        for tool in [Tool::Draw, Tool::ErasePart, Tool::EraseStroke] {
            core.set_tool(tool);
            stroke_points(&mut core, 1, &[[450.0, 400.0], [550.0, 400.0]]);
            assert_eq!(core.infinite_scene().embeds, before);
        }
        assert!(core.delete_embed(id));
        assert!(core.snapshot_for_save().3.assets.is_empty());
        add_centered(&mut core, &[sized_item(99)]);
        core.undo();
        core.undo();
        assert_eq!(core.infinite_scene().embeds, before);
        assert_eq!(core.snapshot_for_save().3.assets[0].bytes, clean_item().bytes);
        core.redo();
        assert!(core.infinite_scene().embeds.is_empty());
        core.zoom_at(500.0, 400.0, 1e100);
        add_centered(&mut core, &[clean_item()]);
        assert!(core.set_infinite_zoom(false).is_some());
    }

    #[test]
    fn missing_image_ids_stay_reserved_across_delete_and_undo() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        let id = add_centered(&mut core, &[clean_item()]).added[0];
        let (_, camera, _, mut meta) = core.snapshot_for_save();
        meta.assets.clear();
        let saved = document::serialize(&[], &camera, &[1; 16], &[], &meta).unwrap();
        core.open_document(&saved).unwrap();
        assert!(core.delete_embed(id));
        let other = core.register_image_asset(tiny_png(), 1, 1, false).unwrap();
        assert_ne!(other, 1);
        core.undo();
        assert!(core.infinite_scene().embeds[0].damaged);
        assert!(core.snapshot_for_save().3.assets.is_empty());
    }

    #[test]
    fn group_fits_width_and_restyles_merge_only_with_ink() {
        let mut core = Core::default();
        core.frame(W, H, 0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        add_centered(&mut core, &vec![clean_item(); 10]);
        for (i, e) in core.infinite_scene().embeds.iter().enumerate() {
            let EmbedPlace::Pinned { origin, size } = &e.place else { panic!() };
            assert_eq!(*size, [60.0, 45.0]);
            assert_eq!(core.camera.canvas_to_screen(origin, W, H)[0], 200.0 + 60.0 * i as f64);
        }
        let depth = core.undo.len();
        core.restyled = true;
        core.restyle_selection(false, Some(0x123456), None, true);
        core.restyle_selection(false, Some(0x654321), None, true);
        assert_eq!(core.undo.len(), depth + 1);
        core.undo();
        assert_eq!(core.infinite_scene().embeds.len(), 10);
        core.undo();
        assert!(core.infinite_scene().embeds.is_empty());
    }

    fn pinned_rect(core: &mut Core, id: u32) -> Option<[f64; 4]> {
        let frame = core.frame(W, H, 0);
        frame.pinned_embeds.iter().chain(frame.pages.iter().flat_map(|p| &p.pinned_embeds))
            .find(|e| e.id == id).map(|e| std::array::from_fn(|i| f64::from(e.rect[i])))
    }

    fn floating_rect(core: &mut Core, id: u32) -> Option<[f64; 4]> {
        core.frame(W, H, 0).floating_embeds.iter().find(|e| e.id == id).map(|e| std::array::from_fn(|i| e.rect[i]))
    }

    fn near(a: [f64; 4], b: [f64; 4], px: f64) -> bool {
        a.iter().zip(b).all(|(x, y)| (x - y).abs() <= px)
    }

    fn zoomed_canvas(pages: bool, zoom: f64) -> (Core, u32) {
        let mut core = if pages { a4_pages_core(true) } else { Core::default() };
        core.frame(W, H, 0);
        if zoom != 1.0 { assert!(core.set_zoom_log10(zoom.log10(), false)); }
        core.frame(W, H, 0);
        let id = add_centered(&mut core, &[clean_item()]).added[0];
        (core, id)
    }

    #[test]
    fn float_then_pin_keeps_the_screen_rect_and_undoes_one_switch_at_a_time() {
        for pages in [false, true] {
            for zoom in [0.1, 1.0, 16.0, 1e6, 1e100] {
                let (mut core, id) = zoomed_canvas(pages, zoom);
                let pinned = pinned_rect(&mut core, id).unwrap();
                let steps = core.undo.len();
                assert!(core.float_embed(id));
                assert_eq!(core.undo.len(), steps + 1);
                let floated = floating_rect(&mut core, id).unwrap();
                assert!(near(floated, pinned, 1.0), "{pages} {zoom}: {floated:?} {pinned:?}");
                assert_eq!(pinned_rect(&mut core, id), None);
                assert!(!core.float_embed(id));

                let shown = [floated[0] + 3.5, floated[1] + 2.25, floated[2], floated[3]];
                assert!(core.pin_embed(id, shown));
                assert_eq!(core.undo.len(), steps + 2);
                assert_eq!(floating_rect(&mut core, id), None);
                let back = pinned_rect(&mut core, id).unwrap();
                assert!(near(back, shown, 1.0), "{pages} {zoom}: {back:?} {shown:?}");

                core.undo();
                assert!(near(floating_rect(&mut core, id).unwrap(), floated, 1e-9));
                assert_eq!(pinned_rect(&mut core, id), None);
                core.undo();
                assert!(near(pinned_rect(&mut core, id).unwrap(), pinned, 1.0));
                assert!(core.frame(W, H, 0).floating_embeds.is_empty());
                core.redo();
                assert!(near(floating_rect(&mut core, id).unwrap(), floated, 1e-9));
                core.redo();
                assert!(near(pinned_rect(&mut core, id).unwrap(), shown, 1.0));
            }
        }
    }

    #[test]
    fn a_floating_embed_keeps_its_screen_rect_while_the_view_moves() {
        let (mut core, id) = zoomed_canvas(true, 1.0);
        assert!(core.float_embed(id));
        let floated = floating_rect(&mut core, id).unwrap();
        core.pan(-400.0, 900.0);
        core.zoom_at(200.0, 300.0, 1e6);
        assert_eq!(floating_rect(&mut core, id), Some(floated));
    }

    #[test]
    fn pinning_over_the_desk_moves_the_center_onto_the_nearest_page() {
        let (mut core, id) = zoomed_canvas(true, 0.3);
        assert!(core.float_embed(id));
        let page = core.frame(W, H, 0).pages[0].rect_screen.clone();
        let left = f64::from(page[0]);
        assert!(left > 120.0);
        let shown = [left - 110.0, 300.0, 80.0, 60.0];
        assert!(core.pin_embed(id, shown));
        let [x, y, w, h] = pinned_rect(&mut core, id).unwrap();
        assert!((x + w / 2.0 - left).abs() <= 1.0, "{x} {w} {left}");
        assert!((y - 300.0).abs() <= 1.0 && (w - 80.0).abs() <= 1.0 && (h - 60.0).abs() <= 1.0);
        assert_eq!(core.list_embeds()[0].page_index, Some(0));
    }

    #[test]
    fn a_floating_drag_records_one_step_and_holds_undo_until_it_ends() {
        let (mut core, id) = zoomed_canvas(false, 1.0);
        assert!(core.float_embed(id));
        let start = floating_rect(&mut core, id).unwrap();
        let steps = core.undo.len();
        assert!(core.move_floating_embed(id, [10.0, 20.0, 64.0, 48.0], false));
        assert!(core.move_floating_embed(id, [30.0, 40.0, 64.0, 48.0], false));
        assert_eq!(core.undo.len(), steps);
        assert!(!core.can_undo());
        core.undo();
        assert_eq!(floating_rect(&mut core, id), Some([30.0, 40.0, 64.0, 48.0]));
        assert!(!core.pin_embed(id, [30.0, 40.0, 64.0, 48.0]));
        core.pointer_down(9, 500.0, 400.0, None, 0);
        core.pointer_move(9, 540.0, 420.0, None, 4000);
        core.pointer_up(9, 8000);
        assert!(core.infinite_scene().has_ink());
        let steps = core.undo.len();
        assert!(core.move_floating_embed(id, [50.0, 60.0, 128.0, 96.0], true));
        assert_eq!(core.undo.len(), steps + 1);
        core.undo();
        assert_eq!(floating_rect(&mut core, id), Some(start));
        core.redo();
        assert_eq!(floating_rect(&mut core, id), Some([50.0, 60.0, 128.0, 96.0]));
        assert!(core.move_floating_embed(id, [50.0, 60.0, 128.0, 96.0], true));
        assert_eq!(core.undo.len(), steps + 1);
        for bad in [[f64::NAN, 0.0, 1.0, 1.0], [0.0, 0.0, 0.0, 1.0], [0.0, 0.0, 1.0, -1.0]] {
            assert!(!core.move_floating_embed(id, bad, true));
        }
    }

    fn floating_state(core: &mut Core, id: u32) -> Option<FloatingState> {
        core.frame(W, H, 0).floating_embeds.iter().find(|e| e.id == id).map(|e| e.state)
    }

    #[test]
    fn go_to_embed_frames_selects_and_keeps_the_previous_view() {
        for pages in [false, true] {
            let (mut core, id) = zoomed_canvas(pages, 1.0);
            core.zoom_at(W / 2.0, H / 2.0, 16.0);
            let previous = core.camera.clone();
            let undo = core.undo.len();
            let history = core.view_history.len();
            assert!(!core.go_to_embed(id, 0.0, H, [0.0; 2]));
            assert!(!core.go_to_embed(u32::MAX, W, H, [0.0; 2]));
            assert_eq!(core.view_history.len(), history);
            assert!(core.go_to_embed(id, W - 320.0, H, [-160.0, 0.0]));
            assert_eq!(core.view_history.len(), history + 1);
            assert_eq!(core.selected_embeds, [id]);
            let [x, y, w, h] = core.selected_embed_rects()[0].1;
            assert!(x >= 0.0 && y >= 0.0 && x + w <= W - 320.0 && y + h <= H);
            assert_eq!(core.undo.len(), undo);
            assert!(core.view_back());
            assert_eq!(core.camera, previous);
            assert_eq!(core.view_history.len(), history);
        }
    }

    #[test]
    fn previous_view_restores_a_go_to_outside_page_pan_limits() {
        let (mut core, id) = zoomed_canvas(true, 1.0);
        let (scene, index) = core.find_embed(id).unwrap();
        let EmbedPlace::Pinned { origin, .. } = &mut core.embed_list_mut(scene)[index].place else { panic!("expected pinned image"); };
        *origin = origin.shifted_from_level([20_000.0, 0.0], 0);
        assert!(core.go_to_embed(id, W, H, [0.0; 2]));
        let framed = core.camera.clone();
        core.home();
        assert_ne!(core.camera, framed);
        assert!(core.view_back());
        assert_eq!(core.camera, framed);
    }

    #[test]
    fn floating_clipboard_uses_the_pinned_paste_path_and_cut_can_undo() {
        let (mut core, id) = zoomed_canvas(false, 1.0);
        assert!(core.float_embed(id));
        assert!(!core.go_to_embed(id, W, H, [0.0; 2]));
        assert!(core.copy_floating_embed(id, false));
        core.paste(100.0, 200.0);
        let copy = core.selected_embeds[0];
        assert_ne!(copy, id);
        let rect = pinned_rect(&mut core, copy).unwrap();
        assert!(near(rect, [100.0, 200.0, 64.0, 48.0], 0.01));
        assert!(core.copy_floating_embed(id, true));
        assert!(core.find_embed(id).is_none());
        core.undo();
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Open));
    }

    #[test]
    fn floating_states_record_no_undo_and_survive_save_and_reopen() {
        let mut core = a4_pages_core(false);
        core.frame(W, H, 0);
        let ids = add_centered(&mut core, &[clean_item(), clean_item(), clean_item(), sized_item(100)]).added;
        for &id in &ids[..3] { assert!(core.float_embed(id)); }
        assert!(core.move_floating_embed(ids[0], [12.5, 80.25, 64.0, 48.0], true));
        core.undo();
        let (undo, redo) = (core.undo.len(), core.redo.len());
        assert!(core.set_floating_embed_state(ids[1], FloatingState::Minimized));
        assert!(core.set_floating_embed_state(ids[2], FloatingState::Closed));
        assert!(!core.set_floating_embed_state(ids[2], FloatingState::Closed));
        assert!(!core.set_floating_embed_state(ids[3], FloatingState::Closed));
        assert_eq!((core.undo.len(), core.redo.len()), (undo, redo));
        let states = |core: &mut Core| ids[..3].iter().map(|&id| floating_state(core, id)).collect::<Vec<_>>();
        let expected = [Some(FloatingState::Open), Some(FloatingState::Minimized), Some(FloatingState::Closed)];
        assert_eq!(states(&mut core), expected);

        let list = core.list_embeds();
        let saved = core.save_document(&[9; 16]).unwrap();
        let mut reopened = Core::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(reopened.list_embeds(), list);
        assert_eq!(reopened.floating_embeds, core.floating_embeds);
        assert_eq!(states(&mut reopened), expected);
    }

    #[test]
    fn undo_and_redo_keep_floating_states_and_reopen_unpinned_ones() {
        let (mut core, id) = zoomed_canvas(false, 1.0);
        assert!(core.float_embed(id));
        let start = floating_rect(&mut core, id).unwrap();
        assert!(core.move_floating_embed(id, [10.0, 20.0, 64.0, 48.0], true));
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        core.undo();
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
        assert_eq!(floating_rect(&mut core, id), Some(start));
        core.redo();
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
        assert!(core.set_floating_embed_state(id, FloatingState::Open));
        assert!(core.pin_embed(id, [10.0, 20.0, 64.0, 48.0]));
        core.undo();
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Open));
        assert!(core.set_floating_embed_state(id, FloatingState::Closed));
        core.redo();
        assert_eq!(floating_state(&mut core, id), None);
        core.undo();
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Open));
    }

    #[test]
    fn leaving_the_screen_ends_a_floating_drag_as_one_move() {
        let (mut core, id) = zoomed_canvas(false, 1.0);
        assert!(core.float_embed(id));
        let start = floating_rect(&mut core, id).unwrap();
        let steps = core.undo.len();
        assert!(core.move_floating_embed(id, [30.0, 40.0, 64.0, 48.0], false));
        assert!(!core.can_undo());
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        assert!(core.can_undo());
        assert_eq!(core.undo.len(), steps + 1);
        assert!(!core.move_floating_embed(id, [50.0, 60.0, 64.0, 48.0], false));
        assert!(!core.move_floating_embed(id, [50.0, 60.0, 64.0, 48.0], true));
        assert!(core.can_undo());
        assert_eq!(floating_rect(&mut core, id), Some([30.0, 40.0, 64.0, 48.0]));
        core.undo();
        assert_eq!(floating_rect(&mut core, id), Some(start));
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
    }

    fn order(list: &[Embed]) -> Vec<u32> { list.iter().map(|e| e.id).collect() }

    #[test]
    fn layer_steps_move_one_place_or_to_an_end_within_their_group() {
        let mut core = a4_pages_core(false);
        core.frame(W, H, 0);
        let pinned = add_centered(&mut core, &[clean_item(), clean_item(), clean_item()]).added;
        let floats = add_centered(&mut core, &[clean_item(), clean_item(), clean_item(), clean_item()]).added;
        for &id in &floats { assert!(core.float_embed(id)); }
        core.floating_embeds[1].place = EmbedPlace::Floating { rect: [0.0, 0.0, 9.0, 9.0], state: FloatingState::Minimized };
        let hidden = floats[1];
        let open = [floats[0], floats[2], floats[3]];
        let pid = core.list_embeds()[4].page_index.map(|_| core.frame(W, H, 0).pages[0].page_id).unwrap();

        let pinned_order = |core: &mut Core| order(core.embed_list_mut(Some(pid)));
        let open_order = |core: &Core| order(&core.floating_embeds).into_iter().filter(|id| *id != hidden).collect::<Vec<_>>();
        let [a, b, c] = pinned[..] else { unreachable!() };
        let [x, y, z] = open;
        let cases = [
            (b, LayerStep::Up, vec![a, c, b]), (b, LayerStep::Down, vec![b, a, c]),
            (a, LayerStep::Top, vec![b, c, a]), (c, LayerStep::Bottom, vec![c, a, b]),
        ];
        for (id, step, want) in cases {
            let steps = core.undo.len();
            assert!(core.reorder_embed(id, step));
            assert_eq!(pinned_order(&mut core), want);
            assert_eq!(core.undo.len(), steps + 1);
            core.undo();
            assert_eq!(pinned_order(&mut core), vec![a, b, c]);
            core.redo();
            assert_eq!(pinned_order(&mut core), want);
            core.undo();
        }
        for (id, step) in [(c, LayerStep::Up), (c, LayerStep::Top), (a, LayerStep::Down), (a, LayerStep::Bottom)] {
            let steps = core.undo.len();
            assert!(!core.reorder_embed(id, step));
            assert_eq!(core.undo.len(), steps);
        }

        let cases = [
            (y, LayerStep::Up, vec![x, z, y]), (y, LayerStep::Down, vec![y, x, z]),
            (x, LayerStep::Top, vec![y, z, x]), (z, LayerStep::Bottom, vec![z, x, y]),
            (x, LayerStep::Up, vec![y, x, z]),
        ];
        for (id, step, want) in cases {
            assert!(core.reorder_embed(id, step));
            assert_eq!(open_order(&core), want);
            core.undo();
            assert_eq!(open_order(&core), vec![x, y, z]);
            assert_eq!(order(&core.floating_embeds), vec![x, hidden, y, z]);
        }
        for (id, step) in [(z, LayerStep::Up), (x, LayerStep::Bottom), (hidden, LayerStep::Up), (hidden, LayerStep::Bottom)] {
            assert!(!core.reorder_embed(id, step));
        }

        assert!(core.reorder_embed(a, LayerStep::Top));
        assert!(core.reorder_embed(z, LayerStep::Bottom));
        let list = core.list_embeds();
        let places: Vec<_> = list.iter().map(|e| (e.id, e.floating, e.layer_index, e.layer_count)).collect();
        assert_eq!(places, [
            (y, true, 0, 3), (hidden, true, 0, 1), (x, true, 1, 3), (z, true, 2, 3),
            (a, false, 0, 3), (c, false, 1, 3), (b, false, 2, 3),
        ]);
        let saved = core.save_document(&[21; 16]).unwrap();
        let mut reopened = Core::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(reopened.list_embeds(), list);
    }
}
