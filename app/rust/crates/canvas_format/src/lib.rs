use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use canvas_model::asset::{
    match_asset, may_be_see_through, validate_image_params, ImageAsset, ImageMime, MAX_IMAGE_ASSETS,
    MAX_IMAGE_ASSET_BYTES, MAX_TOTAL_ASSET_BYTES,
};
use canvas_model::coords::{BigInt, Camera, CanvasPos, LEVEL_SCALE};
use canvas_model::document::{AssistantPin, DocumentBookmark, DocumentRevision, DocumentSnapshot, LaserSample, Page};
use canvas_model::embed::{image_page_width, valid_address, valid_window, Embed, EmbedContent, EmbedCount, EmbedKind, EmbedPlace, FloatingState, TextEmbed, TypedPageEmbed, MAX_EMBEDS, MAX_EMBED_BYTES, MAX_NAME_BYTES, MAX_PAGE_IMAGES, MAX_TEXTS, MAX_TEXT_BYTES, MAX_VISUAL_BYTES, MAX_VISUAL_VERSIONS};
use canvas_model::order::{OrderKey, MAX_ORDER_KEY_BYTES};
use canvas_model::paper::{
    validate_cover, validate_page_dims, validate_paper, CoverKind, PaperPattern, PaperSpec, SpaceKind, MAX_PAGES,
};
use canvas_model::pdf::{PageRange, PdfEmbed, PdfLink, PdfMark, PdfShape, PdfTextMark, PdfView, MAX_PDF_LINK_BYTES, MAX_PDF_MARKS, MAX_PDF_NOTE_BYTES, MAX_PDF_RANGES};
use canvas_model::scene::{InkTime, Scene, TileData, TileStroke};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};

#[derive(Clone, Debug)]
pub struct DocumentTile {
    pub origin: CanvasPos,
    pub order: OrderKey,
    pub strokes: Vec<DocumentStroke>,
}

#[derive(Clone, Debug)]
pub struct DocumentStroke {
    pub sample_offsets: Option<Arc<[u32]>>,
    pub time: Option<InkTime>,
    pub style: StrokeStyle,
    pub group: u32,
    pub offset: [f32; 2],
    pub drawn_zoom: f32,
    pub points: Arc<[Point]>,
}

mod mind_map;

const MAGIC: [u8; 4] = *b"CNVL";
pub const FORMAT_VERSION: u16 = FORMAT_MAP_AND_PIN;
const FORMAT_MAP_AND_PIN: u16 = 23;
const FORMAT_SHAPE_FILL: u16 = 22;
const FORMAT_RED_TRAIL: u16 = 21;
const FORMAT_TYPED_PAGE: u16 = 20;
const FORMAT_SOUND: u16 = 19;
const TIMING_BYTES: usize = 28;
const LASER_INDEX: u32 = u32::MAX;
const FORMAT_WITHOUT_SOUND: u16 = 18;
const FORMAT_WITHOUT_DASH: u16 = 17;
const FORMAT_WITHOUT_VISUAL: u16 = 16;
const FORMAT_WITHOUT_TEXT_BACKGROUND: u16 = 15;
const FORMAT_WITHOUT_FULL_LENGTH: u16 = 14;
const FORMAT_WITHOUT_ORDER: u16 = 13;
const FORMAT_WITHOUT_TEXT: u16 = 12;
const FORMAT_WITHOUT_IMAGE_WINDOW: u16 = 11;
const FORMAT_WITHOUT_FLOATING_WINDOW: u16 = 10;
const FORMAT_WITHOUT_PDF_WINDOW: u16 = 9;
const FORMAT_WITHOUT_WEB_WINDOW: u16 = 8;
const UNKNOWN_PAGE_SIDE: f64 = 1024.0;
const OLD_PDF_WINDOW: f64 = 540.0;
const FORMAT_WITHOUT_WEB: u16 = 7;
const FORMAT_WITHOUT_PDF: u16 = 6;
pub use canvas_model::document::{MAX_BOOKMARKS, MAX_BOOKMARK_NAME_BYTES};

const ID_BYTES: usize = 16;
const MAX_CELL_BYTES: usize = 1 << 20;
const MAX_LEVEL: i64 = 4096;
const POINT_BYTES: usize = 12;

#[derive(Clone, Debug)]
pub struct DocumentPage {
    pub embeds: Vec<Embed>,
    pub id: u64,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpec,
    pub tiles: Vec<DocumentTile>,
}

#[derive(Clone, Debug)]
pub struct DocumentMeta {
    pub assistant_pin: Option<AssistantPin>,
    pub laser: Arc<Vec<LaserSample>>,
    pub embeds: Vec<Embed>,
    pub floating_embeds: Vec<Embed>,
    pub space_kind: SpaceKind,
    pub infinite_zoom: bool,
    pub default_paper: PaperSpec,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub cover: CoverKind,
    pub assets: Vec<ImageAsset>,
    pub pages: Vec<DocumentPage>,
}

impl DocumentMeta {
    pub fn all_embeds(&self) -> impl Iterator<Item = &Embed> {
        self.embeds.iter().chain(self.pages.iter().flat_map(|p| &p.embeds)).chain(&self.floating_embeds)
    }

    fn validate_embeds(&self) -> Result<(), String> {
        for list in std::iter::once(self.embeds.as_slice()).chain(self.pages.iter().map(|p| p.embeds.as_slice())) {
            if list.windows(2).any(|w| w[0].order > w[1].order) {
                return Err("Embeds are out of order".into());
            }
        }
        let pages: Vec<_> = self.pages.iter().map(|p| (&p.paper, p.embeds.as_slice())).collect();
        validate_embeds(self.space_kind, &self.default_paper, self.cover, &self.embeds, &pages, &self.floating_embeds,
            &self.assets)
    }

    pub fn infinite_default() -> Self {
        Self {
            assistant_pin: None,
            laser: Arc::default(),
            embeds: vec![], floating_embeds: vec![],
            space_kind: SpaceKind::Infinite,
            infinite_zoom: true,
            default_paper: PaperSpec::default(),
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            cover: CoverKind::None,
            assets: Vec::new(),
            pages: Vec::new(),
        }
    }
}

fn validate_embeds(
    space_kind: SpaceKind,
    default_paper: &PaperSpec,
    cover: CoverKind,
    top: &[Embed],
    pages: &[(&PaperSpec, &[Embed])],
    floating_embeds: &[Embed],
    assets: &[ImageAsset],
) -> Result<(), String> {
    if (space_kind == SpaceKind::Pages && !top.is_empty())
        || (space_kind == SpaceKind::Infinite && !pages.is_empty())
    {
        return Err("Invalid embed scene".into());
    }
    let mut paper = HashSet::new();
    paper.extend(default_paper.image_asset_id);
    paper.extend(pages.iter().filter_map(|(paper, _)| paper.image_asset_id));
    if let CoverKind::Image { asset_id } = cover {
        paper.insert(asset_id);
    }
    let mut ids = HashSet::new();
    let mut images = HashSet::new();
    let mut map_images = HashSet::new();
    for (floating, list) in std::iter::once((false, top))
        .chain(pages.iter().map(|(_, embeds)| (false, *embeds)))
        .chain(std::iter::once((true, floating_embeds)))
    {
        for e in list {
            let content_valid = match &e.content {
                EmbedContent::Image { asset_id } => *asset_id != 0,
                EmbedContent::Pdf(pdf) => pdf.is_valid() && (pdf.window_size.is_none() || (!floating && space_kind == SpaceKind::Infinite)),
                EmbedContent::Web { address, picture } => floating == picture.is_none() && *picture != Some(0) && valid_address(address),
                EmbedContent::Visual { versions, shown, picture } => versions.len() <= MAX_VISUAL_VERSIONS
                    && usize::from(*shown) < versions.len() && versions.iter().all(|code| code.len() <= MAX_VISUAL_BYTES)
                    && *picture != Some(0),
                EmbedContent::Text(text) => text.is_valid(),
                EmbedContent::Sound { key, samples } => !floating && (*key != 0 || *samples == 0),
                EmbedContent::Page(page) => page.is_valid(),
                EmbedContent::MindMap(_) => !floating,
            };
            let valid = match &e.place {
                EmbedPlace::Pinned { origin, .. } => !floating
                    && (-MAX_LEVEL..=MAX_LEVEL).contains(&origin.level)
                    && origin.offset.iter().all(|x| x.is_finite()),
                EmbedPlace::Floating { rect, .. } => floating && rect[0].is_finite() && rect[1].is_finite(),
            };
            if !valid || !e.content.fits(&e.place) || e.id == 0 || !ids.insert(e.id)
                || !content_valid || e.name.is_empty() || e.name.trim() != e.name || e.name.len() > MAX_NAME_BYTES
            {
                return Err("Invalid embed".into());
            }
            if matches!(e.content, EmbedContent::MindMap(_)) {
                map_images.extend(e.content.asset_ids());
            } else {
                images.extend(e.content.asset_ids());
            }
        }
    }
    if !EmbedCount::of(top.iter().chain(pages.iter().flat_map(|(_, embeds)| *embeds)).chain(floating_embeds)).fits() {
        return Err("Too many embeds".into());
    }
    let mut count = 0;
    let mut paper_left = MAX_TOTAL_ASSET_BYTES;
    let mut embed_left = MAX_EMBED_BYTES;
    for a in assets {
        let len = a.bytes.len();
        if map_images.remove(&a.id) { images.insert(a.id); }
        if images.contains(&a.id) {
            embed_left = embed_left.checked_sub(len).ok_or("Embed images exceed limit")?;
        }
        if !images.contains(&a.id) || paper.contains(&a.id) {
            count += 1;
            if count > MAX_IMAGE_ASSETS || len > MAX_IMAGE_ASSET_BYTES {
                return Err("Paper image limit exceeded".into());
            }
            paper_left = paper_left.checked_sub(len).ok_or("Paper images exceed limit")?;
        }
    }
    if !map_images.is_empty() { return Err("Missing map image".into()); }
    Ok(())
}

#[derive(Debug)]
pub struct ParsedDocument {
    pub canvas_id: Vec<u8>,
    pub camera: Camera,
    pub tiles: Vec<DocumentTile>,
    pub bookmarks: Vec<DocumentBookmark>,
    pub meta: DocumentMeta,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DocumentClass {
    Readable,
    Corrupt,
    NewerVersion,
}

pub fn classify(bytes: &[u8]) -> DocumentClass {
    if bytes.len() < 6 || bytes[..4] != MAGIC {
        return DocumentClass::Corrupt;
    }
    let version = u16::from_le_bytes([bytes[4], bytes[5]]);
    if version > FORMAT_VERSION {
        return DocumentClass::NewerVersion;
    }
    match parse(bytes) {
        Ok(_) => DocumentClass::Readable,
        Err(_) => DocumentClass::Corrupt,
    }
}

pub fn is_canvas(start: &[u8]) -> bool { start.starts_with(&MAGIC) }

pub fn is_before_pdfs(start: &[u8]) -> bool {
    is_canvas(start) && start.len() >= 6 && u16::from_le_bytes([start[4], start[5]]) <= FORMAT_WITHOUT_PDF
}

pub fn sound_name(key: u64) -> String { format!("Recording {key:016x}.opus") }

pub fn copied_media(bytes: &[u8]) -> Result<Vec<String>, String> {
    Ok(parse(bytes)?.meta.all_embeds().filter_map(|embed| match &embed.content {
        EmbedContent::Sound { key, .. } if *key != 0 => Some(sound_name(*key)),
        EmbedContent::Pdf(pdf) => match &pdf.link {
            PdfLink::Copy { file_name } => Some(file_name.to_string()),
            PdfLink::Original { .. } => None,
        },
        _ => None,
    }).collect())
}

pub fn replace_canvas_id(bytes: &[u8], new_id: &[u8]) -> Option<Vec<u8>> {
    if new_id.len() != ID_BYTES || classify(bytes) != DocumentClass::Readable {
        return None;
    }
    let mut out = bytes.to_vec();
    out[6..6 + ID_BYTES].copy_from_slice(new_id);
    Some(out)
}

fn paper_pattern_tag(pattern: PaperPattern) -> u8 {
    match pattern {
        PaperPattern::Blank => 0,
        PaperPattern::Lined => 1,
        PaperPattern::Grid => 2,
        PaperPattern::Dotted => 3,
        PaperPattern::Cornell => 4,
        PaperPattern::Music => 5,
        PaperPattern::CustomPattern => 6,
        PaperPattern::CustomImage => 7,
        PaperPattern::CalligraphyGuide => 8,
        PaperPattern::Checklist => 9,
        PaperPattern::DailyPlanner => 10,
        PaperPattern::DotGrid => 11,
        PaperPattern::EngineeringPaper => 12,
        PaperPattern::GuitarTablature => 13,
        PaperPattern::HandwritingPractice => 14,
        PaperPattern::HexagonGrid => 15,
        PaperPattern::IsometricDots => 16,
        PaperPattern::IsometricGrid => 17,
        PaperPattern::PleadingPaper => 18,
        PaperPattern::PolarGrid => 19,
        PaperPattern::RuledWithMargin => 20,
        PaperPattern::SemiLogPaper => 21,
        PaperPattern::Seyes => 22,
        PaperPattern::Storyboard => 23,
        PaperPattern::TwoPointPerspective => 24,
        PaperPattern::WeeklyPlanner => 25,
    }
}

fn paper_pattern_from_tag(tag: u8) -> Result<PaperPattern, String> {
    match tag {
        0 => Ok(PaperPattern::Blank),
        1 => Ok(PaperPattern::Lined),
        2 => Ok(PaperPattern::Grid),
        3 => Ok(PaperPattern::Dotted),
        4 => Ok(PaperPattern::Cornell),
        5 => Ok(PaperPattern::Music),
        6 => Ok(PaperPattern::CustomPattern),
        7 => Ok(PaperPattern::CustomImage),
        8 => Ok(PaperPattern::CalligraphyGuide),
        9 => Ok(PaperPattern::Checklist),
        10 => Ok(PaperPattern::DailyPlanner),
        11 => Ok(PaperPattern::DotGrid),
        12 => Ok(PaperPattern::EngineeringPaper),
        13 => Ok(PaperPattern::GuitarTablature),
        14 => Ok(PaperPattern::HandwritingPractice),
        15 => Ok(PaperPattern::HexagonGrid),
        16 => Ok(PaperPattern::IsometricDots),
        17 => Ok(PaperPattern::IsometricGrid),
        18 => Ok(PaperPattern::PleadingPaper),
        19 => Ok(PaperPattern::PolarGrid),
        20 => Ok(PaperPattern::RuledWithMargin),
        21 => Ok(PaperPattern::SemiLogPaper),
        22 => Ok(PaperPattern::Seyes),
        23 => Ok(PaperPattern::Storyboard),
        24 => Ok(PaperPattern::TwoPointPerspective),
        25 => Ok(PaperPattern::WeeklyPlanner),
        other => Err(format!("paper pattern {other} is unknown")),
    }
}

struct Writer {
    bytes: Vec<u8>,
}

impl Writer {
    fn embeds(&mut self, list: &[Embed], version: u16, sort_by_order: bool) {
        self.u32(list.len() as u32);
        if sort_by_order && list.windows(2).any(|w| w[0].order > w[1].order) {
            let mut sorted: Vec<&Embed> = list.iter().collect();
            sorted.sort_by(|a, b| a.order.cmp(&b.order));
            for e in sorted {
                self.write_embed(e, version);
            }
            return;
        }
        for e in list {
            self.write_embed(e, version);
        }
    }

    fn write_embed(&mut self, e: &Embed, version: u16) {
        self.u32(e.id);
        self.u8(match &e.content {
            EmbedContent::Pdf(pdf) if pdf.window_size.is_some() => 4,
            EmbedContent::Image { .. } => 0,
            EmbedContent::Pdf(_) => 1,
            EmbedContent::Web { .. } => 2,
            EmbedContent::Text(_) => 3,
            EmbedContent::Visual { .. } => 5,
            EmbedContent::Sound { .. } => 6,
            EmbedContent::Page(_) => 7,
            EmbedContent::MindMap(_) => 8,
        });
        self.u16(e.name.len() as u16);
        self.bytes.extend_from_slice(e.name.as_bytes());
        match &e.content {
            EmbedContent::Image { asset_id } => self.u32(*asset_id),
            EmbedContent::MindMap(map) => self.mind_map(map),
            EmbedContent::Pdf(pdf) => {
                self.pdf(pdf);
                if let Some([w, h]) = pdf.window_size {
                    self.f64(w);
                    self.f64(h);
                }
            }
            EmbedContent::Web { address, picture } => {
                self.u16(address.len() as u16);
                self.bytes.extend_from_slice(address.as_bytes());
                if let Some(asset_id) = picture { self.u32(*asset_id); }
            }
            EmbedContent::Visual { versions, shown, picture } => {
                self.u8(versions.len() as u8);
                self.u8(*shown);
                self.u32(picture.unwrap_or(0));
                for code in versions.iter() {
                    self.u32(code.len() as u32);
                    self.bytes.extend_from_slice(code.as_bytes());
                }
            }
            EmbedContent::Text(text) => {
                self.text(&text.text);
                self.u32(text.color);
                self.f64(text.size);
                self.f64(text.wrap);
                if version > FORMAT_WITHOUT_TEXT_BACKGROUND { self.u32(text.background.unwrap_or(0)); }
            }
            EmbedContent::Sound { key, samples } => { self.u64(*key); self.u64(*samples); }
            EmbedContent::Page(page) => {
                self.text(&page.text);
                self.u32(page.images.len() as u32);
                for &asset_id in &page.images {
                    self.u32(asset_id);
                }
                self.bool(page.paper_mm.is_some());
                if let Some([w, h]) = page.paper_mm {
                    self.f64(w);
                    self.f64(h);
                }
            }
        }
        match &e.place {
            EmbedPlace::Pinned { origin, size, window } => {
                if saves_window(e.content.kind(), false, version) { self.f64(*window); }
                self.pos(origin);
                self.f64(size[0]);
                self.f64(size[1]);
            }
            EmbedPlace::Floating { rect, window, state } => {
                if saves_window(e.content.kind(), true, version) { self.f64(*window); }
                for v in rect { self.f64(*v); }
                self.u8(match state {
                    FloatingState::Open => 0,
                    FloatingState::Minimized => 1,
                    FloatingState::Closed => 2,
                });
            }
        }
        if version > FORMAT_WITHOUT_ORDER {
            self.order(&e.order);
        }
    }

    fn order(&mut self, order: &OrderKey) {
        let bytes = order.saved_bytes();
        self.u16(bytes.len() as u16);
        self.bytes.extend_from_slice(bytes);
    }

    fn pdf(&mut self, pdf: &PdfEmbed) {
        self.u8(match pdf.link {
            PdfLink::Copy { .. } => 0,
            PdfLink::Original { .. } => 1,
        });
        let link = pdf.link.text().as_bytes();
        self.u16(link.len() as u16);
        self.bytes.extend_from_slice(link);
        self.u16(pdf.pages.len() as u16);
        for range in &pdf.pages {
            self.u32(range.first);
            self.u32(range.count);
        }
        self.u32(pdf.view.page);
        self.f32(pdf.view.down);
        self.f32(pdf.view.across);
        self.f32(pdf.view.zoom);
        self.bool(pdf.marks_stay);
        self.u32(pdf.marks.len() as u32);
        for mark in pdf.marks.iter() {
            self.u32(mark.page);
            self.u32(mark.color);
            match &mark.shape {
                PdfShape::Text { kind, lines, words } => {
                    self.u8(match kind {
                        PdfTextMark::Highlight => 0,
                        PdfTextMark::Underline => 1,
                        PdfTextMark::StrikeOut => 2,
                    });
                    self.floats(lines);
                    self.text(words);
                }
                PdfShape::Ink { highlighter, width, points } => {
                    self.u8(if *highlighter { 4 } else { 3 });
                    self.f32(*width);
                    self.floats(points);
                }
                PdfShape::Note { at, text } => {
                    self.u8(5);
                    self.f32(at[0]);
                    self.f32(at[1]);
                    self.text(text);
                }
            }
        }
    }

    fn floats<const N: usize>(&mut self, groups: &[[f32; N]]) {
        self.u32(groups.len() as u32);
        for value in groups.iter().flatten() { self.f32(*value); }
    }

    fn text(&mut self, text: &str) {
        self.u32(text.len() as u32);
        self.bytes.extend_from_slice(text.as_bytes());
    }

    fn style(&mut self, style: StrokeStyle) {
        self.u8(match style.kind {
            BrushKind::Pen => 0,
            BrushKind::Highlight => 1,
        });
        self.u32(style.color);
    }

    fn points(&mut self, count: usize, points: impl Iterator<Item = Point>) {
        self.u32(count as u32);
        for point in points {
            self.f32(point.x);
            self.f32(point.y);
            self.f32(point.width);
        }
    }

    fn u8(&mut self, value: u8) {
        self.bytes.push(value);
    }

    fn bool(&mut self, value: bool) {
        self.u8(u8::from(value));
    }

    fn u16(&mut self, value: u16) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn u32(&mut self, value: u32) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn u64(&mut self, value: u64) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn i64(&mut self, value: i64) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn f32(&mut self, value: f32) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn f64(&mut self, value: f64) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn bigint(&mut self, value: &BigInt) {
        let bytes = value.to_signed_bytes_le();
        self.u32(bytes.len() as u32);
        self.bytes.extend_from_slice(&bytes);
    }

    fn pos(&mut self, pos: &CanvasPos) {
        self.i64(pos.level);
        for cell in &pos.cell {
            self.bigint(cell);
        }
        self.f32(pos.offset[0]);
        self.f32(pos.offset[1]);
    }

    fn tiles(&mut self, tiles: &[Arc<TileData>], version: u16) -> Result<(), String> {
        self.u32(tiles.len() as u32);
        for tile in tiles {
            self.pos(&tile.origin);
            if version > FORMAT_WITHOUT_ORDER {
                self.order(&tile.order);
            }
            self.u32(tile.strokes.len() as u32);
            for stroke in &tile.strokes {
                let TileStroke { style, group, offset, drawn_zoom, .. } = stroke;
                if !offset[0].is_finite() || !offset[1].is_finite() {
                    return Err("a stroke offset is not a number".to_string());
                }
                if !drawn_zoom.is_finite() || *drawn_zoom < 0.0 {
                    return Err("a stroke zoom is not usable".to_string());
                }
                self.style(*style);
                self.u32(*group);
                self.f32(offset[0]);
                self.f32(offset[1]);
                self.points(stroke.point_count(), stroke.iter_points());
                if version > FORMAT_WITHOUT_DASH {
                    self.bool(style.dash.is_some());
                    if let Some(dash) = style.dash {
                        let width = stroke.iter_points().next().ok_or("a stroke has no points")?.width;
                        self.f64(canvas_model::dash::Dash::run(width));
                        self.f64(dash.phase * f64::from(width));
                        self.bool(dash.fitted);
                        self.bool(dash.solid_from.is_some());
                        if let Some(head) = dash.solid_from { self.u32(head); }
                    }
                }
                if version >= FORMAT_SHAPE_FILL {
                    self.u8(style.fill_opacity);
                }
                if version >= 5 {
                    self.f32(*drawn_zoom);
                }
            }
        }
        Ok(())
    }

    fn paper(&mut self, spec: &PaperSpec) {
        self.u8(paper_pattern_tag(spec.pattern));
        self.u32(spec.paper_color);
        self.u8(paper_pattern_tag(spec.base_pattern));
        self.f32(spec.spacing_mm);
        self.bool(spec.margin_enabled);
        self.f32(spec.margin_mm);
        self.u32(spec.line_color);
        self.u32(spec.image_asset_id.unwrap_or(0));
        self.bool(spec.image_cover_fit);
    }

    fn cover(&mut self, cover: CoverKind) {
        match cover {
            CoverKind::None => self.u8(0),
            CoverKind::BuiltIn { design_id, show_title } => {
                self.u8(1);
                self.u8(design_id);
                self.bool(show_title);
            }
            CoverKind::Image { asset_id } => {
                self.u8(2);
                self.u32(asset_id);
            }
            CoverKind::PdfPage { page_index } => {
                self.u8(3);
                self.u32(page_index);
            }
        }
    }
}

fn saves_window(kind: EmbedKind, floating: bool, version: u16) -> bool {
    version > match (kind, floating) {
        (EmbedKind::Image, _) => FORMAT_WITHOUT_IMAGE_WINDOW,
        (_, true) => FORMAT_WITHOUT_FLOATING_WINDOW,
        (EmbedKind::Pdf, false) => FORMAT_WITHOUT_PDF_WINDOW,
        (EmbedKind::Web | EmbedKind::Visual, false) => FORMAT_WITHOUT_WEB_WINDOW,
        (EmbedKind::Text, false) => FORMAT_WITHOUT_TEXT,
        (EmbedKind::Sound, false) => FORMAT_WITHOUT_SOUND,
        (EmbedKind::Page, false) => FORMAT_SOUND,
        (EmbedKind::MindMap, false) => FORMAT_SHAPE_FILL,
    }
}

struct Reader<'a> {
    bytes: &'a [u8],
}

impl Reader<'_> {
    fn embeds(&mut self, version: u16, floating: bool, left: &mut usize, other_left: &mut usize, assets: &HashSet<u32>) -> Result<Vec<Embed>, String> {
        let count = self.u32()? as usize;
        *left = left.checked_sub(count).ok_or("Too many embeds")?;
        let mut list = Vec::with_capacity(count);
        for _ in 0..count {
            let id = self.u32()?;
            let kind = self.u8()?;
            if kind != 3 {
                *other_left = other_left.checked_sub(1).ok_or("Too many embeds")?;
            }
            let len = self.u16()? as usize;
            if len > MAX_NAME_BYTES { return Err("Embed name too long".into()); }
            let name = std::str::from_utf8(self.take(len)?).map_err(|_| "Invalid embed name")?.to_owned();
            let (content, damaged) = match kind {
                0 => {
                    let asset_id = self.u32()?;
                    (EmbedContent::Image { asset_id }, !assets.contains(&asset_id))
                }
                4 if version > FORMAT_WITHOUT_FULL_LENGTH => {
                    let mut pdf = self.pdf()?;
                    pdf.window_size = Some([self.f64()?, self.f64()?]);
                    (EmbedContent::Pdf(Arc::new(pdf)), false)
                }
                1 if version >= 7 => (EmbedContent::Pdf(Arc::new(self.pdf()?)), false),
                2 if version >= 8 => {
                    let len = self.u16()? as usize;
                    let address = std::str::from_utf8(self.take(len)?).map_err(|_| "Invalid web address")?;
                    let address = address.into();
                    let picture = if floating { None } else { Some(self.u32()?) };
                    (EmbedContent::Web { address, picture }, picture.is_some_and(|id| !assets.contains(&id)))
                }
                5 if version > FORMAT_WITHOUT_VISUAL => {
                    let count = self.u8()?;
                    let shown = self.u8()?;
                    if usize::from(count) > MAX_VISUAL_VERSIONS || shown >= count { return Err("Invalid visual versions".into()); }
                    let asset = self.u32()?;
                    let picture = (asset != 0).then_some(asset);
                    let mut versions = Vec::new();
                    for _ in 0..count {
                        let len = self.u32()? as usize;
                        if len > MAX_VISUAL_BYTES { return Err("Visual code too long".into()); }
                        versions.push(Arc::from(std::str::from_utf8(self.take(len)?).map_err(|_| "Invalid visual code")?));
                    }
                    (EmbedContent::Visual { versions: versions.into(), shown, picture }, picture.is_some_and(|id| !assets.contains(&id)))
                }
                3 if version > FORMAT_WITHOUT_TEXT => (EmbedContent::Text(Arc::new(self.text_embed(version)?)), false),
                6 if version >= FORMAT_SOUND => (EmbedContent::Sound { key: self.u64()?, samples: self.u64()? }, false),
                7 if version >= FORMAT_TYPED_PAGE => (EmbedContent::Page(Arc::new(self.typed_page()?)), false),
                8 if version >= FORMAT_MAP_AND_PIN && !floating => (EmbedContent::MindMap(Arc::new(self.mind_map()?)), false),
                _ => return Err("Unknown embed type".into()),
            };
            let window = if saves_window(content.kind(), floating, version) { Some(self.f64()?) } else { None };
            let place = if floating {
                let rect = [self.f64()?, self.f64()?, self.f64()?, self.f64()?];
                let state = match self.u8()? {
                    0 => FloatingState::Open,
                    1 => FloatingState::Minimized,
                    2 => FloatingState::Closed,
                    _ => return Err("Unknown floating state".into()),
                };
                let window = window.unwrap_or(if content.has_window() { rect[2] } else { image_page_width(rect[2]) });
                EmbedPlace::Floating { rect, window, state }
            } else {
                let (origin, size) = (self.pos()?, [self.f64()?, self.f64()?]);
                let window = match window {
                    Some(window) => window,
                    None => {
                        let width = match content.kind() {
                            EmbedKind::Image => image_page_width(size[0]),
                            EmbedKind::Web | EmbedKind::Visual => size[0],
                            EmbedKind::Pdf | EmbedKind::Text => OLD_PDF_WINDOW,
                            EmbedKind::Sound | EmbedKind::Page | EmbedKind::MindMap => return Err("Missing window width".into()),
                        };
                        if content.kind() == EmbedKind::Image || valid_window(width, size) {
                            width
                        } else {
                            UNKNOWN_PAGE_SIDE * (size[0] / size[1]).min(1.0)
                        }
                    }
                };
                EmbedPlace::Pinned { origin, size, window }
            };
            let order = if version > FORMAT_WITHOUT_ORDER { self.order()? } else { OrderKey::default() };
            if matches!(&content, EmbedContent::Text(text) if floating && version <= FORMAT_WITHOUT_TEXT_BACKGROUND || !text.is_valid() || !content.fits(&place)) { continue; }
            list.push(Embed { id, name, place, content, order, damaged });
        }
        Ok(list)
    }

    fn order(&mut self) -> Result<OrderKey, String> {
        let len = self.u16()? as usize;
        if len > MAX_ORDER_KEY_BYTES {
            return Err("Order key too long".into());
        }
        OrderKey::from_saved(self.take(len)?)
    }

    fn typed_page(&mut self) -> Result<TypedPageEmbed, String> {
        let len = self.u32()? as usize;
        if len > MAX_TEXT_BYTES { return Err("Page text too long".into()); }
        let text = std::str::from_utf8(self.take(len)?).map_err(|_| "Invalid page text")?.to_owned();
        let image_count = self.u32()? as usize;
        if image_count > MAX_PAGE_IMAGES { return Err("Too many page images".into()); }
        let mut images = Vec::with_capacity(image_count);
        let mut seen = HashSet::with_capacity(image_count);
        for _ in 0..image_count {
            let asset_id = self.u32()?;
            if asset_id == 0 || !seen.insert(asset_id) { return Err("Invalid page image reference".into()); }
            images.push(asset_id);
        }
        let paper_mm = if self.bool()? {
            let dims = [self.f64()?, self.f64()?];
            validate_page_dims(dims[0], dims[1])?;
            Some(dims)
        } else {
            None
        };
        Ok(TypedPageEmbed::new(text, images, paper_mm))
    }

    fn text_embed(&mut self, version: u16) -> Result<TextEmbed, String> {
        let len = self.u32()? as usize;
        let text = String::from_utf8_lossy(self.take(len)?).into_owned();
        let kept = text[..text.floor_char_boundary(MAX_TEXT_BYTES)].to_owned();
        let words = TextEmbed::new(kept, self.u32()?, self.f64()?, self.f64()?);
        let color = if version > FORMAT_WITHOUT_TEXT_BACKGROUND { self.u32()? } else { 0 };
        Ok(if color == 0 { words } else { words.with_background(Some(color)) })
    }

    fn pdf(&mut self) -> Result<PdfEmbed, String> {
        let kind = self.u8()?;
        let len = self.u16()? as usize;
        if len > MAX_PDF_LINK_BYTES { return Err("PDF link too long".into()); }
        let text = std::str::from_utf8(self.take(len)?).map_err(|_| "Invalid PDF link")?.to_owned();
        let link = match kind {
            0 => PdfLink::Copy { file_name: text },
            1 => PdfLink::Original { path: text },
            _ => return Err("Unknown PDF link".into()),
        };
        let count = self.u16()? as usize;
        if count > MAX_PDF_RANGES { return Err("Too many PDF page ranges".into()); }
        let pages = (0..count)
            .map(|_| Ok(PageRange { first: self.u32()?, count: self.u32()? }))
            .collect::<Result<_, String>>()?;
        let view = PdfView { page: self.u32()?, down: self.f32()?, across: self.f32()?, zoom: self.f32()? };
        let marks_stay = self.u8()? != 0;
        let count = self.u32()? as usize;
        if count > MAX_PDF_MARKS { return Err("Too many marks on a PDF".into()); }
        let marks = (0..count).map(|_| self.pdf_mark()).collect::<Result<_, String>>()?;
        Ok(PdfEmbed { window_size: None, link, pages, view, marks: Arc::new(marks), marks_stay })
    }

    fn pdf_mark(&mut self) -> Result<PdfMark, String> {
        let page = self.u32()?;
        let color = self.u32()?;
        let shape = match self.u8()? {
            kind @ 0..=2 => PdfShape::Text {
                kind: [PdfTextMark::Highlight, PdfTextMark::Underline, PdfTextMark::StrikeOut][usize::from(kind)],
                lines: self.floats()?,
                words: self.text()?,
            },
            kind @ 3..=4 => PdfShape::Ink { highlighter: kind == 4, width: self.f32()?, points: self.floats()? },
            5 => PdfShape::Note { at: [self.f32()?, self.f32()?], text: self.text()? },
            _ => return Err("Unknown PDF mark".into()),
        };
        Ok(PdfMark { page, color, shape })
    }

    fn floats<const N: usize>(&mut self) -> Result<Arc<[[f32; N]]>, String> {
        let count = self.u32()? as usize;
        if count > self.bytes.len() / (4 * N) { return Err("the file ends early".into()); }
        (0..count).map(|_| {
            let mut group = [0.0; N];
            for value in &mut group { *value = self.f32()?; }
            Ok(group)
        }).collect()
    }

    fn text(&mut self) -> Result<Arc<str>, String> {
        let len = self.u32()? as usize;
        if len > MAX_PDF_NOTE_BYTES { return Err("PDF note too long".into()); }
        Ok(std::str::from_utf8(self.take(len)?).map_err(|_| "Invalid PDF note")?.into())
    }

    fn take(&mut self, count: usize) -> Result<&[u8], String> {
        let rest = self.bytes.get(..count).ok_or_else(|| "the file ends early".to_string())?;
        self.bytes = &self.bytes[count..];
        Ok(rest)
    }

    fn u8(&mut self) -> Result<u8, String> {
        Ok(self.take(1)?[0])
    }

    fn bool(&mut self) -> Result<bool, String> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            other => Err(format!("flag {other} is invalid")),
        }
    }

    fn style(&mut self) -> Result<StrokeStyle, String> {
        let kind = match self.u8()? {
            0 => BrushKind::Pen,
            1 => BrushKind::Highlight,
            other => return Err(format!("brush {other} is unknown")),
        };
        Ok(StrokeStyle { fill_opacity: 0, dash: None, kind, color: self.u32()? })
    }

    fn u16(&mut self) -> Result<u16, String> {
        Ok(u16::from_le_bytes(self.take(2)?.try_into().unwrap()))
    }

    fn u32(&mut self) -> Result<u32, String> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }

    fn u64(&mut self) -> Result<u64, String> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }

    fn i64(&mut self) -> Result<i64, String> {
        Ok(i64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }

    fn f32(&mut self) -> Result<f32, String> {
        Ok(f32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }

    fn f64(&mut self) -> Result<f64, String> {
        Ok(f64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }

    fn bigint(&mut self) -> Result<BigInt, String> {
        let count = self.u32()? as usize;
        if count > MAX_CELL_BYTES {
            return Err(format!("a cell is {count} bytes long"));
        }
        Ok(BigInt::from_signed_bytes_le(self.take(count)?))
    }

    fn level(&mut self) -> Result<i64, String> {
        let level = self.i64()?;
        if !(-MAX_LEVEL..=MAX_LEVEL).contains(&level) {
            return Err(format!("level {level} is out of range"));
        }
        Ok(level)
    }

    fn pos(&mut self) -> Result<CanvasPos, String> {
        let level = self.level()?;
        let cell = [self.bigint()?, self.bigint()?];
        let offset = [self.f32()?, self.f32()?];
        if !offset[0].is_finite() || !offset[1].is_finite() {
            return Err("a position offset is not a number".to_string());
        }
        Ok(CanvasPos { level, cell, offset })
    }

    fn points(&mut self, count: usize) -> Result<Arc<[Point]>, String> {
        if count == 0 {
            return Err("a stroke has no points".to_string());
        }
        let raw = self.take(count.checked_mul(POINT_BYTES).ok_or("a stroke is too large")?)?;
        let mut points = Vec::with_capacity(count);
        for sample in raw.as_chunks::<POINT_BYTES>().0 {
            let number = |range: std::ops::Range<usize>| f32::from_le_bytes(sample[range].try_into().unwrap());
            let point = Point { x: number(0..4), y: number(4..8), width: number(8..12) };
            if !point.x.is_finite() || !point.y.is_finite() {
                return Err("a stroke point is not a number".to_string());
            }
            if !(0.0..=f32::MAX).contains(&point.width) {
                return Err("a stroke width is out of range".to_string());
            }
            points.push(point);
        }
        Ok(points.into())
    }

    fn tiles(&mut self, version: u16, next_group: &mut u32) -> Result<Vec<DocumentTile>, String> {
        let tile_count = self.u32()? as usize;
        let mut tiles = Vec::new();
        for _ in 0..tile_count {
            let origin = self.pos()?;
            let order = if version > FORMAT_WITHOUT_ORDER { self.order()? } else { OrderKey::default() };
            let stroke_count = self.u32()? as usize;
            let mut strokes = Vec::new();
            for _ in 0..stroke_count {
                let (mut style, group) = if version >= 2 {
                    (self.style()?, self.u32()?)
                } else {
                    *next_group += 1;
                    (StrokeStyle::DEFAULT_PEN, *next_group - 1)
                };
                let offset = [self.f32()?, self.f32()?];
                if !offset[0].is_finite() || !offset[1].is_finite() {
                    return Err("a stroke offset is not a number".to_string());
                }
                let count = self.u32()? as usize;
                let points = self.points(count)?;
                if version > FORMAT_WITHOUT_DASH && self.bool()? {
                    let width = points[0].width;
                    let run = self.f64()?;
                    let phase = self.f64()?;
                    if !run.is_finite() || !phase.is_finite() || points.iter().any(|p| p.width <= 0.0) {
                        return Err("invalid dashed stroke".into());
                    }
                    let dash = canvas_model::dash::Dash {
                        phase: canvas_model::dash::Dash::phase_at(phase, width),
                        fitted: self.bool()?,
                        solid_from: if self.bool()? { Some(self.u32()?) } else { None },
                    };
                    if dash.solid_from.is_some_and(|i| i as usize >= points.len()) {
                        return Err("arrow head lies outside the stroke".into());
                    }
                    style.dash = Some(dash);
                }
                if version >= FORMAT_SHAPE_FILL {
                    style.fill_opacity = self.u8()?;
                    if style.fill_opacity > 100 || (style.fill_opacity != 0 && (points.len() < 4 || points.first() != points.last())) {
                        return Err("invalid shape fill".into());
                    }
                }
                let drawn_zoom = if version >= 5 { self.f32()? } else { 0.0 };
                if !drawn_zoom.is_finite() || drawn_zoom < 0.0 {
                    return Err("a stroke zoom is not usable".to_string());
                }
                strokes.push(DocumentStroke { sample_offsets: None, time: None, style, group, offset, drawn_zoom, points });
            }
            tiles.push(DocumentTile { origin, order, strokes });
        }
        Ok(tiles)
    }

    fn paper(&mut self, space_kind: SpaceKind, asset_ids: &HashSet<u32>) -> Result<PaperSpec, String> {
        let pattern = paper_pattern_from_tag(self.u8()?)?;
        let paper_color = self.u32()?;
        let base_pattern = paper_pattern_from_tag(self.u8()?)?;
        let spacing_mm = self.f32()?;
        let margin_enabled = self.bool()?;
        let margin_mm = self.f32()?;
        let line_color = self.u32()?;
        let raw_asset = self.u32()?;
        let image_asset_id = (raw_asset != 0).then_some(raw_asset);
        let image_cover_fit = self.bool()?;
        let spec = PaperSpec {
            pattern,
            paper_color,
            base_pattern,
            spacing_mm,
            margin_enabled,
            margin_mm,
            line_color,
            image_asset_id,
            image_cover_fit,
        };
        validate_paper(&spec, space_kind, asset_ids)?;
        Ok(spec)
    }

    fn cover(&mut self, asset_ids: &HashSet<u32>) -> Result<CoverKind, String> {
        let cover = match self.u8()? {
            0 => CoverKind::None,
            1 => CoverKind::BuiltIn { design_id: self.u8()?, show_title: self.bool()? },
            2 => CoverKind::Image { asset_id: self.u32()? },
            3 => CoverKind::PdfPage { page_index: self.u32()? },
            other => return Err(format!("cover kind {other} is unknown")),
        };
        validate_cover(cover, asset_ids)?;
        Ok(cover)
    }
}

fn scene_needs_order(scene: &Scene) -> bool {
    scene.embeds.iter().any(|e| !e.order.is_default())
        || scene.tiles().windows(2).any(|w| w[0].order > w[1].order)
        || (!scene.embeds.is_empty() && scene.tiles().iter().any(|t| t.order < OrderKey::default()))
}

fn needs_order(document: &DocumentSnapshot) -> bool {
    document.floating_embeds.iter().any(|e| !e.order.is_default())
        || scene_needs_order(&document.scene)
        || document.pages.iter().any(|p| scene_needs_order(&p.scene))
}

fn validate_pin(pin: &AssistantPin, kind: SpaceKind, mut pages: impl Iterator<Item = u64>) -> Result<(), String> {
    let present = match kind {
        SpaceKind::Infinite => pin.page_id == 0,
        SpaceKind::Pages => pin.page_id != 0 && pages.any(|id| id == pin.page_id),
    };
    if !present || !pin.is_valid() || pin.origin.cell.iter().any(|cell| cell.bits() >= (MAX_CELL_BYTES * 8) as u64) {
        return Err("Invalid assistant pin".into());
    }
    Ok(())
}

pub fn serialize(document: &DocumentSnapshot, camera: &Camera, canvas_id: &[u8]) -> Result<Vec<u8>, String> {
    let DocumentSnapshot { scene, pages, bookmarks, assets, .. } = document;
    let tiles = scene.tiles();
    if canvas_id.len() != ID_BYTES {
        return Err(format!("the canvas id is {} bytes, not {ID_BYTES}", canvas_id.len()));
    }
    if bookmarks.len() > MAX_BOOKMARKS {
        return Err(format!("too many bookmarks ({})", bookmarks.len()));
    }
    let page_embeds: Vec<_> = pages.iter().map(|p| (&p.paper, p.scene.embeds.as_slice())).collect();
    validate_embeds(document.space_kind, &document.default_paper, document.cover, &scene.embeds, &page_embeds,
        &document.floating_embeds, assets)?;
    if assets.len() > MAX_IMAGE_ASSETS + MAX_EMBEDS {
        return Err(format!("too many images ({})", assets.len()));
    }
    validate_page_dims(document.page_width_mm, document.page_height_mm)?;
    let mut asset_ids = HashSet::with_capacity(assets.len());
    let mut total_asset_bytes = 0_usize;
    for asset in assets {
        if asset.id == 0 || !asset_ids.insert(asset.id) {
            return Err("image asset id is invalid or duplicated".to_string());
        }
        validate_image_params(&asset.bytes, asset.width_px, asset.height_px, asset.mime)?;
        total_asset_bytes = total_asset_bytes
            .checked_add(asset.bytes.len())
            .filter(|t| *t <= MAX_TOTAL_ASSET_BYTES + MAX_EMBED_BYTES)
            .ok_or_else(|| "total embedded image size is too large".to_string())?;
    }
    validate_paper(&document.default_paper, document.space_kind, &asset_ids)?;
    if document.space_kind == SpaceKind::Pages {
        if !tiles.is_empty() {
            return Err("paged documents must store strokes per page".to_string());
        }
        if pages.is_empty() || pages.len() > MAX_PAGES {
            return Err(format!("page count {} is out of range", pages.len()));
        }
        validate_cover(document.cover, &asset_ids)?;
        let mut page_ids = HashSet::with_capacity(pages.len());
        for page in pages {
            if page.id == 0 || !page_ids.insert(page.id) {
                return Err("page id is invalid or duplicated".to_string());
            }
            validate_page_dims(page.width_mm, page.height_mm)?;
            validate_paper(&page.paper, SpaceKind::Pages, &asset_ids)?;
        }
    }

    let strokes = tiles.iter().chain(pages.iter().flat_map(|p| p.scene.tiles()))
        .map(|tile| tile.strokes.len()).sum::<usize>();
    let estimated_bytes = total_asset_bytes + 256 + strokes * 64;
    let mut writer = Writer { bytes: Vec::with_capacity(estimated_bytes) };
    let embed_version = document.all_embeds().map(|e| match (&e.content, &e.place) {
        (EmbedContent::Sound { .. }, _) => FORMAT_SOUND,
        (EmbedContent::Page(_), _) => FORMAT_TYPED_PAGE,
        (EmbedContent::MindMap(_), _) => FORMAT_MAP_AND_PIN,
        (EmbedContent::Image { .. }, EmbedPlace::Pinned { size: [shown, _], window, .. } | EmbedPlace::Floating { rect: [_, _, shown, _], window, .. }) =>
            if *window == image_page_width(*shown) { FORMAT_WITHOUT_PDF } else { FORMAT_WITHOUT_TEXT },
        (EmbedContent::Visual { .. }, _) => FORMAT_WITHOUT_DASH,
        (EmbedContent::Text(_), EmbedPlace::Floating { .. }) => FORMAT_WITHOUT_VISUAL,
        (EmbedContent::Text(text), _) if text.background.is_some() => FORMAT_WITHOUT_VISUAL,
        (EmbedContent::Text(_), _) => FORMAT_WITHOUT_ORDER,
        (_, EmbedPlace::Floating { rect, window, .. }) if *window != rect[2] => FORMAT_WITHOUT_IMAGE_WINDOW,
        (EmbedContent::Pdf(_), EmbedPlace::Floating { .. }) => FORMAT_WITHOUT_WEB,
        (EmbedContent::Web { .. }, _) => FORMAT_WITHOUT_PDF_WINDOW,
        (EmbedContent::Pdf(pdf), _) if pdf.window_size.is_some() => FORMAT_WITHOUT_TEXT_BACKGROUND,
        (EmbedContent::Pdf(_), EmbedPlace::Pinned { .. }) => FORMAT_WITHOUT_FLOATING_WINDOW,
    }).max().unwrap_or(FORMAT_WITHOUT_PDF);
    let mut version = if needs_order(document) { embed_version.max(FORMAT_WITHOUT_FULL_LENGTH) } else { embed_version };
    for stroke in tiles.iter().chain(pages.iter().flat_map(|p| p.scene.tiles())).flat_map(|tile| &tile.strokes) {
        if stroke.style.fill_opacity != 0 {
            version = version.max(FORMAT_SHAPE_FILL);
            break;
        }
        if stroke.style.dash.is_some() { version = version.max(FORMAT_WITHOUT_SOUND); }
    }
    if let Some(pin) = &document.assistant_pin {
        validate_pin(pin, document.space_kind, pages.iter().map(|p| p.id))?;
        version = version.max(FORMAT_MAP_AND_PIN);
    }
    writer.bytes.extend_from_slice(&MAGIC);
    writer.u16(version);
    writer.bytes.extend_from_slice(canvas_id);
    writer.pos(&camera.pos);
    writer.i64(camera.view_level);
    writer.f64(camera.zoom);
    writer.tiles(tiles, version)?;
    writer.u32(bookmarks.len() as u32);
    for bookmark in bookmarks {
        let name_bytes = bookmark.name.as_bytes();
        if bookmark.name.trim().is_empty() || name_bytes.len() > MAX_BOOKMARK_NAME_BYTES {
            return Err("bookmark name is invalid".to_string());
        }
        writer.u64(bookmark.page_id);
        writer.u32(name_bytes.len() as u32);
        writer.bytes.extend_from_slice(name_bytes);
        writer.pos(&bookmark.pos);
        writer.i64(bookmark.view_level);
        writer.f64(bookmark.zoom);
    }

    writer.u8(match document.space_kind {
        SpaceKind::Infinite => 0,
        SpaceKind::Pages => 1,
    });
    writer.bool(document.infinite_zoom);
    writer.paper(&document.default_paper);
    writer.u32(assets.len() as u32);
    for asset in assets {
        writer.u32(asset.id);
        writer.u8(match asset.mime {
            ImageMime::Png => 0,
            ImageMime::Jpeg => 1,
        });
        writer.u32(asset.width_px);
        writer.u32(asset.height_px);
        writer.u32(asset.bytes.len() as u32);
        writer.bytes.extend_from_slice(&asset.bytes);
    }
    if document.space_kind == SpaceKind::Pages {
        writer.f64(document.page_width_mm);
        writer.f64(document.page_height_mm);
        writer.cover(document.cover);
        writer.u32(pages.len() as u32);
        for page in pages {
            writer.u64(page.id);
            writer.f64(page.width_mm);
            writer.f64(page.height_mm);
            writer.paper(&page.paper);
            writer.tiles(page.scene.tiles(), version)?;
        }
    }
    writer.embeds(&scene.embeds, version, true);
    for page in pages {
        writer.embeds(&page.scene.embeds, version, true);
    }
    writer.embeds(&document.floating_embeds, version, false);
    if version >= FORMAT_MAP_AND_PIN {
        writer.bool(document.assistant_pin.is_some());
    }
    if let Some(pin) = &document.assistant_pin {
        writer.u64(pin.page_id);
        writer.pos(&pin.origin);
        writer.f64(pin.size[0]);
        writer.f64(pin.size[1]);
        writer.f64(pin.logical_width);
    }
    if version >= FORMAT_SOUND {
        let sounds = sound_lengths(document.all_embeds());
        let start = writer.bytes.len();
        if !sounds.is_empty() {
            let strokes = tiles.iter().chain(pages.iter().flat_map(|p| p.scene.tiles())).flat_map(|tile| &tile.strokes);
            for (index, stroke) in strokes.enumerate() {
                if let Some(time) = stroke.time.filter(|t| sounds.contains_key(&t.key) && t.start <= t.end) {
                    writer.u32(index as u32);
                    writer.u64(time.key);
                    writer.u64(time.start);
                    writer.u64(time.end);
                    if let Some(offsets) = &stroke.sample_offsets {
                        for chunk in offsets.chunks(4) {
                            writer.u32(index as u32);
                            writer.u64(0);
                            for i in 0..4 {
                                writer.u32(chunk.get(i).copied().unwrap_or_default());
                            }
                        }
                    }
                }
            }
            if !document.laser.is_empty() {
                let pages = pages.iter().map(|p| p.id).collect();
                let mut clocks = HashMap::new();
                let mut has_red_trail = false;
                for sample in document.laser.iter() {
                    if orphaned_laser_end(sample, &pages) { continue; }
                    if !valid_laser(sample, &sounds, &pages, &mut clocks) { continue; }
                    has_red_trail |= matches!(sample.phase, 8..=11);
                    writer.u32(LASER_INDEX);
                    writer.u8(sample.phase);
                    writer.u64(sample.key);
                    writer.u64(sample.at);
                    writer.u64(sample.page);
                    writer.pos(&sample.pos);
                    let len = writer.bytes.len() - start;
                    writer.bytes.resize(start + len.next_multiple_of(TIMING_BYTES), 0);
                }
                if has_red_trail && version < FORMAT_RED_TRAIL {
                    writer.bytes[4..6].copy_from_slice(&FORMAT_RED_TRAIL.to_le_bytes());
                }
            }
        }
        if writer.bytes.len() > start {
            let digest = canvas_model::asset::sha256(&writer.bytes[start..]);
            writer.bytes.extend_from_slice(&digest);
        }
    }
    Ok(writer.bytes)
}

fn sound_lengths<'a>(embeds: impl Iterator<Item = &'a Embed>) -> HashMap<u64, u64> {
    embeds.filter_map(|e| match e.content {
        EmbedContent::Sound { key, samples } if key != 0 => Some((key, samples)),
        _ => None,
    }).collect()
}

fn orphaned_laser_end(sample: &LaserSample, pages: &HashSet<u64>) -> bool {
    match sample.phase {
        2 | 3 if sample.page == 0 => false,
        2 | 3 | 10 | 11 if pages.is_empty() => sample.page != 0,
        2 | 3 | 10 | 11 => !pages.contains(&sample.page),
        _ => false,
    }
}

fn valid_laser(
    sample: &LaserSample,
    sounds: &HashMap<u64, u64>,
    pages: &HashSet<u64>,
    clocks: &mut HashMap<u64, u64>,
) -> bool {
    let Some(&length) = sounds.get(&sample.key) else { return false; };
    let on_canvas = if pages.is_empty() { sample.page == 0 } else { pages.contains(&sample.page) };
    if !matches!(sample.phase, 0..=3 | 8..=11) || sample.at > i64::MAX as u64 || (length != 0 && sample.at > length)
        || (matches!(sample.phase, 0 | 1 | 8 | 9) && !on_canvas)
        || !(-MAX_LEVEL..=MAX_LEVEL).contains(&sample.pos.level)
        || !sample.pos.offset.iter().all(|x| x.is_finite())
        || sample.pos.cell.iter().any(|c| {
            let bits = (MAX_CELL_BYTES * 8) as u64;
            c.bits() > bits || (c.bits() == bits && c.to_signed_bytes_le().len() > MAX_CELL_BYTES)
        })
    {
        return false;
    }
    let last = clocks.entry(sample.key).or_default();
    if sample.at < *last { return false; }
    *last = sample.at;
    true
}

fn read_laser(bytes: &[u8], sounds: &HashMap<u64, u64>, pages: &[DocumentPage]) -> Result<Vec<LaserSample>, String> {
    let pages = pages.iter().map(|p| p.id).collect();
    let mut reader = Reader { bytes };
    let mut clocks = HashMap::new();
    let mut open = HashMap::<u64, usize>::new();
    let mut samples = Vec::<LaserSample>::new();
    while !reader.bytes.is_empty() {
        if reader.u32()? != LASER_INDEX { return Err("Invalid laser record".into()); }
        let mut sample = LaserSample {
            phase: reader.u8()?,
            key: reader.u64()?,
            at: reader.u64()?,
            page: reader.u64()?,
            pos: reader.pos()?,
        };
        let padding = reader.bytes.len() % TIMING_BYTES;
        if !valid_laser(&sample, sounds, &pages, &mut clocks) || reader.take(padding)?.iter().any(|&b| b != 0) {
            return Err("Invalid laser sample".into());
        }
        if matches!(sample.phase, 0 | 1) {
            open.insert(sample.key, samples.len());
        } else {
            let previous = open.remove(&sample.key);
            if orphaned_laser_end(&sample, &pages) {
                let Some(index) = previous.filter(|_| matches!(sample.phase, 2 | 3)) else { continue; };
                sample = LaserSample { phase: 3, at: sample.at, ..samples[index].clone() };
            }
        }
        samples.push(sample);
    }
    Ok(samples)
}

fn read_times(bytes: &[u8], sounds: &HashMap<u64, u64>, tiles: &mut [DocumentTile], pages: &mut [DocumentPage]) -> Vec<LaserSample> {
    let Some((data, digest)) = bytes.split_last_chunk::<32>() else { return Vec::new(); };
    if !data.len().is_multiple_of(TIMING_BYTES) || canvas_model::asset::sha256(data) != *digest { return Vec::new(); }
    let mut strokes = tiles.iter_mut().chain(pages.iter_mut().flat_map(|p| &mut p.tiles)).flat_map(|t| &mut t.strokes);
    let mut next = 0;
    let mut blocks = data.as_chunks::<TIMING_BYTES>().0.iter().enumerate().peekable();
    while let Some((block, chunk)) = blocks.next() {
        let mut entry = Reader { bytes: chunk };
        let index = entry.u32().unwrap() as usize;
        if index == LASER_INDEX as usize {
            return read_laser(&data[block * TIMING_BYTES..], sounds, pages).unwrap_or_default();
        }
        let key = entry.u64().unwrap();
        let start = entry.u64().unwrap();
        let end = entry.u64().unwrap();
        if index < next { continue; }
        let Some(stroke) = strokes.nth(index - next) else { break; };
        next = index + 1;
        if let Some(&length) = sounds.get(&key) {
            if start <= end && end <= i64::MAX as u64 {
                let end = if length == 0 { end } else { end.min(length) };
                stroke.time = Some(InkTime { key, start: start.min(end), end });
                let mut offsets = Vec::new();
                while offsets.len() < stroke.points.len() {
                    let Some((_, block)) = blocks.next_if(|(_, b)| b[..4] == chunk[..4] && b[4..12] == [0; 8]) else { break; };
                    for bytes in block[12..].as_chunks::<4>().0 {
                        if offsets.len() == stroke.points.len() { break; }
                        offsets.push(u32::from_le_bytes(*bytes));
                    }
                }
                if offsets.first() == Some(&0) && offsets.len() == stroke.points.len() && offsets.is_sorted() {
                    stroke.sample_offsets = Some(offsets.into());
                }
            }
        }
    }
    Vec::new()
}

pub fn snapshot_of(tiles: Vec<DocumentTile>, bookmarks: Vec<DocumentBookmark>, meta: DocumentMeta) -> DocumentSnapshot {
    DocumentSnapshot {
        assistant_pin: meta.assistant_pin,
        laser: meta.laser,
        revision: DocumentRevision::next(),
        space_kind: meta.space_kind,
        infinite_zoom: meta.infinite_zoom,
        scene: scene_of(tiles, meta.embeds),
        default_paper: meta.default_paper,
        page_width_mm: meta.page_width_mm,
        page_height_mm: meta.page_height_mm,
        cover: meta.cover,
        pages: meta.pages.into_iter().map(|p| Page {
            id: p.id,
            width_mm: p.width_mm,
            height_mm: p.height_mm,
            paper: p.paper,
            scene: scene_of(p.tiles, p.embeds),
        }).collect(),
        floating_embeds: meta.floating_embeds,
        assets: meta.assets,
        bookmarks,
    }
}

fn scene_of(tiles: Vec<DocumentTile>, embeds: Vec<Embed>) -> Scene {
    Scene::from_tiles(tiles.into_iter().map(|tile| {
        let strokes = tile.strokes.into_iter()
            .map(|s| TileStroke::new(s.style, s.group, s.points, s.offset, s.drawn_zoom).timed(s.time).with_sample_offsets(s.sample_offsets))
            .collect();
        (tile.origin, tile.order, strokes)
    }), embeds)
}

pub fn parse(bytes: &[u8]) -> Result<ParsedDocument, String> {
    let mut reader = Reader { bytes };
    if reader.take(4)? != MAGIC {
        return Err("this file is not a Canvelis canvas".to_string());
    }
    let version = reader.u16()?;
    if version > FORMAT_VERSION {
        return Err(format!("this canvas uses format {version}, newer than this app's {FORMAT_VERSION}"));
    }
    if version == 0 {
        return Err(format!("this canvas uses unknown format {version}"));
    }
    let canvas_id = reader.take(ID_BYTES)?.to_vec();
    let pos = reader.pos()?;
    let view_level = reader.level()?;
    let zoom = reader.f64()?;
    if !zoom.is_finite() || !(1.0..LEVEL_SCALE).contains(&zoom) {
        return Err("the saved zoom is not usable".to_string());
    }
    let camera = Camera { pos, view_level, zoom };
    let mut next_group = 0_u32;
    let mut tiles = reader.tiles(version, &mut next_group)?;
    let mut bookmarks = Vec::new();
    if version >= 3 {
        let bookmark_count = reader.u32()? as usize;
        if bookmark_count > MAX_BOOKMARKS {
            return Err(format!("too many bookmarks ({bookmark_count})"));
        }
        bookmarks.reserve(bookmark_count);
        for _ in 0..bookmark_count {
            let page_id = if version >= 4 { reader.u64()? } else { 0 };
            let name_len = reader.u32()? as usize;
            if name_len == 0 || name_len > MAX_BOOKMARK_NAME_BYTES {
                return Err("bookmark name length is invalid".to_string());
            }
            let raw_name = reader.take(name_len)?;
            let name = std::str::from_utf8(raw_name)
                .map_err(|_| "bookmark name is not valid text".to_string())?
                .to_string();
            if name.trim().is_empty() {
                return Err("bookmark name is empty".to_string());
            }
            let pos = reader.pos()?;
            let view_level = reader.level()?;
            let zoom = reader.f64()?;
            if !zoom.is_finite() || !(1.0..LEVEL_SCALE).contains(&zoom) {
                return Err("a saved bookmark zoom is not usable".to_string());
            }
            bookmarks.push(DocumentBookmark { page_id, name, pos, view_level, zoom });
        }
    }

    let mut meta = if version >= 4 {
        let space_kind = match reader.u8()? {
            0 => SpaceKind::Infinite,
            1 => SpaceKind::Pages,
            other => return Err(format!("space mode {other} is unknown")),
        };
        if space_kind == SpaceKind::Pages && !tiles.is_empty() {
            return Err("paged canvas contains invalid top-level tiles".to_string());
        }
        let infinite_zoom = reader.bool()?;
        let default_pattern = paper_pattern_from_tag(reader.u8()?)?;
        let default_color = reader.u32()?;
        let default_base = paper_pattern_from_tag(reader.u8()?)?;
        let default_spacing = reader.f32()?;
        let default_margin_enabled = reader.bool()?;
        let default_margin = reader.f32()?;
        let default_line_color = reader.u32()?;
        let raw_default_asset = reader.u32()?;
        let default_paper = PaperSpec {
            pattern: default_pattern,
            paper_color: default_color,
            base_pattern: default_base,
            spacing_mm: default_spacing,
            margin_enabled: default_margin_enabled,
            margin_mm: default_margin,
            line_color: default_line_color,
            image_asset_id: (raw_default_asset != 0).then_some(raw_default_asset),
            image_cover_fit: reader.bool()?,
        };

        let asset_count = reader.u32()? as usize;
        let (count_limit, size_limit, total_limit) = if version >= 6 {
            (MAX_IMAGE_ASSETS + MAX_EMBEDS, MAX_EMBED_BYTES, MAX_TOTAL_ASSET_BYTES + MAX_EMBED_BYTES)
        } else {
            (MAX_IMAGE_ASSETS, MAX_IMAGE_ASSET_BYTES, MAX_TOTAL_ASSET_BYTES)
        };
        if asset_count > count_limit {
            return Err(format!("too many images ({asset_count})"));
        }
        let mut assets = Vec::with_capacity(asset_count);
        let mut asset_ids = HashSet::with_capacity(asset_count);
        let mut total_asset_bytes = 0_usize;
        for _ in 0..asset_count {
            let id = reader.u32()?;
            if id == 0 || !asset_ids.insert(id) {
                return Err("image asset id is invalid or duplicated".to_string());
            }
            let mime = match reader.u8()? {
                0 => ImageMime::Png,
                1 => ImageMime::Jpeg,
                other => return Err(format!("image format {other} is unknown")),
            };
            let width_px = reader.u32()?;
            let height_px = reader.u32()?;
            let byte_len = reader.u32()? as usize;
            if byte_len == 0 || byte_len > size_limit {
                return Err("image asset size is out of range".to_string());
            }
            total_asset_bytes = total_asset_bytes
                .checked_add(byte_len)
                .filter(|t| *t <= total_limit)
                .ok_or_else(|| "total embedded image size is too large".to_string())?;
            let data = reader.take(byte_len)?;
            validate_image_params(data, width_px, height_px, mime)?;
            let (sha256, existing) = match_asset(&assets, data);
            let bytes = existing.map_or_else(|| Arc::from(data), |asset| Arc::clone(&asset.bytes));
            let see_through = existing.map_or_else(|| may_be_see_through(mime, &bytes), |asset| asset.see_through);
            assets.push(ImageAsset { id, mime, width_px, height_px, bytes, sha256, see_through });
        }
        validate_paper(&default_paper, space_kind, &asset_ids)?;

        if space_kind == SpaceKind::Pages {
            let page_width_mm = reader.f64()?;
            let page_height_mm = reader.f64()?;
            validate_page_dims(page_width_mm, page_height_mm)?;
            let cover = reader.cover(&asset_ids)?;
            let page_count = reader.u32()? as usize;
            if page_count == 0 || page_count > MAX_PAGES {
                return Err(format!("page count {page_count} is out of range"));
            }
            let mut pages = Vec::with_capacity(page_count);
            let mut page_ids = HashSet::with_capacity(page_count);
            for _ in 0..page_count {
                let id = reader.u64()?;
                if id == 0 || !page_ids.insert(id) {
                    return Err("page id is invalid or duplicated".to_string());
                }
                let width_mm = reader.f64()?;
                let height_mm = reader.f64()?;
                validate_page_dims(width_mm, height_mm)?;
                let paper = reader.paper(SpaceKind::Pages, &asset_ids)?;
                let page_tiles = reader.tiles(version, &mut next_group)?;
                pages.push(DocumentPage { embeds: vec![], id, width_mm, height_mm, paper, tiles: page_tiles });
            }
            DocumentMeta {
                assistant_pin: None,
                laser: Arc::default(),
                embeds: vec![], floating_embeds: vec![],
                space_kind,
                infinite_zoom,
                default_paper,
                page_width_mm,
                page_height_mm,
                cover,
                assets,
                pages,
            }
        } else {
            DocumentMeta {
                assistant_pin: None,
                laser: Arc::default(),
                embeds: vec![], floating_embeds: vec![],
                space_kind,
                infinite_zoom,
                default_paper,
                page_width_mm: 210.0,
                page_height_mm: 297.0,
                cover: CoverKind::None,
                assets,
                pages: Vec::new(),
            }
        }
    } else {
        DocumentMeta::infinite_default()
    };

    if version >= 6 {
        let mut left = MAX_EMBEDS + if version > FORMAT_WITHOUT_TEXT { MAX_TEXTS } else { 0 };
        let mut other_left = MAX_EMBEDS;
        let assets = meta.assets.iter().map(|a| a.id).collect();
        meta.embeds = reader.embeds(version, false, &mut left, &mut other_left, &assets)?;
        for page in &mut meta.pages {
            page.embeds = reader.embeds(version, false, &mut left, &mut other_left, &assets)?;
        }
        meta.floating_embeds = reader.embeds(version, true, &mut left, &mut other_left, &assets)?;
        meta.validate_embeds()?;
    }
    if version >= FORMAT_MAP_AND_PIN && reader.bool()? {
        let pin = AssistantPin {
            page_id: reader.u64()?,
            origin: reader.pos()?,
            size: [reader.f64()?, reader.f64()?],
            logical_width: reader.f64()?,
        };
        validate_pin(&pin, meta.space_kind, meta.pages.iter().map(|p| p.id))?;
        meta.assistant_pin = Some(pin);
    }
    if version == 5 && reader.bytes.len() == 16 {
        let min = reader.f64()?;
        let max = reader.f64()?;
        if !(0.1..=16.0).contains(&min) || !(0.1..=16.0).contains(&max) || min >= max - 1e-6 {
            return Err("invalid legacy zoom limits".to_string());
        }
    }
    if version >= FORMAT_SOUND && !reader.bytes.is_empty() {
        let sounds = sound_lengths(meta.all_embeds());
        if !sounds.is_empty() {
            meta.laser = Arc::new(read_times(reader.bytes, &sounds, &mut tiles, &mut meta.pages));
            reader.bytes = &[];
        }
    }
    if !reader.bytes.is_empty() {
        return Err(format!("{} unexpected bytes at the end", reader.bytes.len()));
    }
    Ok(ParsedDocument { canvas_id, camera, tiles, bookmarks, meta })
}

#[cfg(test)]
mod tiny_images;

#[cfg(test)]
mod tests;
