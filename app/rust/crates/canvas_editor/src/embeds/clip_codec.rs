//! Versioned binary encoding for selection clips.
//!
//! This is a small standalone format used to move a selection between canvases
//! and packages (e.g. the Lua `canvelis.canvas` host API). It is intentionally
//! independent from `.cnvl` / `canvas_format` and carries only the in-memory
//! clipboard representation.
//!
//! Format (little-endian):
//!   magic "CVLC", version u16 (currently 1), clip count u32, followed by each
//!   clip tagged as ink / floating web / embed.
//!
//! Limits:
//!   - Blob size: 256 MiB.
//!   - Clips: 1,000,000; ink points per stroke: 2,000,000.
//!   - Strings and byte arrays are length bounded per field (names 4 KiB,
//!     text/visual code 200 KiB, image bytes 100 MiB, PDF links 4 KiB).
//!   - All floating point values must be finite. Counts are checked against the
//!     remaining input before allocation so truncated or hostile blobs cannot
//!     force huge allocations.
//!   - PDF, text, page and web content is validated with the same invariants
//!     used when adding embeds; unknown tags/versions are rejected.
//!   - `tile_index` on ink clips is preserved for round-trip fidelity but is not
//!     meaningful after pasting (the paste path always creates new tiles).

use std::collections::HashSet;
use std::sync::Arc;

use canvas_model::asset::{self, validate_image_params, ImageMime};
use canvas_model::dash::Dash;
use canvas_model::embed::{
    valid_address, valid_size, TextEmbed, MAX_ADDRESS_BYTES, MAX_EMBED_BYTES, MAX_NAME_BYTES,
    MAX_PAGE_IMAGES, MAX_TEXT_BYTES, MAX_VISUAL_BYTES, MAX_VISUAL_VERSIONS,
};
use canvas_model::paper::validate_page_dims;
use canvas_model::pdf::{
    PageRange, PdfEmbed, PdfLink, PdfMark, PdfShape, PdfTextMark, PdfView, MAX_PDF_LINK_BYTES,
    MAX_PDF_MARKS, MAX_PDF_NOTE_BYTES, MAX_PDF_RANGES,
};
use canvas_model::scene::{InkTime, ScreenInstance};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};

use super::images::IntakeItem;
use super::{Clip, ClipContent};

const MAGIC: &[u8; 4] = b"CVLC";
const VERSION: u16 = 1;
const MAX_BLOB_BYTES: usize = 256 * 1024 * 1024;
const MAX_CLIPS: usize = 1_000_000;
const MAX_POINTS: usize = 2_000_000;
const MAX_CLIP_NAME_BYTES: usize = 4096;
const MAX_PDF_MARK_LINES: usize = 1_000_000;
const MAX_PDF_MARK_POINTS: usize = 2_000_000;

const CLIP_INK: u8 = 0;
const CLIP_FLOATING_WEB: u8 = 1;
const CLIP_EMBED: u8 = 2;

const CONTENT_IMAGE: u8 = 0;
const CONTENT_PDF: u8 = 1;
const CONTENT_WEB: u8 = 2;
const CONTENT_TEXT: u8 = 3;
const CONTENT_VISUAL: u8 = 4;
const CONTENT_SOUND: u8 = 5;
const CONTENT_PAGE: u8 = 6;

struct Writer {
    buf: Vec<u8>,
}

impl Writer {
    fn new() -> Self {
        Self { buf: Vec::new() }
    }

    fn raw(&mut self, bytes: &[u8]) {
        self.buf.extend_from_slice(bytes);
    }

    fn u8(&mut self, value: u8) {
        self.buf.push(value);
    }

    fn bool(&mut self, value: bool) {
        self.u8(u8::from(value));
    }

    fn u16(&mut self, value: u16) {
        self.raw(&value.to_le_bytes());
    }

    fn u32(&mut self, value: u32) {
        self.raw(&value.to_le_bytes());
    }

    fn u64(&mut self, value: u64) {
        self.raw(&value.to_le_bytes());
    }

    fn f32(&mut self, value: f32) {
        self.raw(&value.to_le_bytes());
    }

    fn f64(&mut self, value: f64) {
        self.raw(&value.to_le_bytes());
    }

    fn len_u32(&mut self, len: usize, field: &str) -> Result<(), String> {
        let len = u32::try_from(len).map_err(|_| format!("{field} is too large to encode"))?;
        self.u32(len);
        Ok(())
    }

    fn bytes(&mut self, data: &[u8], field: &str) -> Result<(), String> {
        self.len_u32(data.len(), field)?;
        self.raw(data);
        Ok(())
    }

    fn string(&mut self, text: &str, field: &str) -> Result<(), String> {
        self.bytes(text.as_bytes(), field)
    }
}

struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    fn remaining(&self) -> usize {
        self.data.len().saturating_sub(self.pos)
    }

    fn take(&mut self, len: usize) -> Result<&'a [u8], String> {
        let end = self
            .pos
            .checked_add(len)
            .ok_or_else(|| "clip data length overflow".to_string())?;
        if end > self.data.len() {
            return Err("unexpected end of clip data".to_string());
        }
        let slice = &self.data[self.pos..end];
        self.pos = end;
        Ok(slice)
    }

    fn u8(&mut self) -> Result<u8, String> {
        Ok(self.take(1)?[0])
    }

    fn bool(&mut self) -> Result<bool, String> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err("invalid clip boolean".to_string()),
        }
    }

    fn u16(&mut self) -> Result<u16, String> {
        let mut bytes = [0u8; 2];
        bytes.copy_from_slice(self.take(2)?);
        Ok(u16::from_le_bytes(bytes))
    }

    fn u32(&mut self) -> Result<u32, String> {
        let mut bytes = [0u8; 4];
        bytes.copy_from_slice(self.take(4)?);
        Ok(u32::from_le_bytes(bytes))
    }

    fn u64(&mut self) -> Result<u64, String> {
        let mut bytes = [0u8; 8];
        bytes.copy_from_slice(self.take(8)?);
        Ok(u64::from_le_bytes(bytes))
    }

    fn f32(&mut self, field: &str) -> Result<f32, String> {
        let mut bytes = [0u8; 4];
        bytes.copy_from_slice(self.take(4)?);
        let value = f32::from_le_bytes(bytes);
        if !value.is_finite() {
            return Err(format!("clip {field} is not finite"));
        }
        Ok(value)
    }

    fn f64(&mut self, field: &str) -> Result<f64, String> {
        let mut bytes = [0u8; 8];
        bytes.copy_from_slice(self.take(8)?);
        let value = f64::from_le_bytes(bytes);
        if !value.is_finite() {
            return Err(format!("clip {field} is not finite"));
        }
        Ok(value)
    }

    fn count(&mut self, min_bytes: usize, max: usize, field: &str) -> Result<usize, String> {
        let count = self.u32()? as usize;
        if count > max {
            return Err(format!("clip {field} count {count} exceeds limit {max}"));
        }
        let needed = count
            .checked_mul(min_bytes)
            .ok_or_else(|| format!("clip {field} count overflow"))?;
        if needed > self.remaining() {
            return Err(format!("clip data truncated while reading {field}"));
        }
        Ok(count)
    }

    fn bytes(&mut self, max: usize, field: &str) -> Result<Vec<u8>, String> {
        let len = self.u32()? as usize;
        if len > max {
            return Err(format!("clip {field} exceeds {max} bytes"));
        }
        if len > self.remaining() {
            return Err(format!("clip data truncated while reading {field}"));
        }
        Ok(self.take(len)?.to_vec())
    }

    fn string(&mut self, max: usize, field: &str) -> Result<String, String> {
        let bytes = self.bytes(max, field)?;
        String::from_utf8(bytes).map_err(|_| format!("clip {field} is not valid UTF-8"))
    }
}

/// Encode a selection clip list into the versioned binary format.
pub fn encode_clips(clips: &[Clip]) -> Result<Vec<u8>, String> {
    if clips.len() > MAX_CLIPS {
        return Err(format!("clip count exceeds limit {MAX_CLIPS}"));
    }
    let mut w = Writer::new();
    w.raw(MAGIC);
    w.u16(VERSION);
    w.u32(clips.len() as u32);
    for clip in clips {
        write_clip(&mut w, clip)?;
    }
    if w.buf.len() > MAX_BLOB_BYTES {
        return Err(format!("clip data exceeds limit {MAX_BLOB_BYTES} bytes"));
    }
    Ok(w.buf)
}

/// Decode and validate a versioned selection clip list.
pub fn decode_clips(bytes: &[u8]) -> Result<Vec<Clip>, String> {
    if bytes.len() > MAX_BLOB_BYTES {
        return Err(format!("clip data exceeds limit {MAX_BLOB_BYTES} bytes"));
    }
    if bytes.len() < MAGIC.len() + 2 {
        return Err("clip data is too short".to_string());
    }
    let mut r = Reader::new(bytes);
    let magic = r.take(MAGIC.len())?;
    if magic != MAGIC {
        return Err("invalid clip data magic".to_string());
    }
    let version = r.u16()?;
    if version != VERSION {
        return Err(format!("unsupported clip data version {version}"));
    }
    let count = r.count(1, MAX_CLIPS, "clips")?;
    // A clip is at least ~30 bytes; do not preallocate a 1M-element Vec from a
    // tiny hostile blob whose count field merely claims that many clips.
    let mut clips = Vec::with_capacity(count.min(r.remaining() / 32).max(usize::from(count > 0)));
    for _ in 0..count {
        clips.push(read_clip(&mut r)?);
    }
    if r.remaining() != 0 {
        return Err("clip data has trailing bytes".to_string());
    }
    Ok(clips)
}

fn write_clip(w: &mut Writer, clip: &Clip) -> Result<(), String> {
    match clip {
        Clip::Ink(ink) => {
            w.u8(CLIP_INK);
            write_ink(w, ink)?;
        }
        Clip::FloatingWeb { name, address, size } => {
            w.u8(CLIP_FLOATING_WEB);
            w.string(name, "floating web name")?;
            w.string(address, "floating web address")?;
            w.f64(size[0]);
            w.f64(size[1]);
        }
        Clip::Embed { source_id, name, rect, window, content, raised } => {
            w.u8(CLIP_EMBED);
            w.u32(*source_id);
            w.string(name, "embed name")?;
            for value in rect {
                w.f64(*value);
            }
            w.f64(*window);
            w.bool(*raised);
            write_content(w, content)?;
        }
    }
    Ok(())
}

fn write_ink(w: &mut Writer, ink: &ScreenInstance) -> Result<(), String> {
    write_style(w, ink.style);
    w.u32(ink.group);
    w.f64(ink.scale);
    w.f64(ink.base[0]);
    w.f64(ink.base[1]);
    w.u64(ink.tile_index.0 as u64);
    w.u64(ink.tile_index.1 as u64);
    match ink.time {
        Some(time) => {
            w.bool(true);
            w.u64(time.key);
            w.u64(time.start);
            w.u64(time.end);
        }
        None => w.bool(false),
    }
    match &ink.sample_offsets {
        Some(offsets) => {
            w.bool(true);
            w.len_u32(offsets.len(), "sample offsets")?;
            for offset in offsets.iter() {
                w.u32(*offset);
            }
        }
        None => w.bool(false),
    }
    let points = ink.points.points();
    if points.len() > MAX_POINTS {
        return Err(format!("ink point count exceeds limit {MAX_POINTS}"));
    }
    w.u32(points.len() as u32);
    for point in points.iter() {
        w.f32(point.x);
        w.f32(point.y);
        w.f32(point.width);
    }
    Ok(())
}

fn write_style(w: &mut Writer, style: StrokeStyle) {
    w.u8(style.fill_opacity);
    w.u8(match style.kind {
        BrushKind::Pen => 0,
        BrushKind::Highlight => 1,
    });
    w.u32(style.color);
    match style.dash {
        Some(dash) => {
            w.bool(true);
            w.f64(dash.phase);
            match dash.solid_from {
                Some(index) => {
                    w.bool(true);
                    w.u32(index);
                }
                None => w.bool(false),
            }
            w.bool(dash.fitted);
        }
        None => w.bool(false),
    }
}

fn write_content(w: &mut Writer, content: &ClipContent) -> Result<(), String> {
    match content {
        ClipContent::Image(item) => {
            w.u8(CONTENT_IMAGE);
            write_item(w, item.as_ref())?;
        }
        ClipContent::Pdf(pdf) => {
            w.u8(CONTENT_PDF);
            write_pdf(w, pdf)?;
        }
        ClipContent::Web { address, picture } => {
            w.u8(CONTENT_WEB);
            w.string(address, "web address")?;
            write_item(w, picture.as_ref())?;
        }
        ClipContent::Text(text) => {
            w.u8(CONTENT_TEXT);
            w.string(&text.text, "text")?;
            w.u32(text.color);
            w.f64(text.size);
            w.f64(text.wrap);
            match text.background {
                Some(color) => {
                    w.bool(true);
                    w.u32(color);
                }
                None => w.bool(false),
            }
            w.u32(text.stamp);
        }
        ClipContent::Visual { versions, shown, picture } => {
            w.u8(CONTENT_VISUAL);
            w.len_u32(versions.len(), "visual versions")?;
            for version in versions.iter() {
                w.string(version, "visual code")?;
            }
            w.u8(*shown);
            write_item(w, picture.as_ref())?;
        }
        ClipContent::Sound { key, samples } => {
            w.u8(CONTENT_SOUND);
            w.u64(*key);
            w.u64(*samples);
        }
        ClipContent::Page { text, images, paper_mm } => {
            w.u8(CONTENT_PAGE);
            w.string(text, "page text")?;
            w.len_u32(images.len(), "page images")?;
            for (id, item) in images {
                w.u32(*id);
                write_item(w, item.as_ref())?;
            }
            match paper_mm {
                Some([width, height]) => {
                    w.bool(true);
                    w.f64(*width);
                    w.f64(*height);
                }
                None => w.bool(false),
            }
        }
    }
    Ok(())
}

fn write_pdf(w: &mut Writer, pdf: &PdfEmbed) -> Result<(), String> {
    match pdf.window_size {
        Some([width, height]) => {
            w.bool(true);
            w.f64(width);
            w.f64(height);
        }
        None => w.bool(false),
    }
    match &pdf.link {
        PdfLink::Copy { file_name } => {
            w.u8(0);
            w.string(file_name, "pdf link")?;
        }
        PdfLink::Original { path } => {
            w.u8(1);
            w.string(path, "pdf link")?;
        }
    }
    w.len_u32(pdf.pages.len(), "pdf pages")?;
    for range in &pdf.pages {
        w.u32(range.first);
        w.u32(range.count);
    }
    w.u32(pdf.view.page);
    w.f32(pdf.view.down);
    w.f32(pdf.view.across);
    w.f32(pdf.view.zoom);
    w.bool(pdf.marks_stay);
    w.len_u32(pdf.marks.len(), "pdf marks")?;
    for mark in pdf.marks.iter() {
        w.u32(mark.page);
        w.u32(mark.color);
        match &mark.shape {
            PdfShape::Text { kind, lines, words } => {
                w.u8(0);
                w.u8(match kind {
                    PdfTextMark::Highlight => 0,
                    PdfTextMark::Underline => 1,
                    PdfTextMark::StrikeOut => 2,
                });
                w.len_u32(lines.len(), "pdf mark lines")?;
                for line in lines.iter() {
                    for value in line {
                        w.f32(*value);
                    }
                }
                w.string(words, "pdf mark words")?;
            }
            PdfShape::Ink { highlighter, width, points } => {
                w.u8(1);
                w.bool(*highlighter);
                w.f32(*width);
                w.len_u32(points.len(), "pdf mark points")?;
                for point in points.iter() {
                    w.f32(point[0]);
                    w.f32(point[1]);
                }
            }
            PdfShape::Note { at, text } => {
                w.u8(2);
                w.f32(at[0]);
                w.f32(at[1]);
                w.string(text, "pdf note")?;
            }
        }
    }
    Ok(())
}

fn write_item(w: &mut Writer, item: Option<&IntakeItem>) -> Result<(), String> {
    let Some(item) = item else {
        w.bool(false);
        return Ok(());
    };
    w.bool(true);
    w.bytes(&item.bytes, "image bytes")?;
    w.u8(match item.mime {
        ImageMime::Png => 0,
        ImageMime::Jpeg => 1,
    });
    w.u32(item.width_px);
    w.u32(item.height_px);
    w.string(&item.name, "image name")?;
    w.raw(&item.sha256);
    Ok(())
}

fn read_clip(r: &mut Reader) -> Result<Clip, String> {
    match r.u8()? {
        CLIP_INK => Ok(Clip::Ink(read_ink(r)?)),
        CLIP_FLOATING_WEB => {
            let name = r.string(MAX_NAME_BYTES, "floating web name")?;
            let address = r.string(MAX_ADDRESS_BYTES, "floating web address")?;
            if !valid_address(&address) {
                return Err("invalid floating web address in clip".to_string());
            }
            let size = [r.f64("floating web width")?, r.f64("floating web height")?];
            if !valid_size(size) {
                return Err("invalid floating web size in clip".to_string());
            }
            Ok(Clip::FloatingWeb { name, address: Arc::from(address), size })
        }
        CLIP_EMBED => {
            let source_id = r.u32()?;
            let name = r.string(MAX_NAME_BYTES, "embed name")?;
            let rect = [
                r.f64("embed rect x")?,
                r.f64("embed rect y")?,
                r.f64("embed rect width")?,
                r.f64("embed rect height")?,
            ];
            if !valid_size([rect[2], rect[3]]) {
                return Err("invalid embed rect size in clip".to_string());
            }
            let window = r.f64("embed window")?;
            if window <= 0.0 {
                return Err("invalid embed window in clip".to_string());
            }
            let raised = r.bool()?;
            let content = read_content(r)?;
            Ok(Clip::Embed { source_id, name, rect, window, content, raised })
        }
        _ => Err("unknown clip tag".to_string()),
    }
}

fn read_ink(r: &mut Reader) -> Result<ScreenInstance, String> {
    let style = read_style(r)?;
    let group = r.u32()?;
    let scale = r.f64("ink scale")?;
    if scale <= 0.0 {
        return Err("invalid ink scale in clip".to_string());
    }
    let base = [r.f64("ink base x")?, r.f64("ink base y")?];
    let tile_index = (
        usize::try_from(r.u64()?).map_err(|_| "ink tile index is too large".to_string())?,
        usize::try_from(r.u64()?).map_err(|_| "ink tile index is too large".to_string())?,
    );
    let time = if r.bool()? {
        let key = r.u64()?;
        let start = r.u64()?;
        let end = r.u64()?;
        if start > end {
            return Err("invalid ink time range in clip".to_string());
        }
        Some(InkTime { key, start, end })
    } else {
        None
    };
    let sample_offsets = if r.bool()? {
        let count = r.count(4, MAX_POINTS, "sample offsets")?;
        let mut offsets = Vec::with_capacity(count);
        for _ in 0..count {
            offsets.push(r.u32()?);
        }
        Some(Arc::<[u32]>::from(offsets))
    } else {
        None
    };
    let count = r.count(12, MAX_POINTS, "ink points")?;
    if count == 0 {
        return Err("ink clip has no points".to_string());
    }
    let mut points = Vec::with_capacity(count);
    for _ in 0..count {
        let x = r.f32("point x")?;
        let y = r.f32("point y")?;
        let width = r.f32("point width")?;
        if width < 0.0 {
            return Err("negative point width in clip".to_string());
        }
        points.push(Point { x, y, width });
    }
    if sample_offsets.is_some() && time.is_none() {
        return Err("sample offsets require ink timing in clip".to_string());
    }
    if sample_offsets.as_ref().is_some_and(|offsets| offsets.len() != count) {
        return Err("sample offset count does not match points in clip".to_string());
    }
    Ok(ScreenInstance {
        sample_offsets,
        time,
        tile_index,
        style,
        group,
        points: Arc::<[Point]>::from(points).into(),
        scale,
        base,
    })
}

fn read_style(r: &mut Reader) -> Result<StrokeStyle, String> {
    let fill_opacity = r.u8()?;
    let kind = match r.u8()? {
        0 => BrushKind::Pen,
        1 => BrushKind::Highlight,
        _ => return Err("invalid brush kind in clip".to_string()),
    };
    let color = r.u32()?;
    let dash = if r.bool()? {
        let phase = r.f64("dash phase")?;
        let solid_from = if r.bool()? { Some(r.u32()?) } else { None };
        let fitted = r.bool()?;
        Some(Dash { phase, solid_from, fitted })
    } else {
        None
    };
    Ok(StrokeStyle { fill_opacity, dash, kind, color })
}

fn read_content(r: &mut Reader) -> Result<ClipContent, String> {
    match r.u8()? {
        CONTENT_IMAGE => Ok(ClipContent::Image(read_item(r)?)),
        CONTENT_PDF => Ok(ClipContent::Pdf(Arc::new(read_pdf(r)?))),
        CONTENT_WEB => {
            let address = r.string(MAX_ADDRESS_BYTES, "web address")?;
            if !valid_address(&address) {
                return Err("invalid web address in clip".to_string());
            }
            let picture = read_item(r)?;
            Ok(ClipContent::Web { address: Arc::from(address), picture })
        }
        CONTENT_TEXT => {
            let text = r.string(MAX_TEXT_BYTES, "text")?;
            let color = r.u32()?;
            let size = r.f64("text size")?;
            let wrap = r.f64("text wrap")?;
            let background = if r.bool()? { Some(r.u32()?) } else { None };
            let stamp = r.u32()?;
            let embed = TextEmbed { text, color, size, wrap, background, stamp };
            if !embed.is_valid() {
                return Err("invalid text embed in clip".to_string());
            }
            Ok(ClipContent::Text(Arc::new(embed)))
        }
        CONTENT_VISUAL => {
            let count = r.count(4, MAX_VISUAL_VERSIONS, "visual versions")?;
            if count == 0 {
                return Err("visual clip has no versions".to_string());
            }
            let mut versions = Vec::with_capacity(count);
            for _ in 0..count {
                let code = r.string(MAX_VISUAL_BYTES, "visual code")?;
                versions.push(Arc::from(code) as Arc<str>);
            }
            let shown = r.u8()?;
            if usize::from(shown) >= versions.len() {
                return Err("invalid shown visual version in clip".to_string());
            }
            let picture = read_item(r)?;
            Ok(ClipContent::Visual { versions: Arc::from(versions), shown, picture })
        }
        CONTENT_SOUND => {
            let key = r.u64()?;
            let samples = r.u64()?;
            Ok(ClipContent::Sound { key, samples })
        }
        CONTENT_PAGE => {
            let text = r.string(MAX_TEXT_BYTES, "page text")?;
            let count = r.count(5, MAX_PAGE_IMAGES, "page images")?;
            let mut images = Vec::with_capacity(count);
            let mut seen = HashSet::with_capacity(count);
            for _ in 0..count {
                let id = r.u32()?;
                if id == 0 || !seen.insert(id) {
                    return Err("invalid page image id in clip".to_string());
                }
                let item = read_item(r)?;
                images.push((id, item));
            }
            let paper_mm = if r.bool()? {
                let width = r.f64("page paper width")?;
                let height = r.f64("page paper height")?;
                validate_page_dims(width, height)
                    .map_err(|_| "invalid page paper size in clip".to_string())?;
                Some([width, height])
            } else {
                None
            };
            Ok(ClipContent::Page { text, images, paper_mm })
        }
        _ => Err("unknown clip content tag".to_string()),
    }
}

fn read_pdf(r: &mut Reader) -> Result<PdfEmbed, String> {
    let window_size = if r.bool()? {
        let width = r.f64("pdf window width")?;
        let height = r.f64("pdf window height")?;
        if !valid_size([width, height]) {
            return Err("invalid pdf window size in clip".to_string());
        }
        Some([width, height])
    } else {
        None
    };
    let link = match r.u8()? {
        0 => PdfLink::Copy { file_name: r.string(MAX_PDF_LINK_BYTES, "pdf link")? },
        1 => PdfLink::Original { path: r.string(MAX_PDF_LINK_BYTES, "pdf link")? },
        _ => return Err("invalid pdf link kind in clip".to_string()),
    };
    let page_count = r.count(8, MAX_PDF_RANGES, "pdf pages")?;
    let mut pages = Vec::with_capacity(page_count);
    for _ in 0..page_count {
        let first = r.u32()?;
        let count = r.u32()?;
        pages.push(PageRange { first, count });
    }
    let view = PdfView {
        page: r.u32()?,
        down: r.f32("pdf view down")?,
        across: r.f32("pdf view across")?,
        zoom: r.f32("pdf view zoom")?,
    };
    let marks_stay = r.bool()?;
    let mark_count = r.count(9, MAX_PDF_MARKS, "pdf marks")?;
    let mut marks = Vec::with_capacity(mark_count);
    for _ in 0..mark_count {
        let page = r.u32()?;
        let color = r.u32()?;
        let shape = match r.u8()? {
            0 => {
                let kind = match r.u8()? {
                    0 => PdfTextMark::Highlight,
                    1 => PdfTextMark::Underline,
                    2 => PdfTextMark::StrikeOut,
                    _ => return Err("invalid pdf text mark kind in clip".to_string()),
                };
                let line_count = r.count(16, MAX_PDF_MARK_LINES, "pdf mark lines")?;
                let mut lines = Vec::with_capacity(line_count);
                for _ in 0..line_count {
                    lines.push([
                        r.f32("pdf mark line")?,
                        r.f32("pdf mark line")?,
                        r.f32("pdf mark line")?,
                        r.f32("pdf mark line")?,
                    ]);
                }
                let words = r.string(MAX_PDF_NOTE_BYTES, "pdf mark words")?;
                PdfShape::Text {
                    kind,
                    lines: Arc::from(lines),
                    words: Arc::from(words),
                }
            }
            1 => {
                let highlighter = r.bool()?;
                let width = r.f32("pdf mark ink width")?;
                let point_count = r.count(8, MAX_PDF_MARK_POINTS, "pdf mark points")?;
                let mut points = Vec::with_capacity(point_count);
                for _ in 0..point_count {
                    points.push([r.f32("pdf mark point")?, r.f32("pdf mark point")?]);
                }
                PdfShape::Ink { highlighter, width, points: Arc::from(points) }
            }
            2 => {
                let at = [r.f32("pdf note x")?, r.f32("pdf note y")?];
                let text = r.string(MAX_PDF_NOTE_BYTES, "pdf note")?;
                PdfShape::Note { at, text: Arc::from(text) }
            }
            _ => return Err("invalid pdf mark shape in clip".to_string()),
        };
        marks.push(PdfMark { page, color, shape });
    }
    let pdf = PdfEmbed {
        window_size,
        link,
        pages,
        view,
        marks: Arc::new(marks),
        marks_stay,
    };
    if !pdf.is_valid() {
        return Err("invalid pdf embed in clip".to_string());
    }
    Ok(pdf)
}

fn read_item(r: &mut Reader) -> Result<Option<IntakeItem>, String> {
    if !r.bool()? {
        return Ok(None);
    }
    let bytes = r.bytes(MAX_EMBED_BYTES, "image bytes")?;
    let mime = match r.u8()? {
        0 => ImageMime::Png,
        1 => ImageMime::Jpeg,
        _ => return Err("invalid image mime in clip".to_string()),
    };
    let width_px = r.u32()?;
    let height_px = r.u32()?;
    let name = r.string(MAX_CLIP_NAME_BYTES, "image name")?;
    let mut sha256 = [0u8; 32];
    sha256.copy_from_slice(r.take(32)?);
    validate_image_params(&bytes, width_px, height_px, mime)
        .map_err(|error| format!("invalid image in clip: {error}"))?;
    if sha256 != asset::sha256(&bytes) {
        return Err("image checksum does not match bytes in clip".to_string());
    }
    Ok(Some(IntakeItem {
        bytes: Arc::from(bytes),
        mime,
        width_px,
        height_px,
        name,
        sha256,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{SelectMode, Session, Tool};

    fn stroke_clip() -> Clip {
        let points = vec![
            Point { x: 10.0, y: 20.0, width: 2.5 },
            Point { x: 30.0, y: 40.0, width: 3.0 },
            Point { x: 50.0, y: 35.0, width: 2.0 },
        ];
        Clip::Ink(ScreenInstance {
            sample_offsets: Some(Arc::from([0u32, 40, 90])),
            time: Some(InkTime { key: 7, start: 100, end: 190 }),
            tile_index: (2, 5),
            style: StrokeStyle {
                fill_opacity: 35,
                dash: Some(Dash { phase: 1.25, solid_from: Some(2), fitted: true }),
                kind: BrushKind::Highlight,
                color: 0xAABB_CCDD,
            },
            group: 9,
            points: Arc::<[Point]>::from(points).into(),
            scale: 1.5,
            base: [-12.0, 34.5],
        })
    }

    fn item() -> IntakeItem {
        let bytes = b"\x89PNG\r\n\x1a\nfake-image-bytes";
        IntakeItem {
            bytes: Arc::from(bytes.as_slice()),
            mime: ImageMime::Png,
            width_px: 64,
            height_px: 48,
            name: "pic.png".into(),
            sha256: canvas_model::asset::sha256(bytes),
        }
    }

    fn pdf_clip() -> Clip {
        let pdf = PdfEmbed {
            window_size: Some([500.0, 700.0]),
            link: PdfLink::Copy { file_name: "book.pdf".into() },
            pages: vec![PageRange { first: 2, count: 3 }, PageRange { first: 8, count: 1 }],
            view: PdfView { page: 3, down: 0.25, across: 0.5, zoom: 1.5 },
            marks: Arc::new(vec![
                PdfMark {
                    page: 3,
                    color: 0xFFFF_0000,
                    shape: PdfShape::Text {
                        kind: PdfTextMark::Highlight,
                        lines: Arc::from([[1.0, 2.0, 30.0, 4.0], [5.0, 6.0, 7.0, 8.0]]),
                        words: Arc::from("hello world"),
                    },
                },
                PdfMark {
                    page: 4,
                    color: 0xFF00_FF00,
                    shape: PdfShape::Ink {
                        highlighter: true,
                        width: 4.0,
                        points: Arc::from([[1.0, 2.0], [3.0, 4.0]]),
                    },
                },
                PdfMark {
                    page: 8,
                    color: 0xFF00_00FF,
                    shape: PdfShape::Note { at: [9.0, 10.0], text: Arc::from("note") },
                },
            ]),
            marks_stay: true,
        };
        Clip::Embed {
            source_id: 42,
            name: "Book".into(),
            rect: [10.0, 20.0, 300.0, 400.0],
            window: 300.0,
            content: ClipContent::Pdf(Arc::new(pdf)),
            raised: true,
        }
    }

    fn text_clip() -> Clip {
        let text = TextEmbed::new("Hello\nworld".into(), 0xFF11_2233, 20.0, 200.0)
            .with_background(Some(0xFFFF_FF00));
        Clip::Embed {
            source_id: 5,
            name: "Note".into(),
            rect: [1.0, 2.0, 80.0, 40.0],
            window: 80.0,
            content: ClipContent::Text(Arc::new(text)),
            raised: true,
        }
    }

    fn image_clip() -> Clip {
        Clip::Embed {
            source_id: 8,
            name: "Image 8".into(),
            rect: [0.0, 0.0, 64.0, 48.0],
            window: 64.0,
            content: ClipContent::Image(Some(item())),
            raised: false,
        }
    }

    fn assert_stroke(decoded: &Clip, original: &Clip) {
        let (Clip::Ink(a), Clip::Ink(b)) = (original, decoded) else { panic!("expected ink") };
        assert_eq!(a.style, b.style);
        assert_eq!(a.group, b.group);
        assert_eq!(a.scale, b.scale);
        assert_eq!(a.base, b.base);
        assert_eq!(a.tile_index, b.tile_index);
        assert_eq!(a.time, b.time);
        assert_eq!(a.sample_offsets, b.sample_offsets);
        let pa: Vec<[u32; 3]> = a.points.points().iter().map(|p| [p.x.to_bits(), p.y.to_bits(), p.width.to_bits()]).collect();
        let pb: Vec<[u32; 3]> = b.points.points().iter().map(|p| [p.x.to_bits(), p.y.to_bits(), p.width.to_bits()]).collect();
        assert_eq!(pa, pb);
    }

    #[test]
    fn round_trips_inks_images_text_and_pdf_embeds() {
        let clips = vec![stroke_clip(), image_clip(), text_clip(), pdf_clip()];
        let encoded = encode_clips(&clips).unwrap();
        let decoded = decode_clips(&encoded).unwrap();
        assert_eq!(decoded.len(), 4);
        assert_stroke(&decoded[0], &clips[0]);
        let Clip::Embed { source_id, name, rect, window, content, raised } = &decoded[1] else {
            panic!("expected image embed");
        };
        assert_eq!((*source_id, name.as_str(), *rect, *window, *raised), (8, "Image 8", [0.0, 0.0, 64.0, 48.0], 64.0, false));
        let ClipContent::Image(Some(image)) = content else { panic!("expected image item") };
        assert_eq!(image.bytes.as_ref(), item().bytes.as_ref());
        assert_eq!((image.mime, image.width_px, image.height_px, image.name.as_str(), image.sha256), (ImageMime::Png, 64, 48, "pic.png", item().sha256));
        let Clip::Embed { name, content: ClipContent::Text(text), .. } = &decoded[2] else { panic!("expected text") };
        let Clip::Embed { content: ClipContent::Text(original_text), .. } = &clips[2] else { panic!("expected text original") };
        assert_eq!(name, "Note");
        assert_eq!(text.text, "Hello\nworld");
        assert_eq!((text.color, text.size, text.wrap, text.background, text.stamp), (original_text.color, original_text.size, original_text.wrap, original_text.background, original_text.stamp));
        let Clip::Embed { content: ClipContent::Pdf(pdf), .. } = &decoded[3] else { panic!("expected pdf") };
        let Clip::Embed { content: ClipContent::Pdf(original), .. } = &clips[3] else { panic!("expected pdf original") };
        assert_eq!(pdf.as_ref(), original.as_ref());
    }

    #[test]
    fn round_trips_web_sound_visual_page_and_missing_image() {
        let page = Clip::Embed {
            source_id: 9,
            name: "Page".into(),
            rect: [0.0, 0.0, 200.0, 300.0],
            window: 200.0,
            content: ClipContent::Page {
                text: "page text asset:1".into(),
                images: vec![(1, Some(item())), (2, None)],
                paper_mm: Some([210.0, 297.0]),
            },
            raised: false,
        };
        let web = Clip::Embed {
            source_id: 10,
            name: "Web".into(),
            rect: [1.0, 1.0, 100.0, 80.0],
            window: 100.0,
            content: ClipContent::Web { address: Arc::from("https://example.com/"), picture: None },
            raised: false,
        };
        let visual = Clip::Embed {
            source_id: 11,
            name: "Visual".into(),
            rect: [2.0, 2.0, 120.0, 90.0],
            window: 120.0,
            content: ClipContent::Visual {
                versions: Arc::from([Arc::from("v1"), Arc::from("v2")]),
                shown: 1,
                picture: Some(item()),
            },
            raised: false,
        };
        let sound = Clip::Embed {
            source_id: 12,
            name: "Sound".into(),
            rect: [3.0, 3.0, 260.0, 44.0],
            window: 260.0,
            content: ClipContent::Sound { key: 99, samples: 12345 },
            raised: false,
        };
        let floating = Clip::FloatingWeb {
            name: "Floating".into(),
            address: Arc::from("http://localhost:8080/x"),
            size: [300.0, 200.0],
        };
        let missing_image = Clip::Embed {
            source_id: 13,
            name: "Missing".into(),
            rect: [0.0, 0.0, 64.0, 48.0],
            window: 64.0,
            content: ClipContent::Image(None),
            raised: true,
        };
        let clips = vec![page, web, visual, sound, floating, missing_image];
        let decoded = decode_clips(&encode_clips(&clips).unwrap()).unwrap();
        assert_eq!(decoded.len(), 6);
        let Clip::Embed { content: ClipContent::Page { text, images, paper_mm }, .. } = &decoded[0] else { panic!() };
        assert_eq!(text, "page text asset:1");
        assert_eq!(images.len(), 2);
        assert_eq!(images[0].0, 1);
        assert!(images[0].1.as_ref().is_some_and(|i| i.bytes.as_ref() == item().bytes.as_ref()));
        assert_eq!(images[1], (2, None));
        assert_eq!(*paper_mm, Some([210.0, 297.0]));
        let Clip::Embed { content: ClipContent::Web { address, picture }, .. } = &decoded[1] else { panic!() };
        assert_eq!(address.as_ref(), "https://example.com/");
        assert!(picture.is_none());
        let Clip::Embed { content: ClipContent::Visual { versions, shown, picture }, .. } = &decoded[2] else { panic!() };
        assert_eq!(versions.iter().map(AsRef::as_ref).collect::<Vec<_>>(), ["v1", "v2"]);
        assert_eq!(*shown, 1);
        assert!(picture.is_some());
        let Clip::Embed { content: ClipContent::Sound { key, samples }, .. } = &decoded[3] else { panic!() };
        assert_eq!((*key, *samples), (99, 12345));
        let Clip::FloatingWeb { name, address, size } = &decoded[4] else { panic!() };
        assert_eq!((name.as_str(), address.as_ref(), *size), ("Floating", "http://localhost:8080/x", [300.0, 200.0]));
        assert!(matches!(&decoded[5], Clip::Embed { content: ClipContent::Image(None), raised: true, .. }));
    }

    #[test]
    fn rejects_malformed_headers_and_trailing_data() {
        assert!(decode_clips(b"").is_err());
        assert!(decode_clips(b"XXXX\x01\x00\x00\x00\x00\x00").is_err());
        let mut bad_version = encode_clips(&[]).unwrap();
        bad_version[4] = 2;
        assert!(decode_clips(&bad_version).unwrap_err().contains("version"));
        let mut trailing = encode_clips(&[]).unwrap();
        trailing.push(0);
        assert!(decode_clips(&trailing).unwrap_err().contains("trailing"));
        let truncated = encode_clips(&[stroke_clip()]).unwrap();
        assert!(decode_clips(&truncated[..truncated.len() - 5]).is_err());
    }

    #[test]
    fn rejects_non_finite_values_and_bad_counts() {
        let encoded = encode_clips(&[stroke_clip()]).unwrap();
        // The first f64 after style/group is the ink scale; locate it by rebuilding
        // a single clip and overwriting the f64 with NaN.
        let nan = f64::NAN.to_le_bytes();
        let needle = 1.5f64.to_le_bytes();
        let pos = encoded.windows(8).position(|w| w == needle).unwrap();
        let mut mutated = encoded.clone();
        mutated[pos..pos + 8].copy_from_slice(&nan);
        assert!(decode_clips(&mutated).unwrap_err().contains("not finite"));

        // Huge clip count is rejected before allocation.
        let mut huge_count = encode_clips(&[]).unwrap();
        huge_count[6..10].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(decode_clips(&huge_count).unwrap_err().contains("exceeds limit"));
    }

    #[test]
    fn rejects_invalid_embed_payloads() {
        let mut encoded = encode_clips(&[text_clip()]).unwrap();
        encoded[10] = 99;
        assert!(decode_clips(&encoded).is_err());

        let pdf = match pdf_clip() {
            Clip::Embed { content: ClipContent::Pdf(pdf), .. } => pdf,
            _ => unreachable!(),
        };
        let bad_pdf = PdfEmbed {
            link: PdfLink::Copy { file_name: "../evil.pdf".into() },
            ..pdf.as_ref().clone()
        };
        let bad_clip = Clip::Embed {
            source_id: 1,
            name: "Bad".into(),
            rect: [0.0, 0.0, 100.0, 100.0],
            window: 100.0,
            content: ClipContent::Pdf(Arc::new(bad_pdf)),
            raised: false,
        };
        let bad_bytes = encode_clips(&[bad_clip]).unwrap();
        assert!(decode_clips(&bad_bytes).unwrap_err().contains("pdf"));

        let bad_text = TextEmbed::new("   ".into(), 0xFF11_2233, 20.0, 200.0);
        let bad_text_clip = Clip::Embed {
            source_id: 2,
            name: "Bad text".into(),
            rect: [0.0, 0.0, 100.0, 100.0],
            window: 100.0,
            content: ClipContent::Text(Arc::new(bad_text)),
            raised: false,
        };
        let bad_text_bytes = encode_clips(&[bad_text_clip]).unwrap();
        assert!(decode_clips(&bad_text_bytes).unwrap_err().contains("text"));
    }

    #[test]
    fn rejects_invalid_or_forged_image_items() {
        let embed = |content| Clip::Embed {
            source_id: 1,
            name: "Image".into(),
            rect: [0.0, 0.0, 64.0, 48.0],
            window: 64.0,
            content,
            raised: false,
        };
        let mut wrong_magic = item();
        wrong_magic.bytes = Arc::from(b"not an image".as_slice());
        wrong_magic.sha256 = asset::sha256(&wrong_magic.bytes);
        let bytes = encode_clips(&[embed(ClipContent::Image(Some(wrong_magic)))]).unwrap();
        assert!(decode_clips(&bytes).unwrap_err().contains("invalid image"));

        let mut huge_dims = item();
        huge_dims.width_px = canvas_model::asset::MAX_IMAGE_DIM_PX + 1;
        let bytes = encode_clips(&[embed(ClipContent::Image(Some(huge_dims)))]).unwrap();
        assert!(decode_clips(&bytes).unwrap_err().contains("invalid image"));

        let mut forged_hash = item();
        forged_hash.sha256[0] ^= 0xFF;
        let bytes = encode_clips(&[embed(ClipContent::Image(Some(forged_hash)))]).unwrap();
        assert!(decode_clips(&bytes).unwrap_err().contains("checksum"));

        let mut bad_page = item();
        bad_page.mime = ImageMime::Jpeg;
        let bytes = encode_clips(&[embed(ClipContent::Page {
            text: String::new(),
            images: vec![(1, Some(bad_page))],
            paper_mm: None,
        })]).unwrap();
        assert!(decode_clips(&bytes).unwrap_err().contains("invalid image"));
    }

    #[test]
    fn empty_clip_list_round_trips() {
        let encoded = encode_clips(&[]).unwrap();
        assert!(decode_clips(&encoded).unwrap().is_empty());
    }

    #[test]
    fn session_capture_and_paste_at_viewport_center_leave_clipboard_untouched() {
        let mut source = Session::default();
        source.set_viewport(800.0, 600.0);
        source.set_tool(Tool::Draw);
        source.pointer_down(1, 380.0, 280.0, None, 0);
        source.pointer_move(1, 420.0, 310.0, None, 1000);
        source.pointer_up(1, 2000);
        source.set_tool(Tool::Select);
        source.set_select_mode(SelectMode::Rectangle);
        source.pointer_down(2, 360.0, 260.0, None, 3000);
        source.pointer_move(2, 440.0, 330.0, None, 4000);
        source.pointer_up(2, 5000);
        assert_eq!(source.selection_count(), 1);

        let blob = source.capture_selection_clip().expect("selection clip bytes");
        assert!(source.clipboard.is_empty(), "capture must not touch clipboard");

        let mut target = Session::default();
        target.set_viewport(800.0, 600.0);
        assert_eq!(target.paste_clip_here(&blob), Ok(true));
        assert!(target.clipboard.is_empty(), "paste must not touch clipboard");
        let pasted: usize = target.infinite_scene().tiles().iter().map(|t| t.strokes.len()).sum();
        assert_eq!(pasted, 1);
        assert_eq!(target.selection_count(), 1);
        let steps = target.history.undo.len();
        target.undo();
        assert_eq!(target.infinite_scene().tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 0);
        target.redo();
        assert_eq!(target.history.undo.len(), steps);
        assert_eq!(target.infinite_scene().tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 1);

        // Pasting again in the same session is centered and redoable.
        assert_eq!(target.paste_clip_here(&blob), Ok(true));
        assert_eq!(target.infinite_scene().tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 2);
        assert!(target.clipboard.is_empty());
    }

    #[test]
    fn session_paste_clip_here_errors_on_malformed_and_false_on_empty() {
        let mut session = Session::default();
        session.set_viewport(800.0, 600.0);
        assert!(session.paste_clip_here(b"not a clip").is_err());
        let empty = encode_clips(&[]).unwrap();
        assert_eq!(session.paste_clip_here(&empty), Ok(false));
        // Zero viewport falls back to the camera center rather than failing.
        let mut zero = Session::default();
        let mut source = Session::default();
        source.set_viewport(800.0, 600.0);
        source.set_tool(Tool::Draw);
        source.pointer_down(1, 100.0, 100.0, None, 0);
        source.pointer_move(1, 140.0, 130.0, None, 1000);
        source.pointer_up(1, 2000);
        source.set_tool(Tool::Select);
        source.set_select_mode(SelectMode::Rectangle);
        source.pointer_down(2, 80.0, 80.0, None, 3000);
        source.pointer_move(2, 160.0, 150.0, None, 4000);
        source.pointer_up(2, 5000);
        let blob = source.capture_selection_clip().unwrap();
        assert_eq!(zero.paste_clip_here(&blob), Ok(true));
        assert_eq!(zero.selection_count(), 1);
    }
}
