use std::path::Path;
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::sync::atomic::{AtomicU64, Ordering};
use sha2::{Digest, Sha256};
use canvas_editor::embeds::images::{self, AddAt};
use canvas_editor::pages::{CanvasConfig, CoverRequest, PageSummary, SpaceInfo};
use canvas_editor::Session;
use canvas_format::{DocumentClass, ParsedDocument};
use canvas_model::asset::ImageMime;
pub use canvas_model::embed::{EmbedKind, FloatingState, TextEmbed};
use canvas_model::exact::covered;
pub use canvas_model::figure::ShapeKind;
use canvas_model::paper::{CoverKind, PaperSpec};
pub use canvas_model::paper::{PaperPattern, SpaceKind};
use canvas_model::pdf::{PageRange, PdfLink, PdfMark, PdfShape, PdfTextMark, PdfView};
use canvas_model::scene::Scene;
use crate::canvas_file::{
    self, CanvasHandle, CreateError, MovePathError, OpenError, RenameError, SaveOutcome,
};
use crate::export::{
    self, ExportFormat, ExportGeometry, ExportRange, ExportSnapshotHandle, ExportSurvey, ExportUnit, ShapedText,
    TextWord,
};
use crate::frames::{Canvas, FrameRead, Frames};
use crate::intake;
use crate::pdf_copy;
use crate::pdf_use;
pub use canvas_editor::embeds::images::intake::{AddBudget, DecodeImage, SkipReason};
pub use canvas_editor::embeds::images::{AddOutcome, AddStatus};
pub use canvas_editor::embeds::{EmbedListItem, LayerRoom, LayerStep};
pub use canvas_editor::navigation::{BookmarkOut, MinimapPageRect, MinimapPin, MinimapSnapshot, MinimapUpdate, ZoomGaugeOut};
pub use canvas_editor::pages::ImageAssetIn;
pub use canvas_editor::{Corner, SelectMode, Tool};
use crate::preview::{self, PreviewOut};
use crate::scene::{drawn, StyleRun, Transform, VisibleTile};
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

pub fn unused_pdfs(root: String, folder: String) -> Result<Vec<String>, String> {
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
pub enum _EmbedKind { Image, Pdf, Web, Text }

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
pub fn add_text(text: String, color: u32, size: f64, wrap: f64, width: f64, height: f64) -> Option<u32> {
    session().add_text(TextEmbed::new(text, color, size, wrap), width, height)
}

#[flutter_rust_bridge::frb(sync)]
pub fn change_text(id: u32, text: String, color: u32, size: f64, wrap: f64, width: f64, height: f64) -> Option<bool> {
    session().change_text(id, TextEmbed::new(text, color, size, wrap), width, height)
}

#[flutter_rust_bridge::frb(sync)]
pub fn keep_typed(id: Option<u32>, text: String, color: u32, size: f64, wrap: f64, width: f64, height: f64) {
    session().keep_typed(id, TextEmbed::new(text, color, size, wrap), width, height);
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
    let budget = AddBudget { embeds_left: 1, ..session().add_budget() };
    intake_bytes(png, budget, Some(Vec::new())).ok()?.item.map(|picture| picture.0)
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

pub fn fixture_image(bytes: Vec<u8>, width: u32, height: u32, jpeg: bool) -> Option<IntakeItem> {
    if !cfg!(debug_assertions) && option_env!("CANVELIS_EMBED_BENCH").is_none() {
        return None;
    }
    if !(1..=canvas_model::asset::MAX_IMAGE_DIM_PX).contains(&width)
        || !(1..=canvas_model::asset::MAX_IMAGE_DIM_PX).contains(&height)
        || bytes.is_empty() || bytes.len() > canvas_model::embed::MAX_INPUT_BYTES {
        return None;
    }
    Some(IntakeItem(images::IntakeItem {
        sha256: Sha256::digest(&bytes).into(), bytes: bytes.into(), width_px: width, height_px: height,
        mime: if jpeg { ImageMime::Jpeg } else { ImageMime::Png }, name: String::new(),
    }))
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
pub fn set_infinite_zoom(enable: bool) -> Option<String> { session().set_infinite_zoom(enable) }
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
pub fn pan(dx: f64, dy: f64) { session().pan(dx, dy); }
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
pub fn set_tool(tool: Tool) { session().set_tool(tool); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_pen_style(color: u32, width_px: f32) { session().set_pen_style(color, width_px); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_highlighter_style(color: u32, width_px: f32) {
    session().set_highlighter_style(color, width_px);
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_smoothing(strength: f64) { session().set_smoothing(strength); }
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
pub fn set_shape_kind(kind: ShapeKind) { session().set_shape_kind(kind); }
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
pub fn frame(width: f64, height: f64, frame_interval_us: u64, held: Option<u64>) -> FrameOut {
    let mut frame = on_frame_path(
        |session| FrameRead::for_frame(session, width, height),
        |frames, read| frames.frame(read, frame_interval_us, held),
    );
    frame.keep_outlines_only();
    frame
}

pub fn save_document(canvas_id: Vec<u8>) -> Result<Vec<u8>, String> {
    let (document, camera) = {
        let session = session();
        (session.snapshot_to_save(), session.view.camera.clone())
    };
    #[cfg(feature = "lock-hooks")]
    crate::lock_hooks::pause(crate::lock_hooks::Stage::Serialize);
    canvas_format::serialize(&document, &camera, &canvas_id)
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


#[flutter_rust_bridge::frb(sync)]
pub fn deep_zoom_checks() -> Vec<CheckResult> {
    fn distance(actual: [f64; 2], expected: [f64; 2]) -> f64 {
        let error = (actual[0] - expected[0]).hypot(actual[1] - expected[1]);
        if error.is_finite() { error } else { f64::INFINITY }
    }

    fn draw(core: &mut Canvas, id: u64, points: [[f64; 2]; 2]) {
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
        let mut check = Canvas::default();
        check.frame(1000.0, 800.0, 16_667);
        check.pan(-231.25, 77.5);
        check.zoom_at(500.0, 400.0, factor);
        let points = [[271.25, 583.75], [291.25, 573.75]];
        draw(&mut check, 1, points);
        let mut cache = std::collections::HashMap::new();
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

        let boundary_factor = 65000.0 / check.view.camera.zoom;
        check.zoom_at(500.0, 400.0, boundary_factor);
        *check.infinite_scene_mut() = Scene::default();
        let center = [620.0, 310.0];
        let anchor = check.view.camera.screen_to_canvas(center[0], center[1], 1000.0, 800.0);
        let coarse = [[580.0, 340.0], [600.0, 340.0]];
        draw(&mut check, 2, coarse);
        let mut cache = std::collections::HashMap::new();
        let frame = check.frame(1000.0, 800.0, 16_667);
        let mut error = stroke_error(&drawn(&frame.tiles, &mut cache), coarse);
        check.zoom_at(center[0], center[1], 1.02);
        error = error.max(distance(check.view.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
        let fine = [[650.0, 350.0], [670.0, 350.0]];
        draw(&mut check, 3, fine);
        let frame = check.frame(1000.0, 800.0, 16_667);
        let triangles = drawn(&frame.tiles, &mut cache);
        error = error.max(stroke_error(&triangles,
            coarse.map(|p| [center[0] + (p[0] - center[0]) * 1.02, center[1] + (p[1] - center[1]) * 1.02])));
        error = error.max(stroke_error(&triangles, fine));
        check.zoom_at(center[0], center[1], 1.0 / 1.02);
        error = error.max(distance(check.view.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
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
    use std::collections::HashMap;
    use canvas_editor::embeds::images::IntakeItem;
    use canvas_editor::{Clip, ClipContent, Selecting, ERASER_RADIUS_PX, ROTATE_HANDLE_PX};
    use canvas_model::coords::Camera;
    use canvas_model::embed::{EmbedPlace, MAX_EMBEDS};
    use canvas_model::stroke::{BrushKind, Stroke, StrokeStyle, PEN_WIDTH_PX};
    use crate::frames::Canvas;

    fn selection_canvas(with_ink: bool) -> Canvas {
        let mut core = Canvas::default();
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

    fn select_picture_and_ink(core: &mut Canvas) {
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
            let history = core.history.undo.len();
            for (right, count) in [(499.0, 0), (500.0, 1), (501.0, 1)] {
                core.clear_selection();
                if mode == SelectMode::Lasso {
                    selection_tests::lasso(&mut core, 460.0, 370.0, right, 430.0);
                } else {
                    selection_tests::gesture(&mut core, &[[460.0, 370.0], [right, 430.0]]);
                }
                assert_eq!(core.selection_count(), count);
            }
            assert_eq!(core.history.undo.len(), history);
        }
    }

    #[test]
    fn a_mixed_drag_lifts_the_sent_ink_tile_while_the_picture_frame_follows() {
        let mut core = selection_canvas(true);
        select_picture_and_ink(&mut core);
        let shown = core.frame(1000.0, 800.0, 0);
        let rect = shown.pinned_embeds[0].rect.clone();
        core.pointer_down(9, 500.0, 400.0, None, 0);
        core.pointer_move(9, 500.0, 430.0, None, 4_000);
        let frame = core.frame(1000.0, 800.0, 0);
        let selection = frame.selection.unwrap();
        assert!(selection.mesh.is_none() && selection.has_embed && selection.has_ink);
        assert_eq!(selection.lifted.unwrap().iter().map(|t| t.id).collect::<Vec<_>>(), [0]);
        assert!(frame.tiles.is_empty(), "the lifted ink leaves the committed tiles");
        let dragged = &frame.pinned_embeds[0].rect;
        assert_eq!((dragged[0], dragged[1] - 30.0, dragged[2], dragged[3]), (rect[0], rect[1], rect[2], rect[3]));
        core.pointer_up(9, 8_000);
        let dropped = core.frame(1000.0, 800.0, 0);
        assert!(dropped.tiles.iter().any(|t| t.id == 0 && t.changed_mesh.is_some()), "a drop resends the moved ink");
        let landed = &dropped.pinned_embeds[0].rect;
        assert!((landed[1] - rect[1] - 30.0).abs() < 0.01 && landed[0] == rect[0], "{landed:?} from {rect:?}");
    }

    #[test]
    fn the_bounds_sent_with_a_tile_hold_all_of_its_ink() {
        for (width, zoom) in [(0.5, 0.3), (3.0, 1.0), (40.0, 1.0), (40.0, 6.0), (8.0, 900.0)] {
            let mut core = Canvas::default();
            core.frame(1000.0, 800.0, 0);
            core.set_pen_style(0xFF00_0000, width);
            for (id, turn) in [(1, 0.4), (2, 1.3), (3, 2.8)] {
                let at = |i: i32| [300.0 + 60.0 * f64::from(i) * f64::cos(turn / 2.0), 400.0 + 90.0 * f64::sin(turn * f64::from(i))];
                core.pointer_down(id, at(0)[0], at(0)[1], Some(0.2), 0);
                for i in 1..8 {
                    core.pointer_move(id, at(i)[0], at(i)[1], Some(0.2 + 0.1 * i as f32), i as u64 * 8_000);
                }
                core.pointer_up(id, 80_000);
            }
            core.zoom_at(420.0, 430.0, zoom);
            let mut points = 0;
            for tile in core.frame(1000.0, 800.0, 0).tiles {
                let mesh = tile.changed_mesh.expect("a tile zoomed to is sent anew");
                for point in mesh.outline_points.chunks(2).chain(mesh.vertices.chunks(2)) {
                    points += 1;
                    let x = point[0] * tile.transform.scale + tile.transform.translate_x;
                    let y = point[1] * tile.transform.scale + tile.transform.translate_y;
                    let past = (tile.bounds[0] - x).max(tile.bounds[1] - y).max(x - tile.bounds[2]).max(y - tile.bounds[3]);
                    assert!(past < 0.5, "{past} px past the bounds, width {width}, zoom {zoom}");
                }
            }
            assert!(points > 0, "width {width}, zoom {zoom}");
        }
    }

    #[test]
    fn mixed_drag_resize_nudge_and_restyle_use_joint_history() {
        let mut core = selection_canvas(true);
        select_picture_and_ink(&mut core);
        let original_embed = core.infinite_scene().embeds[0].clone();
        let original_ink = crate::scene::ink(core.infinite_scene());
        let ink_bounds = |core: &Canvas| core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, core.interaction.select.strokes());
        let original_ink_bounds = ink_bounds(&core);
        let history = core.history.undo.len();
        let original_bounds = [468.0, 376.0, 532.0, 424.0];

        core.transform_selection([500.0, 400.0], 1.0, 0.5, [0.0; 2]);
        assert_eq!(core.history.undo.len(), history, "rotation refuses the whole mixed selection");
        assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);
        near_screen(core.selection_box().unwrap().0, original_bounds);
        let rotate = [500.0, original_bounds[1] - ROTATE_HANDLE_PX];
        core.start_select(9, rotate);
        assert!(matches!(core.interaction.select.gesture(), Some(Selecting::Lasso { .. })));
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
        core.start_pull(9, [550.0, 445.0], Corner::Shape);
        assert!(core.interaction().drag.is_none(), "ink with an image has no shape corner");
        near_screen(core.selection_box().unwrap().0, [489.0, 401.0, 553.0, 449.0]);
        selection_tests::pull(&mut core, Corner::Size, [-64.0, 48.0]);
        near_screen(ink_bounds(&core), std::array::from_fn(|i| {
            let anchor = [553.0, 401.0][i % 2];
            anchor + (nudged_ink[i] - anchor) * 2.0
        }));
        near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 553.0, 497.0]);
        core.resize_selection_step(10.0);
        near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 563.0, 504.5]);
        core.resize_selection_step(-10.0);
        near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 553.0, 497.0]);
        let moved_embed = core.infinite_scene().embeds[0].clone();
        let moved_ink = crate::scene::ink(core.infinite_scene());
        core.restyle_selection(false, Some(0xAA5500), Some(6.0), false);
        assert_ne!(crate::scene::ink(core.infinite_scene()), moved_ink);
        assert_eq!(core.infinite_scene().embeds[0], moved_embed);
        core.resize_selection_step(-200.0);
        near_screen(core.selection_box().unwrap().0, [425.0, 401.0, 429.0, 404.0]);
        assert_eq!(core.history.undo.len(), history + 7);
        core.undo();
        assert_eq!(core.infinite_scene().embeds[0], moved_embed);
        core.undo();
        assert_eq!(crate::scene::ink(core.infinite_scene()), moved_ink);
        for _ in 0..5 { core.undo(); }
        assert_eq!(core.infinite_scene().embeds[0], original_embed);
        assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);
    }

    #[test]
    fn mixed_clone_cut_delete_and_cross_canvas_paste_undo_together() {
        let mut core = selection_canvas(true);
        select_picture_and_ink(&mut core);
        let original_embed = core.infinite_scene().embeds[0].clone();
        let original_ink = crate::scene::ink(core.infinite_scene());
        let history = core.history.undo.len();
        core.clone_selection();
        assert_eq!(core.selection_count(), 2);
        assert_eq!(core.infinite_scene().embeds.len(), 2);
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 2);
        near_screen(core.selection_box().unwrap().0, [492.0, 400.0, 556.0, 448.0]);
        assert_eq!(core.document.assets.len(), 1, "clone shares the image asset");
        assert!(!core.can_paste());
        assert_eq!(core.history.undo.len(), history + 1);
        core.undo();
        assert_eq!(core.selection_count(), 0);
        assert_eq!(core.infinite_scene().embeds.as_slice(), std::slice::from_ref(&original_embed));
        assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);

        select_picture_and_ink(&mut core);
        assert!(core.copy_selection());
        assert_eq!(core.history.undo.len(), history);
        assert_eq!(core.clipboard.len(), 2);
        core.cut_selection();
        assert_eq!(core.history.undo.len(), history + 1);
        assert!(core.infinite_scene().embeds.is_empty());
        assert!(crate::scene::ink(core.infinite_scene()).is_empty());
        core.undo();
        assert_eq!(core.infinite_scene().embeds, [original_embed]);
        assert_eq!(crate::scene::ink(core.infinite_scene()), original_ink);
        assert!(!core.copy_selection());
        assert!(core.can_paste());

        select_picture_and_ink(&mut core);
        core.copy_selection();
        let destination = Canvas::default().save_document(&[2; 16]).unwrap();
        core.open_document(&destination).unwrap();
        core.frame(1000.0, 800.0, 0);
        assert!(core.document.assets.is_empty(), "the source asset table was destroyed");
        core.paste(200.0, 300.0);
        assert_eq!(core.selection_count(), 2);
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1);
        assert_eq!(core.infinite_scene().embeds.len(), 1);
        let pasted = core.infinite_scene().embeds[0].clone();
        let frame = core.frame(1000.0, 800.0, 0);
        assert!(frame.floating_embeds.is_empty());
        assert_eq!(frame.pinned_embeds[0].rect, [200.0, 300.0, 64.0, 48.0]);
        let Clip::Embed { content: ClipContent::Image(Some(item)), .. } = &core.clipboard[0] else { panic!("image clipboard"); };
        assert!(std::sync::Arc::ptr_eq(&core.document.assets[0].bytes, &item.bytes));
        assert_eq!(core.history.undo.len(), 1);
        core.delete_selection();
        assert_eq!(core.history.undo.len(), 2);
        assert!(core.infinite_scene().embeds.is_empty());
        assert!(crate::scene::ink(core.infinite_scene()).is_empty());
        core.undo();
        assert_eq!(core.infinite_scene().embeds, [pasted]);
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1);
        core.undo();
        assert!(core.infinite_scene().embeds.is_empty());
        assert!(crate::scene::ink(core.infinite_scene()).is_empty());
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
        assert!(core.pin_embed(1, rect, None));
        core.clear_selection();
        select_picture_and_ink(&mut core);
        let history = core.history.undo.len();
        let original = crate::scene::ink(core.infinite_scene());
        core.clone_selection();
        assert_eq!(core.history.undo.len(), history);
        assert_eq!(core.selection_count(), 2);
        assert_eq!(crate::scene::ink(core.infinite_scene()), original);
        assert_eq!(core.infinite_scene().embeds.len(), 1);
        assert_eq!(core.clone_embed(2), None);
    }

    #[test]
    fn floating_clone_and_delete_preserve_mode_and_geometry_through_undo() {
        let mut core = selection_canvas(false);
        assert!(core.float_embed(1));
        let original = core.document.floating_embeds[0].clone();
        let history = core.history.undo.len();
        let copy = core.clone_embed(1).unwrap();
        assert_ne!(copy, original.id);
        assert_eq!(core.document.floating_embeds[0], original);
        assert_eq!(core.document.floating_embeds[1].place,
            EmbedPlace::Floating { rect: [492.0, 400.0, 64.0, 48.0], window: 340.0, state: FloatingState::Open });
        assert_eq!(core.history.undo.len(), history + 1);
        assert!(core.set_floating_embed_state(copy, FloatingState::Minimized));
        let removed = core.document.floating_embeds[1].clone();
        assert!(core.delete_embed(copy));
        assert_eq!(core.history.undo.len(), history + 2);
        core.undo();
        assert_eq!(core.document.floating_embeds[1], removed);
        core.undo();
        assert_eq!(core.document.floating_embeds, [original]);
        core.redo();
        assert_eq!(core.document.floating_embeds[1].id, copy);
        assert_eq!(core.document.assets.len(), 1);
    }

    #[test]
    fn the_mark_moves_with_the_ink_and_changes_with_the_canvas() {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 0);
        selection_tests::gesture(&mut core, &[[480.0, 400.0], [520.0, 400.0]]);
        let parts = |frame: FrameOut| (frame.mark.unwrap(), frame.tiles[0].transform);
        let (mark, tile) = parts(core.frame(1000.0, 800.0, 0));
        for (factor, dx) in [(1.0, 37.5), (3.0, -30.0), (0.2, 4.0), (40.0, 0.0), (0.5, 80.0)] {
            core.pan(dx, dx / 2.0);
            core.zoom_at(500.0, 400.0, factor);
            let (now, moved) = parts(core.frame(1000.0, 800.0, 0));
            assert_eq!(now.id, mark.id);
            let scale = now.scale / mark.scale;
            let place = [now.x + (f64::from(tile.translate_x) - mark.x) * scale, now.y + (f64::from(tile.translate_y) - mark.y) * scale];
            assert!((place[0] - f64::from(moved.translate_x)).abs() < 1.0 / 64.0, "{place:?} != {moved:?}");
            assert!((place[1] - f64::from(moved.translate_y)).abs() < 1.0 / 64.0, "{place:?} != {moved:?}");
            assert!((f64::from(tile.scale) * scale / f64::from(moved.scale) - 1.0).abs() < 1e-6);
        }
        core.zoom_at(500.0, 400.0, 1e15);
        let deep = core.frame(1000.0, 800.0, 0).mark.unwrap();
        assert!(deep.id != mark.id && deep.scale < 1e9 && deep.x.abs() < 1e9);
        core.load_scene(1, 1);
        assert_ne!(core.frame(1000.0, 800.0, 0).mark.unwrap().id, deep.id);
    }

    #[test]
    fn inverse_navigation_preserves_crossing_strokes_at_all_checkpoints() {
        let mut core = Canvas::default();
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
                let anchor = core.view.camera.screen_to_canvas(x, y, width, height);
                for _ in 0..count { core.zoom_at(x, y, step); }
                let at_depth = core.view.camera.canvas_to_screen(&anchor, width, height);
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
        let mut core = Canvas::default();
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
        let mut core = Canvas::default();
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
        let mut core = Canvas::default();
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
        let live = session();
        let live_frames = frames();
        let camera = live.view.camera.clone();
        let viewport = live.view.viewport;
        let prediction = live.tools.prediction;
        let active = live.interaction.pen.stroke().map(|(id, stroke)| (*id, stroke.anchor.clone(), stroke.points().to_vec()));
        let vertices = live_frames.active_mesh.vertices.clone();
        let indices = live_frames.active_mesh.indices.clone();
        assert_eq!(deep_zoom_checks().len(), 9);
        assert_eq!(live.view.camera.pos, camera.pos);
        assert_eq!(live.view.camera.view_level, camera.view_level);
        assert_eq!(live.view.camera.zoom, camera.zoom);
        assert_eq!(live.view.viewport, viewport);
        assert_eq!(live.tools.prediction, prediction);
        assert_eq!(live.interaction.pen.stroke().map(|(id, stroke)| (*id, stroke.anchor.clone(), stroke.points().to_vec())), active);
        assert_eq!(live_frames.active_mesh.vertices, vertices);
        assert_eq!(live_frames.active_mesh.indices, indices);
    }

    #[test]
    fn increasing_deep_stroke_counts_produce_no_drawing_work_at_one_x() {
        for factor in [1e50, 1e100] {
            for count in [1, 100, 10_000] {
                let mut core = Canvas::default();
                let mut camera = Camera::default();
                camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
                for i in 0..count {
                    let anchor = camera.screen_to_canvas(100.0 + (i % 500) as f64, 300.0, 1000.0, 800.0)
                        .at_level(camera.view_level);
                    let mut stroke = Stroke::new(anchor, (f64::from(PEN_WIDTH_PX) / camera.zoom) as f32, camera.zoom);
                    stroke.push(0.0, 0.0, None, 0);
                    stroke.push((20.0 / camera.zoom) as f32, 0.0, None, 10_000);
                    core.infinite_scene_mut().add(stroke);
                }
                core.publish();
                core.view.camera = camera.clone();
                let tiles = core.frame(1000.0, 800.0, 0).tiles;
                assert!(!tiles.is_empty(), "{count} strokes at {factor}x must first be drawable");
                core.view.camera.zoom_at(500.0, 400.0, 1.0 / factor, 1000.0, 800.0);
                for _ in 0..2 {
                    let tiles = core.frame(1000.0, 800.0, 0).tiles;
                    assert!(tiles.is_empty(), "{count} hidden strokes from {factor}x returned drawing work at 1x");
                }
            }
        }
    }

    #[test]
    fn synchronous_api_keeps_samples_and_finishes_on_background() {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.pointer_down(1, 500.0, 400.0, None, 0);
        core.pointer_down(2, 900.0, 700.0, None, 1);
        core.pointer_move(2, 900.0, 700.0, None, 2);
        for i in 1..1000 { core.pointer_move(1, 500.0 + i as f64 / 10.0, 400.0, Some(0.5), i * 100); }
        core.set_prediction(true);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(frame.active_mesh.indices.len(), 1000 * 6 + 54);
        assert_eq!(core.interaction.pen.stroke().unwrap().1.points().len(), 1000);
        core.pointer_up(2, 100_000);
        assert!(core.interaction.pen.stroke().is_some());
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
            let mut core = Canvas::default();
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
        frame(1000.0, 800.0, 16_667, None);
        set_prediction(false);
        pointer_down(1, 500.0, 400.0, None, 0);
        pointer_move(1, 520.0, 400.0, None, 10_000);
        pointer_up(1, 20_000);
        pan(1.0, 2.0);
        zoom_at(500.0, 400.0, 2.0);
        assert_eq!(frame(1000.0, 800.0, 16_667, None).tiles.len(), 1);
        finish_stroke();
    }

    #[test]
    fn active_stroke_is_culled_after_zooming_out() {
        let mut core = Canvas::default();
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
        let mut core = Canvas::default();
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
            assert_eq!(core.interaction.pen.stroke().unwrap().1.points().len(), 31);
        }
        core.set_prediction(false);
        assert_eq!(core.frame(1000.0, 800.0, 8_333).active_tip.unwrap().x, 520.0);
    }

    fn draw(core: &mut Canvas, id: u64, points: &[[f64; 2]], pressure: Option<f32>) {
        core.pointer_down(id, points[0][0], points[0][1], pressure, 0);
        for (i, p) in points.iter().enumerate().skip(1) {
            core.pointer_move(id, p[0], p[1], pressure, i as u64 * 4_000);
        }
        core.pointer_up(id, points.len() as u64 * 4_000);
    }

    fn committed(core: &Canvas) -> Vec<(usize, [f32; 2], Vec<canvas_model::stroke::Point>, StrokeStyle)> {
        crate::scene::ink(core.infinite_scene())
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
        let mut core = Canvas::default();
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
            let mut core = Canvas::default();
            core.frame(1000.0, 800.0, 16_667);
            core.set_smoothing(strength);
            let input = noisy_line(7);
            draw(&mut core, 1, &input, None);
            let points = &committed(&core)[0].2;
            let start = core.view.camera.canvas_to_screen(&core.view.camera.screen_to_canvas(input[0][0], input[0][1], 1000.0, 800.0), 1000.0, 800.0);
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
            let mut core = Canvas::default();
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
                let mut core = Canvas::default();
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
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.5);
        let input = noisy_line(5);
        core.pointer_down(1, input[0][0], input[0][1], None, 0);
        for (i, p) in input.iter().enumerate().skip(1) { core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000); }
        let live = core.interaction.pen.stroke().unwrap().1.points().to_vec();
        core.pointer_up(1, 1_000_000);
        assert_eq!(committed(&core)[0].2, live);
    }

    fn crossing(core: &mut Canvas) {
        core.frame(1000.0, 800.0, 16_667);
        draw(core, 1, &[[300.0, 400.0], [500.0, 400.0], [700.0, 400.0]], None);
        draw(core, 2, &[[500.0, 300.0], [500.0, 500.0]], None);
        draw(core, 3, &[[300.0, 600.0], [700.0, 600.0]], None);
    }

    #[test]
    fn partial_erase_splits_in_place_and_keeps_the_rest_untouched() {
        let mut core = Canvas::default();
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
        let mut core = Canvas::default();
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
        let mut core = Canvas::default();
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
        assert_eq!((core.history.undo.len(), core.history.redo.len()), (2, 1));
        core.set_tool(Tool::Draw);
        core.pointer_down(6, 10.0, 10.0, None, 0);
        core.cancel_stroke();
        assert_eq!((core.history.undo.len(), core.history.redo.len()), (2, 1));
        core.redo();
        assert_eq!(committed(&core).len(), 3);
        core.undo();
        draw(&mut core, 7, &[[100.0, 700.0], [200.0, 700.0]], None);
        assert!(core.history.redo.is_empty(), "a new edit clears redo");
        assert!(!core.can_redo());
    }

    #[test]
    fn a_cancelled_erase_resends_the_restored_tile_under_a_newer_revision() {
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 0);
        draw(&mut core, 1, &[[450.0, 400.0], [550.0, 400.0]], None);
        let full = core.frame(1000.0, 800.0, 0).tiles[0].changed_mesh.as_ref().unwrap().indices.len();
        let before = core.snapshot();
        core.set_tool(Tool::EraseStroke);
        core.pointer_down(2, 500.0, 400.0, None, 0);
        assert!(core.frame(1000.0, 800.0, 0).tiles.is_empty(), "the held erase hides the stroke");
        assert!(std::sync::Arc::ptr_eq(&core.snapshot(), &before), "committed reads stay put while the erase is held");
        let erased = core.live_snapshot().scene.tiles()[0].revision;
        core.cancel_stroke();
        let restored = core.frame(1000.0, 800.0, 0);
        assert_eq!(restored.tiles[0].changed_mesh.as_ref().unwrap().indices.len(), full);
        assert!(core.snapshot().scene.tiles()[0].revision > erased);
        assert_eq!(committed(&core), crate::scene::ink(&before.scene));
        assert_eq!(core.history.undo.len(), 1, "the cancel adds no undo step");
    }

    #[test]
    fn thirty_mixed_edits_undo_and_redo_to_every_state() {
        let mut core = Canvas::default();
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
                let edits = core.history.undo.len();
                draw(&mut core, edit, &path, pressure);
                if core.history.undo.len() > edits { break; }
            }
            states.push(committed(&core));
            if edit % 7 == 3 { core.pan(15.0, -9.0); core.zoom_at(400.0, 300.0, 1.5); core.zoom_at(400.0, 300.0, 1.0 / 1.5); core.pan(-15.0, 9.0); }
        }
        assert_eq!(core.history.undo.len(), 30);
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
            let mut core = Canvas::default();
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
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        draw(&mut core, 1, &[[500.0, 400.0], [510.0, 400.0]], None);
        core.zoom_at(500.0, 400.0, 1e-3);
        core.set_tool(Tool::EraseStroke);
        draw(&mut core, 2, &[[499.0, 400.0], [501.0, 400.0]], None);
        assert_eq!(committed(&core).len(), 1);
        assert!(core.history.undo.len() == 1);
    }

    #[test]
    fn loading_a_scene_starts_a_blank_history() {
        let mut core = Canvas::default();
        crossing(&mut core);
        core.undo();
        core.load_scene(0, 0);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.tiles.is_empty() && !core.can_undo() && !core.can_redo());
    }

    #[test]
    fn a_saved_canvas_reopens_with_the_same_ink_order_and_view() {
        let id = [7_u8; 16];
        let mut core = Canvas::default();
        crossing(&mut core);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 4, &[[400.0, 380.0], [400.0, 420.0]], None);
        core.undo();
        core.redo();
        core.pan(-123.5, 77.25);
        core.zoom_at(500.0, 400.0, 1.5);
        let before = committed(&core);
        let camera = core.view.camera.clone();
        let bytes = core.save_document(&id).unwrap();
        let mut resumed = Canvas::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(resumed.view.camera, camera);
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
            let mut core = Canvas::default();
            core.frame(1000.0, 800.0, 16_667);
            core.zoom_at(500.0, 400.0, factor);
            draw(&mut core, 1, &[[620.0, 310.0], [640.0, 330.0]], None);
            core.pan(20.0, -30.0);
            draw(&mut core, 2, &[[20_000.0, -40_000.0], [20_020.0, -40_020.0]], None);
            let before = committed(&core);
            let bytes = core.save_document(&id).unwrap();
            let mut resumed = Canvas::default();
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
        let mut core = Canvas::default();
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

        let mut reopened = Canvas::default();
        reopened.set_pen_style(0xFF1E_64E8, 3.0);
        reopened.open_document(&core.save_document(&[4_u8; 16]).unwrap()).unwrap();
        assert_eq!(committed(&reopened), ink);
        assert_eq!(reopened.tools.pen, (0xFF1E_64E8, 3.0), "opening a canvas keeps the chosen pen");
        reopened.undo();
        assert_eq!(committed(&reopened), ink, "a reopened canvas has no history");

        core.undo();
        assert_eq!(committed(&core), ink[..1]);
        core.redo();
        assert_eq!(committed(&core), ink);
        core.set_pen_style(0xFF00_0000, f32::NAN);
        assert_eq!(core.tools.pen, (0xFFD9_3025, 8.0));
        core.set_pen_style(0xFF00_0000, 0.1);
        assert_eq!(core.tools.pen, (0xFF00_0000, 1.0));
    }

    #[test]
    fn a_full_tile_round_trips_and_keeps_filling_the_next_tile() {
        let id = [2_u8; 16];
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        for index in 0..513 {
            let x = 100.0 + index as f64 * 0.1;
            draw(&mut core, index + 1, &[[x, 300.0], [x + 1.0, 300.0]], None);
        }
        let before = committed(&core);
        assert_eq!(before.iter().filter(|(tile, ..)| *tile == 0).count(), 512);
        assert_eq!(before.last().unwrap().0, 1);
        let bytes = core.save_document(&id).unwrap();
        let mut resumed = Canvas::default();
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
        let mut core = Canvas::default();
        core.load_scene(42, 100_000);
        core.pan(17.5, -21.25);
        let camera = core.view.camera.clone();
        let bytes = core.save_document(&id).unwrap();
        assert!(bytes.len() > 1_000_000, "{}", bytes.len());
        let mut resumed = Canvas::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        assert_eq!(resumed.view.camera, camera);
        assert_eq!(committed(&resumed), committed(&core));
    }

    #[test]
    fn a_save_during_a_held_or_cancelled_erase_restores_the_pre_gesture_ink() {
        let id = [4_u8; 16];
        for cancelled in [false, true] {
            let mut core = Canvas::default();
            crossing(&mut core);
            let before = committed(&core);
            core.set_tool(Tool::ErasePart);
            core.pointer_down(4, 400.0, 380.0, None, 0);
            for i in 0..20 {
                core.pointer_move(4, 400.0 + i as f64 * 16.0, 420.0, None, i * 100);
            }
            assert!(!core.interaction.eraser.changes().is_empty(), "the live gesture has erased ink");
            let bytes = core.save_document(&id).unwrap();
            if cancelled {
                core.cancel_stroke();
                assert_eq!(committed(&core), before, "the cancel restores the ink");
            }
            let mut resumed = Canvas::default();
            assert_eq!(resumed.open_document(&bytes).unwrap(), id);
            resumed.frame(1000.0, 800.0, 16_667);
            assert_eq!(committed(&resumed), before,
                "the file saved mid-gesture reopens with the pre-gesture ink");
        }
    }

    #[test]
    fn a_save_after_a_completed_erase_persists_the_erased_ink() {
        let id = [8_u8; 16];
        let mut core = Canvas::default();
        crossing(&mut core);
        core.set_tool(Tool::EraseStroke);
        core.pointer_down(4, 500.0, 350.0, None, 0);
        core.pointer_move(4, 500.0, 360.0, None, 10_000);
        core.pointer_up(4, 20_000);
        assert!(!core.interaction.eraser.is_erasing() && core.can_undo());
        let erased = committed(&core);
        let bytes = core.save_document(&id).unwrap();
        core.cancel_stroke();
        let mut resumed = Canvas::default();
        resumed.open_document(&bytes).unwrap();
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(committed(&resumed), erased, "the completed erase is in the reopened canvas");
        assert!(!resumed.can_undo() && !resumed.can_redo(), "history starts blank after a reopen");
    }

    #[test]
    fn an_unreadable_file_is_rejected_and_leaves_the_canvas_untouched() {
        let mut core = Canvas::default();
        crossing(&mut core);
        let before = committed(&core);
        let camera = core.view.camera.clone();
        for bytes in [&b""[..], b"CNVL", b"XXXX00000000000000000000000"] {
            assert!(core.open_document(bytes).is_err(), "{bytes:?}");
        }
        assert_eq!(committed(&core), before);
        assert_eq!(core.view.camera, camera);
        assert!(core.can_undo());
    }

    #[test]
    fn home_returns_from_ten_views_without_touching_history() {
        let mut core = Canvas::default();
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
        let origin = canvas_model::coords::CanvasPos::default();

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
            assert_eq!(core.view.camera, Camera::default(), "view {idx}");
            assert_eq!(core.zoom_readout(), "1×");
            let center = core.view.camera.canvas_to_screen(&origin, w, h);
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
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        draw(&mut core, 1, &[[100.0, 100.0], [200.0, 200.0]], None);
        let bytes = core.save_document(&[7_u8; 16]).unwrap();

        for idx in 0..bytes.len() {
            for value in [0x00_u8, 0x01, 0x02, 0x7F, 0x80, 0xFF] {
                let mut mutated = bytes.clone();
                mutated[idx] = value;
                let mut reader_core = Canvas::default();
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
        let mut core = Canvas::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.5);
        let input = noisy_line(5);
        core.pointer_down(1, input[0][0], input[0][1], None, 0);
        for (i, p) in input.iter().enumerate().skip(1) {
            core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000);
        }
        let live_points = core.interaction.pen.stroke().unwrap().1.points().to_vec();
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
    use std::collections::HashSet;
    use canvas_editor::navigation::MAX_VIEW_HISTORY;
    use canvas_editor::{Selecting, ROTATE_HANDLE_PX};
    use canvas_model::coords::Camera;
    use canvas_model::stroke::{BrushKind, StrokeStyle};
    use crate::frames::Canvas;

    pub(super) const W: f64 = 1000.0;
    pub(super) const H: f64 = 800.0;

    pub(super) fn gesture(core: &mut Canvas, points: &[[f64; 2]]) {
        core.pointer_down(9, points[0][0], points[0][1], None, 0);
        for (i, p) in points.iter().enumerate().skip(1) { core.pointer_move(9, p[0], p[1], None, i as u64 * 4_000); }
        core.pointer_up(9, points.len() as u64 * 4_000);
    }

    fn three_lines() -> Canvas {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        for y in [300.0, 400.0, 500.0] { gesture(&mut core, &[[400.0, y], [500.0, y], [600.0, y]]); }
        core.set_tool(Tool::Select);
        core
    }

    pub(super) fn lasso(core: &mut Canvas, l: f64, t: f64, r: f64, b: f64) {
        gesture(core, &[[l, t], [r, t], [r, b], [l, b], [l, t + 1.0]]);
    }

    fn bounds(core: &Canvas) -> [f64; 4] {
        core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, core.interaction.select.strokes())
    }

    fn near(a: [f64; 4], b: [f64; 4]) {
        assert!(a.iter().zip(b).all(|(a, b)| (a - b).abs() < 0.01), "{a:?} != {b:?}");
    }

    #[test]
    fn a_frame_says_where_dragged_ink_came_to_rest_until_the_ink_changes() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let rested = |core: &mut Canvas| core.frame(W, H, 0).rested.map(|r| {
            assert_eq!([r.xx, r.xy, r.yx, r.yy], [1.0, 0.0, 0.0, 1.0]);
            (r.x, r.y)
        });
        let grab = |core: &mut Canvas, id: u64, at: [f64; 2], to: [f64; 2]| {
            core.pointer_down(id, at[0], at[1], None, 0);
            core.pointer_move(id, to[0], to[1], None, 0);
        };
        assert_eq!(rested(&mut core), None);
        let [left, top, right, bottom] = bounds(&core);
        let home = ((left + right) / 2.0, (top + bottom) / 2.0);

        grab(&mut core, 50, [500.0, 400.0], [530.0, 440.0]);
        assert_eq!(rested(&mut core), None, "nothing rests while it moves");
        core.cancel_stroke();
        assert_eq!(rested(&mut core), Some(home), "a cancelled drag rests where it began");

        grab(&mut core, 51, [500.0, 400.0], [530.0, 440.0]);
        let carried = Some((home.0 + 30.0, home.1 + 40.0));
        assert_eq!(rested(&mut core), carried, "the same ink grabbed again carries its old image along");
        core.pointer_up(51, 0);
        let dropped = Some((home.0 + 30.0, home.1 + 40.0));
        assert_eq!(rested(&mut core), dropped);
        assert_eq!(rested(&mut core), dropped, "it holds for every frame until the ink changes");
        core.undo();
        assert_eq!(rested(&mut core), None, "undo puts the ink elsewhere");

        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        gesture(&mut core, &[[500.0, 400.0], [500.0, 400.0]]);
        assert_eq!(rested(&mut core), Some(home), "a click on the selection moves nothing");
        core.nudge_selection(5.0, 0.0);
        assert_eq!(rested(&mut core), None, "a later edit ends it");

        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        gesture(&mut core, &[[500.0, 400.0], [500.0, 400.0]]);
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        assert!(rested(&mut core).is_some(), "picking ink moves nothing");
        grab(&mut core, 52, [500.0, 400.0], [530.0, 440.0]);
        assert_eq!(rested(&mut core), None, "a new selection has no image yet");
    }

    #[test]
    fn a_frame_sent_to_the_painter_has_outlines_and_only_the_triangles_it_needs() {
        let mut core = three_lines();
        core.frames.invalidate_tiles(&FrameRead::for_frame(&mut core.session, W, H));
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        core.pointer_down(60, 500.0, 400.0, None, 0);
        let mut frame = core.frame(W, H, 0);
        let outlines = |frame: &FrameOut| {
            let floating = frame.selection.as_ref().unwrap().mesh.as_ref().unwrap();
            let tile = frame.tiles[0].changed_mesh.as_ref().unwrap();
            [floating, tile].map(|mesh| (mesh.outline_points.clone(), mesh.outline_counts.clone()))
        };
        let before = outlines(&frame);
        assert!(before.iter().all(|(points, counts)| !points.is_empty() && !counts.is_empty()));

        let mut painted = three_lines();
        painted.frames = Frames::for_painter();
        lasso(&mut painted, 380.0, 380.0, 620.0, 420.0);
        painted.pointer_down(60, 500.0, 400.0, None, 0);
        let painted = painted.frame(W, H, 0);
        assert_eq!(outlines(&painted), before);
        assert!(painted.tiles[0].changed_mesh.as_ref().unwrap().vertices.is_empty(), "no triangles are built for the painter");
        assert!(painted.selection.unwrap().mesh.unwrap().vertices.is_empty());

        frame.keep_outlines_only();
        assert_eq!(outlines(&frame), before);
        assert!(frame.tiles[0].changed_mesh.as_ref().unwrap().indices.is_empty());
        assert!(frame.selection.unwrap().mesh.unwrap().vertices.is_empty());

        let mut core = three_lines();
        core.frames.invalidate_tiles(&FrameRead::for_frame(&mut core.session, W, H));
        let mut bare = core.frame(W, H, 0);
        bare.tiles[0].changed_styles.as_mut().unwrap()[0].outline_count = 0;
        bare.keep_outlines_only();
        assert!(!bare.tiles[0].changed_mesh.as_ref().unwrap().indices.is_empty(), "ink without outlines keeps its triangles");
    }

    #[test]
    fn the_view_revision_changes_only_with_the_camera_or_the_viewport() {
        let mut core = three_lines();
        let first = core.frame(W, H, 0).view_revision;
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        gesture(&mut core, &[[500.0, 400.0], [500.0, 500.0]]);
        assert_eq!(core.frame(W, H, 0).view_revision, first);
        core.pan(10.0, 0.0);
        let panned = core.frame(W, H, 0).view_revision;
        assert_ne!(panned, first);
        assert_ne!(core.frame(W + 1.0, H, 0).view_revision, panned);
    }

    #[test]
    fn lasso_picks_one_line_and_a_drag_moves_it_as_one_undo_step() {
        let mut core = three_lines();
        let before = crate::scene::ink(core.infinite_scene());
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        assert_eq!(core.selection_count(), 1);
        let old = bounds(&core);
        gesture(&mut core, &[[500.0, 400.0], [500.0, 500.0], [500.0, 600.0]]);
        near(bounds(&core), [old[0], old[1] + 200.0, old[2], old[3] + 200.0]);
        let moved = crate::scene::ink(core.infinite_scene());
        assert_eq!(core.history.undo.len(), 4, "three lines and one move");
        core.undo();
        assert_eq!(core.selection_count(), 0, "undo clears the selection");
        assert_eq!(crate::scene::ink(core.infinite_scene()), before);
        core.redo();
        assert_eq!(crate::scene::ink(core.infinite_scene()), moved);
        let bytes = core.save_document(&[1; 16]).unwrap();
        let mut reopened = Canvas::default();
        reopened.open_document(&bytes).unwrap();
        assert_eq!(crate::scene::ink(reopened.infinite_scene()), moved);
    }

    #[test]
    fn saving_mid_drag_writes_the_document_as_it_was_before_the_drag() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let [(tile, _)] = core.interaction.select.strokes()[..] else { panic!("one line is selected") };
        let drawn = |frame: &FrameOut| frame.tiles.iter().find(|t| t.id == tile as u64)
            .map(|t| t.changed_mesh.as_ref().map(|mesh| mesh.indices.len()));
        let full = drawn(&core.frame(W, H, 0)).flatten().expect("the tile is sent");
        let before = core.save_document(&[1; 16]).unwrap();
        core.pointer_down(9, 500.0, 400.0, None, 0);
        core.pointer_move(9, 540.0, 450.0, None, 4_000);
        let frame = core.frame(W, H, 0);
        assert!(frame.selection.as_ref().unwrap().mesh.is_some(), "the dragged line follows the pointer");
        assert!(drawn(&frame).is_none_or(|sent| sent.is_some_and(|shown| shown < full)),
            "the tile is drawn again without the dragged line");
        assert_eq!(core.save_document(&[1; 16]).unwrap(), before, "a save mid-drag writes the document before the drag");
        core.pointer_up(9, 8_000);
        assert_ne!(core.save_document(&[1; 16]).unwrap(), before, "the drop is the edit");
    }

    #[test]
    fn rectangle_tap_and_delete() {
        let mut core = three_lines();
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[380.0, 280.0], [500.0, 350.0], [620.0, 420.0]]);
        assert_eq!(core.selection_count(), 2);
        let before = crate::scene::ink(core.infinite_scene());
        core.delete_selection();
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1);
        assert_eq!(core.selection_count(), 0);
        core.undo();
        assert_eq!(crate::scene::ink(core.infinite_scene()), before);
        gesture(&mut core, &[[450.0, 502.0]]);
        assert_eq!(core.selection_count(), 1);
        near(bounds(&core), [398.5, 498.5, 601.5, 501.5]);
        gesture(&mut core, &[[450.0, 700.0]]);
        assert_eq!(core.selection_count(), 0, "a tap on empty canvas clears");
        lasso(&mut core, 700.0, 100.0, 900.0, 200.0);
        assert_eq!(core.selection_count(), 0);
        assert_eq!(core.history.undo.len(), 3, "selecting adds no undo step");
    }

    #[test]
    fn a_save_during_a_drag_keeps_the_ink_where_it_was() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let before = crate::scene::ink(core.infinite_scene());
        core.pointer_down(9, 500.0, 400.0, None, 0);
        core.pointer_move(9, 500.0, 650.0, None, 4_000);
        let frame = core.frame(W, H, 0);
        let selection = frame.selection.unwrap();
        assert!(selection.mesh.is_some_and(|m| !m.indices.is_empty()), "the first drag frame sends the strokes");
        assert_eq!(selection.moved, [0.0, 250.0]);
        assert!(core.frame(W, H, 0).selection.unwrap().mesh.is_none(), "and only once");
        let bytes = core.save_document(&[1; 16]).unwrap();
        let mut saved = Canvas::default();
        saved.open_document(&bytes).unwrap();
        assert_eq!(crate::scene::ink(saved.infinite_scene()), before);
        core.cancel_stroke();
        assert_eq!(crate::scene::ink(core.infinite_scene()), before);
        assert_eq!(core.infinite_scene().tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 3);
    }

    #[test]
    fn strokes_from_far_apart_zoom_levels_move_together() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e6);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e-6);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 520.0);
        assert_eq!(core.selection_count(), 2, "the stroke too small to see is still selected");
        let tiny = vec![*core.interaction.select.strokes().iter().max().unwrap()];
        let before = core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, &tiny);
        gesture(&mut core, &[[500.0, 400.0], [600.0, 400.0]]);
        let after = core.infinite_scene().screen_bounds(&core.view.camera, core.view.viewport, &tiny);
        near(after, [before[0] + 100.0, before[1], before[2] + 100.0, before[3]]);
    }

    #[test]
    fn the_size_corner_doubles_size_and_width_and_the_rotate_handle_turns_it() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        let old = bounds(&core);
        pull(&mut core, Corner::Size, [old[0] - old[2], old[3] - old[1]]);
        let new = bounds(&core);
        near(new, [2.0 * old[0] - old[2], old[1], old[2], 2.0 * old[3] - old[1]]);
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

    pub(crate) fn pull(core: &mut Canvas, corner: Corner, by: [f64; 2]) {
        hold(core, corner, by);
        core.pointer_up(77, 0);
    }

    fn hold(core: &mut Canvas, corner: Corner, by: [f64; 2]) {
        let (b, _) = core.selection_box().unwrap();
        let at = [if corner == Corner::Shape { b[2] - 17.0 } else { b[0] + 11.0 }, b[3] - 9.0];
        core.start_pull(77, at, corner);
        core.pointer_move(77, at[0] + by[0] / 2.0, at[1] + by[1] / 2.0, None, 0);
        core.frame(W, H, 0);
        core.pointer_move(77, at[0] + by[0], at[1] + by[1], None, 0);
    }

    fn hook(tool: Tool) -> Canvas {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        core.set_tool(tool);
        gesture(&mut core, &[[400.0, 300.0], [400.0, 340.0], [400.0, 380.0], [460.0, 380.0], [520.0, 380.0]]);
        gesture(&mut core, &[[430.0, 310.0], [500.0, 340.0]]);
        core.set_tool(Tool::Select);
        lasso(&mut core, 340.0, 240.0, 580.0, 440.0);
        assert_eq!(core.selection_count(), 2);
        core
    }

    fn first_point(core: &Canvas) -> [f64; 2] {
        let selection = core.interaction.select.strokes();
        let start = core.infinite_scene().screen_strokes(&core.view.camera, [W, H], &selection[..1], [0.0; 2])[0].points[0];
        [f64::from(start.x), f64::from(start.y)]
    }

    #[test]
    fn the_shape_corner_sets_width_and_height_apart_and_flips_past_the_far_edges() {
        for tool in [Tool::Draw, Tool::Highlight] {
            for by in [[60.0, -30.0], [-40.0, 90.0], [-300.0, 0.0], [0.0, -250.0], [-300.0, -250.0]] {
                let mut core = hook(tool);
                let before = crate::scene::ink(core.infinite_scene());
                let old = bounds(&core);
                let steps = core.history.undo.len();
                pull(&mut core, Corner::Shape, by);
                let far = [old[2] + by[0], old[3] + by[1]];
                near(bounds(&core), [old[0].min(far[0]), old[1].min(far[1]), old[0].max(far[0]), old[1].max(far[1])]);
                let start = first_point(&core);
                let [left, top, right, bottom] = bounds(&core);
                assert_eq!(start[0] < (left + right) / 2.0, far[0] > old[0], "{by:?} mirrors left and right: {start:?}");
                assert_eq!(start[1] < (top + bottom) / 2.0, far[1] > old[1], "{by:?} mirrors up and down: {start:?}");
                assert_eq!(core.history.undo.len(), steps + 1);
                let after = crate::scene::ink(core.infinite_scene());
                core.undo();
                assert_eq!(crate::scene::ink(core.infinite_scene()), before);
                core.redo();
                assert_eq!(crate::scene::ink(core.infinite_scene()), after);
            }
        }
    }

    #[test]
    fn the_shape_corner_never_makes_ink_vanish_and_keeps_the_side_the_pointer_is_on() {
        for (past, left_of_the_edge) in [(1.0, false), (-1.0, true)] {
            let mut core = hook(Tool::Draw);
            let old = bounds(&core);
            pull(&mut core, Corner::Shape, [old[0] - old[2] + past, old[1] - old[3] + past]);
            let new = bounds(&core);
            for axis in [0, 1] {
                assert!((new[axis + 2] - new[axis] - 7.0).abs() < 0.1, "a pen of 3 and 4 more: {new:?}");
                let edge = if left_of_the_edge { new[axis + 2] } else { new[axis] };
                assert!((edge - old[axis]).abs() < 0.1, "{new:?} from {old:?}");
            }
        }
    }

    #[test]
    fn a_straight_line_only_grows_along_itself() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let old = bounds(&core);
        pull(&mut core, Corner::Shape, [100.0, 300.0]);
        near(bounds(&core), [old[0], old[1], old[2] + 100.0, old[3]]);
        pull(&mut core, Corner::Shape, [-900.0, -900.0]);
        near(bounds(&core), [old[0] - 597.0, old[1], old[0], old[3]]);
    }

    #[test]
    fn a_press_or_a_shake_on_a_corner_changes_nothing() {
        for corner in [Corner::Shape, Corner::Size] {
            for by in [[0.0, 0.0], [1.0, -1.0]] {
                let mut core = hook(Tool::Draw);
                let steps = core.history.undo.len();
                let before = crate::scene::ink(core.infinite_scene());
                pull(&mut core, corner, by);
                assert_eq!((core.history.undo.len(), crate::scene::ink(core.infinite_scene())), (steps, before));
            }
        }
    }

    #[test]
    fn a_second_pull_works_from_the_box_as_it_stands_after_a_turn_or_a_flip() {
        let mut core = hook(Tool::Draw);
        let (b, _) = core.selection_box().unwrap();
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        gesture(&mut core, &[[c[0], b[1] - ROTATE_HANDLE_PX], [c[0] + 80.0, c[1] - 60.0]]);
        for by in [[50.0, 20.0], [-400.0, 0.0], [30.0, -10.0]] {
            let old = bounds(&core);
            pull(&mut core, Corner::Shape, by);
            let right = old[2] + by[0];
            near(bounds(&core), [old[0].min(right), old[1], old[0].max(right), old[3] + by[1]]);
        }
        let old = bounds(&core);
        pull(&mut core, Corner::Size, [-20.0, 0.0]);
        let new = bounds(&core);
        assert!(new[0] < old[0] && (new[2] - old[2]).abs() < 0.1 && (new[1] - old[1]).abs() < 0.1, "{new:?} from {old:?}");
    }

    #[test]
    fn the_size_corner_keeps_the_shape_and_never_flips() {
        let mut core = hook(Tool::Draw);
        let old = bounds(&core);
        pull(&mut core, Corner::Size, [900.0, -900.0]);
        let new = bounds(&core);
        near(new, [old[2] - 4.0, old[1], old[2], old[1] + 4.0 * (old[3] - old[1]) / (old[2] - old[0])]);
        assert!(first_point(&core)[0] < (new[0] + new[2]) / 2.0);
    }

    #[test]
    fn only_the_two_lower_corners_resize() {
        let mut core = hook(Tool::Draw);
        let (b, _) = core.selection_box().unwrap();
        for (x, out) in [(b[0], -1.0), (b[2], 1.0)] {
            for y in [b[1], b[3]] {
                let below = if y == b[1] { -1.0 } else { 1.0 };
                core.pointer_down(9, x + 6.0 * out, y + 6.0 * below, None, 0);
                assert!(matches!(core.interaction.select.gesture(), Some(Selecting::Lasso { .. })));
                core.cancel_stroke();
                core.pointer_down(9, x - 6.0 * out, y - 6.0 * below, None, 0);
                core.pointer_move(9, x + 40.0 * out, y + 40.0 * below, None, 0);
                let drag = core.interaction().drag.unwrap();
                assert_eq!((drag.scale, drag.angle, drag.stretch), (1.0, 0.0, None), "a press inside the box moves it");
                core.cancel_stroke();
            }
        }
    }

    fn same_box(now: &[f32], held: &[f32]) {
        assert!(now.iter().zip(held).all(|(a, b)| (a - b).abs() < 0.01), "the box moved from {held:?} to {now:?} when let go");
    }

    #[test]
    fn the_box_of_a_fast_stroke_stays_where_it_was_let_go() {
        for by in [[900.0, 0.0], [0.0, 500.0], [-700.0, 300.0], [-500.0, -600.0]] {
            let mut core = Canvas::default();
            core.frame(W, H, 0);
            core.set_tool(Tool::Draw);
            gesture(&mut core, &[[400.0, 300.0], [450.0, 360.0], [510.0, 280.0], [530.0, 390.0], [580.0, 350.0]]);
            core.set_tool(Tool::Select);
            lasso(&mut core, 340.0, 240.0, 640.0, 440.0);
            assert_eq!(core.selection_count(), 1);
            let first = core.frame(W, H, 0).selection.unwrap().bounds;
            hold(&mut core, Corner::Shape, by);
            let held = core.frame(W, H, 0).selection.unwrap().bounds;
            for axis in 0..2 {
                let side = if by[axis] < f64::from(first[axis] - first[axis + 2]) { axis + 2 } else { axis };
                assert!((held[side] - first[axis]).abs() < 0.01, "the upper left corner stays put");
            }
            core.pointer_up(77, 0);
            same_box(&core.frame(W, H, 0).selection.unwrap().bounds, &held);
        }
    }

    #[test]
    fn a_pulled_picture_is_the_ink_it_becomes() {
        for tool in [Tool::Draw, Tool::Highlight] {
            for by in [[120.0, -30.0], [-420.0, -200.0]] {
                let mut core = hook(tool);
                core.frame(W, H, 0);
                hold(&mut core, Corner::Shape, by);
                let held = core.frame(W, H, 0).selection.unwrap();
                let floating = held.mesh.unwrap();
                let at = [0, 1].map(|i| held.pivot[i] + held.moved[i]);
                assert_eq!((held.scale, held.angle), (1.0, 0.0));
                assert!(core.frame(W, H, 0).selection.unwrap().mesh.is_none(), "a picture that did not change is sent once");
                core.pointer_up(77, 0);
                let frame = core.frame(W, H, 0);
                same_box(&frame.selection.unwrap().bounds, &held.bounds);
                let tile = frame.tiles.iter().find(|tile| tile.changed_mesh.is_some()).unwrap();
                let rest = tile.changed_mesh.as_ref().unwrap();
                let (t, shown) = (tile.transform, &floating.outline_points);
                assert_eq!(shown.len(), rest.outline_points.len());
                for (i, (a, b)) in shown.iter().zip(&rest.outline_points).enumerate() {
                    let b = b * t.scale + [t.translate_x, t.translate_y][i % 2];
                    assert!((a + at[i % 2] - b).abs() < 0.02, "{tool:?} {by:?} point {i}: {} and {b}", a + at[i % 2]);
                }
            }
        }
    }

    #[test]
    fn flipped_ink_is_ink_like_any_other() {
        let mut core = hook(Tool::Draw);
        pull(&mut core, Corner::Shape, [-300.0, -30.0]);
        let ink = crate::scene::ink(core.infinite_scene());
        let shown = bounds(&core);
        let mut opened = Canvas::default();
        opened.open_document(&core.save_document(&[1; 16]).unwrap()).unwrap();
        opened.frame(W, H, 0);
        assert_eq!(crate::scene::ink(opened.infinite_scene()), ink);
        opened.set_tool(Tool::Select);
        let start = first_point(&core);
        gesture(&mut opened, &[start]);
        assert_eq!(opened.selection_count(), 1, "a tap on flipped ink picks it");

        assert!(core.copy_selection());
        core.paste(shown[0] + 300.0, shown[1]);
        near(bounds(&core), [shown[0] + 300.0, shown[1], shown[2] + 300.0, shown[3]]);

        opened.set_tool(Tool::ErasePart);
        gesture(&mut opened, &[[shown[0] + 60.0, shown[1] - 20.0], [shown[0] + 60.0, shown[3] + 20.0]]);
        assert_eq!(crate::scene::ink(opened.infinite_scene()).len(), 4, "a rub across splits both strokes");
        opened.undo();
        opened.set_tool(Tool::EraseStroke);
        gesture(&mut opened, &[[shown[0] + 60.0, shown[1] - 20.0], [shown[0] + 60.0, shown[3] + 20.0]]);
        assert!(crate::scene::ink(opened.infinite_scene()).is_empty());
    }

    #[test]
    fn pasted_strokes_never_share_a_tile_with_earlier_ink() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        core.copy_selection();
        let last = crate::scene::ink(core.infinite_scene()).last().unwrap().0;
        core.paste(400.0, 498.5);
        let pasted: HashSet<usize> = core.interaction.select.strokes().iter().map(|&(tile, _)| tile).collect();
        assert!(!pasted.contains(&last), "pasted onto the last stroke's spot, still a tile of its own");
        let after = crate::scene::ink(core.infinite_scene());
        assert!(after.iter().filter(|s| pasted.contains(&s.0)).count() == core.interaction.select.strokes().len());
        core.set_tool(Tool::Draw);
        gesture(&mut core, &[[400.0, 520.0], [600.0, 520.0]]);
        assert!(!pasted.contains(&crate::scene::ink(core.infinite_scene()).last().unwrap().0), "nor with later ink");
    }

    #[test]
    fn dragging_a_fresh_clone_lifts_its_sent_tiles_instead_of_a_new_mesh() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 280.0, 620.0, 420.0);
        core.clone_selection();
        let shown = core.frame(W, H, 0).tiles;
        let cloned: HashSet<u64> = core.interaction.select.strokes().iter().map(|&(tile, _)| tile as u64).collect();
        assert!(!cloned.contains(&0), "the clone starts its own tile");
        let before = crate::scene::ink(core.infinite_scene());
        let (b, _) = core.selection_box().unwrap();
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        core.pointer_down(9, c[0], c[1], None, 0);
        core.pointer_move(9, c[0], c[1] + 50.0, None, 4_000);
        let frame = core.frame(W, H, 0);
        let selection = frame.selection.unwrap();
        assert!(selection.mesh.is_none(), "no new mesh for strokes already sent");
        let lifted = selection.lifted.unwrap();
        assert_eq!(lifted.iter().map(|tile| tile.id).collect::<HashSet<_>>(), cloned);
        for tile in &lifted {
            let sent = shown.iter().find(|s| s.id == tile.id).unwrap();
            assert_eq!((tile.transform, &tile.bounds), (sent.transform, &sent.bounds));
        }
        assert!(frame.tiles.iter().all(|tile| !cloned.contains(&tile.id)), "lifted tiles leave the committed ink");
        assert!(core.frame(W, H, 0).selection.unwrap().lifted.is_none(), "and are sent once");
        core.cancel_stroke();
        let back = core.frame(W, H, 0);
        assert!(cloned.iter().all(|id| back.tiles.iter().any(|t| t.id == *id && t.changed_mesh.is_some())),
            "a cancelled drag resends what it lifted");
        assert_eq!(crate::scene::ink(core.infinite_scene()), before);

        core.pointer_down(9, c[0], c[1], None, 0);
        core.pointer_move(9, c[0], c[1] + 50.0, None, 4_000);
        assert!(core.frame(W, H, 0).selection.unwrap().lifted.is_some());
        core.pointer_up(9, 8_000);
        let dropped = core.frame(W, H, 0);
        for id in &cloned {
            let tile = dropped.tiles.iter().find(|t| t.id == *id).unwrap();
            let old = shown.iter().find(|s| s.id == *id).unwrap();
            assert!(tile.changed_mesh.is_some(), "a drop resends the moved tile");
            assert!((tile.bounds[1] - old.bounds[1] - 50.0).abs() < 0.01, "{:?} moved from {:?}", tile.bounds, old.bounds);
        }

        let clone_tile = *cloned.iter().next().unwrap() as usize;
        assert_eq!(cloned.len(), 1);
        assert_eq!(crate::scene::ink(core.infinite_scene()).iter().filter(|s| s.0 == clone_tile).count(), 2, "both clones share their tile");
        lasso(&mut core, 380.0, 360.0, 620.0, 390.0);
        assert_eq!(core.interaction.select.strokes().len(), 1);
        assert_eq!(core.interaction.select.strokes()[0].0, clone_tile);
        core.frame(W, H, 0);
        let (b, _) = core.selection_box().unwrap();
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        core.pointer_down(9, c[0], c[1], None, 0);
        core.pointer_move(9, c[0], c[1] + 50.0, None, 4_000);
        let selection = core.frame(W, H, 0).selection.unwrap();
        assert!(selection.lifted.is_none() && selection.mesh.is_some(), "part of a tile is sent as a mesh");
    }

    #[test]
    fn clone_cut_and_paste_make_independent_strokes() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let original = bounds(&core);
        core.clone_selection();
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 4);
        near(bounds(&core), original.map(|v| v + 24.0));
        assert!(!core.can_paste(), "clone leaves the clipboard alone");
        core.set_tool(Tool::EraseStroke);
        gesture(&mut core, &[[550.0, 424.0]]);
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 3, "erasing the clone");
        core.set_tool(Tool::Select);
        assert!(core.infinite_scene().pick_at(&core.view.camera, core.view.viewport, [550.0, 400.0], 8.0).is_some(), "the original stays");

        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        core.cut_selection();
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 2);
        assert!(core.can_paste());
        let bytes = core.save_document(&[1; 16]).unwrap();
        core.open_document(&bytes).unwrap();
        core.set_tool(Tool::Select);
        core.paste(100.0, 100.0);
        core.paste(100.0, 600.0);
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 4, "the clipboard survives opening a canvas and pastes twice");
        near(bounds(&core), [100.0, 600.0, 100.0 + original[2] - original[0], 600.0 + original[3] - original[1]]);
    }

    #[test]
    fn clones_and_pastes_share_points_and_land_where_copies_did() {
        use std::sync::Arc;
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        for y in [300.0, 400.0] {
            let line: Vec<[f64; 2]> = (0..40).map(|i| [400.0 + 5.0 * f64::from(i), y + f64::from(i % 2) * 3.0]).collect();
            gesture(&mut core, &line);
        }
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 280.0, 620.0, 420.0);
        let view = |core: &Canvas| (core.view.camera.clone(), core.view.viewport);
        let screen = |core: &Canvas| {
            let (camera, viewport) = view(core);
            core.infinite_scene().screen_strokes(&camera, viewport, core.interaction.select.strokes(), [0.0; 2])
        };
        let points = |core: &Canvas| -> Vec<Arc<[canvas_model::stroke::Point]>> {
            let tiles = core.infinite_scene().tiles();
            core.interaction.select.strokes().iter().map(|&(t, i)| tiles[t].strokes[i].shared_points().root().clone()).collect()
        };
        let (source, source_points) = (screen(&core), points(&core));
        let close = |a: &[canvas_model::scene::ScreenStroke], b: &[canvas_model::scene::ScreenStroke], shift: f32| {
            assert_eq!(a.len(), b.len());
            for (a, b) in a.iter().zip(b) {
                assert_eq!(a.points.len(), b.points.len());
                for (p, q) in a.points.iter().zip(&b.points) {
                    assert!((p.x + shift - q.x).abs() < 1e-3 && (p.y + shift - q.y).abs() < 1e-3 && (p.width - q.width).abs() < 1e-4,
                        "{p:?} + {shift} != {q:?}");
                }
            }
        };

        core.clone_selection();
        close(&source, &screen(&core), 24.0);
        assert!(points(&core).iter().zip(&source_points).all(|(a, b)| Arc::ptr_eq(a, b)), "a clone shares its points");

        core.copy_selection();
        core.paste(380.0 + 50.0, 280.0);
        let pasted = points(&core);
        assert!(pasted.iter().zip(&source_points).all(|(a, b)| Arc::ptr_eq(a, b)), "a paste at the copied zoom shares them");

        core.zoom_at(W / 2.0, H / 2.0, 2.0);
        core.paste(100.0, 100.0);
        assert!(points(&core).iter().zip(&source_points).all(|(a, b)| Arc::ptr_eq(a, b)), "a paste at another zoom shares them too");
        let scaled = screen(&core);
        assert_eq!(scaled.len(), source.len());
        for (a, b) in source.iter().zip(&scaled) {
            let [dx, dy] = [b.points[0].x - a.points[0].x, b.points[0].y - a.points[0].y];
            for (p, q) in a.points.iter().zip(&b.points) {
                assert!((p.x + dx - q.x).abs() < 1e-2 && (p.y + dy - q.y).abs() < 1e-2, "{p:?} moved unevenly to {q:?}");
            }
        }
        core.zoom_at(W / 2.0, H / 2.0, 0.5);

        core.set_tool(Tool::EraseStroke);
        gesture(&mut core, &[[source[0].points[1].x as f64 + 24.0, source[0].points[1].y as f64 + 24.0]]);
        assert!(source_points.iter().all(|p| Arc::strong_count(p) > 1), "erasing a clone leaves shared points alone");
    }

    #[test]
    fn review_fixes_thin_resize_cut_and_merge_and_zoom() {
        let mut core = three_lines();
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        let before = crate::scene::ink(core.infinite_scene());
        let (b, _) = core.selection_box().unwrap();
        for corner in [Corner::Size, Corner::Shape] {
            pull(&mut core, corner, [0.0; 2]);
            assert_eq!(crate::scene::ink(core.infinite_scene()), before, "pressing a corner of a thin line without moving changes nothing");
        }
        let c = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        pull(&mut core, Corner::Size, [50.0, 0.0]);
        let shrunk = bounds(&core);
        assert!((shrunk[2] - shrunk[0] - 153.0).abs() < 0.1, "a thin line can shrink: {shrunk:?}");

        core.pan(20.0, 0.0);
        core.pointer_down(9, c[0] + 20.0, c[1], None, 0);
        core.pointer_move(9, c[0] + 70.0, c[1], None, 1);
        let camera = core.view.camera.clone();
        core.zoom_at(500.0, 400.0, 2.0);
        core.pan(10.0, 0.0);
        core.home();
        assert_eq!(core.view.camera, camera, "no zoom, pan or home during a drag");
        core.pointer_up(9, 2);
        core.home();

        core.restyle_selection(false, Some(0xD93025), None, false);
        core.clear_selection();
        lasso(&mut core, 380.0, 280.0, 620.0, 320.0);
        let steps = core.history.undo.len();
        core.restyle_selection(false, Some(0x1E64E8), None, true);
        assert_eq!(core.history.undo.len(), steps + 1, "a new selection never merges into an old restyle");
    }

    #[test]
    fn cut_keeps_strokes_too_small_to_copy() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e6);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.zoom_at(500.0, 500.0, 1e-6);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 520.0);
        assert_eq!(core.selection_count(), 2);
        core.cut_selection();
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), 1, "the tiny stroke that could not be copied stays");
        assert_eq!(core.clipboard.len(), 1);
    }

    #[test]
    fn restyle_changes_one_kind_and_not_the_tool() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        core.set_pen_style(0x1E64E8, 3.0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.set_tool(Tool::Highlight);
        gesture(&mut core, &[[400.0, 450.0], [600.0, 450.0]]);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 480.0);
        assert_eq!(core.selection_count(), 2);
        let before = crate::scene::ink(core.infinite_scene());
        core.restyle_selection(false, Some(0xD93025), Some(6.0), false);
        let after = crate::scene::ink(core.infinite_scene());
        assert_eq!(after[0].3, StrokeStyle { kind: BrushKind::Pen, color: 0xFFD9_3025 });
        assert!(after[0].2.iter().all(|p| (p.width - 6.0).abs() < 1e-4));
        assert_eq!(after[1], before[1], "the highlighter is untouched");
        core.restyle_selection(true, Some(0x34C759), None, false);
        assert_eq!(crate::scene::ink(core.infinite_scene())[1].3.color, 0xFF34_C759);
        core.restyle_selection(false, None, Some(6.0), false);
        assert_eq!(core.history.undo.len(), 4, "a no-op restyle adds no undo step");
        assert_eq!(core.tools.pen, (0xFF1E_64E8, 3.0), "the pen keeps its own color and width");
        core.undo();
        core.undo();
        assert_eq!(crate::scene::ink(core.infinite_scene()), before);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 480.0);
        for (i, width) in [4.0, 5.0, 6.0].into_iter().enumerate() {
            core.restyle_selection(false, None, Some(width), i > 0);
        }
        assert_eq!(core.history.undo.len(), 3, "a slider drag is one undo step");
        core.undo();
        assert_eq!(crate::scene::ink(core.infinite_scene()), before);
    }

    #[test]
    fn fit_all_view_history_and_navigation_keep_ink_undo_intact() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        core.pan(400.0, 300.0);
        assert!(!core.can_view_back());
        core.fit_all();
        assert_eq!(core.view.camera, Camera::default(), "empty canvas fits to Home");
        assert!(core.can_view_back());
        assert!(core.view_back());
        assert!(!core.can_view_back());
        core.home();
        assert_eq!(core.view.view_history.len(), 1);
        core.home();
        assert_eq!(core.view.view_history.len(), 1, "no-op home from Home pushes no view history");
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
            core.minimap_update(168.0 / 120.0, 0).snapshot.unwrap().strokes.iter().any(|s| s.color == 0xFFD9_3025),
            "merged restyle invalidates minimap cache cleanly",
        );
        core.undo();
        core.clear_selection();
        core.set_tool(Tool::Draw);
        core.pan(-1200.0, -900.0);
        core.set_pen_style(0xD93025, 4.0);
        gesture(&mut core, &[[700.0, 620.0], [880.0, 620.0]]);
        let ink_undo = core.history.undo.len();
        assert_eq!(ink_undo, 2);

        for i in 0..25 {
            core.pan(50.0 + i as f64, 10.0);
            core.fit_all();
        }
        assert_eq!(core.view.view_history.len(), MAX_VIEW_HISTORY, "view history caps cleanly at 20");
        assert_eq!(core.history.undo.len(), ink_undo, "navigation never changes drawing undo");
        let snapshot = core.minimap_update(168.0 / 120.0, 0).snapshot.unwrap();
        assert!(snapshot.has_ink);
        assert!(snapshot.can_view_back);
        assert!(snapshot.strokes.iter().any(|s| s.color == 0xFF1E_64E8));
        assert!(snapshot.strokes.iter().any(|s| s.color == 0xFFD9_3025));

        core.fit_all();
        assert_eq!(core.history.undo.len(), ink_undo);
        let far_camera = core.view.camera.clone();
        core.minimap_begin_navigation(168.0 / 120.0);
        let frozen = core.view.minimap_frozen.clone().unwrap();
        core.minimap_jump_normalized(0.02, 0.02);
        assert_eq!(core.view.minimap_frozen, Some(frozen), "drag extent stays frozen across moves");
        core.minimap_jump_normalized(0.8, 0.8);
        core.minimap_end_navigation();
        assert!(core.view.minimap_frozen.is_none());
        assert!(core.view_back());
        assert_eq!(core.view.camera, far_camera, "one slide gesture records a single back step");
    }

    #[test]
    fn bookmarks_persist_validate_and_center_across_screen_sizes() {
        let mut core = Canvas::default();
        core.frame(1440.0, 900.0, 0);
        core.set_pen_style(0x188038, 3.0);
        gesture(&mut core, &[[620.0, 400.0], [820.0, 400.0]]);
        core.zoom_at(720.0, 450.0, 4.0);
        core.pan(-140.0, 85.0);
        let target_pos = core.view.camera.pos.clone();
        let target_level = core.view.camera.view_level;
        let target_zoom = core.view.camera.zoom;

        assert!(core.save_bookmark("   ".to_string()).is_some());
        assert!(core.save_bookmark("  Lecture 1  ".to_string()).is_none());
        assert!(core.save_bookmark("lecture 1".to_string()).is_some());
        assert_eq!(core.bookmarks()[0].name, "Lecture 1");
        assert!(core.rename_bookmark(0, "Formulas".to_string()).is_none());
        let id = [17_u8; 16];
        let bytes = core.save_document(&id).unwrap();

        let mut reopened = Canvas::default();
        assert_eq!(reopened.open_document(&bytes).unwrap(), id);
        assert!(!reopened.can_view_back());
        reopened.frame(375.0, 740.0, 0);
        reopened.home();
        assert!(reopened.jump_to_bookmark(0));
        assert_eq!(reopened.view.camera.pos, target_pos);
        assert_eq!(reopened.view.camera.view_level, target_level);
        assert_eq!(reopened.view.camera.zoom, target_zoom);
        let screen = reopened.view.camera.canvas_to_screen(&target_pos, 375.0, 740.0);
        near([screen[0], screen[1], 0.0, 0.0], [187.5, 370.0, 0.0, 0.0]);

        let snap = reopened.minimap_update(140.0 / 100.0, 0).snapshot.unwrap();
        assert_eq!(snap.pins.len(), 1);
        assert_eq!(snap.pins[0].name, "Formulas");
        reopened.fit_all();
        assert!(
            reopened.minimap_update(140.0 / 100.0, 0).snapshot.unwrap().pins.iter().any(|p| p.name == "Formulas"),
            "bookmark pin stays within minimap extent even after Fit all frames ink elsewhere",
        );
        assert!(reopened.delete_bookmark(0));
        assert!(reopened.bookmarks().is_empty());
        assert!(!reopened.delete_bookmark(0));
    }

    #[test]
    fn minimap_is_continuous_across_level_boundary_and_draws_real_curves() {
        let mut core = Canvas::default();
        core.frame(1440.0, 900.0, 0);
        core.set_pen_style(0xD93025, 4.0);
        gesture(&mut core, &[[400.0, 300.0], [700.0, 300.0], [700.0, 500.0]]);

        let above = core.minimap_update(1.4, 0).snapshot.unwrap();
        assert_eq!(above.strokes.len(), 1);
        assert_eq!(above.strokes[0].points.len(), 6, "L-shape polyline keeps all 3 vertices");
        let w_above = above.vp_right - above.vp_left;

        core.zoom_at(720.0, 450.0, 1.0 / 1.02);
        let below_tiny = core.minimap_update(1.4, 0).snapshot.unwrap();
        assert_eq!(core.view.camera.view_level, -1);
        let w_below_tiny = below_tiny.vp_right - below_tiny.vp_left;
        assert!(
            (w_below_tiny - w_above).abs() < 0.03,
            "viewport rect must not jump across 1.0x boundary: above={w_above}, below={w_below_tiny}",
        );
        assert_eq!(below_tiny.strokes[0].points.len(), 6);

        core.home();
        core.zoom_at(720.0, 450.0, 1.0 / 1.5);
        assert_eq!(core.view.camera.view_level, -1);
        let out_1_5x = core.minimap_update(1.4, 0).snapshot.unwrap();
        let stroke_span_x = out_1_5x.strokes[0].points[2] - out_1_5x.strokes[0].points[0];
        assert!(stroke_span_x > 0.12, "stroke must stay full-scale at -1.5x, got span {stroke_span_x}");
        let vp_w = out_1_5x.vp_right - out_1_5x.vp_left;
        assert!(vp_w > 0.7, "viewport rect covers wide fraction at -1.5x, got {vp_w}");

        let before = core.view.camera.pos.clone();
        core.minimap_begin_navigation(1.4);
        core.minimap_jump_normalized(0.15, 0.25);
        core.minimap_end_navigation();
        let moved = core.view.camera.pos.relative_to(&before, core.view.camera.view_level, core.view.camera.zoom);
        assert!(moved[0].hypot(moved[1]) > 50.0, "minimap navigation works smoothly at -1.5x: {moved:?}");

        gesture(&mut core, &[[200.0, 200.0], [500.0, 200.0]]);
        core.fit_all();
        assert!(core.zoom_readout() != "1/1.5×" || core.view.camera.pos != before);
    }

    #[test]
    fn minimap_keeps_drawings_visible_across_deep_zoom_levels() {
        let mut core = Canvas::default();
        core.frame(1440.0, 900.0, 0);
        core.zoom_at(720.0, 450.0, 1.0 / 1.5);
        core.set_pen_style(0xD93025, 4.0);
        gesture(&mut core, &[[400.0, 300.0], [700.0, 300.0], [700.0, 500.0]]);

        core.home();
        core.set_pen_style(0x1E64E8, 3.0);
        gesture(&mut core, &[[710.0, 440.0], [712.0, 440.0]]);

        for (view_level, zoom) in [(1, 6560.0), (2, 2328.0), (6, 100.0), (104, 10.0)] {
            core.view.camera.view_level = view_level;
            core.view.camera.zoom = zoom;
            core.bump_nav();
            let snap = core.minimap_update(1.4, 0).snapshot.unwrap();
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

        core.view.camera.view_level = 2;
        core.view.camera.zoom = 2328.0;
        core.bump_nav();
        let pre_jump = core.view.camera.pos.clone();
        core.minimap_begin_navigation(1.4);
        core.minimap_jump_normalized(0.2, 0.2);
        core.minimap_end_navigation();
        assert_ne!(core.view.camera.pos, pre_jump);
    }
}

#[cfg(test)]
mod pages_paper_tests {
    use super::selection_tests::{gesture, lasso, H, W};
    use super::*;
    use canvas_editor::embeds::images::IntakeItem;
    use canvas_editor::{pages_margin_fraction, Selecting};
    use canvas_model::asset::MAX_TOTAL_ASSET_BYTES;
    use canvas_model::coords::{cell_scale, CanvasPos, NORMAL_MAX_MAG, NORMAL_MIN_MAG};
    use canvas_model::document::Space;
    use canvas_model::embed::{Embed, EmbedContent, EmbedPlace};
    use canvas_model::paper::MAX_PAGES;
    use crate::frames::Canvas;

    fn tiny_png() -> Vec<u8> {
        vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1]
    }

    fn tiny_jpeg() -> Vec<u8> {
        vec![0xFF, 0xD8, 0xFF, 0xE0, 0, 16, b'J', b'F', b'I', b'F']
    }

    fn a4_pages_core(infinite_zoom: bool) -> Canvas {
        let mut core = Canvas::default();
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

    fn stroke_points(core: &mut Canvas, id: u64, pts: &[[f64; 2]]) {
        core.pointer_down(id, pts[0][0], pts[0][1], None, 0);
        for (i, p) in pts.iter().enumerate().skip(1) {
            core.pointer_move(id, p[0], p[1], None, i as u64 * 4_000);
        }
        core.pointer_up(id, pts.len() as u64 * 4_000);
    }

    fn page_ids(core: &Canvas) -> Vec<u64> {
        let Space::Pages { pages, .. } = &core.document.space else { return vec![] };
        let mut ids: Vec<u64> = pages.iter().map(|page| page.id).collect();
        ids.sort_unstable();
        ids
    }

    fn cached_ids(core: &mut Canvas) -> Vec<u64> {
        let mut ids: Vec<u64> = core.tile_caches().keys().copied().collect();
        ids.sort_unstable();
        ids
    }

    #[test]
    fn page_caches_follow_deleted_restored_and_replaced_pages() {
        let mut core = a4_pages_core(false);
        stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
        assert!(core.frame(1000.0, 1200.0, 16_667).pages[0].tiles.iter().any(|t| t.changed_mesh.is_some()));
        let first = page_ids(&core)[0];
        let home = core.view.camera.clone();
        core.add_page(true);
        core.add_page(true);
        core.defer_meshes(Vec::new());
        assert_eq!(cached_ids(&mut core), page_ids(&core), "every page has a cache");

        let gone = page_ids(&core).into_iter().find(|&id| id != first).unwrap();
        let index = core.list_pages().iter().position(|page| page.page_id == gone).unwrap();
        core.delete_page(index as u32);
        core.view.camera = home.clone();
        for _ in 0..2 {
            let frame = core.frame(1000.0, 1200.0, 16_667);
            let kept = frame.pages.iter().find(|page| page.page_id == first).unwrap();
            assert!(!kept.tiles.is_empty() && kept.tiles.iter().all(|t| t.changed_mesh.is_none()),
                "the surviving page keeps its sent mesh");
            assert_eq!(cached_ids(&mut core), page_ids(&core), "the deleted page's cache is dropped");
        }

        core.undo();
        core.defer_meshes(Vec::new());
        core.frame(1000.0, 1200.0, 16_667);
        assert_eq!(cached_ids(&mut core), page_ids(&core), "undo brings the page and its cache back");
        assert!(page_ids(&core).contains(&gone));
        core.redo();
        core.frame(1000.0, 1200.0, 16_667);
        assert_eq!(cached_ids(&mut core), page_ids(&core), "redo drops it again");

        let mut other = a4_pages_core(false);
        for _ in 0..3 { other.add_page(true); }
        other.delete_page(0);
        let bytes = other.save_document(&[3; 16]).unwrap();
        core.open_document(&bytes).unwrap();
        core.defer_meshes(Vec::new());
        core.frame(1000.0, 1200.0, 16_667);
        assert_eq!(cached_ids(&mut core), page_ids(&other), "an opened canvas keeps no cache of the pages it replaced");

        core.new_canvas();
        core.frame(1000.0, 1200.0, 16_667);
        assert_eq!(cached_ids(&mut core), [0], "the infinite canvas keeps only its own cache");
    }

    #[test]
    fn a_deleted_page_drops_its_cache_while_far_pages_have_none() {
        let mut core = a4_pages_core(false);
        stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
        core.frame(1000.0, 1200.0, 16_667);
        let inked = page_ids(&core)[0];
        for _ in 0..5 { core.add_page(false); }
        core.jump_to_page(0, 1);
        core.frame(1000.0, 1200.0, 16_667);
        assert!(core.tile_caches().contains_key(&inked));
        assert!(core.tile_caches().len() < page_ids(&core).len(), "far pages are never framed");
        core.delete_page(0);
        assert!(!core.tile_caches().contains_key(&inked), "deleting drops the page's meshes at once");
        core.frame(1000.0, 1200.0, 16_667);
        assert!(!core.tile_caches().contains_key(&inked));
        core.undo();
        core.frame(1000.0, 1200.0, 16_667);
        assert!(core.tile_caches().contains_key(&inked), "undo frames the page again");
        core.redo();
        assert!(!core.tile_caches().contains_key(&inked), "redo deletes it again");
        core.undo();
        core.frame(1000.0, 1200.0, 16_667);
        let added = core.list_pages().last().unwrap().page_id;
        let last = core.list_pages().len() as u32 - 1;
        core.jump_to_page(last, 1);
        core.frame(1000.0, 1200.0, 16_667);
        assert!(core.tile_caches().contains_key(&added));
        core.undo();
        assert!(!page_ids(&core).contains(&added) && !core.tile_caches().contains_key(&added),
            "undoing an added page drops its meshes");
    }

    #[test]
    fn replacing_the_document_clears_every_cache_even_for_reused_page_ids() {
        let mut core = a4_pages_core(false);
        stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
        core.frame(1000.0, 1200.0, 16_667);
        assert!(!core.tile_caches().is_empty());
        let other = a4_pages_core(false);
        assert_eq!(page_ids(&other), page_ids(&core), "the opened canvas reuses the page id");
        core.open_document(&other.save_document(&[4; 16]).unwrap()).unwrap();
        assert!(core.tile_caches().is_empty(), "no meshes of the replaced document stay");
        core.frame(1000.0, 1200.0, 16_667);
        assert!(!core.tile_caches().is_empty());
        core.new_canvas();
        assert!(core.tile_caches().is_empty());
        core.frame(1000.0, 1200.0, 16_667);
        core.load_scene(1, 10);
        assert!(core.tile_caches().is_empty());
        core.frame(1000.0, 1200.0, 16_667);
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut::default(),
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        assert!(core.tile_caches().is_empty());
    }

    #[test]
    fn at_the_page_limit_a_delete_drops_one_cache_and_keeps_the_rest() {
        let mut core = a4_pages_core(false);
        while page_ids(&core).len() < MAX_PAGES { core.add_page(true); }
        core.defer_meshes(Vec::new());
        for _ in 0..3 { core.frame(1000.0, 1200.0, 16_667); }
        assert_eq!(cached_ids(&mut core), page_ids(&core));
        let gone = core.list_pages()[5].page_id;
        core.delete_page(5);
        assert_eq!(cached_ids(&mut core), page_ids(&core), "only the deleted page's cache goes");
        assert!(!core.tile_caches().contains_key(&gone) && core.tile_caches().len() == MAX_PAGES - 1);
        core.frame(1000.0, 1200.0, 16_667);
        assert_eq!(core.tile_caches().len(), MAX_PAGES - 1);
    }

    #[test]
    fn dragging_on_a_page_sends_a_mesh_since_page_tiles_go_out_under_other_ids() {
        let mut core = a4_pages_core(false);
        stroke_points(&mut core, 1, &[[450.0, 600.0], [500.0, 600.0], [550.0, 600.0]]);
        core.frame(1000.0, 1200.0, 16_667);
        core.set_tool(Tool::Select);
        stroke_points(&mut core, 2, &[[430.0, 580.0], [570.0, 580.0], [570.0, 620.0], [430.0, 620.0], [430.0, 581.0]]);
        assert_eq!(core.selection_count(), 1);
        core.frame(1000.0, 1200.0, 16_667);
        core.pointer_down(3, 500.0, 600.0, None, 0);
        core.pointer_move(3, 500.0, 650.0, None, 4_000);
        let frame = core.frame(1000.0, 1200.0, 16_667);
        let selection = frame.selection.or_else(|| frame.pages.iter().find_map(|page| page.selection.clone())).unwrap();
        assert!(selection.lifted.is_none() && selection.mesh.is_some());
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
        assert!(!core.minimap_update(1.4, 0).snapshot.unwrap().has_ink);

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
        let mut a1_phone = Canvas::default();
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

        let mut phone = Canvas::default();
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
        let zoomed_out_mag = cell_scale(0, phone.view.camera.view_level, phone.view.camera.zoom);
        assert!((zoomed_out_mag - min_mag).abs() < 1e-4);

        phone.zoom_at(187.5, 370.0, 1e6);
        let zoomed_in_mag = cell_scale(0, phone.view.camera.view_level, phone.view.camera.zoom);
        assert!((zoomed_in_mag - 16.0).abs() < 1e-4, "max normal zoom clamps at 16x, got {zoomed_in_mag}");

        assert!(phone.set_infinite_zoom(true).is_some());
        assert!(!phone.canvas_space_info().infinite_zoom);

        let mut inf = Canvas::default();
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
        assert!(cell_scale(0, inf.view.camera.view_level, inf.view.camera.zoom) > 4_000.0);
        stroke_points(&mut inf, 10, &[[180.0, 370.0], [195.0, 370.0]]);
        assert!(inf.set_infinite_zoom(false).is_some());
        assert!(inf.canvas_space_info().infinite_zoom);

        inf.undo();
        assert!(inf.set_infinite_zoom(false).is_none());
        assert!(!inf.canvas_space_info().infinite_zoom);
        let clamped = cell_scale(0, inf.view.camera.view_level, inf.view.camera.zoom);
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
        let cur_before_2x = cell_scale(0, core.view.camera.view_level, core.view.camera.zoom);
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
        let cur_in = cell_scale(0, core.view.camera.view_level, core.view.camera.zoom);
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
        let cur_out = cell_scale(0, core.view.camera.view_level, core.view.camera.zoom);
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

        let mut open_core = Canvas::default();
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
        let mut core = Canvas::default();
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
        let mut core = Canvas::default();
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
        let mut core = Canvas::default();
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
        let anchor_pos = core.view.camera.pos.clone();

        assert!(core.set_zoom_log10(-20.0, true));
        assert!((core.magnification_log10() - (-20.0)).abs() < 1e-4);
        assert!(core.can_view_back());

        assert!(core.set_zoom_log10(40.0, false));
        assert!((core.magnification_log10() - 40.0).abs() < 1e-4);
        assert_eq!(core.view.camera.pos.relative_to(&anchor_pos, 0, 1.0), [0.0, 0.0]);
    }

    #[test]
    fn the_mark_of_pages_changes_only_when_a_page_that_stays_has_moved() {
        let mut core = a4_pages_core(false);
        core.frame(1000.0, 800.0, 0);
        selection_tests::gesture(&mut core, &[[480.0, 400.0], [520.0, 400.0]]);
        let parts = |core: &mut Canvas| {
            let mut frame = core.frame(1000.0, 800.0, 0);
            (frame.mark.expect("pages have a mark"), frame.pages.remove(0))
        };
        let (mark, page) = parts(&mut core);
        let near = |a: f32, b: f32, scale: f64, from: f64, to: f64| {
            let place = to + (f64::from(a) - from) * scale;
            assert!((place - f64::from(b)).abs() < 1.0 / 64.0, "{place} != {b}");
        };
        for (factor, dx) in [(1.0, 37.5), (2.0, -30.0), (0.4, 4.0)] {
            core.pan(dx, dx / 2.0);
            core.zoom_at(500.0, 400.0, factor);
            let (now, moved) = parts(&mut core);
            assert_eq!(now.id, mark.id, "moving the view");
            let scale = now.scale / mark.scale;
            for corner in [0, 2] {
                near(page.rect_screen[corner], moved.rect_screen[corner], scale, mark.x, now.x);
                near(page.rect_screen[corner + 1], moved.rect_screen[corner + 1], scale, mark.y, now.y);
            }
            near(page.tiles[0].transform.translate_x, moved.tiles[0].transform.translate_x, scale, mark.x, now.x);
            near(page.tiles[0].transform.translate_y, moved.tiles[0].transform.translate_y, scale, mark.y, now.y);
        }
        let mut id = mark.id;
        let mut change = |what: &str, moves: bool, act: &dyn Fn(&mut Canvas)| {
            act(&mut core);
            let now = core.frame(1000.0, 800.0, 0).mark.unwrap().id;
            assert_eq!(now != id, moves, "{what}");
            id = now;
        };
        change("a page added at the end", false, &|c| { c.add_page(false); });
        change("the empty last page undone", true, &|c| c.undo());
        change("the empty last page back", false, &|c| c.redo());
        change("the empty last page deleted", true, &|c| assert!(c.delete_page(1).is_none()));
        change("the last page with ink copied", true, &|c| assert!(c.duplicate_page(0)));
        change("the copy undone", true, &|c| c.undo());
        change("the copy back", true, &|c| c.redo());
        change("the last page with ink deleted", true, &|c| assert!(c.delete_page(1).is_none()));
        change("the last page with ink back", true, &|c| c.undo());
        change("a third page at the end", false, &|c| { c.add_page(false); });
        change("two pages swapped", true, &|c| assert!(c.move_page(0, 1)));
        change("a page put between two others", true, &|c| assert!(c.duplicate_page(0)));
        change("a page above taken away", true, &|c| assert!(c.delete_page(0).is_none()));
        change("a page above back", true, &|c| c.undo());
        change("new paper", false, &|c| {
            assert!(c.set_paper(PaperSpecOut { pattern: PaperPattern::Dotted, ..PaperSpecOut::default() }, false).is_none());
        });
        change("another canvas", true, &|c| *c = a4_pages_core(false));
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
        let mut reopened = Canvas::default();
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
        let snapshot = core.snapshot();
        assert!(std::sync::Arc::ptr_eq(&core.document.assets[0].bytes, &snapshot.assets[0].bytes));

        let canvas_id = [21; 16];
        let saved = core.save_document(&canvas_id).unwrap();
        let mut reopened = Canvas::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(reopened.register_image_asset(png.to_vec(), 64, 48, false).unwrap(), id);
        assert_eq!(reopened.document.assets.len(), 1);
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

        let page_ink = |core: &Canvas| {
            let Space::Pages { pages, .. } = &core.document.space else {
                panic!("expected a page canvas");
            };
            pages.iter().map(|page| {
                let levels: Vec<_> = page.scene.tiles().iter().map(|tile| tile.origin.level).collect();
                (levels, crate::scene::ink(&page.scene))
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
            canvas_format::replace_canvas_id(&copy, &original_id).as_deref(),
            Some(original.as_slice()),
            "the copy differs from the canvas only in its ID",
        );

        let mut reopened = Canvas::default();
        assert_eq!(reopened.open_document(&copy).unwrap(), copy_id);
        assert_eq!(page_ink(&reopened), ink);
        assert_eq!(reopened.list_pages(), pages);
        assert_eq!(reopened.list_pages()[1].paper, custom);
        assert_eq!(reopened.canvas_space_info(), info);
        assert_eq!(reopened.bookmarks(), bookmarks);
        assert_eq!(reopened.image_asset_bytes(image).as_deref(), Some(tiny_png().as_slice()));
        assert_eq!(reopened.image_asset_bytes(cover).as_deref(), Some(tiny_jpeg().as_slice()));

        let mut deep = Canvas::default();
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
            canvas_format::replace_canvas_id(&deep_copy, &deep_orig_id).as_deref(),
            Some(deep.save_document(&deep_orig_id).unwrap().as_slice()),
        );
        let mut deep_reopened = Canvas::default();
        assert_eq!(deep_reopened.open_document(&deep_copy).unwrap(), deep_copy_id);
        let Space::Infinite { scene, .. } = &deep_reopened.document.space else { panic!("expected infinite"); };
        let mut deep_levels: Vec<_> = scene.tiles().iter().map(|tile| tile.origin.level).collect();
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

        let snap = core.minimap_update(1.4, 0).snapshot.unwrap();
        assert_eq!(snap.page_rects.len(), 3);
        assert_eq!(snap.pins.len(), 1);
    }

    #[test]
    fn infinite_space_emits_adaptive_pattern_frame_and_supports_home_fit() {
        let mut core = Canvas::default();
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

    fn image_canvas() -> Canvas {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        add_centered(&mut core, &[clean_item()]);
        core.set_tool(Tool::Select);
        core.clear_selection();
        core
    }

    #[test]
    fn full_length_pdf_frames_keep_fractional_places_and_refuse_page_canvases() {
        for (mut core, allowed) in [(Canvas::default(), true), (a4_pages_core(false), false)] {
            core.frame(W, H, 0);
            let rect = [20.0, 30.0, 540.0, 500.0];
            let id = core.add_pdf("Book", PdfLink::Copy { file_name: "book.pdf".into() },
                vec![PageRange { first: 0, count: 20000 }], rect).unwrap();
            assert!(core.pin_embed(id, rect, None));
            assert_eq!(core.set_pdf_length(id, Some(10_001_000.375)), allowed);
            if allowed {
                assert!(core.resize_pinned_embed(id, [20.0, -10_000_000.25, 540.0, 10_001_000.375], None, true));
                let frame = image_frame(&mut core);
                assert!(frame.full_length);
                assert!((frame.rect[1] + 10_000_000.25).abs() < 0.1);
                assert!((frame.rect[1] + frame.rect[3] - 1000.125).abs() < 0.1);
            }
        }
    }

    fn image_frame(core: &mut Canvas) -> EmbedFrame {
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
        assert!(matches!(core.interaction.select.gesture(), Some(Selecting::Lasso { .. })));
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
    fn a_stretched_image_keeps_its_shape_when_saved_undone_and_unpinned() {
        let mut core = image_canvas();
        let before = image_frame(&mut core);
        let [x, y] = [0, 1].map(|i| before.rect[i]);
        let wide = [x, y, 400.0, 60.0];
        for bad in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            assert!(!core.resize_pinned_embed(before.id, wide, Some(bad), true), "{bad}");
        }
        assert!(core.resize_pinned_embed(before.id, [x, y, 300.0, 50.0], Some(1593.75), false));
        assert!(core.resize_pinned_embed(before.id, wide, Some(2125.0), true));
        let is_wide = |rect: &[f64]| rect.iter().zip(wide).all(|(a, b)| (*a - b).abs() < 1e-3);
        let shown = |core: &mut Canvas| { let image = image_frame(core); (is_wide(&image.rect), image.page_width) };
        assert_eq!(shown(&mut core), (true, 2125.0));
        core.undo();
        assert_eq!((image_frame(&mut core).rect, image_frame(&mut core).page_width), (before.rect, 340.0));
        core.redo();
        assert_eq!(shown(&mut core), (true, 2125.0));

        let bytes = core.save_document(&[1; 16]).unwrap();
        let mut opened = Canvas::default();
        opened.open_document(&bytes).unwrap();
        assert_eq!(shown(&mut opened), (true, 2125.0));

        assert!(core.float_embed(before.id));
        assert_eq!(core.frame(W, H, 0).floating_embeds[0].page_width, 2125.0);
        let floating = core.frame(W, H, 0).floating_embeds[0].rect.clone();
        assert!((floating[2] / floating[3] - 400.0 / 60.0).abs() < 1e-3, "{floating:?}");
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
            for (a, b) in selection.bounds.iter().zip([x, y, x + w, y + h]) { assert!((f64::from(*a) - b).abs() < 1e-3); }
            let center = [x + w / 2.0, y + h / 2.0];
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

    fn add_centered(core: &mut Canvas, items: &[IntakeItem]) -> AddOutcome {
        let ticket = core.begin_add_images(AddAt::Center);
        core.add_images(&ticket, items)
    }

    #[test]
    fn pinned_embed_frames_keep_draw_order_damage_and_page_overflow() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let ids = add_centered(&mut core, &[clean_item(), clean_item()]).added;
        core.infinite_scene_mut().embeds[1].damaged = true;
        core.publish();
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
            origin: CanvasPos::default().shifted([-10.0, 40.0]), size: [64.0, 48.0], window: 340.0,
        };
        pages.publish();
        let frame = pages.frame(1000.0, 1200.0, 0);
        let page = &frame.pages[0];
        assert!(page.has_overflow);
        assert!(page.pinned_embeds[0].rect[0] < f64::from(page.rect_screen[0]));
    }

    #[test]
    fn closed_five_mib_image_survives_without_pinned_frames() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        add_centered(&mut core, &[sized_item(5 * 1024 * 1024)]);
        let mut closed = core.infinite_scene_mut().embeds.pop().unwrap();
        closed.place = EmbedPlace::Floating {
            rect: [10.0, 15.0, 64.0, 48.0], window: 340.0, state: canvas_model::embed::FloatingState::Closed,
        };
        core.document.floating_embeds.push(closed.clone());
        core.publish();
        let bytes = core.save_document(&[7; 16]).unwrap();
        core.new_canvas();
        core.open_document(&bytes).unwrap();
        assert_eq!(core.document.floating_embeds, [closed]);
        assert_eq!(core.document.assets[0].bytes.len(), 5 * 1024 * 1024);
        assert!(core.frame(W, H, 0).pinned_embeds.is_empty());
    }

    #[test]
    fn add_ticket_is_atomic_across_strokes_pan_zoom_and_replacement() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let ticket = core.begin_add_images(AddAt::Point(100.0, 120.0));
        let camera = core.view.camera.clone();
        let mut invalid = clean_item();
        invalid.width_px = 0;
        assert_eq!(core.add_images(&ticket, &[clean_item(), invalid]).status, AddStatus::Failed);
        assert!(core.document.assets.is_empty() && core.history.undo.is_empty());
        core.pan(40.0, 60.0);
        core.zoom_at(300.0, 200.0, 5.0);
        core.pointer_down(1, 300.0, 300.0, None, 0);
        assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Busy);
        assert!(core.document.assets.is_empty() && core.history.undo.is_empty());
        core.pointer_move(1, 390.0, 300.0, None, 4000);
        core.pointer_up(1, 8000);
        assert_eq!(core.add_images(&ticket, &[clean_item()]).status, AddStatus::Added);
        let EmbedPlace::Pinned { origin, size, .. } = &core.infinite_scene().embeds[0].place else { panic!() };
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
        assert!(core.document.assets.is_empty() && core.history.undo.is_empty());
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
            rect: [10.0, 15.0, 64.0, 48.0], window: 340.0, state: canvas_model::embed::FloatingState::Closed,
        };
        core.document.floating_embeds.push(closed.clone());
        core.publish();
        let original = core.embed_list_mut(Some(pid))[0].clone();
        let saved = core.save_document(&[5; 16]).unwrap();
        core.open_document(&saved).unwrap();
        assert_eq!(core.document.assets.len(), 2);
        assert_eq!(core.document.floating_embeds, [closed.clone()]);
        assert!(core.duplicate_page(1));
        let duplicate = core.snapshot().pages[2].scene.embeds[0].clone();
        assert_ne!(duplicate.id, original.id);
        assert_eq!(duplicate.content, original.content);
        core.undo();
        assert_eq!(core.list_pages().len(), 2);
        core.redo();
        assert!(core.move_page(1, 0));
        assert_eq!(core.snapshot().pages[0].scene.embeds.as_slice(), std::slice::from_ref(&original));
        core.undo();
        assert_eq!(core.snapshot().pages[1].scene.embeds.as_slice(), std::slice::from_ref(&original));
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
        assert_eq!(core.document.floating_embeds, [closed]);
    }

    #[test]
    fn add_rechecks_each_image_and_undo_restores_full_budget() {
        const MB: usize = 1 << 20;
        let x = clean_item();
        let d = sized_item(MB);
        let items = [sized_item(2 * MB), sized_item(5 * MB), x.clone(), d.clone(), sized_item(MB / 2), d];
        let mut core = Canvas::default();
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
        assert_eq!(core.document.assets.len(), 4);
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
        let history = core.history.undo.len();
        assert!(core.add_images(&ticket, &items).added.is_empty());
        assert_eq!(core.history.undo.len(), history);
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
        assert_eq!(core.document.assets.len(), 2);
        assert_eq!(core.snapshot().pages[0].scene.embeds[0].content, EmbedContent::Image { asset_id: id });
        for len in 20..100 {
            core.register_image_asset(sized_item(len).bytes.to_vec(), 64, 48, false).unwrap();
        }
        assert_eq!(core.snapshot().assets.len(), 2);
        assert_eq!(core.register_image_asset(item.bytes.to_vec(), 64, 48, false).unwrap(), id);
    }

    #[test]
    fn drawing_and_erasing_leave_images_and_delete_history_intact() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let id = add_centered(&mut core, &[clean_item()]).added[0];
        let before = core.infinite_scene().embeds.clone();
        for tool in [Tool::Draw, Tool::ErasePart, Tool::EraseStroke] {
            core.set_tool(tool);
            stroke_points(&mut core, 1, &[[450.0, 400.0], [550.0, 400.0]]);
            assert_eq!(core.infinite_scene().embeds, before);
        }
        assert!(core.delete_embed(id));
        assert!(core.snapshot().assets.is_empty());
        add_centered(&mut core, &[sized_item(99)]);
        core.undo();
        core.undo();
        assert_eq!(core.infinite_scene().embeds, before);
        assert_eq!(core.snapshot().assets[0].bytes, clean_item().bytes);
        core.redo();
        assert!(core.infinite_scene().embeds.is_empty());
        core.zoom_at(500.0, 400.0, 1e100);
        add_centered(&mut core, &[clean_item()]);
        assert!(core.set_infinite_zoom(false).is_some());
    }

    #[test]
    fn missing_image_ids_stay_reserved_across_delete_and_undo() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let id = add_centered(&mut core, &[clean_item()]).added[0];
        let mut document = std::sync::Arc::unwrap_or_clone(core.snapshot());
        document.assets.clear();
        let saved = canvas_format::serialize(&document, &core.view.camera, &[1; 16]).unwrap();
        core.open_document(&saved).unwrap();
        assert!(core.delete_embed(id));
        let other = core.register_image_asset(tiny_png(), 1, 1, false).unwrap();
        assert_ne!(other, 1);
        core.undo();
        assert!(core.infinite_scene().embeds[0].damaged);
        assert!(core.snapshot().assets.is_empty());
    }

    #[test]
    fn group_fits_width_and_restyles_merge_only_with_ink() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        gesture(&mut core, &[[400.0, 400.0], [600.0, 400.0]]);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        add_centered(&mut core, &vec![clean_item(); 10]);
        for (i, e) in core.infinite_scene().embeds.iter().enumerate() {
            let EmbedPlace::Pinned { origin, size, .. } = &e.place else { panic!() };
            assert_eq!(*size, [60.0, 45.0]);
            assert_eq!(core.view.camera.canvas_to_screen(origin, W, H)[0], 200.0 + 60.0 * i as f64);
        }
        let depth = core.history.undo.len();
        core.history.restyled = true;
        core.restyle_selection(false, Some(0x123456), None, true);
        core.restyle_selection(false, Some(0x654321), None, true);
        assert_eq!(core.history.undo.len(), depth + 1);
        core.undo();
        assert_eq!(core.infinite_scene().embeds.len(), 10);
        core.undo();
        assert!(core.infinite_scene().embeds.is_empty());
    }

    fn pinned_rect(core: &mut Canvas, id: u32) -> Option<[f64; 4]> {
        let frame = core.frame(W, H, 0);
        frame.pinned_embeds.iter().chain(frame.pages.iter().flat_map(|p| &p.pinned_embeds))
            .find(|e| e.id == id).map(|e| std::array::from_fn(|i| e.rect[i]))
    }

    fn floating_rect(core: &mut Canvas, id: u32) -> Option<[f64; 4]> {
        core.frame(W, H, 0).floating_embeds.iter().find(|e| e.id == id).map(|e| std::array::from_fn(|i| e.rect[i]))
    }

    fn near(a: [f64; 4], b: [f64; 4], px: f64) -> bool {
        a.iter().zip(b).all(|(x, y)| (x - y).abs() <= px)
    }

    fn zoomed_canvas(pages: bool, zoom: f64) -> (Canvas, u32) {
        let mut core = if pages { a4_pages_core(true) } else { Canvas::default() };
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
                let steps = core.history.undo.len();
                assert!(core.float_embed(id));
                assert_eq!(core.history.undo.len(), steps + 1);
                let floated = floating_rect(&mut core, id).unwrap();
                assert!(near(floated, pinned, 1.0), "{pages} {zoom}: {floated:?} {pinned:?}");
                assert_eq!(pinned_rect(&mut core, id), None);
                assert!(!core.float_embed(id));

                let shown = [floated[0] + 3.5, floated[1] + 2.25, floated[2], floated[3]];
                assert!(core.pin_embed(id, shown, None));
                assert_eq!(core.history.undo.len(), steps + 2);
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
        assert!(core.pin_embed(id, shown, None));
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
        let steps = core.history.undo.len();
        assert!(core.move_floating_embed(id, [10.0, 20.0, 64.0, 48.0], None, false));
        assert!(core.move_floating_embed(id, [30.0, 40.0, 64.0, 48.0], None, false));
        assert_eq!(core.history.undo.len(), steps);
        assert!(!core.can_undo());
        core.undo();
        assert_eq!(floating_rect(&mut core, id), Some([30.0, 40.0, 64.0, 48.0]));
        assert!(!core.pin_embed(id, [30.0, 40.0, 64.0, 48.0], None));
        core.pointer_down(9, 500.0, 400.0, None, 0);
        core.pointer_move(9, 540.0, 420.0, None, 4000);
        core.pointer_up(9, 8000);
        assert!(core.infinite_scene().has_ink());
        let steps = core.history.undo.len();
        assert!(core.move_floating_embed(id, [50.0, 60.0, 128.0, 96.0], None, true));
        assert_eq!(core.history.undo.len(), steps + 1);
        core.undo();
        assert_eq!(floating_rect(&mut core, id), Some(start));
        core.redo();
        assert_eq!(floating_rect(&mut core, id), Some([50.0, 60.0, 128.0, 96.0]));
        assert!(core.move_floating_embed(id, [50.0, 60.0, 128.0, 96.0], None, true));
        assert_eq!(core.history.undo.len(), steps + 1);
        for bad in [[f64::NAN, 0.0, 1.0, 1.0], [0.0, 0.0, 0.0, 1.0], [0.0, 0.0, 1.0, -1.0]] {
            assert!(!core.move_floating_embed(id, bad, None, true));
        }
    }

    #[test]
    fn a_website_pinned_resized_and_renewed_at_any_zoom_can_be_saved_and_opened() {
        let picture = |shade: u8| sized_item(100 + usize::from(shade));
        for zoom in [-40.0, -2.0, 0.0, 2.5, 40.0] {
            let mut core = Canvas::default();
            core.frame(W, H, 0);
            core.document.infinite_zoom = true;
            core.set_zoom_log10(zoom, false);
            let id = core.add_web("a.example", "https://a.example/", [10.0, 20.0, 400.0, 300.0]).unwrap();
            assert!(core.pin_web(id, [10.0, 20.0, 400.0, 300.0], None, &picture(1)), "{zoom}");
            assert!(core.resize_pinned_embed(id, [10.0, 69.0, 700.0, 500.0], Some(700.0), true), "{zoom}");
            assert!(core.renew_web(id, "https://a.example/b", &picture(2)), "{zoom}");
            let bytes = core.save_document(&[7; 16]).unwrap();
            let kept = core.infinite_scene().embeds.clone();
            core.new_canvas();
            core.open_document(&bytes).unwrap();
            assert_eq!(core.infinite_scene().embeds, kept, "{zoom}");
        }
    }

    fn floating_state(core: &mut Canvas, id: u32) -> Option<FloatingState> {
        core.frame(W, H, 0).floating_embeds.iter().find(|e| e.id == id).map(|e| e.state)
    }

    #[test]
    fn go_to_embed_frames_selects_and_keeps_the_previous_view() {
        for pages in [false, true] {
            let (mut core, id) = zoomed_canvas(pages, 1.0);
            core.zoom_at(W / 2.0, H / 2.0, 16.0);
            let previous = core.view.camera.clone();
            let undo = core.history.undo.len();
            let history = core.view.view_history.len();
            assert!(!core.go_to_embed(id, 0.0, H, [0.0; 2]));
            assert!(!core.go_to_embed(u32::MAX, W, H, [0.0; 2]));
            assert_eq!(core.view.view_history.len(), history);
            assert!(core.go_to_embed(id, W - 320.0, H, [-160.0, 0.0]));
            assert_eq!(core.view.view_history.len(), history + 1);
            assert_eq!(core.interaction.select.embeds(), [id]);
            let [x, y, w, h] = core.selected_embed_rects()[0].1;
            assert!(x >= 0.0 && y >= 0.0 && x + w <= W - 320.0 && y + h <= H);
            assert_eq!(core.history.undo.len(), undo);
            assert!(core.view_back());
            assert_eq!(core.view.camera, previous);
            assert_eq!(core.view.view_history.len(), history);
        }
    }

    #[test]
    fn previous_view_restores_a_go_to_outside_page_pan_limits() {
        let (mut core, id) = zoomed_canvas(true, 1.0);
        let (scene, index) = core.find_embed(id).unwrap();
        let EmbedPlace::Pinned { origin, .. } = &mut core.embed_list_mut(scene)[index].place else { panic!("expected pinned image"); };
        *origin = origin.shifted_from_level([20_000.0, 0.0], 0);
        assert!(core.go_to_embed(id, W, H, [0.0; 2]));
        let framed = core.view.camera.clone();
        core.home();
        assert_ne!(core.view.camera, framed);
        assert!(core.view_back());
        assert_eq!(core.view.camera, framed);
    }

    #[test]
    fn floating_clipboard_uses_the_pinned_paste_path_and_cut_can_undo() {
        let (mut core, id) = zoomed_canvas(false, 1.0);
        assert!(core.float_embed(id));
        assert!(!core.go_to_embed(id, W, H, [0.0; 2]));
        assert!(core.copy_floating_embed(id, false));
        core.paste(100.0, 200.0);
        let copy = core.interaction.select.embeds()[0];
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
        assert!(core.move_floating_embed(ids[0], [12.5, 80.25, 64.0, 48.0], None, true));
        core.undo();
        let (undo, redo) = (core.history.undo.len(), core.history.redo.len());
        assert!(core.set_floating_embed_state(ids[1], FloatingState::Minimized));
        assert!(core.set_floating_embed_state(ids[2], FloatingState::Closed));
        assert!(!core.set_floating_embed_state(ids[2], FloatingState::Closed));
        assert!(!core.set_floating_embed_state(ids[3], FloatingState::Closed));
        assert_eq!((core.history.undo.len(), core.history.redo.len()), (undo, redo));
        let states = |core: &mut Canvas| ids[..3].iter().map(|&id| floating_state(core, id)).collect::<Vec<_>>();
        let expected = [Some(FloatingState::Open), Some(FloatingState::Minimized), Some(FloatingState::Closed)];
        assert_eq!(states(&mut core), expected);

        let list = core.list_embeds();
        let saved = core.save_document(&[9; 16]).unwrap();
        let mut reopened = Canvas::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(reopened.list_embeds(), list);
        assert_eq!(reopened.document.floating_embeds, core.document.floating_embeds);
        assert_eq!(states(&mut reopened), expected);
    }

    #[test]
    fn undo_and_redo_keep_floating_states_and_reopen_unpinned_ones() {
        let (mut core, id) = zoomed_canvas(false, 1.0);
        assert!(core.float_embed(id));
        let start = floating_rect(&mut core, id).unwrap();
        assert!(core.move_floating_embed(id, [10.0, 20.0, 64.0, 48.0], None, true));
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        core.undo();
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
        assert_eq!(floating_rect(&mut core, id), Some(start));
        core.redo();
        assert_eq!(floating_state(&mut core, id), Some(FloatingState::Minimized));
        assert!(core.set_floating_embed_state(id, FloatingState::Open));
        assert!(core.pin_embed(id, [10.0, 20.0, 64.0, 48.0], None));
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
        let steps = core.history.undo.len();
        assert!(core.move_floating_embed(id, [30.0, 40.0, 64.0, 48.0], None, false));
        assert!(!core.can_undo());
        assert!(core.set_floating_embed_state(id, FloatingState::Minimized));
        assert!(core.can_undo());
        assert_eq!(core.history.undo.len(), steps + 1);
        assert!(!core.move_floating_embed(id, [50.0, 60.0, 64.0, 48.0], None, false));
        assert!(!core.move_floating_embed(id, [50.0, 60.0, 64.0, 48.0], None, true));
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
        for &id in &pinned {
            assert!(core.resize_pinned_embed(id, [450.0, 350.0, 80.0, 60.0], None, true));
        }
        let floats = add_centered(&mut core, &[clean_item(), clean_item(), clean_item(), clean_item()]).added;
        for &id in &floats { assert!(core.float_embed(id)); }
        core.document.floating_embeds[1].place = EmbedPlace::Floating { rect: [0.0, 0.0, 9.0, 9.0], window: 340.0, state: FloatingState::Minimized };
        core.publish();
        let hidden = floats[1];
        let open = [floats[0], floats[2], floats[3]];
        let pid = core.list_embeds()[4].page_index.map(|_| core.frame(W, H, 0).pages[0].page_id).unwrap();

        let pinned_order = |core: &mut Canvas| order(core.embed_list_mut(Some(pid)));
        let open_order = |core: &Canvas| order(&core.document.floating_embeds).into_iter().filter(|id| *id != hidden).collect::<Vec<_>>();
        let [a, b, c] = pinned[..] else { unreachable!() };
        let [x, y, z] = open;
        let cases = [
            (b, LayerStep::Up, vec![a, c, b]), (b, LayerStep::Down, vec![b, a, c]),
            (a, LayerStep::Top, vec![b, c, a]), (c, LayerStep::Bottom, vec![c, a, b]),
        ];
        for (id, step, want) in cases {
            let steps = core.history.undo.len();
            assert!(core.reorder_embed(id, step));
            assert_eq!(pinned_order(&mut core), want);
            assert_eq!(core.history.undo.len(), steps + 1);
            core.undo();
            assert_eq!(pinned_order(&mut core), vec![a, b, c]);
            core.redo();
            assert_eq!(pinned_order(&mut core), want);
            core.undo();
        }
        for (id, step) in [(c, LayerStep::Up), (c, LayerStep::Top), (a, LayerStep::Down), (a, LayerStep::Bottom)] {
            let steps = core.history.undo.len();
            assert!(!core.reorder_embed(id, step));
            assert_eq!(core.history.undo.len(), steps);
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
            assert_eq!(order(&core.document.floating_embeds), vec![x, hidden, y, z]);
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
        let mut reopened = Canvas::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(reopened.list_embeds(), list);
    }

    #[test]
    fn every_document_command_publishes_what_a_save_writes() {
        let same = |core: &Canvas, what: &str| {
            assert!(core.idle(), "{what}");
            let cam = &core.view.camera;
            let published = canvas_format::serialize(&core.snapshot(), cam, &[1; 16]).unwrap();
            let fresh = canvas_format::serialize(&core.document_now(), cam, &[1; 16]).unwrap();
            assert!(published == fresh, "{what} left the published snapshot stale");
        };
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let run = |core: &mut Canvas, what: &str, f: &dyn Fn(&mut Canvas)| { f(core); same(core, what); };
        run(&mut core, "load scene", &|c| c.load_scene(3, 40));
        run(&mut core, "draw", &|c| gesture(c, &[[300.0, 300.0], [400.0, 320.0], [500.0, 300.0]]));
        run(&mut core, "infinite zoom", &|c| { c.set_infinite_zoom(true); });
        run(&mut core, "paper", &|c| {
            assert!(c.set_paper(PaperSpecOut { pattern: PaperPattern::Grid, ..PaperSpecOut::default() }, true).is_none());
        });
        run(&mut core, "bookmark", &|c| assert!(c.save_bookmark("a".into()).is_none()));
        run(&mut core, "rename bookmark", &|c| assert!(c.rename_bookmark(0, "b".into()).is_none()));
        run(&mut core, "delete bookmark", &|c| assert!(c.delete_bookmark(0)));
        run(&mut core, "add image", &|c| { add_centered(c, &[clean_item()]); });
        let id = core.list_embeds()[0].id;
        run(&mut core, "float", &|c| assert!(c.float_embed(id)));
        run(&mut core, "clone image", &|c| { assert!(c.clone_embed(id).is_some()); });
        run(&mut core, "reorder", &|c| assert!(c.reorder_embed(id, LayerStep::Top)));
        run(&mut core, "drag floating", &|c| {
            let EmbedPlace::Floating { rect, .. } = c.document.floating_embeds[0].place else { panic!() };
            assert!(c.move_floating_embed(id, [rect[0] + 9.0, rect[1], rect[2], rect[3]], None, false));
            assert!(c.move_floating_embed(id, [rect[0] + 9.0, rect[1], rect[2], rect[3]], None, true));
        });
        run(&mut core, "minimize", &|c| assert!(c.set_floating_embed_state(id, canvas_model::embed::FloatingState::Minimized)));
        run(&mut core, "reopen", &|c| assert!(c.set_floating_embed_state(id, canvas_model::embed::FloatingState::Open)));
        run(&mut core, "pin", &|c| assert!(c.pin_embed(id, [100.0, 100.0, 64.0, 48.0], None)));
        run(&mut core, "delete image", &|c| assert!(c.delete_embed(id)));
        run(&mut core, "select", &|c| { c.set_tool(Tool::Select); lasso(c, 250.0, 250.0, 550.0, 350.0); });
        assert!(core.selection_count() > 0);
        run(&mut core, "nudge", &|c| c.nudge_selection(5.0, 0.0));
        run(&mut core, "resize step", &|c| c.resize_selection_step(4.0));
        run(&mut core, "drag selection", &|c| {
            let ([l, t, r, b], _) = c.selection_box().unwrap();
            let (x, y) = ((l + r) / 2.0, (t + b) / 2.0);
            gesture(c, &[[x, y], [x + 20.0, y + 10.0], [x + 40.0, y + 20.0]]);
        });
        run(&mut core, "restyle", &|c| c.restyle_selection(false, Some(0xFF00_00FF), None, false));
        run(&mut core, "restyle merge", &|c| c.restyle_selection(false, None, Some(9.0), true));
        run(&mut core, "clone", &|c| c.clone_selection());
        run(&mut core, "cut", &|c| c.cut_selection());
        run(&mut core, "paste", &|c| c.paste(500.0, 500.0));
        run(&mut core, "delete selection", &|c| c.delete_selection());
        run(&mut core, "erase", &|c| {
            c.set_tool(Tool::EraseStroke);
            gesture(c, &[[200.0, 0.0], [200.0, 800.0], [800.0, 800.0], [800.0, 0.0]]);
        });
        run(&mut core, "undo", &|c| c.undo());
        run(&mut core, "redo", &|c| c.redo());
        run(&mut core, "pages", &|c| *c = a4_pages_core(false));
        run(&mut core, "draw on page", &|c| gesture(c, &[[300.0, 300.0], [400.0, 320.0], [500.0, 300.0]]));
        run(&mut core, "add page", &|c| { c.add_page(true); });
        run(&mut core, "duplicate page", &|c| assert!(c.duplicate_page(0)));
        run(&mut core, "move page", &|c| assert!(c.move_page(0, 2)));
        run(&mut core, "page paper", &|c| {
            assert!(c.set_paper(PaperSpecOut { pattern: PaperPattern::Dotted, ..PaperSpecOut::default() }, false).is_none());
        });
        run(&mut core, "cover", &|c| {
            assert!(c.set_cover(CoverSpecOut { has_cover: true, built_in_design: Some(0), ..CoverSpecOut::none() }).is_none());
        });
        run(&mut core, "delete page", &|c| assert!(c.delete_page(1).is_none()));
        run(&mut core, "undo page", &|c| c.undo());
        run(&mut core, "reopen saved", &|c| {
            let bytes = c.save_document(&[1; 16]).unwrap();
            c.open_document(&bytes).unwrap();
        });
        run(&mut core, "new canvas", &|c| c.new_canvas());
    }
}

#[cfg(test)]
mod ink_load_tests {
    use super::*;
    use canvas_model::stroke::Stroke;
    use crate::frames::Canvas;

    const W: f64 = 1920.0;
    const H: f64 = 1080.0;

    fn rebuilt(frame: &FrameOut) -> usize {
        frame.tiles.iter().filter(|tile| tile.changed_mesh.is_some()).count()
    }

    fn gesture(core: &mut Canvas, id: u64, points: &[[f64; 2]], each: &mut dyn FnMut(&mut Canvas, usize)) {
        core.pointer_down(id, points[0][0], points[0][1], None, 0);
        for (i, p) in points.iter().enumerate().skip(1) {
            core.pointer_move(id, p[0], p[1], None, i as u64 * 8_000);
            each(core, i);
        }
        core.pointer_up(id, points.len() as u64 * 8_000);
    }

    fn loaded(count: usize, zoom: f64) -> Canvas {
        let mut core = Canvas::default();
        core.frame(W, H, 8_333);
        core.zoom_at(W / 2.0, H / 2.0, zoom);
        let columns = (count as f64 * W / H).sqrt().ceil() as usize;
        let step = [(W - 80.0) / columns as f64, (H - 80.0) / (count / columns + 1) as f64];
        for i in 0..count {
            let at = [40.0 + step[0] * (i % columns) as f64, 40.0 + step[1] * (i / columns) as f64];
            let anchor = core.view.camera.screen_to_canvas(at[0], at[1], W, H).at_level(core.view.camera.view_level);
            let unit = 1.0 / core.view.camera.zoom;
            let mut stroke = Stroke::new(anchor, (1.5 * unit) as f32, core.view.camera.zoom);
            stroke.push(0.0, 0.0, None, 0);
            stroke.push((step[0] * 0.8 * unit) as f32, (step[1] * 0.5 * unit) as f32, None, 10);
            core.infinite_scene_mut().add(stroke);
        }
        core.publish();
        core
    }

    fn writes_without_rebuilding_settled_ink(core: &mut Canvas, label: &str) {
        core.set_tool(Tool::Draw);
        let line: Vec<[f64; 2]> = (0..40).map(|i| [600.0 + 12.0 * f64::from(i), 500.0 + 4.0 * f64::from(i)]).collect();
        gesture(core, 3, &line, &mut |core, i| {
            let frame = core.frame(W, H, 8_333);
            assert_eq!(rebuilt(&frame), 0, "{label}: pen frame {i} rebuilt settled tiles");
            assert!(!frame.active_mesh.indices.is_empty(), "{label}: pen frame {i} lost the live stroke");
        });
        let landed = rebuilt(&core.frame(W, H, 8_333));
        assert!((1..=2).contains(&landed), "{label}: lifting the pen rebuilt {landed} tiles");
        assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: the frame after the pen kept rebuilding");
    }

    fn duplicates_and_writes(count: usize, zoom: f64) {
        let label = format!("{count} strokes at {zoom}x");
        let mut core = loaded(count, zoom);
        let tiles = core.frame(W, H, 8_333).tiles.len();
        assert!(tiles >= count / 512, "{label}: only {tiles} tiles on screen");
        for pan in [[0.0, 0.0], [3.0, 2.0], [-7.5, 4.25]] {
            core.pan(pan[0], pan[1]);
            assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: panning by {pan:?} rebuilt tiles");
        }
        writes_without_rebuilding_settled_ink(&mut core, &label);

        core.set_tool(Tool::Select);
        gesture(&mut core, 9, &[[2.0, 2.0], [W - 2.0, 2.0], [W - 2.0, H - 2.0], [2.0, H - 2.0], [2.0, 3.0]], &mut |_, _| {});
        let selected = core.selection_count() as usize;
        assert!(selected > count, "{label}: lasso picked {selected}");
        core.clone_selection();
        assert_eq!(core.selection_count() as usize, selected, "{label}: the clone is selected");
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), count + 1 + selected, "{label}: clone count");
        core.frame(W, H, 8_333);
        assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: the frame after cloning kept rebuilding");

        let (b, _) = core.selection_box().unwrap();
        let grip = [(b[0] + b[2]) / 2.0, (b[1] + b[3]) / 2.0];
        let path: Vec<[f64; 2]> = (0..12).map(|i| [grip[0] + 9.0 * f64::from(i), grip[1] + 5.0 * f64::from(i)]).collect();
        gesture(&mut core, 4, &path, &mut |core, i| {
            let frame = core.frame(W, H, 8_333);
            let selection = frame.selection.as_ref().expect("dragging keeps the selection");
            if i > 1 {
                assert_eq!(rebuilt(&frame), 0, "{label}: drag frame {i} rebuilt tiles");
                assert!(selection.mesh.is_none(), "{label}: drag frame {i} resent the dragged mesh");
            }
        });
        core.frame(W, H, 8_333);
        assert_eq!(rebuilt(&core.frame(W, H, 8_333)), 0, "{label}: the frame after dragging kept rebuilding");

        core.clear_selection();
        writes_without_rebuilding_settled_ink(&mut core, &format!("{label} after cloning"));
    }

    #[test]
    fn ten_thousand_strokes_duplicate_and_write_at_fractional_zoom() {
        duplicates_and_writes(10_000, 0.45158);
    }

    #[test]
    fn ten_thousand_strokes_duplicate_and_write_at_normal_zoom() {
        duplicates_and_writes(10_000, 1.0);
    }

    #[test]
    fn hundred_thousand_strokes_duplicate_and_write_at_fractional_zoom() {
        duplicates_and_writes(100_000, 0.45158);
    }

    #[test]
    fn hundred_thousand_strokes_duplicate_and_write_at_normal_zoom() {
        duplicates_and_writes(100_000, 1.0);
    }
}

#[cfg(test)]
mod affine_duplicate_tests {
    use std::sync::Arc;
    use super::*;
    use super::selection_tests::{gesture, H, W};

    fn line_points(a: [f64; 2], b: [f64; 2], steps: usize) -> Vec<[f64; 2]> {
        (0..steps)
            .map(|i| {
                let t = i as f64 / (steps - 1) as f64;
                [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]
            })
            .collect()
    }

    fn draw_stroke(core: &mut Canvas, pts: &[[f64; 2]]) {
        core.set_tool(Tool::Draw);
        gesture(core, pts);
    }

    fn all_strokes(scene: &canvas_model::scene::Scene) -> Vec<&canvas_model::scene::TileStroke> {
        let mut out = Vec::new();
        for tile in scene.tiles() {
            for stroke in &tile.strokes {
                out.push(stroke);
            }
        }
        out
    }

    #[test]
    fn persistent_affine_duplicate_preserves_shared_root_across_transforms_and_release() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let s1 = line_points([200.0, 220.0], [320.0, 220.0], 16);
        let s2 = line_points([220.0, 260.0], [300.0, 340.0], 16);
        draw_stroke(&mut core, &s1);
        draw_stroke(&mut core, &s2);
        core.frame(W, H, 0);

        let orig_roots: Vec<_> = all_strokes(core.infinite_scene())
            .into_iter()
            .map(|s| Arc::clone(s.shared_points().root()))
            .collect();
        assert_eq!(orig_roots.len(), 2);

        core.set_tool(Tool::Select);
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[180.0, 200.0], [340.0, 360.0]]);
        assert_eq!(core.selection_count(), 2);

        core.clone_selection();
        assert_eq!(core.selection_count(), 2);
        let pivot = [400.0, 300.0];
        let transforms: [([f64; 4], [f64; 2]); 6] = [
            ([1.0, 0.0, 0.0, 1.0], [45.0, -20.0]),
            ([0.4f64.cos(), -0.4f64.sin(), 0.4f64.sin(), 0.4f64.cos()], [0.0, 0.0]),
            ([1.25, 0.0, 0.0, 1.25], [0.0, 0.0]),
            ([0.6, 0.0, 0.0, 1.35], [0.0, 0.0]),
            ([-1.0, 0.0, 0.0, 1.0], [0.0, 0.0]),
            ([1.0, 0.3, -0.15, 1.0], [12.0, 8.0]),
        ];
        for (linear, d) in transforms {
            core.transform_selection_affine(pivot, linear, d);
        }
        for _ in 0..8 {
            core.transform_selection_affine(pivot, [1.02, 0.05, -0.02, 0.98], [3.0, -1.5]);
        }
        core.frame(W, H, 0);
        core.clear_selection();
        core.frame(W, H, 0);

        let strokes = all_strokes(core.infinite_scene());
        assert_eq!(strokes.len(), 4);
        let copies: Vec<_> = strokes.iter().filter(|s| s.shared_points().is_lazy_shared()).collect();
        assert_eq!(copies.len(), 2);
        for (copy, orig_root) in copies.iter().zip(orig_roots.iter()) {
            assert!(Arc::ptr_eq(copy.shared_points().root(), orig_root));
        }
    }

    #[test]
    fn left_edge_squeeze_with_right_edge_fixed_rotate_release_and_partial_edit() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let s1 = line_points([140.0, 200.0], [260.0, 200.0], 16);
        let s2 = line_points([140.0, 320.0], [260.0, 320.0], 16);
        draw_stroke(&mut core, &s1);
        draw_stroke(&mut core, &s2);
        core.frame(W, H, 0);

        let orig_ink_before = crate::scene::ink(core.infinite_scene());
        let orig_roots: Vec<_> = all_strokes(core.infinite_scene())
            .into_iter()
            .map(|s| Arc::clone(s.shared_points().root()))
            .collect();
        assert_eq!(orig_roots.len(), 2);

        core.set_tool(Tool::Select);
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[120.0, 180.0], [280.0, 340.0]]);
        assert_eq!(core.selection_count(), 2);

        core.clone_selection();
        assert_eq!(core.selection_count(), 2);
        core.transform_selection_affine([0.0, 0.0], [1.0, 0.0, 0.0, 1.0], [260.0, 0.0]);
        let box_before_squeeze = core.infinite_scene().screen_bounds(
            &core.view.camera,
            [W, H],
            core.interaction.select.strokes(),
        );

        let right_edge = box_before_squeeze[2];
        let mid_y = (box_before_squeeze[1] + box_before_squeeze[3]) * 0.5;
        core.transform_selection_affine([right_edge, mid_y], [0.5, 0.0, 0.0, 1.0], [0.0, 0.0]);
        let box_after_squeeze = core.infinite_scene().screen_bounds(
            &core.view.camera,
            [W, H],
            core.interaction.select.strokes(),
        );
        assert!(
            (box_after_squeeze[2] - right_edge).abs() < 1.0,
            "before={box_before_squeeze:?} after={box_after_squeeze:?} right_edge={right_edge}"
        );
        let expected_left = (box_before_squeeze[0] + right_edge) * 0.5;
        assert!(
            (box_after_squeeze[0] - expected_left).abs() < 1.0,
            "before={box_before_squeeze:?} after={box_after_squeeze:?} expected_left={expected_left}"
        );

        let rot_pivot = [
            (box_after_squeeze[0] + box_after_squeeze[2]) * 0.5,
            (box_after_squeeze[1] + box_after_squeeze[3]) * 0.5,
        ];
        let theta = 0.45f64;
        core.transform_selection_affine(
            rot_pivot,
            [theta.cos(), -theta.sin(), theta.sin(), theta.cos()],
            [0.0, 0.0],
        );
        let (box_after_rot, _) = core.selection_box().expect("rotated box");
        let after_rot_frame = core.frame(W, H, 0);
        assert!(!after_rot_frame.tiles.is_empty());

        core.clear_selection();
        core.frame(W, H, 0);

        let after_release_strokes = all_strokes(core.infinite_scene());
        assert_eq!(after_release_strokes.len(), 4);
        assert!(Arc::ptr_eq(after_release_strokes[2].shared_points().root(), &orig_roots[0]));
        assert!(Arc::ptr_eq(after_release_strokes[3].shared_points().root(), &orig_roots[1]));
        assert!(after_release_strokes[2].shared_points().is_lazy_shared());
        assert!(after_release_strokes[3].shared_points().is_lazy_shared());

        let cam = &core.view.camera;
        let bounds = core
            .infinite_scene()
            .content_bounds(&cam.pos, cam.view_level, cam.zoom)
            .expect("scene bounds");
        assert!(bounds[2] > bounds[0] + 200.0);

        core.set_tool(Tool::Select);
        core.set_select_mode(SelectMode::Rectangle);
        gesture(
            &mut core,
            &[[box_after_rot[0] - 4.0, box_after_rot[1] - 4.0], [box_after_rot[2] + 4.0, box_after_rot[3] + 4.0]],
        );
        assert_eq!(core.selection_count(), 2);
        core.clear_selection();

        let copy_a_pts: Vec<_> = {
            let s = all_strokes(core.infinite_scene())[2];
            let tile = &core.infinite_scene().tiles()[1];
            let cam = &core.view.camera;
            let [ox, oy] = cam.canvas_to_screen(&tile.origin, W, H);
            let scale = cam.zoom * 2.0f64.powi((cam.view_level - tile.origin.level) as i32);
            s.iter_points()
                .map(|p| [ox + f64::from(s.offset[0] + p.x) * scale, oy + f64::from(s.offset[1] + p.y) * scale])
                .collect()
        };
        let mid_pt = copy_a_pts[copy_a_pts.len() / 2];

        core.set_tool(Tool::ErasePart);
        gesture(
            &mut core,
            &[[mid_pt[0], mid_pt[1] - 25.0], [mid_pt[0], mid_pt[1] + 25.0]],
        );
        core.frame(W, H, 0);

        let after_edit = all_strokes(core.infinite_scene());
        assert!(after_edit.len() >= 4);
        assert_eq!(crate::scene::ink(core.infinite_scene())[..2], orig_ink_before[..2]);
        let shared_b_count = after_edit
            .iter()
            .filter(|s| s.shared_points().is_lazy_shared() && Arc::ptr_eq(s.shared_points().root(), &orig_roots[1]))
            .count();
        assert_eq!(shared_b_count, 1);
        let shared_a_count = after_edit
            .iter()
            .filter(|s| s.shared_points().is_lazy_shared() && Arc::ptr_eq(s.shared_points().root(), &orig_roots[0]))
            .count();
        assert_eq!(shared_a_count, 0);

        let edited_ink = crate::scene::ink(core.infinite_scene());
        let saved = core.save_document(&[9; 16]).expect("save document");
        let export_before = canvas_export::geometry(
            &core.export_snapshot(W, H).0,
            crate::export::ExportRange::Screen,
            None,
            None,
            crate::export::ExportUnit::Px,
        );
        assert!(!export_before.pages.is_empty());

        let mut reopened = Canvas::default();
        reopened.open_document(&saved).expect("reopen document");
        reopened.frame(W, H, 0);
        let reopened_ink = crate::scene::ink(reopened.infinite_scene());
        assert_eq!(reopened_ink.len(), edited_ink.len());
        let export_after = canvas_export::geometry(
            &reopened.export_snapshot(W, H).0,
            crate::export::ExportRange::Screen,
            None,
            None,
            crate::export::ExportUnit::Px,
        );
        assert_eq!(export_before.pages.len(), export_after.pages.len());
        assert_eq!(export_before.pages[0].strokes.len(), export_after.pages[0].strokes.len());

        core.undo();
        let after_undo_edit = all_strokes(core.infinite_scene());
        assert_eq!(after_undo_edit.len(), 4);
        assert!(Arc::ptr_eq(after_undo_edit[2].shared_points().root(), &orig_roots[0]));
        assert!(Arc::ptr_eq(after_undo_edit[3].shared_points().root(), &orig_roots[1]));

        core.redo();
        assert_eq!(crate::scene::ink(core.infinite_scene()).len(), edited_ink.len());
    }

    #[test]
    fn short_strokes_and_read_duplicates_keep_shared_roots_through_affines_release_and_undo() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        draw_stroke(&mut core, &[[150.0, 150.0]]);
        draw_stroke(&mut core, &[[170.0, 170.0], [210.0, 170.0]]);
        draw_stroke(&mut core, &[[170.0, 210.0], [200.0, 220.0], [230.0, 210.0]]);
        let long = line_points([170.0, 260.0], [310.0, 260.0], 24);
        draw_stroke(&mut core, &long);
        core.frame(W, H, 0);

        let orig_roots: Vec<_> = all_strokes(core.infinite_scene())
            .into_iter()
            .map(|s| Arc::clone(s.shared_points().root()))
            .collect();
        assert_eq!(orig_roots.len(), 4);

        core.set_tool(Tool::Select);
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[130.0, 130.0], [330.0, 290.0]]);
        assert_eq!(core.selection_count(), 4);

        core.clone_selection();
        assert_eq!(core.selection_count(), 4);
        for s in all_strokes(core.infinite_scene()).into_iter().skip(4) {
            let _ = s.points();
        }
        core.transform_selection_affine([250.0, 220.0], [0.7, 0.2, -0.1, 1.3], [80.0, 20.0]);
        core.clear_selection();
        core.frame(W, H, 0);

        let strokes = all_strokes(core.infinite_scene());
        assert_eq!(strokes.len(), 8);
        for (copy, orig_root) in strokes[4..8].iter().zip(orig_roots.iter()) {
            assert!(Arc::ptr_eq(copy.shared_points().root(), orig_root));
        }

        core.set_tool(Tool::Select);
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[180.0, 100.0], [520.0, 420.0]]);
        let picked = core.selection_count();
        assert!(picked >= 4);
        core.transform_selection_affine([320.0, 240.0], [1.0, 0.0, 0.0, 1.0], [30.0, -15.0]);
        core.clear_selection();

        core.undo();
        let after_undo = all_strokes(core.infinite_scene());
        assert_eq!(after_undo.len(), 8);
        for (copy, orig_root) in after_undo[4..8].iter().zip(orig_roots.iter()) {
            assert!(Arc::ptr_eq(copy.shared_points().root(), orig_root));
        }
    }

    #[test]
    fn opt_in_retained_tile_handoff_skips_mesh_resend_when_acked_and_resends_on_any_invalidation() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        for i in 0..80 {
            let y = 120.0 + (i as f64) * 3.0;
            draw_stroke(&mut core, &[[140.0, y], [240.0, y]]);
        }
        core.frame(W, H, 0);

        core.set_tool(Tool::Select);
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[120.0, 100.0], [260.0, 400.0]]);
        assert_eq!(core.selection_count(), 80);

        core.clone_selection();
        let after_clone = core.frame(W, H, 0);
        let acks: Vec<(u64, u64)> = after_clone
            .tiles
            .iter()
            .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
            .collect();
        assert!(!acks.is_empty());

        let (b, _) = core.selection_box().expect("cloned box");
        let c = [(b[0] + b[2]) * 0.5, (b[1] + b[3]) * 0.5];

        core.acknowledge_retained_tiles(&acks);
        gesture(&mut core, &[c, [c[0] + 60.0, c[1] + 20.0]]);
        let retained_drop = core.frame(W, H, 0);
        assert!(retained_drop.tiles.iter().all(|t| t.changed_mesh.is_none()));
        assert!(retained_drop.tiles.iter().all(|t| t.content_generation.is_some()));

        let stale: Vec<(u64, u64)> = acks.iter().map(|&(id, g)| (id, g + 9999)).collect();
        core.acknowledge_retained_tiles(&stale);
        gesture(&mut core, &[[c[0] + 60.0, c[1] + 20.0], [c[0] + 100.0, c[1] + 40.0]]);
        let stale_drop = core.frame(W, H, 0);
        assert!(stale_drop.tiles.iter().any(|t| t.changed_mesh.is_some()));

        let fresh_acks: Vec<(u64, u64)> = stale_drop
            .tiles
            .iter()
            .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
            .collect();
        core.acknowledge_retained_tiles(&fresh_acks);
        core.transform_selection_affine([c[0] + 100.0, c[1] + 40.0], [0.5, 0.0, 0.0, 1.0], [0.0, 0.0]);
        let squeezed = core.frame(W, H, 0);
        assert!(squeezed.tiles.iter().any(|t| t.changed_mesh.is_some()));

        core.undo();
        let undo_squeeze = core.frame(W, H, 0);
        assert!(undo_squeeze.tiles.iter().any(|t| t.changed_mesh.is_some()));

        let post_undo_acks: Vec<(u64, u64)> = undo_squeeze
            .tiles
            .iter()
            .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
            .collect();
        core.acknowledge_retained_tiles(&post_undo_acks);
        core.undo();
        let retained_undo = core.frame(W, H, 0);
        assert!(retained_undo.tiles.iter().all(|t| t.changed_mesh.is_none()));

        core.redo();
        let retained_redo = core.frame(W, H, 0);
        assert!(retained_redo.tiles.iter().all(|t| t.changed_mesh.is_none()));

        core.acknowledge_retained_tiles(&[]);
        core.invalidate_tiles();
        let invalidated = core.frame(W, H, 0);
        assert!(invalidated.tiles.iter().any(|t| t.changed_mesh.is_some()));
    }

    #[test]
    fn retained_handoff_transfer_bytes_legacy_cancel_partial_and_export_parity() {
        fn mesh_bytes(frame: &FrameOut) -> (usize, usize) {
            let mut count = 0usize;
            let mut bytes = 0usize;
            for t in &frame.tiles {
                if let Some(m) = &t.changed_mesh {
                    count += 1;
                    bytes += m.vertices.len() * 4
                        + m.indices.len() * 4
                        + m.outline_points.len() * 4
                        + m.outline_counts.len() * 4;
                }
            }
            (count, bytes)
        }

        let mut core = Canvas::default();
        core.frame(W, H, 0);
        for i in 0..80 {
            let y = 120.0 + (i as f64) * 3.0;
            draw_stroke(&mut core, &[[140.0, y], [240.0, y]]);
        }
        core.frame(W, H, 0);

        core.set_tool(Tool::Select);
        core.set_select_mode(SelectMode::Rectangle);
        gesture(&mut core, &[[120.0, 100.0], [260.0, 400.0]]);
        assert_eq!(core.selection_count(), 80);

        core.clone_selection();
        let after_clone = core.frame(W, H, 0);
        let (clone_meshes, clone_bytes) = mesh_bytes(&after_clone);
        assert!(clone_meshes > 0 && clone_bytes > 0);

        let (b, _) = core.selection_box().expect("cloned box");
        let c = [(b[0] + b[2]) * 0.5, (b[1] + b[3]) * 0.5];
        gesture(&mut core, &[c, [c[0] + 40.0, c[1] + 10.0]]);
        let legacy_drop = core.frame(W, H, 0);
        let (legacy_meshes, legacy_bytes) = mesh_bytes(&legacy_drop);
        assert!(legacy_meshes > 0 && legacy_bytes > 0);

        let acks: Vec<(u64, u64)> = legacy_drop
            .tiles
            .iter()
            .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
            .collect();
        core.acknowledge_retained_tiles(&acks);
        let (b2, _) = core.selection_box().expect("moved box");
        let c2 = [(b2[0] + b2[2]) * 0.5, (b2[1] + b2[3]) * 0.5];
        gesture(&mut core, &[c2, [c2[0] + 50.0, c2[1] + 25.0]]);
        let fast_drop = core.frame(W, H, 0);
        assert_eq!(mesh_bytes(&fast_drop), (0, 0));

        let saved = core.save_document(&[9; 16]).expect("save");
        let mut reopened = Canvas::default();
        reopened.open_document(&saved).expect("reopen");
        let reopened_frame = reopened.frame(W, H, 0);
        assert_eq!(reopened_frame.tiles.len(), fast_drop.tiles.len());

        selection_tests::pull(&mut core, Corner::Size, [-40.0, 40.0]);
        let resized = core.frame(W, H, 0);
        assert!(mesh_bytes(&resized).0 > 0);

        let (b4, _) = core.selection_box().expect("box before rotate");
        let top = [(b4[0] + b4[2]) * 0.5, b4[1] - 40.0];
        let acks_rot: Vec<(u64, u64)> = resized
            .tiles
            .iter()
            .filter_map(|t| t.content_generation.map(|g| (t.id, g)))
            .collect();
        core.acknowledge_retained_tiles(&acks_rot);
        core.pointer_down(91, top[0], top[1], None, 10_030_000);
        core.pointer_move(91, top[0] + 50.0, top[1] + 20.0, None, 10_040_000);
        core.pointer_up(91, 10_050_000);
        let rotated = core.frame(W, H, 0);
        assert!(mesh_bytes(&rotated).0 > 0);

        core.clear_selection();
        gesture(&mut core, &[[120.0, 100.0], [260.0, 140.0]]);
        assert!(core.selection_count() > 0 && core.selection_count() < 80);
        let (bp, _) = core.selection_box().expect("partial box");
        let cp = [(bp[0] + bp[2]) * 0.5, (bp[1] + bp[3]) * 0.5];
        gesture(&mut core, &[cp, [cp[0] + 20.0, cp[1] + 10.0]]);
        let partial_drop = core.frame(W, H, 0);
        assert!(mesh_bytes(&partial_drop).0 > 0);

        core.set_paper(
            PaperSpecOut {
                pattern: PaperPattern::Blank,
                paper_color: 0xff111111,
                base_pattern: PaperPattern::Blank,
                spacing_mm: 8.0,
                margin_enabled: false,
                margin_mm: 20.0,
                line_color: 0xff333333,
                image_asset_id: None,
                image_cover_fit: false,
            },
            true,
        );
        let paper_changed = core.frame(W, H, 0);
        assert!(mesh_bytes(&paper_changed).0 > 0);
    }
}

#[cfg(test)]
mod snapshot_tests {
    use super::selection_tests::{gesture, lasso, H, W};
    use super::*;
    use std::sync::Arc;
    use canvas_model::document::DocumentSnapshot;
    use crate::frames::Canvas;
    use canvas_model::scene::TileRevision;
    use std::collections::BTreeSet;

    const ID: [u8; 16] = [3; 16];

    fn unshared(old: &Scene, new: &Scene) -> Vec<usize> {
        (0..new.tiles().len())
            .filter(|&i| old.tiles().get(i).is_none_or(|tile| !Arc::ptr_eq(tile, &new.tiles()[i])))
            .collect()
    }

    #[test]
    fn snapshot_shares_unchanged_tiles() {
        let mut core = Canvas::default();
        core.load_scene(7, 10_000);
        core.frame(W, H, 0);
        let before = core.snapshot();
        let strokes = |document: &DocumentSnapshot| document.scene.tiles().iter().map(|t| t.strokes.len()).sum::<usize>();
        assert_eq!(strokes(&before), 10_000);
        assert!(before.scene.tiles().len() >= 20, "{} tiles", before.scene.tiles().len());

        gesture(&mut core, &[[480.0, 390.0], [500.0, 400.0], [520.0, 410.0]]);
        let drawn = core.snapshot();
        assert_eq!(unshared(&before.scene, &drawn.scene).len(), 1, "one stroke copies one tile");
        assert_eq!(strokes(&drawn), 10_001);

        core.undo();
        let undone = core.snapshot();
        assert_eq!(unshared(&drawn.scene, &undone.scene), unshared(&before.scene, &drawn.scene),
            "undo copies only the tile it changes");
        assert_eq!((strokes(&before), strokes(&drawn), strokes(&undone)), (10_000, 10_001, 10_000),
            "edits never reach an older snapshot");
    }

    #[test]
    fn undo_and_redo_of_a_drag_publish_new_revisions_and_resend_every_touched_tile() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        for (i, [x, y]) in [[100.0, 100.0], [700.0, 100.0], [100.0, 650.0], [700.0, 650.0]].into_iter().enumerate() {
            core.pointer_down(i as u64, x, y, None, 0);
            core.pointer_move(i as u64, x + 150.0, y + 20.0, None, 4_000);
            core.pointer_up(i as u64, 8_000);
            core.infinite_scene_mut().start_fresh_tile();
        }
        core.set_tool(Tool::Select);
        lasso(&mut core, 50.0, 50.0, 950.0, 750.0);
        let touched: BTreeSet<usize> = core.interaction.select.strokes().iter().map(|&(tile, _)| tile).collect();
        assert!(touched.len() >= 4, "the selection spans {touched:?}");
        let revisions = |document: &DocumentSnapshot| -> Vec<TileRevision> {
            touched.iter().map(|&i| document.scene.tiles()[i].revision).collect()
        };
        let grew = |old: &DocumentSnapshot, new: &DocumentSnapshot| {
            new.revision > old.revision && revisions(old).iter().zip(revisions(new)).all(|(old, new)| new > *old)
        };
        let resent = |core: &mut Canvas| {
            let frame = core.frame(W, H, 0);
            touched.iter().all(|&i| frame.tiles.iter().any(|t| t.id == i as u64 && t.changed_mesh.is_some()))
        };
        core.frame(W, H, 0);
        let before = core.snapshot();

        gesture(&mut core, &[[500.0, 400.0], [520.0, 430.0], [540.0, 460.0]]);
        core.frame(W, H, 0);
        let dragged = core.snapshot();
        assert!(grew(&before, &dragged));

        core.undo();
        let undone = core.snapshot();
        assert!(grew(&dragged, &undone), "undo publishes new revisions");
        assert!(touched.iter().all(|&i| !Arc::ptr_eq(&undone.scene.tiles()[i], &before.scene.tiles()[i])),
            "undo never brings back an old snapshot's tile");
        assert_eq!(crate::scene::ink(&undone.scene), crate::scene::ink(&before.scene));
        assert!(resent(&mut core), "the frame after undo sends new content for every touched tile");

        core.redo();
        let redone = core.snapshot();
        assert!(grew(&undone, &redone), "redo publishes new revisions");
        assert_eq!(crate::scene::ink(&redone.scene), crate::scene::ink(&dragged.scene));
        assert!(resent(&mut core), "the frame after redo sends new content for every touched tile");

        let saved = core.save_document(&ID).unwrap();
        core.open_document(&saved).unwrap();
        let loaded = core.snapshot();
        assert!(grew(&redone, &loaded), "a load publishes new revisions");
    }

    #[test]
    fn a_save_in_progress_writes_its_snapshot_while_edits_continue() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        for y in [300.0, 400.0, 500.0] { gesture(&mut core, &[[400.0, y], [500.0, y], [600.0, y]]); }
        let expected = core.save_document(&ID).unwrap();
        let (document, camera) = (core.snapshot(), core.view.camera.clone());

        gesture(&mut core, &[[400.0, 600.0], [600.0, 650.0]]);
        core.set_tool(Tool::EraseStroke);
        gesture(&mut core, &[[500.0, 280.0], [500.0, 520.0]]);
        core.set_tool(Tool::Select);
        lasso(&mut core, 380.0, 380.0, 620.0, 420.0);
        gesture(&mut core, &[[500.0, 400.0], [500.0, 450.0]]);
        core.undo();
        core.pan(40.0, 30.0);
        assert_ne!(core.save_document(&ID).unwrap(), expected, "the live document moved on");

        assert_eq!(canvas_format::serialize(&document, &camera, &ID).unwrap(), expected,
            "the save writes the snapshot taken when it started");
        assert!(core.snapshot().revision > document.revision);
    }

    #[test]
    fn snapshots_saves_and_exports_share_image_bytes() {
        let mut core = Canvas::default();
        core.frame(W, H, 0);
        let png = include_bytes!("../../test/fixtures/embeds/clean/opaque.png").to_vec();
        let item = fixture_image(png, 64, 48, false).unwrap().0;
        let ticket = core.begin_add_images(AddAt::Center);
        assert_eq!(core.add_images(&ticket, &[item]).added.len(), 1);
        let live = core.document.assets[0].bytes.clone();

        let first = core.snapshot();
        gesture(&mut core, &[[100.0, 100.0], [200.0, 120.0]]);
        let second = core.snapshot();
        let export = core.export_snapshot(W, H);
        for shared in [&first.assets[0].bytes, &second.assets[0].bytes, &export.0.document.assets[0].bytes] {
            assert!(Arc::ptr_eq(shared, &live), "a snapshot shares the image bytes");
        }
        let geometry = canvas_export::geometry(&export.0, crate::export::ExportRange::Screen, None, None,
            crate::export::ExportUnit::Px);
        assert_eq!(geometry.images[0].bytes.as_ptr(), live.as_ptr(), "export geometry shares the image bytes");
        let bridged = crate::export::ExportGeometry::from(geometry);
        assert_eq!(bridged.images[0].bytes, *live, "the bridge gets a copy of the bytes");

        let saved = core.save_document(&ID).unwrap();
        assert!(Arc::ptr_eq(&core.document.assets[0].bytes, &live), "a save leaves the image bytes shared");
        let mut reopened = Canvas::default();
        reopened.open_document(&saved).unwrap();
        assert_eq!(*reopened.snapshot().assets[0].bytes, *live);
    }
}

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
