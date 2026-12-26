use std::collections::HashSet;
use std::sync::Arc;

use canvas_model::asset::{
    match_asset, may_be_see_through, validate_image_params, ImageAsset, ImageMime, MAX_IMAGE_ASSETS,
    MAX_IMAGE_ASSET_BYTES, MAX_TOTAL_ASSET_BYTES,
};
use canvas_model::coords::{BigInt, Camera, CanvasPos, LEVEL_SCALE};
use canvas_model::document::{DocumentBookmark, DocumentRevision, DocumentSnapshot, Page};
use canvas_model::embed::{image_page_width, valid_address, valid_window, Embed, EmbedContent, EmbedCount, EmbedKind, EmbedPlace, FloatingState, TextEmbed, MAX_EMBEDS, MAX_EMBED_BYTES, MAX_NAME_BYTES, MAX_TEXTS, MAX_TEXT_BYTES, MAX_VISUAL_BYTES, MAX_VISUAL_VERSIONS};
use canvas_model::order::{OrderKey, MAX_ORDER_KEY_BYTES};
use canvas_model::paper::{
    validate_cover, validate_page_dims, validate_paper, CoverKind, PaperPattern, PaperSpec, SpaceKind, MAX_PAGES,
};
use canvas_model::pdf::{PageRange, PdfEmbed, PdfLink, PdfMark, PdfShape, PdfTextMark, PdfView, MAX_PDF_LINK_BYTES, MAX_PDF_MARKS, MAX_PDF_NOTE_BYTES, MAX_PDF_RANGES};
use canvas_model::scene::{Scene, TileData, TileStroke};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};

#[derive(Clone, Debug)]
pub struct DocumentTile {
    pub origin: CanvasPos,
    pub order: OrderKey,
    pub strokes: Vec<DocumentStroke>,
}

#[derive(Clone, Debug)]
pub struct DocumentStroke {
    pub style: StrokeStyle,
    pub group: u32,
    pub offset: [f32; 2],
    pub drawn_zoom: f32,
    pub points: Arc<[Point]>,
}

const MAGIC: [u8; 4] = *b"CNVL";
pub const FORMAT_VERSION: u16 = 18;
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
            images.extend(e.content.asset_id());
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

pub fn copied_pdfs(bytes: &[u8]) -> Result<Vec<String>, String> {
    Ok(parse(bytes)?.meta.all_embeds().filter_map(|embed| match &embed.content {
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
        });
        self.u16(e.name.len() as u16);
        self.bytes.extend_from_slice(e.name.as_bytes());
        match &e.content {
            EmbedContent::Image { asset_id } => self.u32(*asset_id),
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
                        let width = stroke.points()[0].width;
                        self.f64(canvas_model::dash::Dash::run(width));
                        self.f64(dash.phase * f64::from(width));
                        self.bool(dash.fitted);
                        self.bool(dash.solid_from.is_some());
                        if let Some(head) = dash.solid_from { self.u32(head); }
                    }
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
    }
}

struct Reader<'a> {
    bytes: &'a [u8],
}

impl Reader<'_> {
    fn embeds(&mut self, version: u16, floating: bool, left: &mut usize, assets: &HashSet<u32>) -> Result<Vec<Embed>, String> {
        let count = self.u32()? as usize;
        *left = left.checked_sub(count).ok_or("Too many embeds")?;
        let mut list = Vec::with_capacity(count);
        for _ in 0..count {
            let id = self.u32()?;
            let kind = self.u8()?;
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
                let window = window.unwrap_or_else(|| {
                    let width = match content.kind() {
                        EmbedKind::Image => return image_page_width(size[0]),
                        EmbedKind::Web | EmbedKind::Visual => size[0],
                        EmbedKind::Pdf | EmbedKind::Text => OLD_PDF_WINDOW,
                    };
                    if valid_window(width, size) { width } else { UNKNOWN_PAGE_SIDE * (size[0] / size[1]).min(1.0) }
                });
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
        Ok(StrokeStyle { dash: None, kind, color: self.u32()? })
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

    fn points(&mut self) -> Result<Arc<[Point]>, String> {
        let count = self.u32()? as usize;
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
                let points = self.points()?;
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
                let drawn_zoom = if version >= 5 { self.f32()? } else { 0.0 };
                if !drawn_zoom.is_finite() || drawn_zoom < 0.0 {
                    return Err("a stroke zoom is not usable".to_string());
                }
                strokes.push(DocumentStroke { style, group, offset, drawn_zoom, points });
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
    let version = if needs_order(document) { embed_version.max(FORMAT_WITHOUT_FULL_LENGTH) } else { embed_version };
    let has_dashes = tiles.iter().chain(pages.iter().flat_map(|p| p.scene.tiles()))
        .any(|tile| tile.strokes.iter().any(|stroke| stroke.style.dash.is_some()));
    let version = if has_dashes { FORMAT_VERSION } else { version };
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
    Ok(writer.bytes)
}

pub fn snapshot_of(tiles: Vec<DocumentTile>, bookmarks: Vec<DocumentBookmark>, meta: DocumentMeta) -> DocumentSnapshot {
    DocumentSnapshot {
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
            .map(|s| TileStroke::new(s.style, s.group, s.points, s.offset, s.drawn_zoom))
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
    let tiles = reader.tiles(version, &mut next_group)?;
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
        let assets = meta.assets.iter().map(|a| a.id).collect();
        meta.embeds = reader.embeds(version, false, &mut left, &assets)?;
        for page in &mut meta.pages {
            page.embeds = reader.embeds(version, false, &mut left, &assets)?;
        }
        meta.floating_embeds = reader.embeds(version, true, &mut left, &assets)?;
        meta.validate_embeds()?;
    }
    if version == 5 && reader.bytes.len() == 16 {
        let min = reader.f64()?;
        let max = reader.f64()?;
        if !(0.1..=16.0).contains(&min) || !(0.1..=16.0).contains(&max) || min >= max - 1e-6 {
            return Err("invalid legacy zoom limits".to_string());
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
mod tests {
    use super::tiny_images::{tiny_jpeg, tiny_png};
    use super::*;

    fn save(
        tiles: &[DocumentTile],
        camera: &Camera,
        canvas_id: &[u8],
        bookmarks: &[DocumentBookmark],
        meta: &DocumentMeta,
    ) -> Result<Vec<u8>, String> {
        serialize(&snapshot_of(tiles.to_vec(), bookmarks.to_vec(), meta.clone()), camera, canvas_id)
    }

    fn sample() -> (Vec<DocumentTile>, Camera) {
        let origin = CanvasPos::default().shifted([100.5, -300.25]);
        let points: Arc<[Point]> = vec![
            Point { x: 0.0, y: 0.0, width: 2.0 },
            Point { x: 10.5, y: -3.25, width: 2.0 },
        ]
        .into();
        let highlight = StrokeStyle { dash: None, kind: BrushKind::Highlight, color: 0xFF38_BDF8 };
        let tiles = vec![DocumentTile {
            origin,
            order: OrderKey::default(),
            strokes: vec![
                DocumentStroke {
                    style: StrokeStyle::DEFAULT_PEN,
                    group: 7,
                    offset: [0.25, -0.5],
                    drawn_zoom: 1.0,
                    points: points.clone(),
                },
                DocumentStroke { style: highlight, group: 9, offset: [1.0, 2.0], drawn_zoom: 2.0, points },
            ],
        }];
        (tiles, Camera::default())
    }

    fn sample_asset(id: u32, mime: ImageMime, width_px: u32, height_px: u32, bytes: Vec<u8>) -> ImageAsset {
        let sha256 = match_asset(&[], &bytes).0;
        let see_through = may_be_see_through(mime, &bytes);
        ImageAsset { id, mime, width_px, height_px, bytes: bytes.into(), sha256, see_through }
    }

    fn v4_pages_sample() -> (Camera, Vec<DocumentBookmark>, DocumentMeta) {
        let (tiles, camera) = sample();
        let assets = vec![
            sample_asset(1, ImageMime::Png, 120, 160, tiny_png()),
            sample_asset(2, ImageMime::Jpeg, 200, 150, tiny_jpeg()),
        ];
        let custom_pattern = PaperSpec {
            pattern: PaperPattern::CustomPattern,
            paper_color: 0xFF23_262E,
            base_pattern: PaperPattern::Grid,
            spacing_mm: 6.5,
            margin_enabled: true,
            margin_mm: 28.0,
            line_color: 0xFF6E_7891,
            image_asset_id: None,
            image_cover_fit: true,
        };
        let custom_image = PaperSpec {
            pattern: PaperPattern::CustomImage,
            image_asset_id: Some(2),
            ..PaperSpec::default()
        };
        let meta = DocumentMeta {
            embeds: vec![], floating_embeds: vec![],
            space_kind: SpaceKind::Pages,
            infinite_zoom: false,
            default_paper: custom_pattern.clone(),
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            cover: CoverKind::Image { asset_id: 1 },
            assets,
            pages: vec![
                DocumentPage {
                    embeds: vec![],
                    id: 10,
                    width_mm: 210.0,
                    height_mm: 297.0,
                    paper: custom_pattern,
                    tiles: tiles.clone(),
                },
                DocumentPage {
                    embeds: vec![],
                    id: 25,
                    width_mm: 210.0,
                    height_mm: 297.0,
                    paper: custom_image,
                    tiles: Vec::new(),
                },
            ],
        };
        let bookmarks = vec![DocumentBookmark {
            page_id: 25,
            name: "Diagram".to_string(),
            pos: CanvasPos::default().shifted([50.0, 60.0]),
            view_level: 0,
            zoom: 2.0,
        }];
        (camera, bookmarks, meta)
    }

    #[test]
    fn round_trips_the_id_tiles_and_camera_exactly() {
        let (tiles, camera) = sample();
        let id = [9_u8; 16];
        let mut meta = DocumentMeta::infinite_default();
        meta.infinite_zoom = false;
        let bytes = save(&tiles, &camera, &id, &[], &meta).unwrap();
        let ParsedDocument {
            canvas_id: parsed_id,
            camera: parsed_camera,
            tiles: parsed_tiles,
            bookmarks: parsed_bookmarks,
            meta: parsed_meta,
        } = parse(&bytes).unwrap();
        assert_eq!(parsed_id, id);
        assert_eq!(parsed_camera, camera);
        assert!(parsed_bookmarks.is_empty());
        assert_eq!(parsed_meta.space_kind, SpaceKind::Infinite);
        assert!(!parsed_meta.infinite_zoom);
        assert_eq!(parsed_tiles.len(), tiles.len());
        assert_eq!(parsed_tiles[0].origin, tiles[0].origin);
        assert_eq!(parsed_tiles[0].strokes.len(), 2);
        for (parsed, saved) in parsed_tiles[0].strokes.iter().zip(&tiles[0].strokes) {
            assert_eq!(parsed.style, saved.style);
            assert_eq!(parsed.group, saved.group);
            assert_eq!(parsed.offset, saved.offset);
            assert_eq!(&*parsed.points, &*saved.points);
        }
    }

    #[test]
    fn v4_pages_assets_covers_and_bookmarks_round_trip() {
        let (camera, bookmarks, meta) = v4_pages_sample();
        let id = [14_u8; 16];
        let bytes = save(&[], &camera, &id, &bookmarks, &meta).unwrap();
        let parsed = parse(&bytes).unwrap();
        assert_eq!(parsed.canvas_id, id);
        assert!(parsed.tiles.is_empty());
        assert_eq!(parsed.bookmarks, bookmarks);
        assert_eq!(parsed.meta.space_kind, SpaceKind::Pages);
        assert!(!parsed.meta.infinite_zoom);
        assert_eq!(parsed.meta.cover, CoverKind::Image { asset_id: 1 });
        assert_eq!(parsed.meta.assets, meta.assets);
        assert_eq!(parsed.meta.pages.len(), 2);
        assert_eq!(parsed.meta.pages[0].id, 10);
        assert_eq!(parsed.meta.pages[0].paper, meta.default_paper);
        assert_eq!(parsed.meta.pages[0].tiles[0].strokes.len(), 2);
        assert_eq!(parsed.meta.pages[1].id, 25);
        assert_eq!(parsed.meta.pages[1].paper.image_asset_id, Some(2));

        let mut pdf_hook_meta = meta.clone();
        pdf_hook_meta.cover = CoverKind::PdfPage { page_index: 4 };
        let pdf_bytes = save(&[], &camera, &id, &bookmarks, &pdf_hook_meta).unwrap();
        assert_eq!(parse(&pdf_bytes).unwrap().meta.cover, CoverKind::PdfPage { page_index: 4 });
    }

    fn version_one(tiles: &[DocumentTile], camera: &Camera, id: &[u8]) -> Vec<u8> {
        let mut writer = Writer { bytes: Vec::new() };
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(1);
        writer.bytes.extend_from_slice(id);
        writer.pos(&camera.pos);
        writer.i64(camera.view_level);
        writer.f64(camera.zoom);
        writer.u32(tiles.len() as u32);
        for tile in tiles {
            writer.pos(&tile.origin);
            writer.u32(tile.strokes.len() as u32);
            for stroke in &tile.strokes {
                writer.f32(stroke.offset[0]);
                writer.f32(stroke.offset[1]);
                writer.u32(stroke.points.len() as u32);
                for point in stroke.points.iter() {
                    writer.f32(point.x);
                    writer.f32(point.y);
                    writer.f32(point.width);
                }
            }
        }
        writer.bytes
    }

    fn version_two(tiles: &[DocumentTile], camera: &Camera, id: &[u8]) -> Vec<u8> {
        let mut writer = Writer { bytes: Vec::new() };
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(2);
        writer.bytes.extend_from_slice(id);
        writer.pos(&camera.pos);
        writer.i64(camera.view_level);
        writer.f64(camera.zoom);
        writer.tiles(scene_of(tiles.to_vec(), vec![]).tiles(), 2).unwrap();
        writer.bytes
    }

    fn version_three(
        tiles: &[DocumentTile],
        camera: &Camera,
        id: &[u8],
        bookmarks: &[DocumentBookmark],
    ) -> Vec<u8> {
        let mut writer = Writer { bytes: version_two(tiles, camera, id) };
        writer.bytes[4..6].copy_from_slice(&3_u16.to_le_bytes());
        writer.u32(bookmarks.len() as u32);
        for bookmark in bookmarks {
            let name_bytes = bookmark.name.as_bytes();
            writer.u32(name_bytes.len() as u32);
            writer.bytes.extend_from_slice(name_bytes);
            writer.pos(&bookmark.pos);
            writer.i64(bookmark.view_level);
            writer.f64(bookmark.zoom);
        }
        writer.bytes
    }

    #[test]
    fn version_one_and_three_open_as_infinite_blank_with_infinite_zoom() {
        let (tiles, camera) = sample();
        let bytes = version_one(&tiles, &camera, &[3_u8; 16]);
        assert_eq!(classify(&bytes), DocumentClass::Readable);
        let parsed = parse(&bytes).unwrap();
        assert_eq!(parsed.canvas_id, [3_u8; 16]);
        assert_eq!(parsed.camera, camera);
        assert!(parsed.bookmarks.is_empty());
        assert_eq!(parsed.meta.space_kind, SpaceKind::Infinite);
        assert!(parsed.meta.infinite_zoom);
        assert_eq!(parsed.meta.default_paper, PaperSpec::default());
        assert_eq!(parsed.tiles[0].strokes.iter().map(|s| s.group).collect::<Vec<_>>(), [0, 1]);
        for (parsed_s, saved) in parsed.tiles[0].strokes.iter().zip(&tiles[0].strokes) {
            assert_eq!(parsed_s.style, StrokeStyle::DEFAULT_PEN);
            assert_eq!(parsed_s.offset, saved.offset);
            assert_eq!(&*parsed_s.points, &*saved.points);
        }

        let v3_bookmarks = vec![DocumentBookmark {
            page_id: 0,
            name: "Origin".to_string(),
            pos: CanvasPos::default(),
            view_level: 0,
            zoom: 1.0,
        }];
        let v3_bytes = version_three(&tiles, &camera, &[3_u8; 16], &v3_bookmarks);
        let parsed_v3 = parse(&v3_bytes).unwrap();
        assert_eq!(parsed_v3.meta.space_kind, SpaceKind::Infinite);
        assert!(parsed_v3.meta.infinite_zoom);
        assert_eq!(parsed_v3.bookmarks, v3_bookmarks);

        let resaved = save(
            &parsed.tiles,
            &parsed.camera,
            &parsed.canvas_id,
            &parsed.bookmarks,
            &parsed.meta,
        )
        .unwrap();
        assert_eq!(u16::from_le_bytes([resaved[4], resaved[5]]), FORMAT_WITHOUT_PDF);
    }

    #[test]
    fn unknown_brushes_and_newer_versions_are_refused() {
        let (tiles, camera) = sample();
        let meta = DocumentMeta::infinite_default();
        let mut prefix = Writer { bytes: Vec::new() };
        prefix.pos(&camera.pos);
        prefix.i64(camera.view_level);
        prefix.f64(camera.zoom);
        prefix.u32(tiles.len() as u32);
        prefix.pos(&tiles[0].origin);
        prefix.u32(tiles[0].strokes.len() as u32);
        let brush = 4 + 2 + ID_BYTES + prefix.bytes.len();
        let bytes = save(&tiles, &camera, &[1_u8; 16], &[], &meta).unwrap();
        assert_eq!(bytes[brush], 0, "the first stroke starts with the pen brush");
        let mut unknown = bytes.clone();
        unknown[brush] = 2;
        assert_eq!(parse(&unknown).unwrap_err(), "brush 2 is unknown");
        assert_eq!(classify(&unknown), DocumentClass::Corrupt);
        let mut newer = bytes.clone();
        newer[4] = (FORMAT_VERSION + 1) as u8;
        assert_eq!(classify(&newer), DocumentClass::NewerVersion);
        assert!(parse(&newer).unwrap_err().contains("newer"));
    }

    #[test]
    fn every_truncation_is_rejected_without_panicking() {
        let (camera, bookmarks, meta) = v4_pages_sample();
        let bytes = save(&[], &camera, &[1_u8; 16], &bookmarks, &meta).unwrap();
        for end in 0..bytes.len() {
            assert!(!parse(&bytes[..end]).unwrap_err().is_empty(), "prefix {end}");
        }
        let mut trailing = bytes.clone();
        trailing.push(0);
        assert!(parse(&trailing).is_err());
    }

    #[test]
    fn rejects_broken_headers_and_values() {
        let (tiles, camera) = sample();
        let id = [1_u8; 16];
        let meta = DocumentMeta::infinite_default();
        let bytes = save(&tiles, &camera, &id, &[], &meta).unwrap();
        let mut broken = bytes.clone();
        broken[0] = b'X';
        assert_eq!(parse(&broken).unwrap_err(), "this file is not a Canvelis canvas");
        for version in [0_u8, (FORMAT_VERSION + 1) as u8] {
            let mut broken = bytes.clone();
            broken[4] = version;
            broken[5] = 0;
            assert!(parse(&broken).is_err(), "version {version}");
        }
        assert_eq!(parse(&broken[..2]).unwrap_err(), "the file ends early");

        let mut writer = Writer { bytes: Vec::new() };
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(FORMAT_VERSION);
        writer.bytes.extend_from_slice(&id);
        writer.pos(&CanvasPos::default());
        writer.i64(0);
        writer.f64(0.0);
        let zero_zoom = writer.bytes.clone();
        writer.bytes.clear();
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(FORMAT_VERSION);
        writer.bytes.extend_from_slice(&id);
        writer.pos(&CanvasPos::default());
        writer.i64(0);
        writer.f64(f64::NAN);
        let nan_zoom = writer.bytes.clone();

        writer.bytes.clear();
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(FORMAT_WITHOUT_ORDER);
        writer.bytes.extend_from_slice(&id);
        writer.pos(&CanvasPos::default());
        writer.i64(0);
        writer.f64(1.0);
        writer.u32(1);
        writer.pos(&CanvasPos::default());
        writer.u32(1);
        writer.u8(0);
        writer.u32(StrokeStyle::DEFAULT_PEN.color);
        writer.u32(0);
        writer.f32(0.0);
        writer.f32(0.0);
        writer.u32(0);
        let empty_stroke = writer.bytes.clone();
        let mut nan_point = empty_stroke.clone();
        nan_point.pop();
        nan_point.extend_from_slice(&1_u32.to_le_bytes());
        nan_point.extend_from_slice(&f32::NAN.to_le_bytes());
        nan_point.extend_from_slice(&0.0_f32.to_le_bytes());
        nan_point.extend_from_slice(&0.0_f32.to_le_bytes());
        let mut negative_width = empty_stroke.clone();
        negative_width.pop();
        negative_width.extend_from_slice(&1_u32.to_le_bytes());
        negative_width.extend_from_slice(&0.0_f32.to_le_bytes());
        negative_width.extend_from_slice(&0.0_f32.to_le_bytes());
        negative_width.extend_from_slice(&(-1.0_f32).to_le_bytes());
        let mut huge_count = empty_stroke.clone();
        huge_count.pop();
        huge_count.extend_from_slice(&u32::MAX.to_le_bytes());
        let mut huge_cell = empty_stroke.clone();
        huge_cell.splice(22..26, (MAX_CELL_BYTES as u32 + 1).to_le_bytes());

        for (name, bytes) in [
            ("zero zoom", &zero_zoom[..]),
            ("nan zoom", &nan_zoom[..]),
            ("empty stroke", &empty_stroke[..]),
            ("nan point", &nan_point[..]),
            ("negative width", &negative_width[..]),
            ("huge point count", &huge_count[..]),
            ("huge cell", &huge_cell[..]),
        ] {
            assert!(!parse(bytes).unwrap_err().is_empty(), "{name}");
        }

        let mut deep = empty_stroke.clone();
        deep.splice(22..30, 4097_i64.to_le_bytes());
        assert!(!parse(&deep).unwrap_err().is_empty(), "level out of range");
        assert_eq!(
            save(&tiles, &camera, &[0_u8; 15], &[], &meta).unwrap_err(),
            "the canvas id is 15 bytes, not 16"
        );
    }

    #[test]
    fn rejects_i64_min_levels_and_out_of_range_zoom_without_panicking() {
        let mut cam_pos_min = Writer { bytes: Vec::new() };
        cam_pos_min.bytes.extend_from_slice(&MAGIC);
        cam_pos_min.u16(FORMAT_VERSION);
        cam_pos_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
        cam_pos_min.i64(i64::MIN);
        cam_pos_min.bigint(&0.into());
        cam_pos_min.bigint(&0.into());
        cam_pos_min.f32(0.0);
        cam_pos_min.f32(0.0);
        cam_pos_min.i64(0);
        cam_pos_min.f64(1.0);
        cam_pos_min.u32(0);
        cam_pos_min.u32(0);
        assert!(parse(&cam_pos_min.bytes).is_err());

        let mut view_level_min = Writer { bytes: Vec::new() };
        view_level_min.bytes.extend_from_slice(&MAGIC);
        view_level_min.u16(FORMAT_VERSION);
        view_level_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
        view_level_min.pos(&CanvasPos::default());
        view_level_min.i64(i64::MIN);
        view_level_min.f64(1.0);
        view_level_min.u32(0);
        view_level_min.u32(0);
        assert!(parse(&view_level_min.bytes).is_err());

        let mut tile_level_min = Writer { bytes: Vec::new() };
        tile_level_min.bytes.extend_from_slice(&MAGIC);
        tile_level_min.u16(FORMAT_WITHOUT_ORDER);
        tile_level_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
        tile_level_min.pos(&CanvasPos::default());
        tile_level_min.i64(0);
        tile_level_min.f64(1.0);
        tile_level_min.u32(1);
        tile_level_min.i64(i64::MIN);
        tile_level_min.bigint(&0.into());
        tile_level_min.bigint(&0.into());
        tile_level_min.f32(0.0);
        tile_level_min.f32(0.0);
        tile_level_min.u32(0);
        tile_level_min.u32(0);
        assert!(parse(&tile_level_min.bytes).is_err());

        let (tiles, _) = sample();
        let meta = DocumentMeta::infinite_default();
        for bad_zoom in [
            0.0,
            -1.0,
            0.5,
            f64::MIN_POSITIVE,
            1e-300,
            LEVEL_SCALE,
            1e300,
            f64::MAX,
            f64::INFINITY,
            f64::NAN,
        ] {
            let bad_cam = Camera { zoom: bad_zoom, ..Camera::default() };
            let bytes = save(&tiles, &bad_cam, &[1_u8; ID_BYTES], &[], &meta).unwrap();
            assert!(parse(&bytes).is_err(), "zoom {bad_zoom} should be rejected");
        }

        for good_zoom in [1.0, LEVEL_SCALE - 1.0] {
            let good_cam = Camera { zoom: good_zoom, ..Camera::default() };
            let bytes = save(&tiles, &good_cam, &[1_u8; ID_BYTES], &[], &meta).unwrap();
            assert!(parse(&bytes).is_ok(), "zoom {good_zoom} should be accepted");
        }
    }

    #[test]
    fn replace_canvas_id_updates_readable_v1_v2_v3_v4_and_preserves_bookmarks() {
        let (tiles, camera) = sample();
        let old_id = [1_u8; ID_BYTES];
        let new_id = [42_u8; ID_BYTES];
        let bookmarks = vec![
            DocumentBookmark {
                page_id: 0,
                name: "Formulas".to_string(),
                pos: CanvasPos::default().shifted([24.5, -18.25]),
                view_level: 1,
                zoom: 4.5,
            },
            DocumentBookmark {
                page_id: 0,
                name: "Summary".to_string(),
                pos: CanvasPos::default(),
                view_level: 0,
                zoom: 1.0,
            },
        ];

        let v3_bytes = version_three(&tiles, &camera, &old_id, &bookmarks);
        let reid_v3 = replace_canvas_id(&v3_bytes, &new_id).unwrap();
        assert_ne!(reid_v3, v3_bytes);
        let parsed_v3 = parse(&reid_v3).unwrap();
        assert_eq!(parsed_v3.canvas_id, new_id);
        assert_eq!(parsed_v3.tiles.len(), 1);
        assert_eq!(parsed_v3.bookmarks, bookmarks);
        assert_eq!(parse(&v3_bytes).unwrap().canvas_id, old_id);

        let v2_bytes = version_two(&tiles, &camera, &old_id);
        let reid_v2 = replace_canvas_id(&v2_bytes, &new_id).unwrap();
        let parsed_v2 = parse(&reid_v2).unwrap();
        assert_eq!(parsed_v2.canvas_id, new_id);
        assert_eq!(parsed_v2.tiles.len(), 1);
        assert!(parsed_v2.bookmarks.is_empty());

        let v1_bytes = version_one(&tiles, &camera, &old_id);
        let reid_v1 = replace_canvas_id(&v1_bytes, &new_id).unwrap();
        assert_eq!(parse(&reid_v1).unwrap().canvas_id, new_id);

        let (v4_cam, v4_bm, v4_meta) = v4_pages_sample();
        let v4_bytes = save(&[], &v4_cam, &old_id, &v4_bm, &v4_meta).unwrap();
        let reid_v4 = replace_canvas_id(&v4_bytes, &new_id).unwrap();
        let parsed_v4 = parse(&reid_v4).unwrap();
        assert_eq!(parsed_v4.canvas_id, new_id);
        assert_eq!(parsed_v4.bookmarks, v4_bm);
        assert_eq!(parsed_v4.meta.pages.len(), 2);

        assert!(replace_canvas_id(b"corrupt", &new_id).is_none());
        let mut newer = v4_bytes.clone();
        newer[4..6].copy_from_slice(&(FORMAT_VERSION + 1).to_le_bytes());
        assert!(replace_canvas_id(&newer, &new_id).is_none());
        assert!(replace_canvas_id(&v4_bytes, &[7_u8; 15]).is_none());
    }

    #[test]
    fn v3_bookmarks_truncation_and_malformed_bounds_are_rejected() {
        let (tiles, camera) = sample();
        let meta = DocumentMeta::infinite_default();
        let bookmark = DocumentBookmark {
            page_id: 0,
            name: "Intro".to_string(),
            pos: CanvasPos::default().shifted([5.0, -7.5]),
            view_level: 0,
            zoom: 2.5,
        };
        let valid = save(&tiles, &camera, &[5_u8; ID_BYTES], std::slice::from_ref(&bookmark), &meta).unwrap();
        for end in 0..valid.len() {
            assert!(parse(&valid[..end]).is_err(), "truncated at {end}");
        }

        let too_long_name = "a".repeat(MAX_BOOKMARK_NAME_BYTES + 1);
        assert!(save(
            &tiles,
            &camera,
            &[5_u8; ID_BYTES],
            &[DocumentBookmark { name: too_long_name, ..bookmark.clone() }],
            &meta,
        )
        .is_err());

        let mut writer = Writer {
            bytes: version_two(&tiles, &camera, &[5_u8; ID_BYTES]),
        };
        writer.bytes[4..6].copy_from_slice(&3_u16.to_le_bytes());
        writer.u32(1);
        writer.u32(2);
        writer.bytes.extend_from_slice(&[0xFF, 0xFE]);
        writer.pos(&bookmark.pos);
        writer.i64(0);
        writer.f64(1.0);
        assert!(parse(&writer.bytes).is_err());

        let mut bad_zoom = Writer {
            bytes: version_two(&tiles, &camera, &[5_u8; ID_BYTES]),
        };
        bad_zoom.bytes[4..6].copy_from_slice(&3_u16.to_le_bytes());
        bad_zoom.u32(1);
        bad_zoom.u32(1);
        bad_zoom.bytes.push(b'A');
        bad_zoom.pos(&bookmark.pos);
        bad_zoom.i64(0);
        bad_zoom.f64(0.5);
        assert!(parse(&bad_zoom.bytes).is_err());
    }

    #[test]
    fn parsing_equal_images_shares_bytes_and_preserves_both_ids() {
        let (camera, bookmarks, mut meta) = v4_pages_sample();
        meta.assets[1] = ImageAsset { id: 2, ..meta.assets[0].clone() };
        let saved = save(&[], &camera, &[8; ID_BYTES], &bookmarks, &meta).unwrap();
        let assets = parse(&saved).unwrap().meta.assets;
        assert_eq!(assets, meta.assets);
        assert!(Arc::ptr_eq(&assets[0].bytes, &assets[1].bytes));
    }

    #[test]
    fn v4_rejects_malicious_assets_dimensions_and_dangling_references() {
        let (camera, bookmarks, base_meta) = v4_pages_sample();
        let id = [8_u8; 16];

        let mut bad_png = base_meta.clone();
        bad_png.assets[0].bytes = Arc::from(&b"not-a-png"[..]);
        assert!(save(&[], &camera, &id, &bookmarks, &bad_png).is_err());

        let mut oversized = base_meta.clone();
        let mut bytes = tiny_png();
        bytes.resize(MAX_IMAGE_ASSET_BYTES + 1, 0);
        oversized.assets[0].bytes = bytes.into();
        assert!(save(&[], &camera, &id, &bookmarks, &oversized).is_err());

        let mut too_many_assets = base_meta.clone();
        too_many_assets.assets = (1..=(MAX_IMAGE_ASSETS as u32 + 1))
            .map(|aid| sample_asset(aid, ImageMime::Png, 10, 10, tiny_png()))
            .collect();
        assert!(save(&[], &camera, &id, &bookmarks, &too_many_assets).is_err());

        let mut total_overflow = base_meta.clone();
        let mut four_mb = tiny_png();
        four_mb.resize(MAX_IMAGE_ASSET_BYTES, 0);
        let large = sample_asset(1, ImageMime::Png, 100, 100, four_mb);
        total_overflow.assets = (1..=9_u32)
            .map(|id| ImageAsset { id, ..large.clone() })
            .collect();
        assert!(save(&[], &camera, &id, &bookmarks, &total_overflow).is_err());

        let mut dangling_cover = base_meta.clone();
        dangling_cover.cover = CoverKind::Image { asset_id: 999 };
        assert!(save(&[], &camera, &id, &bookmarks, &dangling_cover).is_err());

        let mut img_on_infinite = DocumentMeta::infinite_default();
        img_on_infinite.default_paper.pattern = PaperPattern::CustomImage;
        img_on_infinite.default_paper.image_asset_id = Some(1);
        img_on_infinite.assets = vec![sample_asset(1, ImageMime::Png, 10, 10, tiny_png())];
        assert!(save(&[], &camera, &id, &[], &img_on_infinite).is_err());

        for bad_w in [49.9, 2000.1, f64::NAN, f64::INFINITY] {
            let mut bad_dim = base_meta.clone();
            bad_dim.page_width_mm = bad_w;
            assert!(save(&[], &camera, &id, &bookmarks, &bad_dim).is_err());
        }

        let mut dup_page_id = base_meta.clone();
        dup_page_id.pages[1].id = dup_page_id.pages[0].id;
        assert!(save(&[], &camera, &id, &bookmarks, &dup_page_id).is_err());

        let mut zero_pages = base_meta.clone();
        zero_pages.pages.clear();
        assert!(save(&[], &camera, &id, &bookmarks, &zero_pages).is_err());
    }

    #[test]
    fn v5_accepts_only_valid_optional_zoom_limits() {
        let (tiles, camera) = sample();
        let mut bytes = save(&tiles, &camera, &[7; ID_BYTES], &[], &DocumentMeta::infinite_default()).unwrap();
        let limits = |min: f64, max: f64| [min.to_le_bytes(), max.to_le_bytes()].concat();
        let mut newer = bytes.clone();
        newer.extend(limits(0.5, 8.0));
        assert!(parse(&newer).is_err());

        bytes.truncate(bytes.len() - 8);
        bytes[4] = 5;
        let end = bytes.len();
        assert_eq!(parse(&bytes).unwrap().tiles[0].strokes.len(), 2);
        for (min, max) in [(0.1, 16.0), (0.5, 8.0)] {
            bytes.truncate(end);
            bytes.extend(limits(min, max));
            let parsed = parse(&bytes).unwrap();
            assert_eq!(parsed.tiles[0].strokes[1].points, tiles[0].strokes[1].points);
        }
        assert!(parse(&bytes[..end + 8]).is_err());
        bytes.push(0);
        assert!(parse(&bytes).is_err());
        for (min, max) in [(0.0, 0.0), (0.1, 17.0), (2.0, 1.0), (f64::NAN, 1.0), (1.0, 1.0000001)] {
            bytes.truncate(end);
            bytes.extend(limits(min, max));
            assert!(parse(&bytes).is_err());
        }
    }

    #[test]
    fn v5_drawn_zoom_and_v4_backwards_compatibility() {
        let (mut tiles, camera) = sample();
        tiles[0].strokes[0].drawn_zoom = 1.0;
        tiles[0].strokes[1].drawn_zoom = 2.0;
        let mut meta = DocumentMeta::infinite_default();
        meta.infinite_zoom = false;
        let id = [19_u8; ID_BYTES];

        let bytes = save(&tiles, &camera, &id, &[], &meta).unwrap();
        let parsed = parse(&bytes).unwrap();
        assert_eq!(parsed.tiles[0].strokes[0].drawn_zoom, 1.0);
        assert_eq!(parsed.tiles[0].strokes[1].drawn_zoom, 2.0);

        let mut v4_writer = Writer { bytes: Vec::new() };
        v4_writer.bytes.extend_from_slice(&MAGIC);
        v4_writer.u16(4);
        v4_writer.bytes.extend_from_slice(&id);
        v4_writer.pos(&camera.pos);
        v4_writer.i64(camera.view_level);
        v4_writer.f64(camera.zoom);
        v4_writer.tiles(scene_of(tiles.clone(), vec![]).tiles(), 4).unwrap();
        v4_writer.u32(0);
        v4_writer.u8(0);
        v4_writer.bool(false);
        v4_writer.paper(&meta.default_paper);
        v4_writer.u32(0);
        let parsed_v4 = parse(&v4_writer.bytes).unwrap();
        assert_eq!(parsed_v4.tiles[0].strokes[0].drawn_zoom, 0.0);
    }

    fn pinned(id: u32, asset_id: u32, level: i64) -> Embed {
        let origin = CanvasPos { level, ..CanvasPos::default() }.shifted([-23.5, 17.25]);
        Embed {
            id, name: format!("Image {id}"), content: EmbedContent::Image { asset_id },
            place: EmbedPlace::Pinned { origin, size: [3.125, 9.5], window: 340.0 },
            order: OrderKey::default(), damaged: false,
        }
    }

    fn encoded(meta: &DocumentMeta) -> Result<Vec<u8>, String> {
        save(&[], &Camera::default(), &[4; ID_BYTES], &[], meta)
    }

    #[test]
    fn format_six_preserves_places_order_and_missing_images() {
        for mut meta in [DocumentMeta::infinite_default(), v4_pages_sample().2] {
            meta.assets.push(sample_asset(3, ImageMime::Png, 10, 10, tiny_png()));
            meta.assets.push(sample_asset(4, ImageMime::Jpeg, 10, 10, tiny_jpeg()));
            let list = if meta.pages.is_empty() { &mut meta.embeds } else { &mut meta.pages[1].embeds };
            list.extend([pinned(1, 3, 0), pinned(2, 3, 4), pinned(3, 3, 21), pinned(4, 99, 0)]);
            list[3].damaged = true;
            for (id, state) in [(5, FloatingState::Open), (6, FloatingState::Minimized), (7, FloatingState::Closed)] {
                let mut e = pinned(id, if id == 7 { 4 } else { 3 }, 0);
                e.place = EmbedPlace::Floating { rect: [-1.25, 4.5, 77.0, 35.0], window: 340.0, state };
                meta.floating_embeds.push(e);
            }
            let bytes = encoded(&meta).unwrap();
            assert_eq!(bytes[4], 6);
            assert_eq!(classify(&bytes), DocumentClass::Readable);
            let copy = replace_canvas_id(&bytes, &[7; ID_BYTES]).unwrap();
            assert_eq!(&copy[22..], &bytes[22..]);
            let loaded = parse(&copy).unwrap().meta;
            assert!(loaded.all_embeds().eq(meta.all_embeds()));
            assert_eq!(loaded.assets, meta.assets);
            assert_eq!(encoded(&loaded).unwrap(), bytes);
        }
    }

    fn pdf(link: PdfLink) -> PdfEmbed {
        let mark = |page, shape| PdfMark { page, color: 0x66F5_C518, shape };
        let marks = vec![
            mark(41, PdfShape::Ink { highlighter: true, width: 0.01, points: Arc::from([[0.125, 0.5], [0.25, 0.625]]) }),
            mark(60, PdfShape::Note { at: [0.9, 0.25], text: "ملاحظة".into() }),
            mark(42, PdfShape::Text {
                kind: PdfTextMark::StrikeOut, lines: Arc::from([[0.125, 0.25, 0.5, 0.3125]]), words: "one line".into(),
            }),
        ];
        PdfEmbed {
            window_size: None, link, pages: vec![PageRange { first: 40, count: 12 }, PageRange { first: 60, count: 1 }],
            view: PdfView { page: 41, down: 0.25, across: 0.125, zoom: 1.5 }, marks: Arc::new(marks), marks_stay: true,
        }
    }

    fn with_pdf(id: u32, pdf: PdfEmbed) -> Embed {
        let mut embed = Embed { content: EmbedContent::Pdf(Arc::new(pdf)), ..pinned(id, 1, 0) };
        if let EmbedPlace::Pinned { window, .. } = &mut embed.place { *window = 612.5; }
        embed
    }

    #[test]
    fn full_length_alone_needs_format_15_and_both_sizes_are_checked() {
        let mut meta = DocumentMeta::infinite_default();
        let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
        meta.embeds.push(with_pdf(1, book.clone()));
        let old = encoded(&meta).unwrap();
        assert_eq!(old[4], 10);
        assert_eq!(encoded(&parse(&old).unwrap().meta).unwrap(), old);
        book.window_size = Some([612.5, 400.25]);
        meta.embeds.push(with_pdf(2, book));
        let long = &mut meta.embeds[1];
        long.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [612.5, 371000.75], window: 612.5 };
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 15);
        assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
        for value in [371000.75_f64, 400.25] {
            let at = bytes.windows(8).position(|b| b == value.to_le_bytes()).unwrap();
            for bad in [0.0_f64, -1.0, f64::INFINITY, f64::NAN, 1e20] {
                let mut broken = bytes.clone();
                broken[at..at + 8].copy_from_slice(&bad.to_le_bytes());
                assert!(parse(&broken).is_err());
            }
        }
        meta.embeds[0].place = meta.embeds[1].place.clone();
        assert!(encoded(&meta).is_err());
    }

    #[test]
    fn ordered_pdfs_only_extend_the_height_limit_for_the_column() {
        let mut meta = DocumentMeta::infinite_default();
        let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
        let mut item = with_pdf(1, book.clone());
        item.order = key(&[0x81]);
        item.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [540.0, 16384.0], window: 540.0 };
        meta.embeds.push(item);
        let old = encoded(&meta).unwrap();
        assert_eq!(old[4], 14);
        book.window_size = Some([540.0, 16384.0]);
        meta.embeds[0].content = EmbedContent::Pdf(Arc::new(book));
        for (width, height, valid) in [(540.0, 1e8, true), (540.0, 1e8 + 1.0, false), (16385.0, 371000.0, false)] {
            meta.embeds[0].place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [width, height], window: width };
            let bytes = encoded(&meta);
            assert_eq!(bytes.is_ok(), valid);
            if let Ok(bytes) = bytes {
                assert_eq!(bytes[4], 15);
                assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
            }
        }
        assert_eq!(encoded(&parse(&old).unwrap().meta).unwrap(), old);
    }

    #[test]
    fn pdfs_keep_their_links_pages_view_marks_and_window() {
        for mut meta in [DocumentMeta::infinite_default(), v4_pages_sample().2] {
            let without = encoded(&meta).unwrap();
            assert_eq!(without[4], 6);
            let list = if meta.pages.is_empty() { &mut meta.embeds } else { &mut meta.pages[1].embeds };
            list.extend([with_pdf(1, pdf(PdfLink::Copy { file_name: "كتاب 1a2b.pdf".into() })), pinned(2, 99, 0)]);
            list[1].damaged = true;
            let mut floating = with_pdf(3, pdf(PdfLink::Original { path: "/home/me/book.pdf".into() }));
            floating.place = EmbedPlace::Floating { rect: [1.0, 2.0, 300.0, 400.0], window: 300.0, state: FloatingState::Open };
            meta.floating_embeds.push(floating);
            let bytes = encoded(&meta).unwrap();
            assert_eq!(bytes[4], 10);
            let loaded = parse(&bytes).unwrap().meta;
            assert!(loaded.all_embeds().eq(meta.all_embeds()));
            assert_eq!(encoded(&loaded).unwrap(), bytes);
            for end in without.len()..bytes.len() {
                assert!(parse(&bytes[..end]).is_err(), "prefix {end}");
            }
            let mut older = bytes;
            let width = older.windows(8).position(|w| w == 612.5_f64.to_le_bytes()).unwrap();
            older.drain(width..width + 8);
            let mut first = with_pdf(1, pdf(PdfLink::Copy { file_name: "كتاب 1a2b.pdf".into() }));
            if let EmbedPlace::Pinned { window, .. } = &mut first.place { *window = 540.0; }
            for version in [7, 9] {
                older[4] = version;
                assert_eq!(parse(&older).unwrap().meta.all_embeds().find(|e| e.id == 1), Some(&first));
            }
            older[4] = 6;
            assert_eq!(classify(&older), DocumentClass::Corrupt);
        }
        let mut floating = with_pdf(3, pdf(PdfLink::Original { path: "/home/me/book.pdf".into() }));
        floating.place = EmbedPlace::Floating { rect: [1.0, 2.0, 300.0, 400.0], window: 300.0, state: FloatingState::Open };
        let mut meta = DocumentMeta::infinite_default();
        meta.floating_embeds.push(floating);
        assert_eq!(encoded(&meta).unwrap()[4], 7, "an older app can still open a floating PDF");
    }

    #[test]
    fn a_website_keeps_a_picture_and_its_page_width_only_while_it_is_pinned() {
        let mut meta = DocumentMeta::infinite_default();
        let web = |address: &str| Embed {
            content: EmbedContent::Web { address: address.into(), picture: None },
            place: EmbedPlace::Floating { rect: [1.0, 2.0, 300.0, 400.0], window: 300.0, state: FloatingState::Closed }, ..pinned(4, 1, 0)
        };
        meta.floating_embeds.push(web("https://مثال.example/a?b=1"));
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 9);
        let loaded = parse(&bytes).unwrap().meta;
        assert_eq!(loaded.floating_embeds, meta.floating_embeds);
        assert_eq!(encoded(&loaded).unwrap(), bytes);
        let mut older = bytes.clone();
        older[4] = 7;
        assert_eq!(classify(&older), DocumentClass::Corrupt);
        let shown = |picture, window| Embed {
            content: EmbedContent::Web { address: "https://a.example/".into(), picture },
            place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [280.0, 310.0], window }, ..pinned(5, 1, 0)
        };
        meta.embeds.push(shown(Some(1), 560.0));
        let bytes_with_picture = encoded(&meta).unwrap();
        assert_eq!(parse(&bytes_with_picture).unwrap().meta.embeds, [Embed { damaged: true, ..shown(Some(1), 560.0) }]);
        let width = bytes_with_picture.windows(8).position(|w| w == 560.0_f64.to_le_bytes()).unwrap();
        let mut eight = bytes_with_picture;
        eight.drain(width..width + 8);
        eight[4] = 8;
        assert_eq!(parse(&eight).unwrap().meta.embeds, [Embed { damaged: true, ..shown(Some(1), 280.0) }]);
        for size in [[60000.0, 90000.0], [0.5, 0.3]] {
            let mut far = meta.clone();
            far.embeds[0].place = EmbedPlace::Pinned { origin: CanvasPos::default(), size, window: 777.0 };
            let mut eight = encoded(&far).unwrap();
            let width = eight.windows(8).position(|w| w == 777.0_f64.to_le_bytes()).unwrap();
            eight.drain(width..width + 8);
            eight[4] = 8;
            let opened = parse(&eight).unwrap().meta;
            assert_eq!(parse(&encoded(&opened).unwrap()).unwrap().meta.embeds, opened.embeds, "{size:?}");
        }
        for (picture, window) in [(None, 560.0), (Some(0), 560.0), (Some(1), 0.0), (Some(1), f64::NAN), (Some(1), 1e9)] {
            meta.embeds[0] = shown(picture, window);
            assert!(encoded(&meta).is_err());
        }
        meta.embeds.clear();
        let mut other = bytes;
        let scheme = other.windows(8).position(|w| w == b"https://").unwrap();
        other[scheme..scheme + 8].copy_from_slice(b"file:///");
        assert!(parse(&other).is_err());
        meta.floating_embeds[0] = web("file:///etc/passwd");
        assert!(encoded(&meta).is_err());
    }

    #[test]
    fn only_a_scaled_floating_window_needs_format_eleven_and_it_keeps_its_page_width() {
        let web = |width: f64| Embed {
            content: EmbedContent::Web { address: "https://a.example/".into(), picture: None },
            place: EmbedPlace::Floating { rect: [1.0, 2.0, 336.0, 372.0], window: width, state: FloatingState::Minimized }, ..pinned(4, 1, 0)
        };
        let book = |width: f64| Embed {
            content: EmbedContent::Pdf(Arc::new(pdf(PdfLink::Copy { file_name: "a.pdf".into() }))), id: 5, ..web(width)
        };
        let mut meta = DocumentMeta::infinite_default();
        meta.floating_embeds = vec![book(336.0)];
        assert_eq!(encoded(&meta).unwrap()[4], 7);
        meta.floating_embeds.push(web(336.0));
        let unscaled = encoded(&meta).unwrap();
        assert_eq!(unscaled[4], 9);
        assert_eq!(parse(&unscaled).unwrap().meta.floating_embeds, meta.floating_embeds);
        meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
        let mut picture = pinned(6, 1, 0);
        picture.place = EmbedPlace::Floating { rect: [1.0, 2.0, 30.0, 40.0], window: 340.0, state: FloatingState::Open };
        for scaled in [web(560.0), book(560.0), web(210.0)] {
            meta.floating_embeds = vec![book(336.0), picture.clone(), scaled];
            meta.floating_embeds[0].id = 7;
            let bytes = encoded(&meta).unwrap();
            assert_eq!(bytes[4], 11);
            let loaded = parse(&bytes).unwrap().meta;
            assert_eq!(loaded.floating_embeds, meta.floating_embeds);
            assert_eq!(encoded(&loaded).unwrap(), bytes);
            for end in unscaled.len() - 300..bytes.len() {
                assert!(parse(&bytes[..end]).is_err(), "prefix {end}");
            }
        }
        meta.floating_embeds = vec![web(560.0)];
        let bytes = encoded(&meta).unwrap();
        let width = bytes.windows(8).position(|w| w == 560.0_f64.to_le_bytes()).unwrap();
        for bad in [0.0, -560.0, 0.5, 1e9, f64::NAN, f64::INFINITY] {
            let mut damaged = bytes.clone();
            damaged[width..width + 8].copy_from_slice(&bad.to_le_bytes());
            assert_eq!(classify(&damaged), DocumentClass::Corrupt, "{bad}");
            meta.floating_embeds = vec![web(bad)];
            assert!(encoded(&meta).is_err(), "{bad}");
        }
    }

    #[test]
    fn an_image_keeps_its_page_width_and_an_older_one_opens_with_a_width_that_suits_its_size() {
        let image = |id, size: [f64; 2], window| Embed {
            damaged: true, place: EmbedPlace::Pinned { origin: CanvasPos::default(), size, window }, ..pinned(id, 9, 0)
        };
        let floating = |id, side: f64, window| Embed {
            place: EmbedPlace::Floating { rect: [1.0, 2.0, side, side], window, state: FloatingState::Open }, ..image(id, [1.0; 2], 0.0)
        };
        let mut meta = DocumentMeta::infinite_default();
        meta.embeds = vec![image(1, [64.0, 48.0], 340.0), image(2, [810.0, 540.0], 810.0), image(3, [7200.0, 4800.0], 1024.0), image(4, [0.01, 900.0], 340.0)];
        meta.floating_embeds = vec![floating(5, 96.0, 340.0), floating(6, 500.0, 500.0)];
        let six = encoded(&meta).unwrap();
        assert_eq!(six[4], 6, "an older app can still open images that kept the width they started with");
        assert!(parse(&six).unwrap().meta.all_embeds().eq(meta.all_embeds()));

        let scaled = Embed {
            content: EmbedContent::Web { address: "https://a.example/".into(), picture: None }, damaged: false, ..floating(7, 300.0, 560.0)
        };
        let mut eleven = meta.clone();
        eleven.floating_embeds.push(scaled);
        let bytes = encoded(&eleven).unwrap();
        assert_eq!(bytes[4], 11);
        assert!(parse(&bytes).unwrap().meta.all_embeds().eq(eleven.all_embeds()));

        for changed in [image(1, [64.0, 48.0], 212.5), floating(5, 96.0, 212.5)] {
            let mut resized = meta.clone();
            let place = if changed.id == 1 { &mut resized.embeds[0] } else { &mut resized.floating_embeds[0] };
            *place = changed;
            let bytes = encoded(&resized).unwrap();
            assert_eq!(bytes[4], 12);
            let loaded = parse(&bytes).unwrap().meta;
            assert!(loaded.all_embeds().eq(resized.all_embeds()));
            assert_eq!(encoded(&loaded).unwrap(), bytes);
            let width = bytes.windows(8).position(|w| w == 212.5_f64.to_le_bytes()).unwrap();
            for bad in [0.0, -1.0, f64::NAN, f64::INFINITY] {
                let mut damaged = bytes.clone();
                damaged[width..width + 8].copy_from_slice(&bad.to_le_bytes());
                assert_eq!(classify(&damaged), DocumentClass::Corrupt, "{bad}");
            }
        }
    }

    fn text(id: u32, words: &str) -> Embed {
        Embed {
            id, name: format!("Text {id}"), content: EmbedContent::Text(Arc::new(TextEmbed::new(words.into(), 0xFF1B_2340, 20.0, 400.0))),
            place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [60.5, 35.25], window: 121.0 },
            order: OrderKey::default(), damaged: false,
        }
    }

    #[test]
    fn ordered_pdf_and_text_keep_the_lowest_compatible_format() {
        let mut meta = DocumentMeta::infinite_default();
        let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
        let mut item = with_pdf(1, book.clone());
        item.order = key(&[0x81]);
        meta.embeds = vec![text(2, "Margin"), item];
        for version in [14, 15, 16] {
            if version == 15 {
                book.window_size = Some([612.5, 400.25]);
                meta.embeds[1].content = EmbedContent::Pdf(Arc::new(book.clone()));
                meta.embeds[1].place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [612.5, 371000.75], window: 612.5 };
            }
            if version == 16 {
                let EmbedContent::Text(words) = &mut meta.embeds[0].content else { unreachable!() };
                *words = Arc::new((**words).clone().with_background(Some(0xFFFF_FFFF)));
            }
            let mut bytes = encoded(&meta).unwrap();
            assert_eq!(bytes[4], version);
            assert_eq!(classify(&bytes), DocumentClass::Readable);
            let reopened = parse(&bytes).unwrap().meta;
            assert_eq!(reopened.embeds, meta.embeds);
            assert_eq!(encoded(&reopened).unwrap(), bytes);
            bytes[4..6].copy_from_slice(&u16::MAX.to_le_bytes());
            assert_eq!(classify(&bytes), DocumentClass::NewerVersion);
            assert!(parse(&bytes).err().unwrap().contains("newer than this app"));
        }
    }

    #[test]
    fn visual_versions_round_trip_with_full_length_and_floating_text() {
        let mut meta = DocumentMeta::infinite_default();
        let mut book = pdf(PdfLink::Copy { file_name: "book.pdf".into() });
        book.window_size = Some([612.5, 400.25]);
        let mut column = with_pdf(1, book);
        column.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [612.5, 371000.75], window: 612.5 };
        meta.embeds.push(column);
        let mut words = text(2, "Floating");
        words.place = EmbedPlace::Floating { rect: [20.0, 40.0, 200.0, 70.0], window: 100.0, state: FloatingState::Open };
        meta.floating_embeds.push(words);
        let old = encoded(&meta).unwrap();
        assert_eq!(old[4], 16);
        meta.assets.push(sample_asset(1, ImageMime::Png, 1, 1, tiny_png()));
        let versions = Arc::from([Arc::from("<html>"), Arc::from("é".repeat(100_000))]);
        meta.embeds.push(Embed { content: EmbedContent::Visual { versions, shown: 1, picture: Some(1) }, ..pinned(3, 1, 0) });
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 17);
        let reopened = parse(&bytes).unwrap().meta;
        assert_eq!(reopened.embeds, meta.embeds);
        assert_eq!(reopened.floating_embeds, meta.floating_embeds);
        let at = bytes.windows(6).position(|b| b == b"<html>").unwrap();
        for (back, value) in [(10, 0), (10, 6), (9, 2), (1, 255), (0, 255)] {
            let mut broken = bytes.clone();
            broken[at - back] = value;
            assert!(parse(&broken).is_err());
        }
        assert!(parse(&bytes[..at + 2]).is_err());
        meta.embeds.pop();
        meta.assets.clear();
        assert_eq!(encoded(&meta).unwrap(), old);
    }

    #[test]
    fn floating_text_without_background_needs_sixteen() {
        let mut meta = DocumentMeta::infinite_default();
        let mut words = text(1, "Floating");
        words.place = EmbedPlace::Floating { rect: [20.0, 40.0, 200.0, 70.0], window: 100.0, state: FloatingState::Open };
        meta.floating_embeds.push(words);
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 16);
        assert_eq!(parse(&bytes).unwrap().meta.floating_embeds, meta.floating_embeds);
    }

    #[test]
    fn text_background_uses_sixteen_only_when_needed() {
        let mut meta = DocumentMeta::infinite_default();
        meta.embeds = vec![text(1, "one"), text(2, "two")];
        let old = encoded(&meta).unwrap();
        assert_eq!(old[4], 13);
        assert_eq!(encoded(&parse(&old).unwrap().meta).unwrap(), old);
        let EmbedContent::Text(words) = &mut meta.embeds[0].content else { unreachable!() };
        *words = Arc::new((**words).clone().with_background(Some(0xFFFF_FFFF)));
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 16);
        assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
        meta.embeds[0] = text(1, "one");
        assert_eq!(encoded(&meta).unwrap(), old);
    }

    #[test]
    fn only_a_canvas_with_text_needs_the_new_format_and_it_keeps_the_text_exactly() {
        let mut meta = DocumentMeta::infinite_default();
        meta.assets.push(sample_asset(1, ImageMime::Png, 1, 1, tiny_png()));
        let mut wide = pinned(1, 1, 0);
        let EmbedPlace::Pinned { window, .. } = &mut wide.place else { unreachable!() };
        *window = 1000.0;
        meta.embeds = vec![wide];
        assert_eq!(encoded(&meta).unwrap()[4], FORMAT_WITHOUT_TEXT as u8, "a canvas without text still opens in older versions");
        meta.embeds.push(text(2, "# مرحبا\n**bold**"));
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], FORMAT_WITHOUT_ORDER as u8);
        assert_eq!(parse(&bytes).unwrap().meta.embeds, meta.embeds);
    }

    #[test]
    fn damaged_or_oversized_text_never_loses_the_rest_of_the_canvas() {
        let mut meta = DocumentMeta::infinite_default();
        meta.embeds = vec![text(1, "first"), text(2, "MARKER"), text(3, "last")];
        let bytes = encoded(&meta).unwrap();
        let at = bytes.windows(6).position(|w| w == b"MARKER").unwrap();
        let read = |bytes: &[u8]| -> Vec<_> {
            parse(bytes).unwrap().meta.embeds.iter().map(|e| (e.id, e.content.text().unwrap().text.clone())).collect()
        };
        let mut broken = bytes.clone();
        broken[at] = 0xFF;
        assert_eq!(read(&broken), [(1, "first".into()), (2, "\u{FFFD}ARKER".into()), (3, "last".into())]);
        let size = at + 6 + 4;
        let mut broken = bytes.clone();
        broken[size..size + 8].copy_from_slice(&f64::NAN.to_le_bytes());
        assert_eq!(read(&broken), [(1, "first".into()), (3, "last".into())]);
        let mut long = bytes[..at - 4].to_vec();
        long.extend_from_slice(&((MAX_TEXT_BYTES + 3) as u32).to_le_bytes());
        long.extend("é".repeat(MAX_TEXT_BYTES / 2 + 1).bytes().chain(*b"x"));
        long.extend_from_slice(&bytes[at + 6..]);
        let kept = read(&long);
        assert_eq!((kept.len(), kept[1].1.len()), (3, MAX_TEXT_BYTES));
    }

    #[test]
    fn an_older_floating_window_of_any_size_opens_unscaled_and_is_written_back_unchanged() {
        let mut meta = DocumentMeta::infinite_default();
        for (id, side) in [(1, 0.25), (2, 560.0), (3, 90000.0)] {
            meta.floating_embeds.push(Embed {
                content: EmbedContent::Web { address: "https://a.example/".into(), picture: None },
                place: EmbedPlace::Floating { rect: [1.0, 2.0, side, side], window: side, state: FloatingState::Open }, ..pinned(id, 1, 0)
            });
        }
        let bytes = encoded(&meta).unwrap();
        assert_eq!(bytes[4], 9);
        for version in [8, 9, 10] {
            let mut older = bytes.clone();
            older[4] = version;
            let loaded = parse(&older).unwrap().meta;
            assert_eq!(loaded.floating_embeds, meta.floating_embeds);
            assert_eq!(encoded(&loaded).unwrap(), bytes);
        }
    }

    #[test]
    fn a_pdf_that_breaks_its_own_rules_is_refused_on_save_and_open() {
        let mut meta = DocumentMeta::infinite_default();
        meta.embeds.push(with_pdf(1, pdf(PdfLink::Copy { file_name: "a.pdf".into() })));
        let mut bytes = encoded(&meta).unwrap();
        let name = bytes.windows(5).position(|w| w == b"a.pdf").unwrap();
        bytes[name + 1] = b'/';
        assert!(parse(&bytes).is_err());
        meta.embeds[0] = with_pdf(1, pdf(PdfLink::Copy { file_name: "../a.pdf".into() }));
        assert!(encoded(&meta).is_err());
    }

    #[test]
    fn old_formats_have_no_embeds_and_keep_old_asset_limits() {
        let camera = Camera::default();
        let id = [0; ID_BYTES];
        let mut legacy = encoded(&DocumentMeta::infinite_default()).unwrap();
        legacy.truncate(legacy.len() - 8);
        legacy[4] = 4;
        let mut five = legacy.clone();
        five[4] = 5;
        for bytes in [version_one(&[], &camera, &id), version_two(&[], &camera, &id),
            version_three(&[], &camera, &id, &[]), legacy, five.clone()]
        {
            assert_eq!(parse(&bytes).unwrap().meta.all_embeds().count(), 0);
        }
        let offset = five.len() - 4;
        five[offset..].copy_from_slice(&65_u32.to_le_bytes());
        assert!(parse(&five).unwrap_err().contains("too many images"));
        five[4] = (FORMAT_VERSION + 1) as u8;
        assert_eq!(classify(&five), DocumentClass::NewerVersion);
    }

    #[test]
    fn format_six_checks_counts_and_lengths_before_reading_payloads() {
        let mut meta = DocumentMeta::infinite_default();
        let mut bytes = encoded(&meta).unwrap();
        let count = bytes.len() - 12;
        bytes[count..count + 4].copy_from_slice(&265_u32.to_le_bytes());
        assert!(parse(&bytes).unwrap_err().contains("too many images"));
        bytes[count..count + 4].fill(0);
        bytes[count + 4..count + 8].copy_from_slice(&201_u32.to_le_bytes());
        assert!(parse(&bytes).unwrap_err().contains("Too many embeds"));
        meta.assets.push(sample_asset(1, ImageMime::Png, 1, 1, tiny_png()));
        let mut bytes = encoded(&meta).unwrap();
        let length = count + 4 + 13;
        for n in [1024, MAX_EMBED_BYTES as u32 + 1, u32::MAX] {
            bytes[length..length + 4].copy_from_slice(&n.to_le_bytes());
            assert!(parse(&bytes).is_err());
        }
        meta.embeds = (1..=201).map(|id| pinned(id, 1, 0)).collect();
        assert!(encoded(&meta).is_err());
    }

    #[test]
    fn format_six_allows_both_asset_classes_at_capacity() {
        let mut meta = DocumentMeta::infinite_default();
        for id in 1..=264 {
            let mut png = tiny_png();
            png.extend_from_slice(&u32::to_le_bytes(id));
            meta.assets.push(sample_asset(id, ImageMime::Png, 1, 1, png));
            if id > 64 { meta.embeds.push(pinned(id, id, 0)); }
        }
        let mut bytes = encoded(&meta).unwrap();
        assert_eq!(parse(&bytes).unwrap().meta.assets.len(), 264);
        let mut section = Writer { bytes: vec![] };
        section.embeds(&meta.embeds, FORMAT_WITHOUT_PDF, true);
        let start = bytes.len() - section.bytes.len() - 4;
        bytes.truncate(start);
        bytes.extend_from_slice(&[0; 8]);
        assert!(parse(&bytes).is_err());
        meta.embeds.pop();
        assert!(encoded(&meta).is_err());
    }

    fn padded_image(id: u32, len: usize) -> ImageAsset {
        let mut bytes = tiny_png();
        bytes.resize(len, 0);
        sample_asset(id, ImageMime::Png, 1, 1, bytes)
    }

    #[test]
    fn shared_images_must_fit_both_classes() {
        let mut meta = v4_pages_sample().2;
        meta.assets.push(padded_image(3, MAX_IMAGE_ASSET_BYTES + 1));
        meta.pages[0].embeds.push(pinned(1, 3, 0));
        let mut bytes = encoded(&meta).unwrap();
        assert!(parse(&bytes).is_ok());
        meta.cover = CoverKind::Image { asset_id: 3 };
        assert!(encoded(&meta).is_err());
        let mut suffix = Writer { bytes: vec![] };
        suffix.cover(CoverKind::Image { asset_id: 1 });
        suffix.u32(2);
        suffix.u64(meta.pages[0].id);
        let offset = bytes.windows(suffix.bytes.len()).rposition(|w| w == suffix.bytes).unwrap();
        bytes[offset + 1..offset + 5].copy_from_slice(&3_u32.to_le_bytes());
        assert!(parse(&bytes).is_err());
    }

    #[test]
    fn format_six_checks_inclusive_byte_totals_on_save_and_open() {
        let mut meta = DocumentMeta::infinite_default();
        let full = padded_image(1, MAX_IMAGE_ASSET_BYTES);
        meta.assets = (1..=33).map(|id| ImageAsset { id, ..full.clone() }).collect();
        meta.embeds = (9..=33).map(|id| pinned(id, id, 0)).collect();
        let mut bytes = encoded(&meta).unwrap();
        assert!(parse(&bytes).is_ok());
        let count = encoded(&DocumentMeta::infinite_default()).unwrap().len() - 12;
        let last_len = count + 4 + 32 * (17 + MAX_IMAGE_ASSET_BYTES) + 13;
        bytes[last_len..last_len + 4].copy_from_slice(&(MAX_IMAGE_ASSET_BYTES as u32 + 1).to_le_bytes());
        assert!(parse(&bytes).unwrap_err().contains("total embedded image size"));
        let first_len = count + 4 + 13;
        bytes[first_len..first_len + 4].copy_from_slice(&(MAX_IMAGE_ASSET_BYTES as u32 - 1).to_le_bytes());
        bytes.remove(first_len + 3 + MAX_IMAGE_ASSET_BYTES);
        bytes.insert(last_len + 3 + MAX_IMAGE_ASSET_BYTES, 0);
        assert!(parse(&bytes).unwrap_err().contains("Embed images exceed limit"));
        drop(bytes);
        meta.assets[32] = padded_image(33, MAX_IMAGE_ASSET_BYTES + 1);
        meta.assets[0] = padded_image(1, MAX_IMAGE_ASSET_BYTES - 1);
        assert!(encoded(&meta).is_err());
        meta.assets[0] = full;
        meta.assets.truncate(8);
        meta.embeds.clear();
        meta.assets[7] = padded_image(8, MAX_IMAGE_ASSET_BYTES - tiny_png().len() + 1);
        meta.assets.push(sample_asset(9, ImageMime::Png, 1, 1, tiny_png()));
        assert!(encoded(&meta).is_err());
        meta.embeds.push(pinned(1, 9, 0));
        let mut bytes = encoded(&meta).unwrap();
        let mut section = Writer { bytes: vec![] };
        section.embeds(&meta.embeds, FORMAT_WITHOUT_PDF, true);
        bytes.truncate(bytes.len() - section.bytes.len() - 4);
        bytes.extend_from_slice(&[0; 8]);
        assert!(parse(&bytes).unwrap_err().contains("Paper images exceed limit"));
    }

    fn key(bytes: &[u8]) -> OrderKey {
        OrderKey::from_bytes(bytes).unwrap()
    }

    fn make_tile(order: OrderKey, offset_x: f32) -> DocumentTile {
        let mut tiles = sample().0;
        tiles[0].order = order;
        tiles[0].strokes[0].offset[0] = offset_x;
        tiles.remove(0)
    }

    #[test]
    fn format_14_round_trips_keys_on_embeds_tiles_pages_and_floating_and_resaves_identically() {
        let mut meta = DocumentMeta::infinite_default();
        meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
        let mut raised = pinned(1, 1, 0);
        raised.order = key(&[0x81]);
        let mut floating = pinned(2, 1, 0);
        floating.place = EmbedPlace::Floating { rect: [1.0, 2.0, 40.0, 30.0], window: 340.0, state: FloatingState::Open };
        floating.order = key(&[0x82]);
        meta.embeds = vec![raised];
        meta.floating_embeds = vec![floating];
        let tiles = vec![make_tile(OrderKey::default(), 0.0), make_tile(key(&[0x81]), 5.0)];
        let bytes = save(&tiles, &Camera::default(), &[14; ID_BYTES], &[], &meta).unwrap();
        assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 14);
        let parsed = parse(&bytes).unwrap();
        assert_eq!(parsed.tiles.iter().map(|t| t.order.clone()).collect::<Vec<_>>(), [OrderKey::default(), key(&[0x81])]);
        assert_eq!(parsed.meta.embeds[0].order, key(&[0x81]));
        assert_eq!(parsed.meta.floating_embeds[0].order, key(&[0x82]));
        let resaved = save(&parsed.tiles, &parsed.camera, &parsed.canvas_id, &parsed.bookmarks, &parsed.meta).unwrap();
        assert_eq!(resaved, bytes);

        let mut pages_meta = v4_pages_sample().2;
        pages_meta.assets.push(sample_asset(3, ImageMime::Png, 10, 10, tiny_png()));
        let mut page_embed = pinned(1, 3, 0);
        page_embed.order = key(&[0x83]);
        pages_meta.pages[1].embeds = vec![page_embed];
        pages_meta.pages[1].tiles = vec![make_tile(key(&[0x83]), 1.0), make_tile(OrderKey::default(), 2.0)];
        let page_bytes = save(&[], &Camera::default(), &[15; ID_BYTES], &[], &pages_meta).unwrap();
        assert_eq!(u16::from_le_bytes([page_bytes[4], page_bytes[5]]), 14);
        let parsed_pages = parse(&page_bytes).unwrap();
        assert_eq!(parsed_pages.meta.pages[1].embeds[0].order, key(&[0x83]));
        assert_eq!(parsed_pages.meta.pages[1].tiles[0].order, key(&[0x83]));
        assert_eq!(parsed_pages.meta.pages[1].tiles[1].order, OrderKey::default());
        assert_eq!(
            save(&parsed_pages.tiles, &parsed_pages.camera, &parsed_pages.canvas_id, &parsed_pages.bookmarks, &parsed_pages.meta).unwrap(),
            page_bytes,
        );

        let out_of_order_tiles = vec![make_tile(key(&[0x81]), 0.0), make_tile(OrderKey::default(), 3.0)];
        let tile_bytes = save(&out_of_order_tiles, &Camera::default(), &[16; ID_BYTES], &[], &DocumentMeta::infinite_default()).unwrap();
        assert_eq!(u16::from_le_bytes([tile_bytes[4], tile_bytes[5]]), 14);
        let parsed_tiles = parse(&tile_bytes).unwrap();
        assert_eq!(parsed_tiles.tiles[0].order, key(&[0x81]));
        assert_eq!(parsed_tiles.tiles[1].order, OrderKey::default());
        assert_eq!(
            save(&parsed_tiles.tiles, &parsed_tiles.camera, &parsed_tiles.canvas_id, &parsed_tiles.bookmarks, &parsed_tiles.meta).unwrap(),
            tile_bytes,
        );

        let mut below_meta = DocumentMeta::infinite_default();
        below_meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
        below_meta.embeds = vec![pinned(1, 1, 0)];
        let below_tiles = vec![make_tile(key(&[0x7F]), 0.0)];
        let below_bytes = save(&below_tiles, &Camera::default(), &[17; ID_BYTES], &[], &below_meta).unwrap();
        assert_eq!(u16::from_le_bytes([below_bytes[4], below_bytes[5]]), 14);
        let parsed_below = parse(&below_bytes).unwrap();
        assert_eq!(parsed_below.tiles[0].order, key(&[0x7F]));
        assert_eq!(parsed_below.meta.embeds[0].order, OrderKey::default());
        assert_eq!(
            save(&parsed_below.tiles, &parsed_below.camera, &parsed_below.canvas_id, &parsed_below.bookmarks, &parsed_below.meta).unwrap(),
            below_bytes,
        );

        let mut default_len_meta = DocumentMeta::infinite_default();
        default_len_meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
        let mut raised_last = pinned(2, 1, 0);
        raised_last.order = key(&[0x81]);
        default_len_meta.embeds = vec![pinned(1, 1, 0), raised_last];
        let mixed_bytes = save(&[], &Camera::default(), &[18; ID_BYTES], &[], &default_len_meta).unwrap();
        assert_eq!(u16::from_le_bytes([mixed_bytes[4], mixed_bytes[5]]), 14);
        let parsed_mixed = parse(&mixed_bytes).unwrap();
        assert_eq!(parsed_mixed.meta.embeds[0].order, OrderKey::default());
        assert_eq!(parsed_mixed.meta.embeds[1].order, key(&[0x81]));
        assert_eq!(&mixed_bytes[mixed_bytes.len() - 7..mixed_bytes.len() - 4], &[1, 0, 0x81]);
    }

    #[test]
    fn text_box_without_raised_order_uses_format_13_and_unraised_canvas_keeps_older_format() {
        let mut meta = DocumentMeta::infinite_default();
        meta.embeds = vec![text(1, "Plain note")];
        let bytes = encoded(&meta).unwrap();
        assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 13);

        let ordered_tiles = vec![make_tile(OrderKey::default(), 0.0), make_tile(key(&[0x81]), 5.0)];
        let tile_bytes = save(&ordered_tiles, &Camera::default(), &[19; ID_BYTES], &[], &meta).unwrap();
        assert_eq!(u16::from_le_bytes([tile_bytes[4], tile_bytes[5]]), 13);
        let opened = parse(&tile_bytes).unwrap();
        assert_eq!(opened.meta.embeds[0].order, OrderKey::default());
    }

    #[test]
    fn damaged_oversized_truncated_and_unsorted_keys_are_refused() {
        let mut meta = DocumentMeta::infinite_default();
        meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
        let mut raised = pinned(1, 1, 0);
        raised.order = key(&[0x81]);
        meta.embeds = vec![raised];
        let tiles = vec![make_tile(key(&[0x82]), 0.0)];
        let bytes = save(&tiles, &Camera::default(), &[20; ID_BYTES], &[], &meta).unwrap();
        assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 14);

        for end in 0..bytes.len() {
            assert!(parse(&bytes[..end]).is_err(), "prefix {end}");
        }
        let mut trailing = bytes.clone();
        trailing.push(0);
        assert!(parse(&trailing).is_err());

        let mut newer = bytes.clone();
        newer[4..6].copy_from_slice(&(FORMAT_VERSION + 1).to_le_bytes());
        assert_eq!(classify(&newer), DocumentClass::NewerVersion);

        let tile_key_at = bytes.windows(3).position(|w| w == [1, 0, 0x82]).unwrap();
        let embed_key_at = bytes.windows(3).position(|w| w == [1, 0, 0x81]).unwrap();
        for (name, at) in [("tile", tile_key_at), ("embed", embed_key_at)] {
            for bad in [vec![0x00], vec![0x80, 0x00], vec![0x80; 1025]] {
                let mut broken = bytes[..at].to_vec();
                broken.extend_from_slice(&(bad.len() as u16).to_le_bytes());
                broken.extend_from_slice(&bad);
                broken.extend_from_slice(&bytes[at + 3..]);
                assert!(parse(&broken).is_err(), "{name} key len {}", bad.len());
                assert_eq!(classify(&broken), DocumentClass::Corrupt, "{name} key len {}", bad.len());
            }
            let mut huge_len = bytes.clone();
            huge_len[at..at + 2].copy_from_slice(&u16::MAX.to_le_bytes());
            assert!(parse(&huge_len).is_err(), "{name} u16::MAX key");
            assert_eq!(classify(&huge_len), DocumentClass::Corrupt, "{name} u16::MAX key");
        }

        let mut unsorted_meta = DocumentMeta::infinite_default();
        unsorted_meta.assets.push(sample_asset(1, ImageMime::Png, 10, 10, tiny_png()));
        let mut high = pinned(1, 1, 0);
        high.order = key(&[0x85]);
        let mut low = pinned(2, 1, 0);
        low.order = key(&[0x80]);
        unsorted_meta.embeds = vec![high, low];
        let mut unsorted_snapshot = snapshot_of(vec![], vec![], unsorted_meta);
        unsorted_snapshot.scene.embeds.swap(0, 1);
        let saved_sorted = serialize(&unsorted_snapshot, &Camera::default(), &[21; ID_BYTES]).unwrap();
        let parsed_sorted = parse(&saved_sorted).unwrap();
        assert_eq!(
            parsed_sorted.meta.embeds.iter().map(|e| (e.id, e.order.clone())).collect::<Vec<_>>(),
            [(2, key(&[0x80])), (1, key(&[0x85]))],
        );
        assert_eq!(
            save(&parsed_sorted.tiles, &parsed_sorted.camera, &parsed_sorted.canvas_id, &parsed_sorted.bookmarks, &parsed_sorted.meta).unwrap(),
            saved_sorted,
        );

        let mut raw_unsorted = save(&[], &Camera::default(), &[21; ID_BYTES], &[], &DocumentMeta::infinite_default()).unwrap();
        raw_unsorted[4..6].copy_from_slice(&14_u16.to_le_bytes());
        let mut w = Writer { bytes: Vec::new() };
        w.u32(2);
        for (id, ord) in [(1_u32, &[0x85u8][..]), (2_u32, &[0x80u8][..])] {
            w.u32(id);
            w.u8(0);
            w.u16(1);
            w.bytes.push(b'a');
            w.u32(1);
            w.f64(340.0);
            w.pos(&CanvasPos::default());
            w.f64(10.0);
            w.f64(10.0);
            w.u16(ord.len() as u16);
            w.bytes.extend_from_slice(ord);
        }
        w.u32(0);
        w.u32(0);
        raw_unsorted.truncate(raw_unsorted.len() - 12);
        raw_unsorted.extend_from_slice(&w.bytes);
        assert!(parse(&raw_unsorted).is_err());
    }
}
