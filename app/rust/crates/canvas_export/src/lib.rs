use std::collections::HashSet;
use std::sync::Arc;

use canvas_model::asset::ImageMime;
use canvas_model::coords::{cell_scale, normalize_scale_to_camera, Camera, CanvasPos};
use canvas_model::document::DocumentSnapshot;
use canvas_model::embed::{pinned_rects, Embed, EmbedKind, EmbedPlace, TextEmbed, TypedPageEmbed};
use canvas_model::exact::ExactView;
use canvas_model::paper::{
    page_camera_for, page_rects, InfinitePatternFrame, PaperPattern, PaperSpec, SpaceKind, PAGE_GAP_PX,
};
use canvas_model::scene::{Scene, TileData, TileStroke};
use canvas_model::shape::Mesh;
use canvas_model::stroke::BrushKind;

mod map_ink;
mod maps;
pub use maps::ExportMap;

#[cfg(test)]
mod map_tests;

pub mod glyphs;
pub mod preview;

#[cfg(test)]
mod ink_tests;

pub const DEEP_INK_UNITS: f64 = 1.0 / 64.0;
pub const MAX_PAGE_PT: f64 = 14_400.0;
pub const MAX_PNG_SIDE: u32 = 16_384;
pub const PNG_SCALE: f64 = 2.0;
pub const WHOLE_CANVAS_MARGIN_PX: f64 = 24.0;
pub const EXPORT_DESK_COLOR: u32 = 0xFFFF_FFFF;
const PT_PER_PX: f64 = 0.75;
const MAX_PAGE_PX: f64 = MAX_PAGE_PT / PT_PER_PX;
const MAGNIFIED: f64 = 1024.0;
const FAR_UNITS: f64 = 1e12;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExportRange {
    Screen,
    AllPages,
    PageRange,
    WholeCanvas,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExportFormat {
    Png,
    Pdf,
    Svg,
    Canvelis,
}

impl ExportFormat {
    fn unit(self) -> ExportUnit {
        if self == Self::Pdf { ExportUnit::Pt } else { ExportUnit::Px }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExportUnit {
    Pt,
    Px,
}

impl ExportUnit {
    fn per_px(self) -> f64 {
        match self {
            Self::Pt => PT_PER_PX,
            Self::Px => 1.0,
        }
    }
}

pub struct ExportSnapshot {
    pub document: Arc<DocumentSnapshot>,
    pub camera: Camera,
    pub viewport: [f64; 2],
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportSurvey {
    pub has_ink: bool,
    pub deep_ink_count: u32,
    pub has_deep_embed: bool,
    pub floating_left_out: u32,
    pub png_width: u32,
    pub png_height: u32,
    pub png_limited: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportInfinitePaper {
    pub paper: PaperSpec,
    pub pattern: Option<InfinitePatternFrame>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportSheet {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpec,
    pub edge: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportStroke {
    pub color: u32,
    pub highlighter: bool,
    pub sheet: Option<u32>,
    pub overflow: bool,
    pub index_start: u32,
    pub index_count: u32,
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
    pub bounds: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportPage {
    pub width: f64,
    pub height: f64,
    pub left: f64,
    pub top: f64,
    pub desk: Option<u32>,
    pub infinite_paper: Option<ExportInfinitePaper>,
    pub sheets: Vec<ExportSheet>,
    pub embeds: Vec<ExportEmbed>,
    pub mesh: Mesh,
    pub strokes: Vec<ExportStroke>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportEmbed {
    pub asset_id: u32,
    pub pdf: Option<u32>,
    pub pdf_window_height: Option<f64>,
    pub text: Option<TextEmbed>,
    pub page: Option<TypedPageEmbed>,
    pub mind_map: Option<ExportMap>,
    pub sound: Option<(String, u64)>,
    pub page_width: f64,
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub sheet: Option<u32>,
    pub overflow: bool,
    pub damaged: bool,
    pub ink_from: u32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportImage {
    pub asset_id: u32,
    pub jpeg: bool,
    pub width_px: u32,
    pub height_px: u32,
    pub bytes: Arc<[u8]>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportGeometry {
    pub pages: Vec<ExportPage>,
    pub dropped_deep_ink: u32,
    pub unit_per_px: f64,
    pub stack_width: f64,
    pub stack_height: f64,
    pub images: Vec<ExportImage>,
}

struct Source<'a> {
    scene: &'a Scene,
    camera: Camera,
    sheet: Option<usize>,
}

struct Plan<'a> {
    whole: bool,
    size: [f64; 2],
    at: [f64; 2],
    desk: Option<u32>,
    infinite_paper: Option<ExportInfinitePaper>,
    sheets: Vec<ExportSheet>,
    sources: Vec<Source<'a>>,
}

struct Layout<'a> {
    pages: Vec<Plan<'a>>,
    unit_per_px: f64,
    stack: [f64; 2],
}

struct Placed<'a> {
    stroke: &'a TileStroke,
    scale: f64,
    offset: [f64; 2],
    exact: Option<&'a ExactView>,
    sheet: Option<usize>,
    overflow: bool,
    deep: bool,
}

fn local_bounds(stroke: &TileStroke) -> ([f32; 4], f64) {
    let mut b = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
    let mut max_width = 0.0_f64;
    for p in stroke.iter_points() {
        max_width = max_width.max(f64::from(p.width));
        b[0] = b[0].min(p.x - p.width / 2.0 + stroke.offset[0]);
        b[1] = b[1].min(p.y - p.width / 2.0 + stroke.offset[1]);
        b[2] = b[2].max(p.x + p.width / 2.0 + stroke.offset[0]);
        b[3] = b[3].max(p.y + p.width / 2.0 + stroke.offset[1]);
    }
    (b, max_width)
}

fn overlaps(a: [f64; 4], b: [f64; 4]) -> bool {
    a[0] <= b[2] && a[2] >= b[0] && a[1] <= b[3] && a[3] >= b[1]
}

fn inside(a: [f64; 4], b: [f64; 4]) -> bool {
    a[0] >= b[0] && a[1] >= b[1] && a[2] <= b[2] && a[3] <= b[3]
}

fn sheet_rect(sheet: &ExportSheet) -> [f64; 4] { [sheet.left, sheet.top, sheet.right, sheet.bottom] }

fn whole_frame(snapshot: &ExportSnapshot, origin: &CanvasPos, level: i64, bounds: [f64; 4]) -> (Camera, [f64; 2]) {
    let content = [bounds[2] - bounds[0], bounds[3] - bounds[1]];
    let long = content[0].max(content[1]);
    let on_screen = long * cell_scale(level, snapshot.camera.view_level, snapshot.camera.zoom);
    let room = MAX_PAGE_PX - 2.0 * WHOLE_CANVAS_MARGIN_PX;
    let mut target = on_screen.max(snapshot.viewport[0].max(snapshot.viewport[1]) - 2.0 * WHOLE_CANVAS_MARGIN_PX);
    if !target.is_finite() || target <= 0.0 { target = long; }
    let scale = if long > 0.0 && long.is_finite() { target.min(room) / long } else { 1.0 };
    let center = [(bounds[0] + bounds[2]) / 2.0, (bounds[1] + bounds[3]) / 2.0];
    let camera = normalize_scale_to_camera(center, origin, level, scale);
    let size = content.map(|side| side * scale + 2.0 * WHOLE_CANVAS_MARGIN_PX);
    (camera, size)
}

fn in_units(camera: &Camera, unit_per_px: f64) -> Camera {
    Camera { pos: camera.pos.clone(), view_level: camera.view_level, zoom: camera.zoom * unit_per_px }
}

fn infinite_paper(paper: &PaperSpec, camera_px: &Camera, size_px: [f64; 2]) -> ExportInfinitePaper {
    ExportInfinitePaper {
        paper: paper.clone(),
        pattern: (paper.pattern != PaperPattern::Blank)
            .then(|| canvas_model::paper::infinite_pattern(camera_px, size_px, paper.effective_spacing_mm())),
    }
}

fn layout<'a>(
    snapshot: &'a ExportSnapshot,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> Layout<'a> {
    let u = unit.per_px();
    let one = |plan: Plan<'a>| -> Layout<'a> { Layout { stack: plan.size, pages: vec![plan], unit_per_px: u } };
    let document = &snapshot.document;
    match document.space_kind {
        SpaceKind::Infinite => {
            let (camera_px, size_px) = match range {
                ExportRange::Screen => (snapshot.camera.clone(), snapshot.viewport),
                ExportRange::AllPages | ExportRange::PageRange | ExportRange::WholeCanvas => {
                    match document.scene.fit_bounds(&snapshot.camera) {
                        Some((origin, level, bounds)) => whole_frame(snapshot, &origin, level, bounds),
                        None => (snapshot.camera.clone(), snapshot.viewport),
                    }
                }
            };
            let camera = in_units(&camera_px, u);
            one(Plan {
                whole: !matches!(range, ExportRange::Screen),
                size: size_px.map(|v| v * u),
                at: [0.0, 0.0],
                desk: None,
                infinite_paper: Some(infinite_paper(&document.default_paper, &camera_px, size_px)),
                sheets: Vec::new(),
                sources: vec![Source { scene: &document.scene, camera, sheet: None }],
            })
        }
        SpaceKind::Pages => {
            let pages = &document.pages;
            let rects = page_rects(pages.iter().map(|p| (p.width_mm, p.height_mm)));
            if range == ExportRange::AllPages || range == ExportRange::PageRange {
                let slice = if range == ExportRange::AllPages || pages.is_empty() {
                    0..pages.len()
                } else {
                    let max_page = pages.len() as u32;
                    let from_1 = page_from.unwrap_or(1).clamp(1, max_page) as usize;
                    let to_1 = page_to.unwrap_or(max_page).clamp(from_1 as u32, max_page) as usize;
                    (from_1 - 1)..to_1
                };
                let width = rects[slice.clone()].iter().map(|r| (r[2] - r[0]) * u).fold(0.0, f64::max);
                let mut plans = Vec::with_capacity(slice.len());
                let mut y = 0.0;
                for (page, rect) in pages[slice.clone()].iter().zip(&rects[slice]) {
                    let size = [(rect[2] - rect[0]) * u, (rect[3] - rect[1]) * u];
                    let center = CanvasPos::default().shifted([(rect[2] - rect[0]) / 2.0, (rect[3] - rect[1]) / 2.0]);
                    plans.push(Plan {
                        whole: false,
                        size,
                        at: [(width - size[0]) / 2.0, y],
                        desk: None,
                        infinite_paper: None,
                        sheets: vec![ExportSheet {
                            left: 0.0,
                            top: 0.0,
                            right: size[0],
                            bottom: size[1],
                            width_mm: page.width_mm,
                            height_mm: page.height_mm,
                            paper: page.paper.clone(),
                            edge: false,
                        }],
                        sources: vec![Source {
                            scene: &page.scene,
                            camera: Camera { pos: center, view_level: 0, zoom: u },
                            sheet: Some(0),
                        }],
                    });
                    y += size[1] + PAGE_GAP_PX * u;
                }
                let height = (y - PAGE_GAP_PX * u).max(0.0);
                return Layout { pages: plans, unit_per_px: u, stack: [width, height] };
            }
            let (camera_px, size_px) = match range {
                ExportRange::Screen => (snapshot.camera.clone(), snapshot.viewport),
                _ => {
                    let origin = CanvasPos::default();
                    let mut bounds = [f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY];
                    for (page, rect) in pages.iter().zip(&rects) {
                        let ink = page.scene.content_bounds(&origin, 0, 1.0)
                            .map(|b| [b[0] + rect[0], b[1] + rect[1], b[2] + rect[0], b[3] + rect[1]]);
                        for b in std::iter::once(*rect).chain(ink) {
                            bounds = [bounds[0].min(b[0]), bounds[1].min(b[1]), bounds[2].max(b[2]), bounds[3].max(b[3])];
                        }
                    }
                    if bounds[0].is_finite() {
                        whole_frame(snapshot, &origin, 0, bounds)
                    } else {
                        (snapshot.camera.clone(), snapshot.viewport)
                    }
                }
            };
            let camera = in_units(&camera_px, u);
            let size = size_px.map(|v| v * u);
            let scale0 = cell_scale(0, camera.view_level, camera.zoom);
            let mut sheets = Vec::new();
            let mut sources = Vec::new();
            for (page, rect) in pages.iter().zip(&rects) {
                let tl = camera.canvas_to_screen(&CanvasPos::default().shifted([rect[0], rect[1]]), size[0], size[1]);
                let r = [tl[0], tl[1], tl[0] + (rect[2] - rect[0]) * scale0, tl[1] + (rect[3] - rect[1]) * scale0]
                    .map(|v| v.clamp(-FAR_UNITS, FAR_UNITS));
                let page_camera = page_camera_for(&camera, *rect);
                let sheet = r.iter().all(|v| v.is_finite()).then(|| {
                    sheets.push(ExportSheet {
                        left: r[0],
                        top: r[1],
                        right: r[2],
                        bottom: r[3],
                        width_mm: page.width_mm,
                        height_mm: page.height_mm,
                        paper: page.paper.clone(),
                        edge: true,
                    });
                    sheets.len() - 1
                });
                sources.push(Source { scene: &page.scene, camera: page_camera, sheet });
            }
            one(Plan {
                whole: !matches!(range, ExportRange::Screen),
                size,
                at: [0.0, 0.0],
                desk: Some(EXPORT_DESK_COLOR),
                infinite_paper: None,
                sheets,
                sources,
            })
        }
    }
}

fn tile_strokes<'a>(plan: &'a Plan<'a>, source: &'a Source<'a>, tile: &'a TileData, mut visit: impl FnMut(Placed<'_>)) {
    let frame = [0.0, 0.0, plan.size[0], plan.size[1]];
    let clip = source.sheet.map(|i| sheet_rect(&plan.sheets[i]));
    let scale = cell_scale(tile.origin.level, source.camera.view_level, source.camera.zoom);
    let offset = source.camera.canvas_to_screen(&tile.origin, plan.size[0], plan.size[1]);
    let exact = (scale > MAGNIFIED).then(|| ExactView::new(&source.camera, &tile.origin, plan.size[0], plan.size[1]));
    for stroke in &tile.strokes {
        if stroke.point_count() == 0 { continue; }
        let (local, max_width) = local_bounds(stroke);
        let b = [
            f64::from(local[0]) * scale + offset[0],
            f64::from(local[1]) * scale + offset[1],
            f64::from(local[2]) * scale + offset[0],
            f64::from(local[3]) * scale + offset[1],
        ];
        let finite = b.iter().all(|v| v.is_finite());
        let in_range = match &exact {
            Some(view) => view.overlaps(local),
            None => finite && overlaps(b, frame),
        };
        if !in_range { continue; }
        let width = max_width * scale;
        let deep = width.is_nan() || width < DEEP_INK_UNITS;
        let overflow = clip.is_some_and(|c| !inside(if finite { b } else { frame }, c));
        visit(Placed { stroke, scale, offset, exact: exact.as_ref(), sheet: source.sheet, overflow, deep });
    }
}

fn each_stroke<'a>(plan: &'a Plan<'a>, mut visit: impl FnMut(Placed<'_>)) {
    for source in &plan.sources {
        for tile in source.scene.drawing_tiles() {
            tile_strokes(plan, source, tile, &mut visit);
        }
    }
}

fn source_embeds<'a>(plan: &'a Plan<'a>, source: &'a Source<'a>) -> impl Iterator<Item = (&'a Embed, ExportEmbed, bool)> + 'a {
    let frame = [0.0, 0.0, plan.size[0], plan.size[1]];
    let clip = source.sheet.map(|i| sheet_rect(&plan.sheets[i]));
    pinned_rects(&source.scene.embeds, &source.camera, plan.size).filter_map(move |(embed, [x, y, w, h])| {
        let pdf_window_height = embed.content.pdf_window(w).map(|size| size[1]);
        let h = if plan.whole { pdf_window_height.unwrap_or(h) } else { h };
        let rect = [x, y, x + w, y + h];
        if !rect.iter().all(|v| v.is_finite()) || !overlaps(rect, frame) {
            return None;
        }
        if embed.content.mind_map().is_some() && (x.max(0.) >= rect[2].min(plan.size[0]) || y.max(0.) >= rect[3].min(plan.size[1])) {
            return None;
        }
        let pdf = (embed.content.kind() == EmbedKind::Pdf).then_some(embed.id);
        let (EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. }) = embed.place;
        Some((embed, ExportEmbed {
            asset_id: embed.content.asset_id().unwrap_or(if matches!(embed.content.kind(), EmbedKind::Visual | EmbedKind::Page | EmbedKind::Sound | EmbedKind::MindMap) { 0 } else { !embed.id }),
            pdf,
            pdf_window_height,
            text: embed.content.text().cloned(),
            page: embed.content.page().cloned(),
            mind_map: None,
            sound: embed.sound_label(),
            page_width: window,
            left: rect[0],
            top: rect[1],
            right: rect[2],
            bottom: rect[3],
            sheet: source.sheet.map(|i| i as u32),
            overflow: clip.is_some_and(|sheet| !inside(rect, sheet)),
            damaged: embed.damaged,
            ink_from: 0,
        }, w.max(h) < DEEP_INK_UNITS))
    })
}

fn placed_embeds<'a>(plan: &'a Plan<'a>) -> impl Iterator<Item = (ExportEmbed, bool)> + 'a {
    plan.sources.iter().flat_map(move |source| source_embeds(plan, source).map(|(_, embed, deep)| (embed, deep)))
}

fn png_size(size_px: [f64; 2], cap_pixels: u32) -> (u32, u32, bool) {
    let [w, h] = size_px;
    if !(w > 0.0 && h > 0.0 && w.is_finite() && h.is_finite()) { return (0, 0, false); }
    let side = |scale: f64| ((w * scale).ceil().max(1.0) as u32, (h * scale).ceil().max(1.0) as u32);
    let scale = PNG_SCALE.min(f64::from(MAX_PNG_SIDE) / w.max(h));
    let (fw, fh) = side(scale);
    let cap = u64::from(cap_pixels.max(1));
    if u64::from(fw) * u64::from(fh) <= cap { return (fw, fh, false); }
    let mut limited = scale * (cap as f64 / (w * scale * h * scale)).sqrt();
    loop {
        let (lw, lh) = side(limited);
        if u64::from(lw) * u64::from(lh) <= cap { return (lw, lh, true); }
        limited *= 0.999;
    }
}

pub fn survey(
    snapshot: &ExportSnapshot,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    format: ExportFormat,
    png_cap_px: u32,
) -> ExportSurvey {
    if format == ExportFormat::Canvelis {
        let document = &snapshot.document;
        let has_ink = document.scene.has_ink() || document.pages.iter().any(|p| p.scene.has_ink());
        return ExportSurvey { has_ink: has_ink || !document.floating_embeds.is_empty(), deep_ink_count: 0,
            has_deep_embed: false, floating_left_out: 0, png_width: 0, png_height: 0, png_limited: false };
    }
    let layout = layout(snapshot, range, page_from, page_to, format.unit());
    let (mut has_ink, mut deep_ink_count) = (false, 0u32);
    let mut has_deep_embed = false;
    for plan in &layout.pages {
        for (_, deep) in placed_embeds(plan) {
            has_ink = true;
            has_deep_embed |= deep;
            deep_ink_count += u32::from(deep);
        }
        each_stroke(plan, |placed| {
            has_ink = true;
            if placed.deep { deep_ink_count += 1; }
        });
    }
    let stack_px = layout.stack.map(|v| v / layout.unit_per_px);
    let (png_width, png_height, png_limited) = png_size(stack_px, png_cap_px);
    ExportSurvey { has_ink, deep_ink_count, has_deep_embed,
        floating_left_out: snapshot.document.floating_embeds.len() as u32, png_width, png_height, png_limited }
}

fn add_run(strokes: &mut Vec<ExportStroke>, mesh: &Mesh, placed: &Placed, group: &mut Option<u32>,
    mark: canvas_model::shape::MeshMark, run_floor: usize, fill: Option<u32>) {
    let index_count = mesh.indices.len() - mark.index_start;
    if index_count == 0 { return; }
    let outline_count = mesh.outline_counts.len() - mark.outline_start;
    let highlighter = fill.is_none() && placed.stroke.style.kind == BrushKind::Highlight;
    let color = fill.unwrap_or(placed.stroke.style.color);
    let sheet = placed.sheet.map(|s| s as u32);
    let mut b = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
    for v in mesh.vertices[mark.vertex_start * 2..].as_chunks::<2>().0 {
        b = [b[0].min(v[0]), b[1].min(v[1]), b[2].max(v[0]), b[3].max(v[1])];
    }
    let same_group = *group == Some(placed.stroke.group);
    *group = Some(placed.stroke.group);
    if strokes.len() > run_floor {
        if let Some(last) = strokes.last_mut() {
            if last.color == color && last.highlighter == highlighter && last.sheet == sheet
                && last.overflow == placed.overflow && (!highlighter || same_group) {
                last.index_count += index_count as u32;
                last.outline_count += outline_count as u32;
                for axis in 0..2 {
                    last.bounds[axis] = last.bounds[axis].min(b[axis]);
                    last.bounds[axis + 2] = last.bounds[axis + 2].max(b[axis + 2]);
                }
                return;
            }
        }
    }
    strokes.push(ExportStroke {
        color,
        highlighter,
        sheet,
        overflow: placed.overflow,
        index_start: mark.index_start as u32,
        index_count: index_count as u32,
        outline_start: mark.outline_start as u32,
        outline_count: outline_count as u32,
        outline_point_start: mark.outline_point_start as u32,
        bounds: b.to_vec(),
    });
}

pub fn geometry(
    snapshot: &ExportSnapshot,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> ExportGeometry {
    let layout = layout(snapshot, range, page_from, page_to, unit);
    let mut dropped_deep_ink = 0u32;
    let mut pages = Vec::with_capacity(layout.pages.len());
    let mut stroke_mesh = Mesh::default();
    let mut points = Vec::new();
    for plan in &layout.pages {
        let mut mesh = Mesh::default();
        let mut strokes = Vec::new();
        let mut embeds = Vec::new();
        let mut group = None;
        let mut run_floor = 0;
        for source in &plan.sources {
            let mut waiting = source_embeds(plan, source).map(|(raw, mut embed, deep)| {
                if !embed.damaged {
                    let target = [embed.left, embed.top, embed.right, embed.bottom];
                    embed.mind_map = ExportMap::from_content(&raw.content, target, plan.size, false);
                }
                (raw, embed, deep)
            }).peekable();
            for tile in source.scene.drawing_tiles() {
                while let Some((_, mut embed, _)) = waiting.next_if(|(raw, ..)| raw.order <= tile.order) {
                    embed.ink_from = strokes.len() as u32;
                    run_floor = strokes.len();
                    embeds.push(embed);
                }
                tile_strokes(plan, source, tile, |placed| {
                    if placed.deep {
                        dropped_deep_ink += 1;
                        return;
                    }
                    let path = placed.stroke.points_in(&mut points);
                    for fill in placed.stroke.style.fill_color().into_iter().map(Some).chain([None]) {
                        stroke_mesh.clear();
                        if fill.is_some() {
                            stroke_mesh.append_fill(path, placed.stroke.offset, false);
                        } else {
                            stroke_mesh.append_ink(path, placed.stroke.offset, placed.stroke.style.dash, false);
                        }
                        let mark = mesh.mark();
                        if let Some(view) = placed.exact {
                            view.append_clipped(&stroke_mesh, &mut mesh);
                        } else {
                            let base = u32::try_from(mark.vertex_start).expect("mesh too large");
                            for v in stroke_mesh.vertices.as_chunks::<2>().0 {
                                mesh.vertices.push((f64::from(v[0]) * placed.scale + placed.offset[0]) as f32);
                                mesh.vertices.push((f64::from(v[1]) * placed.scale + placed.offset[1]) as f32);
                            }
                            mesh.indices.extend(stroke_mesh.indices.iter().map(|i| i + base));
                            for v in stroke_mesh.outline_points.as_chunks::<2>().0 {
                                mesh.outline_points.push((f64::from(v[0]) * placed.scale + placed.offset[0]) as f32);
                                mesh.outline_points.push((f64::from(v[1]) * placed.scale + placed.offset[1]) as f32);
                            }
                            mesh.outline_counts.extend_from_slice(&stroke_mesh.outline_counts);
                        }
                        add_run(&mut strokes, &mesh, &placed, &mut group, mark, run_floor, fill);
                    }
                });
            }
            for (_, mut embed, _) in waiting {
                embed.ink_from = strokes.len() as u32;
                run_floor = strokes.len();
                embeds.push(embed);
            }
        }
        pages.push(ExportPage {
            width: plan.size[0],
            height: plan.size[1],
            left: plan.at[0],
            top: plan.at[1],
            desk: plan.desk,
            infinite_paper: plan.infinite_paper.clone(),
            sheets: plan.sheets.clone(),
            embeds,
            mesh,
            strokes,
        });
    }
    let used: HashSet<u32> = pages.iter()
        .flat_map(|p| p.sheets.iter().map(|s| &s.paper).chain(p.infinite_paper.iter().map(|i| &i.paper)))
        .filter(|paper| paper.pattern == PaperPattern::CustomImage)
        .filter_map(|paper| paper.image_asset_id)
        .chain(pages.iter().flat_map(|page| &page.embeds).filter(|embed| !embed.damaged && embed.pdf.is_none() && embed.text.is_none() && embed.page.is_none() && embed.mind_map.is_none() && embed.sound.is_none()).map(|embed| embed.asset_id))
        .chain(pages.iter().flat_map(|page| &page.embeds).flat_map(|embed| embed.page.iter().flat_map(|p| p.images.iter().copied())))
        .chain(pages.iter().flat_map(|page| &page.embeds).filter_map(|e| e.mind_map.as_ref()).flat_map(ExportMap::photos))
        .collect();
    let images = snapshot.document.assets.iter().filter(|a| used.contains(&a.id)).map(|a| ExportImage {
        asset_id: a.id,
        jpeg: a.mime == ImageMime::Jpeg,
        width_px: a.width_px,
        height_px: a.height_px,
        bytes: Arc::clone(&a.bytes),
    }).collect();
    ExportGeometry {
        pages,
        dropped_deep_ink,
        unit_per_px: layout.unit_per_px,
        stack_width: layout.stack[0],
        stack_height: layout.stack[1],
        images,
    }
}

pub fn encode_jpeg(rgba: &[u8], width: u16, height: u16) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    jpeg_encoder::Encoder::new(&mut bytes, 90)
        .encode(rgba, width, height, jpeg_encoder::ColorType::Rgba)
        .ok()
        .map(|_| bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn visual_without_a_picture_cannot_export_a_different_picture() {
        let mut meta = canvas_format::DocumentMeta::infinite_default();
        for (id, picture) in [(1, Some(7)), (!7, None)] {
            meta.embeds.push(Embed {
                id, name: "Example".into(), order: Default::default(), damaged: false,
                content: canvas_model::embed::EmbedContent::Visual { versions: [Arc::from("html")].into(), shown: 0, picture },
                place: EmbedPlace::Pinned { origin: CanvasPos::default(), size: [200.0, 100.0], window: 200.0 },
            });
        }
        let document = canvas_format::snapshot_of(vec![], vec![], meta).into();
        let snapshot = ExportSnapshot { document, camera: Camera::default(), viewport: [800.0, 600.0] };
        let out = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
        assert_eq!(out.pages[0].embeds.iter().map(|e| e.asset_id).collect::<Vec<_>>(), [7, 0]);
    }

    #[test]
    fn png_size_keeps_the_desktop_side_and_the_device_pixel_cap() {
        assert_eq!(png_size([1000.0, 800.0], u32::MAX), (2000, 1600, false));
        assert_eq!(png_size([12_000.0, 3_000.0], 16_384 * 16_384), (16_384, 4_096, false));
        let (w, h, limited) = png_size([10_000.0, 10_000.0], 64_000_000);
        assert!(limited && u64::from(w) * u64::from(h) <= 64_000_000 && w == h && w > 7_900, "{w} {h}");
        assert_eq!(png_size([0.0, 10.0], 100), (0, 0, false));
    }
}
