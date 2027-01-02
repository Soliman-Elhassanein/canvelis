use std::path::Path;
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::sync::atomic::{AtomicU64, Ordering};
use canvas_editor::embeds::images::{self, AddAt};
use canvas_editor::embeds::MindMapPlace;
use canvas_editor::pages::{CanvasConfig, CoverRequest, PageSummary, SpaceInfo};
use canvas_editor::Session;
use canvas_format::{DocumentClass, ParsedDocument};
use canvas_model::document::DocumentRevision;
use canvas_model::view::ViewState;
pub use canvas_model::embed::{EmbedKind, FloatingState, TextEmbed};
pub use canvas_model::figure::ShapeKind;
use canvas_model::paper::{CoverKind, PaperSpec};
pub use canvas_model::paper::{PaperPattern, SpaceKind};
use canvas_model::pdf::{PageRange, PdfLink, PdfMark, PdfShape, PdfTextMark, PdfView};
use crate::canvas_file::{
    self, CanvasHandle, CreateError, MovePathError, OpenError, RenameError, SaveOutcome,
};
use crate::export::{
    self, ExportFormat, ExportGeometry, ExportRange, ExportSnapshotHandle, ExportSurvey, ExportUnit, ShapedText,
    TextWord,
};
use crate::frames::{FrameRead, Frames};
use crate::intake;
use crate::map_proposal::{Fault, Proposal};
use crate::pdf_copy;
use crate::pdf_use;
pub use canvas_editor::embeds::images::intake::{AddBudget, DecodeImage, SkipReason};
pub use canvas_editor::embeds::images::{AddOutcome, AddStatus};
pub use canvas_editor::embeds::{EmbedListItem, LayerRoom, LayerStep};
pub use canvas_editor::navigation::{BookmarkOut, MinimapPageRect, MinimapPin, MinimapSnapshot, MinimapUpdate, ZoomGaugeOut};
pub use canvas_editor::pages::ImageAssetIn;
pub use canvas_editor::{Corner, SelectMode, Tool};
use crate::preview::{self, PreviewOut};
use crate::scene::{StyleRun, Transform, VisibleTile};
pub use crate::scene::{InfinitePatternFrame, MinimapStroke};
use crate::stroke::Mesh;

#[flutter_rust_bridge::frb(mirror(SpaceKind))]
pub enum _SpaceKind {
    Infinite,
    Pages,
}

#[flutter_rust_bridge::frb(mirror(PaperPattern))]
pub enum _PaperPattern {
    Blank,
    Lined,
    Grid,
    Dotted,
    Cornell,
    Music,
    CustomPattern,
    CustomImage,
    CalligraphyGuide,
    Checklist,
    DailyPlanner,
    DotGrid,
    EngineeringPaper,
    GuitarTablature,
    HandwritingPractice,
    HexagonGrid,
    IsometricDots,
    IsometricGrid,
    PleadingPaper,
    PolarGrid,
    RuledWithMargin,
    SemiLogPaper,
    Seyes,
    Storyboard,
    TwoPointPerspective,
    WeeklyPlanner,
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
        PaperSpec::default().into()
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

impl From<PaperSpec> for PaperSpecOut {
    fn from(p: PaperSpec) -> Self {
        Self {
            pattern: p.pattern,
            paper_color: p.paper_color,
            base_pattern: p.base_pattern,
            spacing_mm: p.spacing_mm,
            margin_enabled: p.margin_enabled,
            margin_mm: p.margin_mm,
            line_color: p.line_color,
            image_asset_id: p.image_asset_id,
            image_cover_fit: p.image_cover_fit,
        }
    }
}

impl From<PaperSpecOut> for PaperSpec {
    fn from(p: PaperSpecOut) -> Self {
        Self {
            pattern: p.pattern,
            paper_color: p.paper_color,
            base_pattern: p.base_pattern,
            spacing_mm: p.spacing_mm,
            margin_enabled: p.margin_enabled,
            margin_mm: p.margin_mm,
            line_color: p.line_color,
            image_asset_id: p.image_asset_id,
            image_cover_fit: p.image_cover_fit,
        }
    }
}

impl From<CoverKind> for CoverSpecOut {
    fn from(cover: CoverKind) -> Self {
        let none = Self::none();
        match cover {
            CoverKind::None => none,
            CoverKind::BuiltIn { design_id, show_title } => {
                Self { has_cover: true, built_in_design: Some(design_id), show_title, ..none }
            }
            CoverKind::Image { asset_id } => Self { has_cover: true, image_asset_id: Some(asset_id), ..none },
            CoverKind::PdfPage { page_index } => Self { has_cover: true, pdf_page_index: Some(page_index), ..none },
        }
    }
}

impl From<CoverSpecOut> for CoverRequest {
    fn from(out: CoverSpecOut) -> Self {
        let CoverSpecOut { has_cover, built_in_design, show_title, image_asset_id, pdf_page_index } = out;
        Self { has_cover, built_in_design, show_title, image_asset_id, pdf_page_index }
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

#[flutter_rust_bridge::frb(mirror(ImageAssetIn))]
pub struct _ImageAssetIn {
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

impl From<NewCanvasConfig> for CanvasConfig {
    fn from(config: NewCanvasConfig) -> Self {
        let NewCanvasConfig { space_kind, page_width_mm, page_height_mm, infinite_zoom, default_paper, cover, assets } = config;
        Self {
            space_kind, page_width_mm, page_height_mm, infinite_zoom,
            default_paper: default_paper.into(), cover: cover.into(), assets,
        }
    }
}

impl From<SpaceInfo> for CanvasSpaceInfo {
    fn from(info: SpaceInfo) -> Self {
        let SpaceInfo {
            space_kind, infinite_zoom, page_width_mm, page_height_mm, page_count, active_page_index, default_paper, cover,
        } = info;
        Self {
            space_kind, infinite_zoom, page_width_mm, page_height_mm, page_count, active_page_index,
            default_paper: default_paper.into(), cover: cover.into(),
        }
    }
}

impl From<PageSummary> for PageSummaryOut {
    fn from(page: PageSummary) -> Self {
        let PageSummary { page_id, page_number, width_mm, height_mm, paper } = page;
        Self { page_id, page_number, width_mm, height_mm, paper: paper.into() }
    }
}

#[derive(Clone, Debug)]
pub struct EmbedFrame {
    pub map_revision: Option<u64>,
    pub sound: Option<(u64, u64)>,
    pub id: u32,
    pub name: String,
    pub asset_id: u32,
    pub text_stamp: u32,
    pub kind: EmbedKind,
    pub page_width: f64,
    pub rect: Vec<f64>,
    pub full_length: bool,
    pub damaged: bool,
    pub selected: bool,
    pub ink_from: Option<u32>,
    pub bar_ink_from: Option<u32>,
    pub see_through: bool,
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
    pub active_fill: Option<StyleRun>,
    pub active_transform: Option<Transform>,
    pub selection: Option<SelectionOut>,
    pub has_overflow: bool,
}

#[flutter_rust_bridge::frb(mirror(MinimapPageRect))]
pub struct _MinimapPageRect {
    pub left: f32,
    pub top: f32,
    pub right: f32,
    pub bottom: f32,
    pub paper_color: u32,
}

#[flutter_rust_bridge::frb(mirror(Tool))]
pub enum _Tool {
    Draw,
    Highlight,
    ErasePart,
    EraseStroke,
    Select,
    Shape,
    Text,
}

#[flutter_rust_bridge::frb(mirror(ShapeKind))]
pub enum _ShapeKind {
    Line,
    Arrow,
    Rectangle,
    Ellipse,
}

#[flutter_rust_bridge::frb(mirror(Corner))]
pub enum _Corner {
    Shape,
    Size,
}
#[flutter_rust_bridge::frb(mirror(SelectMode))]
pub enum _SelectMode {
    Lasso,
    Rectangle,
}
#[derive(Clone, Debug)]
pub struct SelectionOut {
    pub outline: Vec<f32>,
    pub bounds: Vec<f32>,
    pub mesh: Option<Mesh>,
    pub styles: Option<Vec<StyleRun>>,
    pub lifted: Option<Vec<VisibleTile>>,
    pub pivot: Vec<f32>,
    pub scale: f32,
    pub angle: f32,
    pub moved: Vec<f32>,
    pub has_embed: bool,
    pub has_ink: bool,
    pub stretch: Option<Stretch>,
    pub paper_color: Option<u32>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Stretch {
    pub drag: u32,
    pub x: f64,
    pub y: f64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RestedInk {
    pub x: f64,
    pub y: f64,
    pub xx: f64,
    pub xy: f64,
    pub yx: f64,
    pub yy: f64,
}

#[derive(Clone, Copy, Debug)]
pub struct InkMark {
    pub id: u64,
    pub scale: f64,
    pub x: f64,
    pub y: f64,
}

#[derive(Clone, Debug)]
pub struct ChangedInk {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub only_added: bool,
}

#[derive(Clone, Debug)]
#[flutter_rust_bridge::frb]
pub struct FrameOut {
    pub assistant_revision: Option<u64>,
    pub assistant_pin: Option<AssistantPinOut>,
    pub replay: Option<Vec<ReplayGroup>>,
    pub tile_list: Option<u64>,
    #[frb(default = false)]
    pub tiles_changed_only: bool,
    pub changed: Option<ChangedInk>,
    pub mark: Option<InkMark>,
    pub presentation_epoch: Option<u64>,
    pub view_revision: Option<u32>,
    pub rested: Option<RestedInk>,
    pub pinned_embeds: Vec<EmbedFrame>,
    pub floating_embeds: Vec<FloatingEmbedOut>,
    pub tiles: Vec<VisibleTile>,
    pub active_mesh: Mesh,
    pub active_style: Option<StyleRun>,
    pub active_fill: Option<StyleRun>,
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

#[flutter_rust_bridge::frb(mirror(MinimapPin))]
pub struct _MinimapPin {
    pub bookmark_index: u32,
    pub name: String,
    pub nx: f32,
    pub ny: f32,
}

#[flutter_rust_bridge::frb(mirror(MinimapSnapshot))]
pub struct _MinimapSnapshot {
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

#[flutter_rust_bridge::frb(mirror(MinimapUpdate))]
pub struct _MinimapUpdate {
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

#[flutter_rust_bridge::frb(mirror(ZoomGaugeOut))]
pub struct _ZoomGaugeOut {
    pub current_log10: f64,
    pub min_log10: Option<f64>,
    pub max_log10: Option<f64>,
    pub at_min: bool,
    pub bookmark_log10: Vec<f64>,
}

#[flutter_rust_bridge::frb(mirror(BookmarkOut))]
pub struct _BookmarkOut {
    pub index: u32,
    pub name: String,
    pub zoom_label: String,
}

#[derive(Clone)]
#[flutter_rust_bridge::frb(opaque)]
pub struct AddTicket(images::AddTicket);

#[derive(Clone)]
#[flutter_rust_bridge::frb(opaque)]
pub struct IntakeItem(pub(crate) images::IntakeItem);

#[flutter_rust_bridge::frb(mirror(AddStatus))]
pub enum _AddStatus { Added, Stale, Busy, Failed }

#[flutter_rust_bridge::frb(mirror(AddOutcome))]
pub struct _AddOutcome {
    pub status: AddStatus,
    pub added: Vec<u32>,
    pub skipped: Vec<(SkipReason, u32)>,
}

#[flutter_rust_bridge::frb(sync)]
pub fn begin_add_images(at: Option<(f64, f64)>) -> AddTicket {
    let target = at.map_or(AddAt::Center, |(x, y)| AddAt::Point(x, y));
    AddTicket(session().begin_add_images(target))
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_budget(ticket: &AddTicket) -> AddBudget { ticket.0.budget.clone() }

#[flutter_rust_bridge::frb(sync)]
pub fn add_images(ticket: &AddTicket, items: Vec<IntakeItem>) -> AddOutcome {
    let items: Vec<images::IntakeItem> = items.into_iter().map(|item| item.0).collect();
    session().add_images(&ticket.0, &items)
}

#[flutter_rust_bridge::frb(sync)]
pub fn embeds_left() -> u32 { session().add_budget().embeds_left }

fn pdf_link(original: bool, link: String) -> PdfLink {
    if original { PdfLink::Original { path: link } } else { PdfLink::Copy { file_name: link } }
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_pdf(name: String, original: bool, link: String, pages: Vec<(u32, u32)>, rect: Vec<f64>) -> Option<u32> {
    let pages = pages.into_iter().map(|(first, count)| PageRange { first, count }).collect();
    session().add_pdf(&name, pdf_link(original, link), pages, rect.try_into().ok()?)
}

pub struct PdfEmbedOut {
    pub original: bool,
    pub link: String,
    pub pages: Vec<(u32, u32)>,
    pub page: u32,
    pub down: f64,
    pub across: f64,
    pub zoom: f64,
    pub width: f64,
    pub height: f64,
    pub marks_stay: bool,
    pub full_length: bool,
}

#[flutter_rust_bridge::frb(sync)]
pub fn pdf_embed(id: u32) -> Option<PdfEmbedOut> {
    let session = session();
    let (pdf, [width, height]) = session.pdf_embed(id)?;
    Some(PdfEmbedOut {
        original: matches!(pdf.link, PdfLink::Original { .. }),
        link: pdf.link.text().into(),
        pages: pdf.pages.iter().map(|range| (range.first, range.count)).collect(),
        page: pdf.view.page,
        down: pdf.view.down.into(),
        across: pdf.view.across.into(),
        zoom: pdf.view.zoom.into(),
        width, height,
        marks_stay: pdf.marks_stay,
        full_length: pdf.window_size.is_some(),
    })
}

#[flutter_rust_bridge::frb(sync)]
pub fn pdf_grew_over_content(id: u32) -> bool {
    session().pdf_grew_over_content(id)
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_pdf_length(id: u32, height: Option<f64>) -> bool {
    session().set_pdf_length(id, height)
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_pdf_view(id: u32, page: u32, down: f64, across: f64, zoom: f64) -> bool {
    session().set_pdf_view(id, PdfView { page, down: down as f32, across: across as f32, zoom: zoom as f32 })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PdfMarkKind { Highlight, Underline, StrikeOut, Pen, Highlighter, Note }

pub struct PdfMarkData {
    pub page: u32,
    pub color: u32,
    pub kind: PdfMarkKind,
    pub places: Vec<f32>,
    pub width: f32,
    pub text: String,
}

impl From<&PdfMark> for PdfMarkData {
    fn from(mark: &PdfMark) -> Self {
        let (kind, places, width, text) = match &mark.shape {
            PdfShape::Text { kind, lines, words } => (match kind {
                PdfTextMark::Highlight => PdfMarkKind::Highlight,
                PdfTextMark::Underline => PdfMarkKind::Underline,
                PdfTextMark::StrikeOut => PdfMarkKind::StrikeOut,
            }, lines.as_flattened().to_vec(), 0.0, words.to_string()),
            PdfShape::Ink { highlighter, width, points } => (
                if *highlighter { PdfMarkKind::Highlighter } else { PdfMarkKind::Pen },
                points.as_flattened().to_vec(), *width, String::new()),
            PdfShape::Note { at, text } => (PdfMarkKind::Note, at.to_vec(), 0.0, text.to_string()),
        };
        Self { page: mark.page, color: mark.color, kind, places, width, text }
    }
}

impl From<PdfMarkData> for PdfMark {
    fn from(data: PdfMarkData) -> Self {
        let words = |kind| PdfShape::Text { kind, lines: data.places.as_chunks().0.into(), words: data.text.as_str().into() };
        let shape = match data.kind {
            PdfMarkKind::Highlight => words(PdfTextMark::Highlight),
            PdfMarkKind::Underline => words(PdfTextMark::Underline),
            PdfMarkKind::StrikeOut => words(PdfTextMark::StrikeOut),
            PdfMarkKind::Pen | PdfMarkKind::Highlighter => PdfShape::Ink {
                highlighter: data.kind == PdfMarkKind::Highlighter, width: data.width, points: data.places.as_chunks().0.into() },
            PdfMarkKind::Note => PdfShape::Note {
                at: data.places.as_chunks().0.first().copied().unwrap_or([f32::NAN; 2]),
                text: data.text.as_str().into(),
            },
        };
        Self { page: data.page, color: data.color, shape }
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn pdf_marks(id: u32) -> Vec<PdfMarkData> {
    session().pdf_embed(id).map_or_else(Vec::new, |(pdf, _)| pdf.marks.iter().map(PdfMarkData::from).collect())
}

#[flutter_rust_bridge::frb(sync)]
pub fn finish_pdf_erase(id: u32, remove: Vec<u32>, outside: bool) -> Option<u64> {
    session().finish_pdf_erase(id, &remove, outside)
}

#[flutter_rust_bridge::frb(sync)]
pub fn change_pdf_marks(id: u32, remove: Vec<u32>, add: Vec<PdfMarkData>) -> bool {
    session().change_pdf_marks(id, &remove, add.into_iter().map(PdfMark::from).collect())
}

#[flutter_rust_bridge::frb(sync)]
pub fn relink_pdf(id: u32, original: bool, link: String) -> bool { session().relink_pdf(id, pdf_link(original, link)) }

#[flutter_rust_bridge::frb(sync)]
pub fn keep_pdf_marks_in_canvas(id: u32, stay: bool) -> bool { session().keep_pdf_marks_in_canvas(id, stay) }

#[flutter_rust_bridge::frb(sync)]
pub fn record_outside_change() -> u64 { session().record_outside_change() }

pub struct OutsideStep {
    pub step: u64,
    pub redone: bool,
}

#[flutter_rust_bridge::frb(sync)]
pub fn take_outside_steps() -> Vec<OutsideStep> {
    session().take_outside_steps().into_iter().map(|(step, redone)| OutsideStep { step, redone }).collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PdfCopyProblem { CannotRead, NoSpace, CannotWrite }

pub struct PdfCopyOut {
    pub file_name: Option<String>,
    pub problem: Option<PdfCopyProblem>,
}

pub fn copy_pdf(source: String, folder: String) -> PdfCopyOut {
    match pdf_copy::copy(source.as_ref(), folder.as_ref()) {
        Ok(file_name) => PdfCopyOut { file_name: Some(file_name), problem: None },
        Err(problem) => PdfCopyOut { file_name: None, problem: Some(problem) },
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum AudioMode {
    #[default]
    Idle,
    Asking,
    Recording,
    Playing,
    Paused,
}

#[derive(Clone, Debug)]
pub struct ReplayGroup {
    pub cards_below: Option<u32>,
    pub index: u32,
    pub page: u64,
    pub revision: u64,
    pub first: u32,
    pub members: u64,
    pub x: f64,
    pub y: f64,
    pub scale: f64,
}

#[derive(Clone, Debug)]
pub struct ReplayStroke {
    pub start: u64,
    pub end: u64,
    pub color: u32,
    pub highlight: bool,
    pub count: u32,
    pub points: Vec<f32>,
    pub contours: Vec<u32>,
    pub sample_offsets: Option<Vec<u32>>,
}

#[flutter_rust_bridge::frb(sync)]
pub fn clear_replay() { frames().clear_replay(); }

#[flutter_rust_bridge::frb(sync)]
pub fn replay_layer_paths(group: u32, prefix: Option<(u32, u32)>) -> Vec<ReplayStroke> {
    frames().replay.paths(group, prefix)
}

#[derive(Clone, Default)]
pub struct AudioState {
    pub id: u32,
    pub mode: AudioMode,
    pub samples: u64,
    pub request: u64,
    pub error: Option<String>,
}

#[flutter_rust_bridge::frb(sync)]
pub fn silent_audio() -> bool { cfg!(feature = "silent-audio") }

#[flutter_rust_bridge::frb(sync)]
pub fn audio_state() -> AudioState { crate::recorder::state() }

#[flutter_rust_bridge::frb(sync)]
pub fn record_laser(phase: u8, x: f64, y: f64) { session().record_laser(phase, x, y); }

#[flutter_rust_bridge::frb(sync)]
pub fn laser_replay(key: u64, at: u64) -> Vec<(u8, u64, f64, f64)> { session().laser_replay(key, at) }

pub fn press_record(id: u32) -> AudioState { crate::recorder::send(crate::recorder::Command::Press(id)) }

pub fn answer_record(request: u64, allow: bool, folder: String, key: u64) -> AudioState {
    let clock = std::sync::Arc::new(canvas_editor::Recording::new(key));
    crate::recorder::send(crate::recorder::Command::Answer(request, allow, folder, clock))
}

pub(crate) fn start_recording_clock(clock: std::sync::Arc<canvas_editor::Recording>) {
    session().recording = Some(clock);
}

pub fn play_audio(id: u32, path: String, at: u64) -> AudioState {
    crate::recorder::send(crate::recorder::Command::Play(id, path, at))
}

pub fn pause_audio() -> AudioState { crate::recorder::send(crate::recorder::Command::Pause) }

pub fn seek_audio(at: u64) -> AudioState { crate::recorder::send(crate::recorder::Command::Seek(at)) }

pub fn pause_audio_request(request: u64) -> AudioState {
    crate::recorder::send(crate::recorder::Command::PauseRequest(request))
}

pub fn seek_audio_request(request: u64, at: u64) -> AudioState {
    crate::recorder::send(crate::recorder::Command::SeekRequest(request, at))
}

pub fn stop_audio_request(request: u64) -> AudioState {
    crate::recorder::send(crate::recorder::Command::StopRequest(request))
}

pub fn stop_audio() -> AudioState { crate::recorder::send(crate::recorder::Command::Stop) }

#[flutter_rust_bridge::frb(sync)]
pub fn finish_sound(key: u64, samples: u64) -> bool { session().finish_sound(key, samples) }

#[flutter_rust_bridge::frb(sync)]
pub fn add_recorder() -> Option<u32> { session().add_recorder() }

#[flutter_rust_bridge::frb(sync)]
pub fn recorder_sound(id: u32) -> Option<(String, u64)> {
    let (key, samples) = session().sound(id)?;
    (key != 0).then(|| (canvas_format::sound_name(key), samples))
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_recorder_sound(id: u32, key: u64, samples: u64) -> bool {
    session().set_sound(id, key, samples)
}

#[flutter_rust_bridge::frb(sync)]
pub fn new_sound_name() -> (u64, String) {
    let key = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos() as u64;
    (key, canvas_format::sound_name(key))
}

pub fn sound_samples(path: String) -> Result<u64, String> {
    canvas_audio::Reader::open(Path::new(&path)).map(|reader| reader.len_samples()).map_err(|e| e.to_string())
}

pub fn unused_media(root: String, folder: String) -> Result<Vec<String>, String> {
    pdf_use::unused(root.as_ref(), folder.as_ref()).map_err(|error| error.to_string())
}

#[flutter_rust_bridge::frb(sync)]
pub fn delete_embed(id: u32) -> bool { session().delete_embed(id) }

#[flutter_rust_bridge::frb(sync)]
pub fn rename_embed(id: u32, name: String) -> bool { session().rename_embed(id, &name) }

#[flutter_rust_bridge::frb(sync)]
pub fn clone_embed(id: u32) -> Option<u32> { session().clone_embed(id) }

#[flutter_rust_bridge::frb(sync)]
pub fn gesture_active() -> bool {
    let session = session();
    !session.idle() || session.has_uncommitted_edit()
}

#[flutter_rust_bridge::frb(sync)]
pub fn ink_above_embed(x: f64, y: f64) -> bool { session().ink_above_embed(x, y) }

#[flutter_rust_bridge::frb(sync)]
pub fn select_embeds(ids: Vec<u32>) { session().select_embeds(&ids); }

#[flutter_rust_bridge::frb(mirror(FloatingState))]
pub enum _FloatingState { Open, Minimized, Closed }

#[flutter_rust_bridge::frb(mirror(EmbedKind))]
pub enum _EmbedKind { Image, Pdf, Web, Text, Visual, Page, MindMap, Sound }

#[derive(Clone, Debug, PartialEq)]
pub struct TypedPageOut {
    pub text: String,
    pub images: Vec<u32>,
    pub paper_width_mm: Option<f64>,
    pub paper_height_mm: Option<f64>,
    pub stamp: u32,
}

impl From<canvas_model::embed::TypedPageEmbed> for TypedPageOut {
    fn from(page: canvas_model::embed::TypedPageEmbed) -> Self {
        Self {
            text: page.text,
            images: page.images,
            paper_width_mm: page.paper_mm.map(|[w, _]| w),
            paper_height_mm: page.paper_mm.map(|[_, h]| h),
            stamp: page.stamp,
        }
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn typed_page(id: u32) -> Option<TypedPageOut> {
    let session = session();
    let page = session.typed_page(id)?;
    Some(page.clone().into())
}

#[flutter_rust_bridge::frb(sync)]
pub fn typed_page_images(id: u32) -> Option<Vec<u32>> {
    session().typed_page_images(id)
}

#[flutter_rust_bridge::frb(sync)]
pub fn typed_page_stamp(id: u32) -> Option<u32> {
    session().typed_page_stamp(id)
}

#[flutter_rust_bridge::frb(sync)]
pub fn page_image_budget() -> AddBudget {
    AddBudget { embeds_left: 1, bytes_left: canvas_model::embed::MAX_EMBED_BYTES as u32, hashes: Vec::new() }
}

#[flutter_rust_bridge::frb(sync)]
pub fn register_page_images(items: Vec<IntakeItem>) -> Vec<u32> {
    let items: Vec<images::IntakeItem> = items.into_iter().map(|item| item.0).collect();
    session().register_page_images(&items)
}

#[flutter_rust_bridge::frb(sync)]
pub fn image_asset_info(asset_id: u32) -> Option<(u32, u32, bool)> {
    session().image_asset_info(asset_id)
}

#[flutter_rust_bridge::frb(sync)]
pub fn typed_page_place(id: u32) -> Option<(f64, f64, f64)> {
    session().typed_page_place(id).map(|[x, y, scale]| (x, y, scale))
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_typed_page(
    name: String,
    text: String,
    images: Vec<u32>,
    paper_width_mm: Option<f64>,
    paper_height_mm: Option<f64>,
    rect: Vec<f64>,
) -> Option<u32> {
    let paper_mm = match (paper_width_mm, paper_height_mm) {
        (Some(w), Some(h)) => Some([w, h]),
        (None, None) => None,
        _ => return None,
    };
    session().add_typed_page(&name, text, images, paper_mm, rect.try_into().ok()?)
}

#[flutter_rust_bridge::frb(sync)]
pub fn change_typed_page(id: u32, text: String, images: Vec<u32>, width: f64, height: f64) -> Option<bool> {
    session().change_typed_page(id, text, images, width, height)
}

#[flutter_rust_bridge::frb(sync)]
pub fn keep_typed_page(id: u32, text: String, images: Vec<u32>, width: f64, height: f64) {
    session().keep_typed_page(id, text, images, width, height);
}

#[flutter_rust_bridge::frb(sync)]
pub fn convert_text_to_page(id: u32, width: f64, height: f64) -> Option<bool> {
    session().convert_text_to_page(id, width, height)
}

#[flutter_rust_bridge::frb(mirror(TextEmbed))]
pub struct _TextEmbed {
    pub text: String,
    pub color: u32,
    pub size: f64,
    pub wrap: f64,
    pub background: Option<u32>,
    pub stamp: u32,
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_text_background(id: u32, background: Option<u32>) -> bool { session().set_text_background(id, background) }

#[flutter_rust_bridge::frb(sync)]
pub fn text_embed(id: u32) -> Option<TextEmbed> { session().text_embed(id).cloned() }

#[flutter_rust_bridge::frb(sync)]
pub fn start_text(x: f64, y: f64) -> bool { session().start_text(x, y) }

#[flutter_rust_bridge::frb(sync)]
pub fn text_place(id: Option<u32>) -> Option<(f64, f64, f64)> { session().text_place(id).map(|[x, y, scale]| (x, y, scale)) }

#[flutter_rust_bridge::frb(sync)]
pub fn add_styled_text(text: String, color: u32, size: f64, wrap: f64, width: f64, height: f64, background: Option<u32>) -> Option<u32> {
    session().add_text(TextEmbed::new(text, color, size, wrap).with_background(background), width, height)
}

#[flutter_rust_bridge::frb(sync)]
pub fn change_text(id: u32, text: String, color: u32, size: f64, wrap: f64, width: f64, height: f64) -> Option<bool> {
    session().change_text(id, TextEmbed::new(text, color, size, wrap), width, height)
}

#[flutter_rust_bridge::frb(sync)]
pub fn keep_styled_text_draft(id: Option<u32>, text: String, color: u32, size: f64, wrap: f64, extent: (f64, f64), background: Option<u32>) {
    let (width, height) = extent;
    session().keep_typed(id, TextEmbed::new(text, color, size, wrap).with_background(background), width, height);
}

#[flutter_rust_bridge::frb(mirror(LayerStep))]
pub enum _LayerStep { Up, Down, Top, Bottom }

#[flutter_rust_bridge::frb(mirror(LayerRoom))]
pub struct _LayerRoom {
    pub above: bool,
    pub below: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct FloatingEmbedOut {
    pub id: u32,
    pub asset_id: u32,
    pub kind: EmbedKind,
    pub name: String,
    pub text_stamp: u32,
    pub page_width: f64,
    pub rect: Vec<f64>,
    pub state: FloatingState,
    pub damaged: bool,
}

#[flutter_rust_bridge::frb(mirror(EmbedListItem))]
pub struct _EmbedListItem {
    pub id: u32,
    pub name: String,
    pub floating: bool,
    pub page_index: Option<u32>,
    pub state: Option<FloatingState>,
    pub asset_id: u32,
    pub kind: EmbedKind,
    pub damaged: bool,
    pub layer_index: u32,
    pub layer_count: u32,
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_visual(name: String, code: String, rect: Vec<f64>) -> Result<u32, String> {
    session().add_visual(&name, &code, rect.try_into().map_err(|_| "Invalid visual rectangle")?)
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_visual_draft(rect: Vec<f64>) -> Result<u32, String> {
    session().add_visual_draft(rect.try_into().map_err(|_| "Invalid visual rectangle")?).ok_or_else(|| "Cannot add visual".into())
}

#[flutter_rust_bridge::frb(sync)]
pub fn visual(id: u32) -> Option<(String, u8, u8)> {
    session().visual(id).map(|(code, shown, count)| (code.into(), shown, count))
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_visual_code(id: u32, code: String) -> Result<bool, String> { session().set_visual_code(id, &code) }

#[flutter_rust_bridge::frb(sync)]
pub fn add_visual_version(id: u32, code: String) -> Result<bool, String> { session().add_visual_version(id, &code) }

#[flutter_rust_bridge::frb(sync)]
pub fn choose_visual_version(id: u32, version: u8) -> bool { session().choose_visual_version(id, version) }

#[flutter_rust_bridge::frb(sync)]
pub fn set_visual_picture(id: u32, png: Vec<u8>) -> bool {
    web_picture(png).is_some_and(|picture| session().set_visual_picture(id, &picture))
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_web(name: String, address: String, rect: Vec<f64>) -> Option<u32> {
    session().add_web(&name, &address, rect.try_into().ok()?)
}

#[flutter_rust_bridge::frb(sync)]
pub fn web_address(id: u32) -> Option<String> { session().web_address(id).map(Into::into) }

#[flutter_rust_bridge::frb(sync)]
pub fn set_web_address(id: u32, address: String) -> bool { session().set_web_address(id, &address) }

#[flutter_rust_bridge::frb(sync)]
pub fn float_embed(id: u32) -> bool { session().float_embed(id) }

#[flutter_rust_bridge::frb(sync)]
pub fn pin_embed(id: u32, shown: Vec<f64>, width: Option<f64>) -> bool {
    let Ok(shown) = <[f64; 4]>::try_from(shown) else { return false; };
    session().pin_embed(id, shown, width)
}

#[flutter_rust_bridge::frb(sync)]
pub fn pin_web(id: u32, shown: Vec<f64>, width: Option<f64>, png: Vec<u8>) -> bool {
    let Ok(shown) = <[f64; 4]>::try_from(shown) else { return false; };
    let Some(picture) = web_picture(png) else { return false; };
    session().pin_web(id, shown, width, &picture)
}

#[flutter_rust_bridge::frb(sync)]
pub fn renew_web(id: u32, address: String, png: Vec<u8>) -> bool {
    web_picture(png).is_some_and(|picture| session().renew_web(id, &address, &picture))
}

fn web_picture(png: Vec<u8>) -> Option<images::IntakeItem> {
    intake_bytes(png, page_image_budget(), Some(Vec::new())).ok()?.item.map(|picture| picture.0)
}

#[flutter_rust_bridge::frb(sync)]
pub fn move_floating_embed(id: u32, rect: Vec<f64>, width: Option<f64>, commit: bool) -> bool {
    let Ok(rect) = <[f64; 4]>::try_from(rect) else { return false; };
    session().move_floating_embed(id, rect, width, commit)
}

#[flutter_rust_bridge::frb(sync)]
pub fn resize_pinned_embed(id: u32, rect: Vec<f64>, width: Option<f64>, commit: bool) -> bool {
    let Ok(rect) = <[f64; 4]>::try_from(rect) else { return false; };
    session().resize_pinned_embed(id, rect, width, commit)
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_floating_embed_state(id: u32, state: FloatingState) -> bool {
    session().set_floating_embed_state(id, state)
}

#[flutter_rust_bridge::frb(sync)]
pub fn reorder_embed(id: u32, step: LayerStep) -> bool { session().reorder_embed(id, step) }

#[flutter_rust_bridge::frb(sync)]
pub fn reorder_selection(step: LayerStep) -> bool { session().reorder_selection(step) }

#[flutter_rust_bridge::frb(sync)]
pub fn selection_layer_room() -> LayerRoom { session().selection_layer_room() }

#[flutter_rust_bridge::frb(sync)]
pub fn layer_room(id: u32) -> LayerRoom { session().layer_room(id) }

#[flutter_rust_bridge::frb(sync)]
pub fn go_to_embed(id: u32, width: f64, height: f64, offset: Option<(f64, f64)>) -> bool {
    let (dx, dy) = offset.unwrap_or_default();
    session().go_to_embed(id, width, height, [dx, dy])
}

#[flutter_rust_bridge::frb(sync)]
pub fn source_revision(id: u32) -> Option<u64> { session().source_revision(id) }

#[flutter_rust_bridge::frb(sync)]
pub fn list_embeds() -> Vec<EmbedListItem> { session().list_embeds() }


#[flutter_rust_bridge::frb(mirror(AddBudget))]
pub struct _AddBudget {
    pub embeds_left: u32,
    pub bytes_left: u32,
    pub hashes: Vec<Vec<u8>>,
}

#[flutter_rust_bridge::frb(mirror(SkipReason))]
pub enum _SkipReason { NotImage, Damaged, TooLarge, Unreadable, OverTwenty, EmbedLimit, ByteLimit }

#[flutter_rust_bridge::frb(mirror(DecodeImage))]
pub struct _DecodeImage {
    pub bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub offset_x: u32,
    pub offset_y: u32,
    pub orientation: u8,
    pub jpeg: bool,
    pub name: String,
}


impl From<images::intake::Intake> for IntakeResult {
    fn from(intake: images::intake::Intake) -> Self {
        Self {
            item: intake.item.map(|image| IntakeItem(image.into())),
            needs_icc: intake.needs_icc,
            needs_decode: intake.needs_decode,
            sha256: intake.sha256,
            cost: intake.cost,
        }
    }
}

#[derive(Default)]
pub struct IntakeResult {
    pub item: Option<IntakeItem>,
    pub needs_icc: Option<Vec<u8>>,
    pub needs_decode: Option<DecodeImage>,
    pub sha256: Vec<u8>,
    pub cost: u32,
}

pub fn intake_file(path: String, budget_left: AddBudget, icc: Option<Vec<u8>>) -> Result<IntakeResult, SkipReason> {
    intake::file(&path, &budget_left, icc.as_deref()).map(IntakeResult::from)
}

pub fn intake_bytes(bytes: Vec<u8>, budget_left: AddBudget, icc: Option<Vec<u8>>) -> Result<IntakeResult, SkipReason> {
    images::intake::parse(&bytes, icc.as_deref(), String::new(), Some(&budget_left)).map(IntakeResult::from)
}

pub fn finish_decoded(rgba: Vec<u8>, width: u32, height: u32, jpeg: bool, name: String, budget_left: AddBudget) -> Result<IntakeResult, SkipReason> {
    intake::finish(rgba, width, height, jpeg, name, &budget_left).map(IntakeResult::from)
}

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

#[flutter_rust_bridge::frb(sync)]
pub fn log_panics(path: String, about: String) {
    crate::failure_log::log_panics(path.into(), about);
}

pub fn write_failure(path: String, head: String, body: String) {
    crate::failure_log::write(Path::new(&path), &head, &body);
}

fn session() -> MutexGuard<'static, Session> {
    static SESSION: OnceLock<Mutex<Session>> = OnceLock::new();
    SESSION.get_or_init(|| Mutex::new(Session::default())).lock().unwrap()
}

fn frames() -> MutexGuard<'static, Frames> {
    static FRAMES: OnceLock<Mutex<Frames>> = OnceLock::new();
    FRAMES.get_or_init(|| Mutex::new(Frames::for_painter())).lock().unwrap()
}

fn on_frame_path<T>(read: impl FnOnce(&mut Session) -> FrameRead, plan: impl FnOnce(&mut Frames, FrameRead) -> T) -> T {
    static TURN: Mutex<()> = Mutex::new(());
    let _turn = TURN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let read = read(&mut session());
    #[cfg(feature = "lock-hooks")]
    crate::lock_hooks::pause(crate::lock_hooks::Stage::Read);
    plan(&mut frames(), read)
}

#[flutter_rust_bridge::frb(sync)]
pub fn load_scene(seed: u64, strokes: u32) { session().load_scene(seed, strokes); }
#[flutter_rust_bridge::frb(sync)]
pub fn new_configured_canvas(config: NewCanvasConfig) { session().new_configured_canvas(config.into()); }
#[flutter_rust_bridge::frb(sync)]
pub fn canvas_space_info() -> CanvasSpaceInfo { session().canvas_space_info().into() }
#[flutter_rust_bridge::frb(sync)]
pub fn list_pages() -> Vec<PageSummaryOut> { session().list_pages().into_iter().map(PageSummaryOut::from).collect() }
#[flutter_rust_bridge::frb(sync)]
pub fn register_image_asset(
    bytes: Vec<u8>,
    width_px: u32,
    height_px: u32,
    mime_is_jpeg: bool,
) -> Result<u32, String> {
    session().register_image_asset(bytes, width_px, height_px, mime_is_jpeg)
}
#[flutter_rust_bridge::frb(sync)]
pub fn image_asset_bytes(asset_id: u32) -> Option<Vec<u8>> { session().image_asset_bytes(asset_id) }
#[flutter_rust_bridge::frb(sync)]
pub fn set_paper(spec: PaperSpecOut, all_pages: bool) -> Option<String> {
    session().set_paper(spec.into(), all_pages)
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_cover(cover: CoverSpecOut) -> Option<String> { session().set_cover(cover.into()) }
#[flutter_rust_bridge::frb(sync)]
pub fn add_page(after_active: bool) -> u32 { session().add_page(after_active) }
#[flutter_rust_bridge::frb(sync)]
pub fn duplicate_page(index: u32) -> bool { session().duplicate_page(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn move_page(from_index: u32, to_index: u32) -> bool { session().move_page(from_index, to_index) }
#[flutter_rust_bridge::frb(sync)]
pub fn delete_page(index: u32) -> Option<String> { session().delete_page(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn jump_to_page(index: u32, fit_mode: u8) -> bool { session().jump_to_page(index, fit_mode) }
#[flutter_rust_bridge::frb(sync)]
pub struct RetainedTileAck {
    pub id: u64,
    pub generation: u64,
}

#[flutter_rust_bridge::frb(sync)]
pub fn acknowledge_retained_tiles(acks: Vec<RetainedTileAck>) {
    let pairs: Vec<(u64, u64)> = acks.into_iter().map(|a| (a.id, a.generation)).collect();
    on_frame_path(FrameRead::of, |frames, read| frames.acknowledge_retained_tiles(&read, &pairs));
}

#[flutter_rust_bridge::frb(sync)]
pub fn invalidate_tiles() {
    on_frame_path(FrameRead::of, |frames, read| frames.invalidate_tiles(&read));
}
#[flutter_rust_bridge::frb(sync)]
pub fn defer_meshes(tiles: Vec<u64>) {
    on_frame_path(FrameRead::of, |frames, read| frames.defer_meshes(&read, tiles));
}
#[flutter_rust_bridge::frb(sync)]
pub fn visible_tiles() -> Vec<VisibleTile> {
    on_frame_path(FrameRead::of, |frames, read| frames.visible_tiles(&read))
}
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_down(id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
    session().pointer_down(id, x, y, pressure, t_us);
}
#[flutter_rust_bridge::frb(sync)]
pub fn start_pull(id: u64, x: f64, y: f64, corner: Corner) { session().start_pull(id, [x, y], corner); }
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_move(id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
    session().pointer_move(id, x, y, pressure, t_us);
}
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_up(id: u64, t_us: u64) { session().pointer_up(id, t_us); }
#[flutter_rust_bridge::frb(sync)]
pub fn finish_stroke() { session().finish_stroke(); }
#[flutter_rust_bridge::frb(sync)]
pub fn cancel_stroke() { session().cancel_stroke(); }
#[flutter_rust_bridge::frb(sync)]
pub fn pan(dx: f64, dy: f64, pull_fraction: Option<f64>) {
    session().pan_with_pull(dx, dy, pull_fraction.unwrap_or_default());
}
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_at(x: f64, y: f64, factor: f64) { session().zoom_at(x, y, factor); }

#[flutter_rust_bridge::frb(sync)]
pub fn zoom_step(factor: f64) -> bool { session().zoom_step(factor) }
#[flutter_rust_bridge::frb(sync)]
pub fn set_zoom_log10(target_log10: f64, keep_history: bool) -> bool {
    session().set_zoom_log10(target_log10, keep_history)
}
#[flutter_rust_bridge::frb(sync)]
pub fn home() { session().home(); }
#[flutter_rust_bridge::frb(sync)]
pub fn fit_all() { session().fit_all(); }
#[flutter_rust_bridge::frb(sync)]
pub fn view_back() -> bool { session().view_back() }
#[flutter_rust_bridge::frb(sync)]
pub fn can_view_back() -> bool { session().can_view_back() }
#[flutter_rust_bridge::frb(sync)]
pub fn navigation_revision() -> u64 { session().navigation_revision() }
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_update(aspect: f64, known_ink_rev: u64) -> MinimapUpdate {
    session().minimap_update(aspect, known_ink_rev)
}
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_begin_navigation(aspect: f64) {
    session().minimap_begin_navigation(aspect);
}
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_jump_normalized(nx: f64, ny: f64) {
    session().minimap_jump_normalized(nx, ny);
}
#[flutter_rust_bridge::frb(sync)]
pub fn minimap_end_navigation() { session().minimap_end_navigation(); }
#[flutter_rust_bridge::frb(sync)]
pub fn bookmarks() -> Vec<BookmarkOut> { session().bookmarks() }
#[flutter_rust_bridge::frb(sync)]
pub fn save_bookmark(name: String) -> Option<String> {
    session().save_bookmark(name)
}
#[flutter_rust_bridge::frb(sync)]
pub fn rename_bookmark(index: u32, new_name: String) -> Option<String> {
    session().rename_bookmark(index, new_name)
}
#[flutter_rust_bridge::frb(sync)]
pub fn delete_bookmark(index: u32) -> bool { session().delete_bookmark(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn jump_to_bookmark(index: u32) -> bool { session().jump_to_bookmark(index) }
#[flutter_rust_bridge::frb(sync)]
pub fn new_canvas() { session().new_canvas(); }
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_readout() -> String { session().zoom_readout() }
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_gauge() -> ZoomGaugeOut { session().zoom_gauge() }
#[flutter_rust_bridge::frb(sync)]
pub fn set_prediction(on: bool) { session().set_prediction(on); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_tool(tool: Tool) { update_brush(|session| session.set_tool(tool)); }

fn update_brush(change: impl FnOnce(&mut Session)) {
    let mut session = session();
    let settings = |session: &Session| {
        let tools = &session.tools;
        (tools.tool, tools.pen_kind, tools.pen, tools.highlighter, tools.smoothing)
    };
    let before = settings(&session);
    change(&mut session);
    if before != settings(&session) {
        if let Some(frame) = DISPLAYED_FRAME.lock().unwrap().as_mut() {
            frame.turn = None;
        }
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn dash_sample(width: f32, length: f32) -> Vec<f32> {
    let points = [0.0, length].map(|x| canvas_model::stroke::Point { x, y: 0.0, width });
    let mut spans = Vec::new();
    canvas_model::dash::Dash::default().runs(&points, |run| spans.extend([run[0].x, run[run.len() - 1].x]));
    spans
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_pen_kind(ballpoint: bool, dashed: bool) {
    use canvas_model::stroke::PenKind;
    let kind = if dashed { PenKind::Dashed } else if ballpoint { PenKind::Ballpoint } else { PenKind::Fountain };
    update_brush(|session| session.tools.pen_kind = kind);
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_pen_style(color: u32, width_px: f32) { update_brush(|session| session.set_pen_style(color, width_px)); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_highlighter_style(color: u32, width_px: f32) {
    update_brush(|session| session.set_highlighter_style(color, width_px));
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_smoothing(strength: f64) { update_brush(|session| session.set_smoothing(strength)); }
#[flutter_rust_bridge::frb(sync)]
pub fn undo() { edit_history(Session::undo); }
#[flutter_rust_bridge::frb(sync)]
pub fn take_back_dot(x: f64, y: f64) -> bool {
    let taken = session().take_back_dot([x, y]);
    if taken { PRESENTATION_HISTORY_EPOCH.fetch_add(1, Ordering::Relaxed); }
    taken
}
#[flutter_rust_bridge::frb(sync)]
pub fn redo() { edit_history(Session::redo); }

static PRESENTATION_HISTORY_EPOCH: AtomicU64 = AtomicU64::new(0);

pub(crate) fn presentation_history_epoch() -> u64 {
    PRESENTATION_HISTORY_EPOCH.load(Ordering::Relaxed)
}

fn edit_history(edit: fn(&mut Session)) {
    let mut session = session();
    let previous = session.navigation_revision();
    edit(&mut session);
    if session.navigation_revision() != previous {
        PRESENTATION_HISTORY_EPOCH.fetch_add(1, Ordering::Relaxed);
    }
}
#[flutter_rust_bridge::frb(sync)]
pub fn can_undo() -> bool { session().can_undo() }
#[flutter_rust_bridge::frb(sync)]
pub fn can_redo() -> bool { session().can_redo() }
#[flutter_rust_bridge::frb(sync)]
pub fn set_select_mode(mode: SelectMode) { session().set_select_mode(mode); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_shape_style(kind: ShapeKind, dashed: bool, fill_opacity: u8) {
    let mut session = session();
    session.tools.shape_dashed = dashed;
    session.tools.shape_fill = fill_opacity.min(100);
    session.set_shape_kind(kind);
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_shape_exact(exact: bool) { session().set_shape_exact(exact); }
#[flutter_rust_bridge::frb(sync)]
pub fn straighten_stroke() -> bool { session().straighten_stroke() }

#[flutter_rust_bridge::frb(sync)]
pub fn clear_selection() { session().clear_selection(); }

#[derive(Clone, Debug)]
pub struct DebugSessionStats {
    pub tile_count: u64,
    pub empty_tile_count: u64,
    pub stroke_count: u64,
    pub undo_len: u64,
    pub redo_len: u64,
    pub mesh_shared_bytes: u64,
    pub mesh_tile_bytes: u64,
    pub direct_reserved_bytes: u64,
}

#[flutter_rust_bridge::frb(sync)]
pub fn debug_session_stats() -> DebugSessionStats {
    let (tile_count, empty_tile_count, stroke_count, undo_len, redo_len) = {
        let s = session();
        let (mut tiles, mut empty, mut strokes) = (0u64, 0u64, 0u64);
        match &s.document.space {
            canvas_model::document::Space::Infinite { scene, .. } => {
                for t in scene.tiles() {
                    tiles += 1;
                    if t.strokes.is_empty() {
                        empty += 1;
                    } else {
                        strokes += t.strokes.len() as u64;
                    }
                }
            }
            canvas_model::document::Space::Pages { pages, .. } => {
                for p in pages {
                    for t in p.scene.tiles() {
                        tiles += 1;
                        if t.strokes.is_empty() {
                            empty += 1;
                        } else {
                            strokes += t.strokes.len() as u64;
                        }
                    }
                }
            }
        }
        (tiles, empty, strokes, s.history.undo.len() as u64, s.history.redo.len() as u64)
    };
    let (mesh_shared, mesh_tile) = frames().cached_mesh_bytes();
    #[cfg(not(target_arch = "wasm32"))]
    let direct_reserved_bytes = canvas_vello::direct::total_reserved_bytes();
    #[cfg(target_arch = "wasm32")]
    let direct_reserved_bytes = 0;
    DebugSessionStats {
        tile_count,
        empty_tile_count,
        stroke_count,
        undo_len,
        redo_len,
        mesh_shared_bytes: mesh_shared as u64,
        mesh_tile_bytes: mesh_tile as u64,
        direct_reserved_bytes,
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn selection_count() -> u32 { session().selection_count() }

#[flutter_rust_bridge::frb(sync)]
pub fn can_paste() -> bool { session().can_paste() }

#[flutter_rust_bridge::frb(sync)]
pub fn delete_selection() { session().delete_selection(); }

#[flutter_rust_bridge::frb(sync)]
pub fn cut_selection() { session().cut_selection(); }

#[flutter_rust_bridge::frb(sync)]
pub fn copy_selection() -> bool { session().copy_selection() }

#[flutter_rust_bridge::frb(sync)]
pub fn copy_floating_embed(id: u32, cut: bool) -> bool {
    session().copy_floating_embed(id, cut)
}

#[flutter_rust_bridge::frb(sync)]
pub fn clone_selection() { session().clone_selection(); }

#[flutter_rust_bridge::frb(sync)]
pub fn paste(x: f64, y: f64) { session().paste(x, y); }

#[flutter_rust_bridge::frb(sync)]
pub fn nudge_selection(dx: f64, dy: f64) { session().nudge_selection(dx, dy); }

#[flutter_rust_bridge::frb(sync)]
pub fn resize_selection_step(px: f64) { session().resize_selection_step(px); }

#[flutter_rust_bridge::frb(sync)]
pub fn restyle_selection(highlighter: bool, color: Option<u32>, width_px: Option<f32>, merge: bool) {
    session().restyle_selection(highlighter, color, width_px, merge);
}

#[flutter_rust_bridge::frb(sync)]
pub fn frame(width: f64, height: f64, frame_interval_us: u64, held: Option<u64>, replay: Option<(u32, u64)>) -> FrameOut {
    let mut frame = on_frame_path(
        |session| {
            let mut read = FrameRead::for_frame(session, width, height);
            read.assistant_revision = Some(displayed_frame_revision(session));
            read.replay = replay.and_then(|(id, key)| session.sound(id).filter(|s| s.0 == key && key != 0).map(|s| s.0));
            read
        },
        |frames, read| frames.frame(read, frame_interval_us, held),
    );
    frame.keep_outlines_only();
    frame
}

pub fn save_document(canvas_id: Vec<u8>) -> Result<Vec<u8>, String> {
    document_bytes(&canvas_id, false)
}

pub fn export_document_copy(canvas_id: Vec<u8>) -> Result<Vec<u8>, String> {
    document_bytes(&canvas_id, true)
}

fn document_bytes(canvas_id: &[u8], export: bool) -> Result<Vec<u8>, String> {
    let (mut document, camera) = {
        let session = session();
        (session.snapshot_to_save(), session.view.camera.clone())
    };
    #[cfg(feature = "lock-hooks")]
    crate::lock_hooks::pause(crate::lock_hooks::Stage::Serialize);
    if export && document.assistant_pin.is_some() {
        std::sync::Arc::make_mut(&mut document).assistant_pin = None;
    }
    canvas_format::serialize(&document, &camera, canvas_id)
}

#[flutter_rust_bridge::frb(sync)]
pub fn export_snapshot(viewport_w: f64, viewport_h: f64) -> ExportSnapshotHandle {
    export_snapshot_of(&session(), viewport_w, viewport_h)
}

pub(crate) fn export_snapshot_of(session: &Session, viewport_w: f64, viewport_h: f64) -> ExportSnapshotHandle {
    let viewport = [viewport_w, viewport_h].map(|v| if v.is_finite() && v > 0.0 { v } else { 0.0 });
    ExportSnapshotHandle::new(canvas_export::ExportSnapshot {
        document: session.snapshot(),
        camera: session.view.camera.clone(),
        viewport,
    })
}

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

pub fn export_geometry(
    snapshot: &ExportSnapshotHandle,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> ExportGeometry {
    export::export_geometry_of(snapshot, range, page_from, page_to, unit)
}

pub fn shape_text(fonts: Vec<Vec<u8>>, words: Vec<TextWord>, outlines: bool) -> Option<ShapedText> {
    canvas_export::glyphs::shape_words(fonts, &words, outlines)
}

pub fn open_document(bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    let ParsedDocument { canvas_id, camera, tiles, bookmarks, meta } = canvas_format::parse(&bytes)?;
    let document = canvas_format::snapshot_of(tiles, bookmarks, meta);
    session().load(camera, document);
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
    let error = |status, message| OpenFileOut { status, bytes: Vec::new(), handle: None, message };
    match canvas_file::open(Path::new(&path)) {
        Ok(opened) => OpenFileOut {
            status: OpenStatus::Ok,
            bytes: opened.bytes,
            handle: Some(opened.handle),
            message: None,
        },
        Err(OpenError::NotFound) => error(OpenStatus::NotFound, None),
        Err(OpenError::Denied) => error(OpenStatus::Denied, Some("permission denied".into())),
        Err(OpenError::Other(msg)) => error(OpenStatus::Other, Some(msg)),
    }
}

#[derive(Clone, Debug)]
pub struct LoadedCanvas {
    pub status: OpenStatus,
    pub canvas_id: Vec<u8>,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

pub fn load_canvas_path(path: String) -> Result<LoadedCanvas, String> {
    let OpenFileOut { status, bytes, handle, message } = if cfg!(target_os = "linux") {
        canvas_file_open(path)
    } else {
        match std::fs::read(path) {
            Ok(bytes) => OpenFileOut { status: OpenStatus::Ok, bytes, handle: None, message: None },
            Err(error) => {
                let status = match error.kind() {
                    std::io::ErrorKind::NotFound => OpenStatus::NotFound,
                    std::io::ErrorKind::PermissionDenied => OpenStatus::Denied,
                    _ => OpenStatus::Other,
                };
                OpenFileOut { status, bytes: Vec::new(), handle: None, message: Some(error.to_string()) }
            }
        }
    };
    let canvas_id = if status == OpenStatus::Ok { open_document(bytes)? } else { Vec::new() };
    Ok(LoadedCanvas { status, canvas_id, handle, message })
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
    let error = |status, message| CreateFileOut { status, handle: None, message };
    match canvas_file::create(Path::new(&path), &bytes, Path::new(&journal_dir)) {
        Ok(handle) => CreateFileOut {
            status: CreateStatus::Ok,
            handle: Some(handle),
            message: None,
        },
        Err(CreateError::Exists) => error(CreateStatus::Exists, None),
        Err(CreateError::Unsupported) => error(CreateStatus::Unsupported, None),
        Err(CreateError::Failed(msg)) => error(CreateStatus::Failed, Some(msg)),
    }
}

pub fn canvas_file_save(handle: CanvasHandle, bytes: Vec<u8>, journal_dir: String) -> SaveFileOut {
    let error = |status, message| SaveFileOut { status, handle: None, message };
    match canvas_file::save(&handle, &bytes, Path::new(&journal_dir)) {
        SaveOutcome::Saved(updated) => SaveFileOut {
            status: SaveStatus::Saved,
            handle: Some(updated),
            message: None,
        },
        SaveOutcome::Gone => error(SaveStatus::Gone, None),
        SaveOutcome::Replaced => error(SaveStatus::Replaced, None),
        SaveOutcome::Modified => error(SaveStatus::Modified, None),
        SaveOutcome::ReadOnly => error(SaveStatus::ReadOnly, None),
        SaveOutcome::Conflict => error(SaveStatus::Conflict, None),
        SaveOutcome::Unsupported => error(SaveStatus::Unsupported, None),
        SaveOutcome::Failed(msg) => error(SaveStatus::Failed, Some(msg)),
    }
}

fn rename_out(res: Result<CanvasHandle, RenameError>) -> RenameFileOut {
    let error = |status, message| RenameFileOut { status, handle: None, message };
    match res {
        Ok(updated) => RenameFileOut {
            status: RenameStatus::Ok,
            handle: Some(updated),
            message: None,
        },
        Err(RenameError::Taken) => error(RenameStatus::Taken, None),
        Err(RenameError::Invalid) => error(RenameStatus::Invalid, None),
        Err(RenameError::Unsupported) => error(RenameStatus::Unsupported, None),
        Err(RenameError::Failed(msg)) => error(RenameStatus::Failed, Some(msg)),
    }
}

pub fn canvas_file_rename(handle: CanvasHandle, new_name: String) -> RenameFileOut {
    rename_out(canvas_file::rename(&handle, &new_name))
}

#[flutter_rust_bridge::frb(sync)]
pub fn update_verify_signature(data: Vec<u8>, signature: String) -> bool {
    crate::update::verify_signature(&data, &signature)
}

#[flutter_rust_bridge::frb(sync)]
pub fn update_verify_signature_with_key(public_key: String, data: Vec<u8>, signature: String) -> bool {
    cfg!(feature = "update-test") && crate::update::verify_signature_with_key(&public_key, &data, &signature)
}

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
    let status = match canvas_file::move_noreplace_path(Path::new(&from), Path::new(&to)) {
        Ok(()) => MovePathStatus::Ok,
        Err(MovePathError::Exists) => MovePathStatus::Exists,
        Err(MovePathError::NotFound) => MovePathStatus::NotFound,
        Err(MovePathError::Unsupported) => MovePathStatus::Unsupported,
        Err(MovePathError::Failed(msg)) => return MovePathOut { status: MovePathStatus::Failed, message: Some(msg) },
    };
    MovePathOut { status, message: None }
}

pub fn replace_canvas_id(bytes: Vec<u8>, new_id: Vec<u8>) -> Option<Vec<u8>> {
    canvas_format::replace_canvas_id(&bytes, &new_id)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileClass {
    Readable,
    Corrupt,
    NewerVersion,
}

pub fn inspect_canvas_bytes(bytes: Vec<u8>) -> FileClass {
    match canvas_format::classify(&bytes) {
        DocumentClass::Readable => FileClass::Readable,
        DocumentClass::Corrupt => FileClass::Corrupt,
        DocumentClass::NewerVersion => FileClass::NewerVersion,
    }
}

pub fn preview_strokes(bytes: Vec<u8>, max_points: u32) -> PreviewOut {
    preview::preview_strokes(&bytes, max_points)
}

#[cfg(test)]
#[path = "api_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "selection_tests.rs"]
mod selection_tests;

#[cfg(test)]
#[path = "pages_paper_tests.rs"]
mod pages_paper_tests;

#[cfg(test)]
#[path = "ink_load_tests.rs"]
mod ink_load_tests;

#[cfg(test)]
#[path = "affine_duplicate_tests.rs"]
mod affine_duplicate_tests;

#[cfg(test)]
#[path = "snapshot_tests.rs"]
mod snapshot_tests;

pub struct VelloRaster {
    pub pixels: Vec<u8>,
    pub width: u16,
    pub height: u16,
    pub left: f64,
    pub top: f64,
    pub gpu: bool,
}

impl From<canvas_vello::Raster> for VelloRaster {
    fn from(r: canvas_vello::Raster) -> Self {
        Self { pixels: r.pixels, width: r.width, height: r.height, left: r.left, top: r.top, gpu: r.gpu }
    }
}

pub fn rasterize_ink_fills(points: Vec<f32>, counts: Vec<u32>, colors: Vec<u32>, fill_counts: Vec<u32>, scale: f64,
    prefer_gpu: bool) -> Option<VelloRaster> {
    if colors.len() != fill_counts.len() {
        return None;
    }
    let fills: Vec<_> = colors.iter().zip(&fill_counts)
        .map(|(&argb, &contours)| canvas_vello::Fill { argb, contours })
        .collect();
    canvas_vello::rasterize_fills(&points, &counts, &fills, scale, prefer_gpu).map(VelloRaster::from)
}

pub fn vello_compose(width: u16, height: u16, words: Vec<u32>, values: Vec<f64>, points: Vec<f32>, counts: Vec<u32>,
    prefer_gpu: bool) -> Option<VelloRaster> {
    crate::vello_compose::compose(width, height, &words, &values, &points, &counts, prefer_gpu).map(VelloRaster::from)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vello_screen_runs(width: u16, height: u16, words: Vec<u32>, values: Vec<f64>, points: Vec<f32>,
    counts: Vec<u32>) -> Option<Vec<u32>> {
    crate::vello_compose::screen_runs(width, height, &words, &values, &points, &counts)
}

pub fn vello_image_put(id: i64, width: u16, height: u16, pixels: Vec<u8>) -> bool {
    canvas_vello::compose::put_image(id as u64, width, height, pixels)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vello_image_drop(id: i64) {
    canvas_vello::compose::drop_image(id as u64);
}

pub fn vello_trim() {
    canvas_vello::compose::trim();
}

pub struct VelloDirectTarget {
    pub id: i64,
    pub slots: u32,
    pub adapter: String,
    pub device_uuid: Vec<u8>,
    pub driver_uuid: Vec<u8>,
    pub entry: i64,
    pub max_side: u32,
    pub budget_bytes: u64,
}

pub enum VelloTint {
    Normal,
    Darken,
    Multiply,
}

pub struct VelloInkRun {
    pub color: u32,
    pub tint: Option<VelloTint>,
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
}

pub struct VelloInkTile {
    pub id: u64,
    pub points: Vec<f32>,
    pub counts: Vec<u32>,
    pub runs: Vec<VelloInkRun>,
}

pub struct VelloPage {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
}

pub struct VelloPicture {
    pub width: u32,
    pub height: u32,
    pub pages: Vec<VelloPage>,
    pub placements: Vec<VelloPlacement>,
}

pub struct VelloPlacement {
    pub tile: u64,
    pub page: Option<u32>,
    pub scale: f64,
    pub angle: f64,
    pub dx: f64,
    pub dy: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VelloDirectStatus {
    Ready,
    Busy,
    Lost,
    Gone,
    Stale,
    Invalid,
    Full,
}

pub struct VelloDirectFrame {
    pub status: VelloDirectStatus,
    pub slot: u32,
    pub generation: i64,
    pub width: u32,
    pub height: u32,
}

pub fn vello_direct_open() -> Result<VelloDirectTarget, String> {
    crate::vello_direct::open()
}

pub fn vello_direct_close(target: i64) {
    crate::vello_direct::close(target);
}

pub fn vello_direct_render(target: i64, generation: i64, changed: Vec<VelloInkTile>, keep: Vec<u64>,
    picture: VelloPicture) -> VelloDirectFrame {
    crate::vello_direct::render(target, generation, changed, keep, picture)
}

#[flutter_rust_bridge::frb(sync)]
pub fn vello_direct_discard(target: i64, slot: u32, generation: i64) -> VelloDirectStatus {
    crate::vello_direct::discard(target, slot, generation)
}

pub struct SearchSource {
    pub id: u32,
    pub text: String,
    pub position: Vec<String>,
    pub pdf: Option<SearchPdf>,
    pub page: bool,
}

pub struct SearchPdf {
    pub link: String,
    pub original: bool,
    pub pages: Vec<(u32, u32)>,
}

pub struct SearchDocument {
    pub canvas_id: Vec<u8>,
    pub sources: Vec<SearchSource>,
}

fn search_sources<'a>(
    bookmarks: &[canvas_model::document::DocumentBookmark],
    embeds: impl Iterator<Item = &'a canvas_model::embed::Embed>,
) -> Vec<SearchSource> {
    let mut sources: Vec<_> = bookmarks.iter().enumerate().map(|(index, bookmark)| {
        let pos = &bookmark.pos;
        SearchSource {
            id: index as u32,
            text: bookmark.name.clone(),
            pdf: None,
            page: false,
            position: vec![
                bookmark.page_id.to_string(), pos.level.to_string(),
                pos.cell[0].to_string(), pos.cell[1].to_string(),
                pos.offset[0].to_string(), pos.offset[1].to_string(),
            ],
        }
    }).collect();
    for embed in embeds {
        if let canvas_model::embed::EmbedContent::Text(text) = &embed.content {
            sources.push(SearchSource { id: embed.id, text: text.text.clone(), position: Vec::new(), pdf: None, page: false });
        } else if let canvas_model::embed::EmbedContent::Page(page) = &embed.content {
            sources.push(SearchSource { id: embed.id, text: page.text.clone(), position: Vec::new(), pdf: None, page: true });
        } else if let canvas_model::embed::EmbedContent::Pdf(pdf) = &embed.content {
            sources.push(SearchSource {
                id: embed.id, text: embed.name.clone(), position: Vec::new(), page: false,
                pdf: Some(SearchPdf {
                    link: pdf.link.text().into(),
                    original: matches!(pdf.link, PdfLink::Original { .. }),
                    pages: pdf.pages.iter().map(|range| (range.first, range.count)).collect(),
                }),
            });
        }
    }
    sources
}

pub fn search_document(path: String) -> Result<SearchDocument, String> {
    let bytes = std::fs::read(path).map_err(|error| error.to_string())?;
    let doc = canvas_format::parse(&bytes)?;
    let sources = search_sources(&doc.bookmarks, doc.meta.all_embeds());
    Ok(SearchDocument { canvas_id: doc.canvas_id, sources })
}

pub fn active_search_sources() -> Vec<SearchSource> {
    let doc = session().snapshot_to_save();
    search_sources(&doc.bookmarks, doc.all_embeds())
}

#[derive(Clone, Debug)]
pub struct AssistantPinOut {
    pub rect: Option<(f64, f64, f64, f64)>,
    pub logical_width: f64,
}

struct DisplayedFrame {
    turn: Option<MapTurnState>,
    revision: u64,
    document: DocumentRevision,
    view: ViewState,
}

impl DisplayedFrame {
    fn matches(&self, session: &Session) -> bool {
        self.document == session.snapshot().revision && self.view == session.view()
    }
}

static DISPLAYED_FRAME: Mutex<Option<DisplayedFrame>> = Mutex::new(None);

fn displayed_frame_revision(session: &Session) -> u64 {
    let mut frame = DISPLAYED_FRAME.lock().unwrap();
    if let Some(current) = frame.as_ref().filter(|current| current.matches(session)) {
        return current.revision;
    }
    let revision = frame.as_ref().map_or(1, |last| last.revision.wrapping_add(1));
    *frame = Some(DisplayedFrame { turn: None, revision, document: session.snapshot().revision, view: session.view() });
    revision
}

fn with_assistant_frame(revision: u64, apply: impl FnOnce(&mut Session) -> bool) -> bool {
    displayed_session(revision).is_some_and(|mut session| apply(&mut session))
}

#[flutter_rust_bridge::frb(sync)]
pub fn set_assistant_pin(revision: u64, shown: (f64, f64, f64, f64), logical_width: f64) -> bool {
    with_assistant_frame(revision, |session| session.set_assistant_pin(shown.into(), logical_width))
}
#[flutter_rust_bridge::frb(sync)]
pub fn move_assistant_pin(revision: u64, shown: (f64, f64, f64, f64), logical_width: f64) -> bool {
    with_assistant_frame(revision, |session| session.move_assistant_pin(shown.into(), logical_width))
}
#[flutter_rust_bridge::frb(sync)]
pub fn resize_assistant_pin(revision: u64, shown: (f64, f64, f64, f64), logical_width: f64) -> bool {
    with_assistant_frame(revision, |session| session.resize_assistant_pin(shown.into(), logical_width))
}
#[flutter_rust_bridge::frb(sync)]
pub fn clear_assistant_pin(revision: u64) -> bool {
    with_assistant_frame(revision, Session::clear_assistant_pin)
}
#[flutter_rust_bridge::frb(sync)]
pub fn reveal_assistant_pin(revision: u64) -> bool {
    with_assistant_frame(revision, Session::reveal_assistant_pin)
}

pub use canvas_model::mind_map::{BranchSide, MapLayout};
use canvas_model::mind_map::{MindMap, MapEdit, MAX_MAP_POINTS};
use std::sync::{Arc, Weak};

#[flutter_rust_bridge::frb(mirror(BranchSide))]
pub enum _BranchSide { Left, Right }

#[flutter_rust_bridge::frb(mirror(MapLayout))]
pub enum _MapLayout { TwoSided, Horizontal, Vertical }

#[derive(Clone, Debug, PartialEq)]
pub struct MindMapOut {
    pub root: u32,
    pub layout: MapLayout,
    pub bounds: (f64, f64, f64, f64),
    pub topics: Vec<MapTopicOut>,
}

#[derive(Clone, Debug, PartialEq)]
#[flutter_rust_bridge::frb]
pub struct MapTopicOut {
    pub id: u32,
    pub heading: String,
    pub heading_at: (f64, f64),
    #[frb(default = 20.0)]
    pub heading_size: f64,
    #[frb(default = false)]
    pub centered: bool,
    pub rect: (f64, f64, f64, f64),
    pub connector_endpoints: Option<((f64, f64), (f64, f64))>,
    pub side: BranchSide,
    pub manual: Option<(f64, f64)>,
    pub collapsed: bool,
    pub child_count: u32,
    pub children: Vec<u32>,
    pub items: Vec<MapItemOut>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapItemOut {
    pub id: u32,
    pub content: MapContentData,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapContentData {
    pub text: Option<MapTextData>,
    pub photo: Option<MapPhotoData>,
    pub ink: Option<MapInkData>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapTextData {
    pub text: String,
    pub rect: (f64, f64, f64, f64),
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapPhotoData {
    pub asset_id: u32,
    pub rect: (f64, f64, f64, f64),
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapInkData {
    pub color: u32,
    pub highlighter: bool,
    pub fill_opacity: u8,
    pub dash: Option<MapDashData>,
    pub points: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapDashData {
    pub phase: f64,
    pub solid_from: Option<u32>,
    pub fitted: bool,
}

pub enum MapEditKind {
    Insert, Heading, MoveHeading, Resize, Place, Reparent, Duplicate, Delete, Collapse, Layout, Add, Replace, Remove,
}

pub struct MapEditIn {
    pub kind: MapEditKind,
    pub topic: Option<u32>,
    pub parent: Option<u32>,
    pub index: Option<u32>,
    pub side: Option<BranchSide>,
    pub text: Option<String>,
    pub at: Option<(f64, f64)>,
    pub size: Option<(f64, f64)>,
    pub collapsed: Option<bool>,
    pub layout: Option<MapLayout>,
    pub item: Option<u32>,
    pub content: Option<MapContentData>,
}

#[flutter_rust_bridge::frb(opaque)]
pub struct MindMapTurn(u64);

struct MapTurnState {
    token: u64,
    id: u32,
    expected: Weak<MindMap>,
    tool: Tool,
}

fn displays(session: &Session, revision: u64) -> bool {
    DISPLAYED_FRAME.lock().unwrap().as_ref().is_some_and(|frame| frame.revision == revision && frame.matches(session))
}

fn displayed_session(revision: u64) -> Option<MutexGuard<'static, Session>> {
    let session = session();
    displays(&session, revision).then_some(session)
}

fn new_map(layout: Option<MapLayout>) -> MindMap {
    let blank = MindMap::default();
    MindMap { layout: layout.unwrap_or(blank.layout), ..blank }
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_mind_map(
    revision: u64, name: String, at: Option<(f64, f64)>, layout: Option<MapLayout>,
) -> Option<u32> {
    if name.len() > canvas_model::embed::MAX_NAME_BYTES { return None; }
    displayed_session(revision)?.add_mind_map_at(&name, new_map(layout), at.map(Into::into))
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_answer_text(
    revision: u64, text: String, color: u32, size: f64, wrap: f64, background: Option<u32>,
    rect: (f64, f64, f64, f64),
) -> Option<u32> {
    let text = TextEmbed::new(text, color, size, wrap).with_background(background);
    displayed_session(revision)?.add_text_box(text, rect.into())
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_answer_page(revision: u64, text: String, rect: (f64, f64, f64, f64)) -> Option<u32> {
    if text.trim().is_empty() { return None; }
    displayed_session(revision)?.add_typed_page("Answer", text, vec![], None, rect.into())
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_answer_visual(revision: u64, code: String, rect: (f64, f64, f64, f64)) -> Option<u32> {
    if code.trim().is_empty() { return None; }
    displayed_session(revision)?.add_visual("Visual", &code, rect.into()).ok()
}

#[flutter_rust_bridge::frb(sync)]
pub fn add_populated_mind_map(revision: u64, headings: Vec<String>) -> Option<u32> {
    let map = crate::map_bridge::populated(headings)?;
    displayed_session(revision)?.add_mind_map("Mind map", map)
}

#[flutter_rust_bridge::frb(sync)]
pub fn map_branch_headings(id: u32, source: u64, root: u32) -> Option<String> {
    let map = crate::map_proposal::target(&mut session(), id, source)?;
    crate::map_proposal::headings(&map, root)
}

#[flutter_rust_bridge::frb(sync)]
pub fn preview_map_proposal(id: u32, source: u64, root: u32, changes: String) -> Option<String> {
    Some(crate::map_proposal::resolve(&mut session(), id, source, root, &changes).ok()?.1.preview)
}

#[flutter_rust_bridge::frb(sync)]
pub fn apply_map_proposal(revision: u64, id: u32, source: u64, root: u32, changes: String) -> Option<u32> {
    let mut session = displayed_session(revision)?;
    let (original, proposal) = crate::map_proposal::resolve(&mut session, id, source, root, &changes).ok()?;
    if id == 0 {
        session.add_mind_map("Mind map", proposal.map)
    } else {
        session.edit_mind_map(id, &original, proposal.edits, &[]).map(|_| id)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MapProblem { Busy, Stale, Request, Size, Heading, Repeated, Topic, Place, Room }

#[derive(Clone, Debug, PartialEq)]
pub struct MapPreviewTopic {
    pub heading: String,
    pub rect: (f64, f64, f64, f64),
    pub parent: Option<u32>,
    pub collapsed: bool,
    pub depth: u32,
    pub primary: u32,
    pub heading_at: (f64, f64),
    pub heading_size: f64,
    pub centered: bool,
    pub connector: Option<((f64, f64), (f64, f64))>,
    pub items: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MapBranchAction { Move, Before, After, Reparent, Collapse, Expand }

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MapBranchStep {
    pub action: MapBranchAction,
    pub topic: u32,
    pub target: Option<u32>,
    pub by: Option<(f64, f64)>,
}

#[derive(Clone, Debug, Default)]
pub struct MapSpace {
    pub at: Option<(f64, f64)>,
    pub area: Option<(f64, f64, f64, f64)>,
    pub panels: Vec<(f64, f64, f64, f64)>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapLanding {
    pub page: Option<u32>,
    pub rect: (f64, f64, f64, f64),
}

pub struct MapCheck {
    pub topics: Vec<MapPreviewTopic>,
    pub reveals_hidden: bool,
    pub landing: Option<MapLanding>,
    pub approval: Option<MapApproval>,
    pub problem: Option<MapProblem>,
    pub change: Option<u32>,
}

#[flutter_rust_bridge::frb(opaque)]
pub struct MapApproval {
    generation: u64,
    waiting: Mutex<Option<MapWrite>>,
}

enum MapWrite {
    Create { map: MindMap, place: MindMapPlace, clear: bool },
    Edit { id: u32, source: u64, edits: Vec<MapEdit>, topic: u32 },
}

fn map_landing(session: &Session, map: &MindMap, space: MapSpace) -> Result<MindMapPlace, MapProblem> {
    let MapSpace { at, area, panels } = space;
    let place = session.mind_map_place(map, at.map(Into::into)).ok_or(MapProblem::Place)?;
    if !session.mind_map_fits(map, &place) { return Err(MapProblem::Place); }
    if at.is_some() { return Ok(place); }
    let [width, height] = session.view.viewport;
    let area = area.map_or([0., 0., width, height], Into::into);
    let panels: Vec<[f64; 4]> = panels.into_iter().map(Into::into).collect();
    if !panels.iter().chain([&area]).flatten().all(|side| side.is_finite()) { return Err(MapProblem::Place); }
    session.clear_mind_map_place(map, area, &panels).ok_or(MapProblem::Room)
}

#[flutter_rust_bridge::frb(sync)]
pub fn canvas_generation() -> u64 { session().canvas_generation() }

fn checked_map(
    session: &mut Session, id: u32, source: u64, root: u32, changes: &str, space: MapSpace, layout: Option<MapLayout>,
) -> Result<MapCheck, Fault> {
    let (original, Proposal { mut map, edits, .. }) = crate::map_proposal::resolve(session, id, source, root, changes)?;
    if id == 0 { map.layout = layout.unwrap_or(map.layout); }
    let (topics, reveals_hidden) = crate::map_proposal::preview_topics(&original, &map, if id == 0 { original.root } else { root })?;
    let (write, landing) = if id == 0 {
        let clear = space.at.is_none();
        let place = map_landing(session, &map, space)?;
        let landing = MapLanding { page: session.mind_map_page(&place).map(|page| page as u32), rect: place.rect.into() };
        (MapWrite::Create { map, place, clear }, Some(landing))
    } else {
        let topic = edits.iter().find_map(|edit| match edit {
            MapEdit::Heading { id, .. } => Some(*id),
            _ => None,
        }).unwrap_or(root);
        (MapWrite::Edit { id, source, edits, topic }, None)
    };
    let approval = MapApproval { generation: session.canvas_generation(), waiting: Mutex::new(Some(write)) };
    Ok(MapCheck { topics, reveals_hidden, landing, approval: Some(approval), problem: None, change: None })
}

fn checked_branch(session: &mut Session, id: u32, source: u64, root: u32, step: MapBranchStep) -> Result<MapCheck, Fault> {
    let original = crate::map_proposal::target(session, id, source).ok_or(MapProblem::Stale)?;
    if id == 0 { return Err(MapProblem::Topic.into()); }
    let (map, edit) = crate::map_proposal::restructure(&original, root, step)?;
    let (topics, reveals_hidden) = crate::map_proposal::preview_topics(&original, &map, root)?;
    let write = MapWrite::Edit { id, source, edits: vec![edit], topic: step.topic };
    let approval = MapApproval { generation: session.canvas_generation(), waiting: Mutex::new(Some(write)) };
    Ok(MapCheck { topics, reveals_hidden, landing: None, approval: Some(approval), problem: None, change: None })
}

fn checked(generation: u64, check: impl FnOnce(&mut Session) -> Result<MapCheck, Fault>) -> MapCheck {
    let mut session = session();
    let checked = if session.canvas_generation() == generation { check(&mut session) } else { Err(MapProblem::Stale.into()) };
    checked.unwrap_or_else(|Fault { problem, change }| {
        MapCheck { topics: vec![], reveals_hidden: false, landing: None, approval: None, problem: Some(problem), change }
    })
}

#[flutter_rust_bridge::frb(sync)]
pub fn check_map(
    generation: u64, id: u32, source: u64, root: u32, changes: String, space: MapSpace,
    layout: Option<MapLayout>,
) -> MapCheck {
    checked(generation, |session| checked_map(session, id, source, root, &changes, space, layout))
}

#[flutter_rust_bridge::frb(sync)]
pub fn check_map_branch(generation: u64, id: u32, source: u64, root: u32, step: MapBranchStep) -> MapCheck {
    checked(generation, |session| checked_branch(session, id, source, root, step))
}

#[flutter_rust_bridge::frb(sync)]
pub fn apply_map(approval: &MapApproval, revision: u64) -> (Option<(u32, u64, u32)>, Option<MapProblem>) {
    let mut session = session();
    let mut waiting = approval.waiting.lock().unwrap();
    let current = session.canvas_generation() == approval.generation && match &*waiting {
        Some(MapWrite::Edit { id, source, .. }) => session.source_revision(*id) == Some(*source),
        Some(MapWrite::Create { .. }) => true,
        None => false,
    };
    if !current {
        *waiting = None;
        return (None, Some(MapProblem::Stale));
    }
    if !displays(&session, revision) || !session.idle() || session.interaction.embeds.is_dragging() {
        return (None, Some(MapProblem::Busy));
    }
    let applied = match &*waiting {
        Some(MapWrite::Create { place, clear: true, .. }) if session.mind_map_covers(place) => {
            return (None, Some(MapProblem::Room));
        }
        Some(MapWrite::Create { map, place, .. }) => {
            session.add_mind_map_in("Mind map", map.clone(), place.clone()).map(|id| (id, map.root))
        }
        Some(MapWrite::Edit { id, edits, topic, .. }) => session.mind_map(*id).cloned()
            .and_then(|map| session.edit_mind_map(*id, &map, edits.clone(), &[])).map(|_| (*id, *topic)),
        None => None,
    };
    let Some((id, topic)) = applied else { return (None, Some(MapProblem::Place)); };
    *waiting = None;
    let source = session.source_revision(id).unwrap_or_default();
    (Some((id, source, topic)), None)
}

#[flutter_rust_bridge::frb(sync)]
pub fn mind_map(id: u32, revision: u64) -> Option<MindMapOut> {
    let map = displayed_session(revision)?.mind_map(id)?.clone();
    Some(crate::map_bridge::visible(&map, map.geometry().ok()?))
}

#[flutter_rust_bridge::frb(sync)]
pub fn mind_map_hit(revision: u64, x: f64, y: f64) -> Option<(u32, u32)> {
    let session = displayed_session(revision)?;
    let [width, height] = session.view.viewport;
    if !(0.0..width).contains(&x) || !(0.0..height).contains(&y) { return None; }
    Some(session.mind_map_hit(x, y).unwrap_or((0, 0)))
}

#[flutter_rust_bridge::frb(sync)]
pub fn begin_mind_map_edit(id: u32, revision: u64) -> Option<MindMapTurn> {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let session = displayed_session(revision)?;
    if !session.idle() || session.interaction.embeds.is_dragging() { return None; }
    let expected = Arc::downgrade(session.mind_map(id)?);
    let token = NEXT.fetch_add(1, Ordering::Relaxed);
    DISPLAYED_FRAME.lock().unwrap().as_mut()?.turn = Some(MapTurnState { token, id, expected, tool: session.tools.tool });
    Some(MindMapTurn(token))
}

fn take_map_turn(turn: &MindMapTurn, session: &Session) -> Option<(u32, Arc<MindMap>)> {
    let mut displayed = DISPLAYED_FRAME.lock().unwrap();
    let frame = displayed.as_mut()?;
    if frame.turn.as_ref()?.token != turn.0 { return None; }
    let state = frame.turn.take()?;
    if !frame.matches(session) || !session.idle() || session.tools.tool != state.tool { return None; }
    let expected = state.expected.upgrade()?;
    Arc::ptr_eq(session.mind_map(state.id)?, &expected).then_some((state.id, expected))
}

#[flutter_rust_bridge::frb(sync)]
pub fn cancel_mind_map_edit(turn: &MindMapTurn) {
    let _ = take_map_turn(turn, &session());
}

fn commit_map(turn: &MindMapTurn, images: Vec<IntakeItem>, build: impl FnOnce(&Session, &MindMap) -> Option<Vec<MapEdit>>) -> Option<u32> {
    let mut session = session();
    let (id, expected) = take_map_turn(turn, &session)?;
    let edits = build(&session, &expected)?;
    if edits.is_empty() { return None; }
    let images: Vec<_> = images.into_iter().map(|item| item.0).collect();
    session.edit_mind_map(id, &expected, edits, &images)
}

#[flutter_rust_bridge::frb(sync)]
pub fn edit_mind_map(turn: &MindMapTurn, edits: Vec<MapEditIn>, images: Vec<IntakeItem>) -> Option<u32> {
    let count = images.len();
    commit_map(turn, images, |_, _| crate::map_bridge::batch(edits, count))
}

#[flutter_rust_bridge::frb(sync)]
pub fn ink_mind_map(turn: &MindMapTurn, topic: u32, scale: f64, samples: Vec<(f64, f64, Option<f32>, u64)>) -> Option<u32> {
    commit_map(turn, vec![], |session, _| {
        if samples.len() > MAX_MAP_POINTS { return None; }
        let samples: Vec<_> = samples.into_iter().map(|(x, y, pressure, time)| ([x, y], pressure, time)).collect();
        Some(vec![session.mind_map_ink(topic, scale, &samples)?])
    })
}

#[flutter_rust_bridge::frb(sync)]
pub fn erase_mind_map(turn: &MindMapTurn, topic: u32, scale: f64, path: Vec<(f64, f64)>) -> Option<u32> {
    commit_map(turn, vec![], |session, map| {
        if path.len() > MAX_MAP_POINTS { return None; }
        let path: Vec<_> = path.into_iter().map(Into::into).collect();
        session.mind_map_erase(map, topic, scale, &path)
    })
}

#[derive(Debug)]
pub struct LuaFailure {
    pub problem: String,
    pub message: String,
}

#[derive(Debug)]
pub struct LuaManifest {
    pub id: String,
    pub name: String,
    pub version: String,
    pub api: u32,
    pub entry: String,
    pub permissions: Vec<String>,
    pub digest: String,
}

#[derive(Debug)]
pub struct LuaCommand {
    pub id: String,
    pub title: String,
    pub menus: Vec<String>,
    pub shortcut: Option<String>,
}

#[derive(Debug)]
pub struct LuaControl {
    pub kind: String,
    pub label: String,
    pub command: Option<String>,
    pub preference: Option<String>,
    pub options: Vec<(String, String)>,
    pub initial: Option<String>,
    pub scope: Option<String>,
}

#[derive(Debug)]
pub struct LuaPanel {
    pub id: String,
    pub title: String,
    pub controls: Vec<LuaControl>,
}

#[derive(Debug)]
pub struct LuaOffer {
    pub handle: u32,
    pub commands: Vec<LuaCommand>,
    pub panels: Vec<LuaPanel>,
    pub events: Vec<String>,
    pub defaults: Vec<(String, String)>,
}

#[derive(Debug)]
pub struct LuaRequest {
    pub id: u32,
    pub operation: String,
    pub input: String,
}

pub fn lua_inspect(folder: String) -> Result<LuaManifest, LuaFailure> {
    crate::extensions::inspect(&folder)
}

pub fn lua_load(folder: String, digest: String) -> Result<LuaOffer, LuaFailure> {
    crate::extensions::load(&folder, &digest)
}

pub fn lua_start(handle: u32, call: u32, name: String, event: bool) -> Result<Option<LuaRequest>, LuaFailure> {
    crate::extensions::start(handle, call, name, event)
}

pub fn lua_answer(handle: u32, request: u32, status: String, value: Option<String>, problem: Option<String>) -> Result<Option<LuaRequest>, LuaFailure> {
    crate::extensions::answer(handle, request, canvas_extensions::Reply { status, value, problem })
}

#[flutter_rust_bridge::frb(sync)]
pub fn lua_cancel(handle: u32, call: u32) {
    crate::extensions::cancel(handle, call);
}

#[flutter_rust_bridge::frb(sync)]
pub fn lua_close(handle: u32) {
    crate::extensions::close(handle);
}
