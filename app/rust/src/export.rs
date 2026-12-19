use std::collections::HashSet;
use std::sync::Arc;

use crate::api::{
    effective_spacing_mm, normalize_scale_to_camera, page_camera_for, page_rects, PaperPattern,
    PaperSpecOut, SpaceKind,
};
use crate::coords::{cell_scale, Camera, CanvasPos};
use crate::document::{DocumentMeta, DocumentStroke, DocumentTile, ImageMime, PAGE_GAP_PX};
use crate::embed::{pinned_rects, Embed, EmbedContent};
use crate::exact::ExactView;
use crate::scene::{compute_infinite_pattern, InfinitePatternFrame, Scene};
use crate::stroke::{BrushKind, Mesh};

/// Ink thinner than this in export units is too deep for other apps to draw.
pub const DEEP_INK_UNITS: f64 = 1.0 / 64.0;
/// Acrobat's largest page side in points; content pages are scaled to fit inside it.
pub const MAX_PAGE_PT: f64 = 14_400.0;
/// The longest side of any exported image.
pub const MAX_PNG_SIDE: u32 = 16_384;
/// Image pixels per screen pixel, as the screen image is saved.
pub const PNG_SCALE: f64 = 2.0;
/// The space left around the ink when the whole canvas is framed, in screen pixels.
pub const WHOLE_CANVAS_MARGIN_PX: f64 = 24.0;
/// The plain backdrop behind page sheets in a file, whatever the app theme.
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

/// Points for PDF; screen pixels for SVG and PNG.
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

/// The canvas as it was when Export was pressed. Later edits do not reach it.
#[flutter_rust_bridge::frb(opaque)]
pub struct ExportSnapshotHandle(Arc<Snapshot>);

pub(crate) struct Snapshot {
    pub(crate) tiles: Vec<DocumentTile>,
    pub(crate) camera: Camera,
    pub(crate) viewport: [f64; 2],
    pub(crate) meta: DocumentMeta,
}

impl ExportSnapshotHandle {
    pub(crate) fn new(snapshot: Snapshot) -> Self { Self(Arc::new(snapshot)) }
}

/// What the Export sheet shows before anything is written.
#[derive(Clone, Debug, PartialEq)]
pub struct ExportSurvey {
    pub has_ink: bool,
    /// Items in the range too small for other apps to draw.
    pub deep_ink_count: u32,
    pub has_deep_embed: bool,
    pub floating_left_out: u32,
    pub png_width: u32,
    pub png_height: u32,
    /// The image is smaller than it would be because of this device's pixel cap.
    pub png_limited: bool,
}

/// The paper of an infinite canvas behind a page, its pattern in screen pixels.
#[derive(Clone, Debug, PartialEq)]
pub struct ExportInfinitePaper {
    pub paper: PaperSpecOut,
    pub pattern: Option<InfinitePatternFrame>,
}

/// One page sheet drawn on an export page, in export units.
#[derive(Clone, Debug, PartialEq)]
pub struct ExportSheet {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub width_mm: f64,
    pub height_mm: f64,
    pub paper: PaperSpecOut,
    /// Draw the thin page edge around the sheet, as the screen does.
    pub edge: bool,
}

/// A run of the page mesh painted one way: neighboring pens of one color, or one highlighter.
#[derive(Clone, Debug, PartialEq)]
pub struct ExportStroke {
    pub color: u32,
    pub highlighter: bool,
    /// The sheet this ink belongs to and is clipped to; none on an infinite canvas.
    pub sheet: Option<u32>,
    /// Some of it lies outside its sheet, where the screen shows it faint.
    pub overflow: bool,
    pub index_start: u32,
    pub index_count: u32,
    pub outline_start: u32,
    pub outline_count: u32,
    pub outline_point_start: u32,
    /// Left, top, right, bottom around the run's vertices.
    pub bounds: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportPage {
    pub width: f64,
    pub height: f64,
    /// Where this page sits when every page is drawn on one image.
    pub left: f64,
    pub top: f64,
    /// The backdrop filling the page behind its sheets.
    pub desk: Option<u32>,
    pub infinite_paper: Option<ExportInfinitePaper>,
    pub sheets: Vec<ExportSheet>,
    pub embeds: Vec<ExportEmbed>,
    /// Triangles in export units from the page's top left.
    pub mesh: Mesh,
    pub strokes: Vec<ExportStroke>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportEmbed {
    pub asset_id: u32,
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub sheet: Option<u32>,
    pub overflow: bool,
    pub damaged: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportImage {
    pub asset_id: u32,
    pub jpeg: bool,
    pub width_px: u32,
    pub height_px: u32,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ExportGeometry {
    pub pages: Vec<ExportPage>,
    pub dropped_deep_ink: u32,
    /// Export units per screen pixel; paper patterns and page edges are sized in screen pixels.
    pub unit_per_px: f64,
    /// The size of one image holding every page, stacked with the screen's gap.
    pub stack_width: f64,
    pub stack_height: f64,
    pub images: Vec<ExportImage>,
}

struct Source<'a> {
    tiles: &'a [DocumentTile],
    embeds: &'a [Embed],
    camera: Camera,
    sheet: Option<usize>,
}

struct Plan<'a> {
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

/// Where a stroke lands on an export page and how it is placed.
struct Placed<'a> {
    stroke: &'a DocumentStroke,
    scale: f64,
    offset: [f64; 2],
    exact: Option<&'a ExactView>,
    sheet: Option<usize>,
    overflow: bool,
    deep: bool,
}

fn local_bounds(stroke: &DocumentStroke) -> [f32; 4] {
    let mut b = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
    for p in stroke.points.iter() {
        b[0] = b[0].min(p.x - p.width / 2.0 + stroke.offset[0]);
        b[1] = b[1].min(p.y - p.width / 2.0 + stroke.offset[1]);
        b[2] = b[2].max(p.x + p.width / 2.0 + stroke.offset[0]);
        b[3] = b[3].max(p.y + p.width / 2.0 + stroke.offset[1]);
    }
    b
}

fn overlaps(a: [f64; 4], b: [f64; 4]) -> bool {
    a[0] <= b[2] && a[2] >= b[0] && a[1] <= b[3] && a[3] >= b[1]
}

fn inside(a: [f64; 4], b: [f64; 4]) -> bool {
    a[0] >= b[0] && a[1] >= b[1] && a[2] <= b[2] && a[3] <= b[3]
}

fn sheet_rect(sheet: &ExportSheet) -> [f64; 4] { [sheet.left, sheet.top, sheet.right, sheet.bottom] }

fn scene_of(tiles: &[DocumentTile], embeds: &[Embed]) -> Scene {
    let mut scene = Scene::default();
    scene.load_document(tiles.to_vec());
    scene.embeds = embeds.to_vec();
    scene
}

/// A camera in screen pixels framing `bounds` (relative to `origin` at `level`, zoom 1) with a
/// margin: the ink keeps the size it has on screen, at least the screen's size and at most the
/// largest PDF page.
fn whole_frame(snapshot: &Snapshot, origin: &CanvasPos, level: i64, bounds: [f64; 4]) -> (Camera, [f64; 2]) {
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

fn infinite_paper(paper: &PaperSpecOut, camera_px: &Camera, size_px: [f64; 2]) -> ExportInfinitePaper {
    ExportInfinitePaper {
        paper: paper.clone(),
        pattern: (paper.pattern != PaperPattern::Blank)
            .then(|| compute_infinite_pattern(camera_px, size_px, effective_spacing_mm(paper))),
    }
}

fn layout<'a>(
    snapshot: &'a Snapshot,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> Layout<'a> {
    let u = unit.per_px();
    let one = |plan: Plan<'a>| -> Layout<'a> { Layout { stack: plan.size, pages: vec![plan], unit_per_px: u } };
    match snapshot.meta.space_kind {
        SpaceKind::Infinite => {
            let (camera_px, size_px) = match range {
                ExportRange::Screen => (snapshot.camera.clone(), snapshot.viewport),
                ExportRange::AllPages | ExportRange::PageRange | ExportRange::WholeCanvas => {
                    match scene_of(&snapshot.tiles, &snapshot.meta.embeds).fit_bounds(&snapshot.camera) {
                        Some((origin, level, bounds)) => whole_frame(snapshot, &origin, level, bounds),
                        None => (snapshot.camera.clone(), snapshot.viewport),
                    }
                }
            };
            let camera = in_units(&camera_px, u);
            one(Plan {
                size: size_px.map(|v| v * u),
                at: [0.0, 0.0],
                desk: None,
                infinite_paper: Some(infinite_paper(&snapshot.meta.default_paper, &camera_px, size_px)),
                sheets: Vec::new(),
                sources: vec![Source { tiles: &snapshot.tiles, embeds: &snapshot.meta.embeds, camera, sheet: None }],
            })
        }
        SpaceKind::Pages => {
            let pages = &snapshot.meta.pages;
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
                            tiles: &page.tiles,
                            embeds: &page.embeds,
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
                        let ink = scene_of(&page.tiles, &page.embeds).content_bounds(&origin, 0, 1.0)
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
                sources.push(Source { tiles: &page.tiles, embeds: &page.embeds, camera: page_camera, sheet });
            }
            one(Plan {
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

/// Calls `visit` with every stroke of `plan` that lies in its frame, in paint order.
fn each_stroke<'a>(plan: &'a Plan<'a>, mut visit: impl FnMut(Placed<'_>)) {
    let frame = [0.0, 0.0, plan.size[0], plan.size[1]];
    for source in &plan.sources {
        let clip = source.sheet.map(|i| sheet_rect(&plan.sheets[i]));
        for tile in source.tiles {
            let scale = cell_scale(tile.origin.level, source.camera.view_level, source.camera.zoom);
            let offset = source.camera.canvas_to_screen(&tile.origin, plan.size[0], plan.size[1]);
            let exact = (scale > MAGNIFIED).then(|| ExactView::new(&source.camera, &tile.origin, plan.size[0], plan.size[1]));
            for stroke in &tile.strokes {
                if stroke.points.is_empty() { continue; }
                let local = local_bounds(stroke);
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
                let width = stroke.points.iter().map(|p| f64::from(p.width)).fold(0.0, f64::max) * scale;
                let deep = width.is_nan() || width < DEEP_INK_UNITS;
                let overflow = clip.is_some_and(|c| !inside(if finite { b } else { frame }, c));
                visit(Placed { stroke, scale, offset, exact: exact.as_ref(), sheet: source.sheet, overflow, deep });
            }
        }
    }
}

fn placed_embeds<'a>(plan: &'a Plan<'a>) -> impl Iterator<Item = (ExportEmbed, bool)> + 'a {
    let frame = [0.0, 0.0, plan.size[0], plan.size[1]];
    plan.sources.iter().flat_map(move |source| {
        let clip = source.sheet.map(|i| sheet_rect(&plan.sheets[i]));
        pinned_rects(source.embeds, &source.camera, plan.size).filter_map(move |(embed, [x, y, w, h])| {
            let rect = [x, y, x + w, y + h];
            if !rect.iter().all(|v| v.is_finite()) || !overlaps(rect, frame) {
                return None;
            }
            let EmbedContent::Image { asset_id } = embed.content;
            Some((ExportEmbed {
                asset_id,
                left: rect[0],
                top: rect[1],
                right: rect[2],
                bottom: rect[3],
                sheet: source.sheet.map(|i| i as u32),
                overflow: clip.is_some_and(|sheet| !inside(rect, sheet)),
                damaged: embed.damaged,
            }, w.max(h) < DEEP_INK_UNITS))
        })
    })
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

pub(crate) fn survey(
    snapshot: &Snapshot,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    format: ExportFormat,
    png_cap_px: u32,
) -> ExportSurvey {
    if format == ExportFormat::Canvelis {
        let has_ink = scene_of(&snapshot.tiles, &snapshot.meta.embeds).has_ink()
            || snapshot.meta.pages.iter().any(|p| scene_of(&p.tiles, &p.embeds).has_ink());
        return ExportSurvey { has_ink: has_ink || !snapshot.meta.floating_embeds.is_empty(), deep_ink_count: 0,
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
        floating_left_out: snapshot.meta.floating_embeds.len() as u32, png_width, png_height, png_limited }
}

fn add_run(strokes: &mut Vec<ExportStroke>, mesh: &Mesh, placed: &Placed, group: &mut Option<u32>,
    mark: crate::stroke::MeshMark) {
    let index_count = mesh.indices.len() - mark.index_start;
    if index_count == 0 { return; }
    let outline_count = mesh.outline_counts.len() - mark.outline_start;
    let highlighter = placed.stroke.style.kind == BrushKind::Highlight;
    let sheet = placed.sheet.map(|s| s as u32);
    let mut b = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
    for v in mesh.vertices[mark.vertex_start * 2..].as_chunks::<2>().0 {
        b = [b[0].min(v[0]), b[1].min(v[1]), b[2].max(v[0]), b[3].max(v[1])];
    }
    let same_group = *group == Some(placed.stroke.group);
    *group = Some(placed.stroke.group);
    if let Some(last) = strokes.last_mut() {
        if last.color == placed.stroke.style.color && last.highlighter == highlighter && last.sheet == sheet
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
    strokes.push(ExportStroke {
        color: placed.stroke.style.color,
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

pub(crate) fn geometry(
    snapshot: &Snapshot,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> ExportGeometry {
    let layout = layout(snapshot, range, page_from, page_to, unit);
    let mut dropped_deep_ink = 0u32;
    let mut pages = Vec::with_capacity(layout.pages.len());
    let mut stroke_mesh = Mesh::default();
    for plan in &layout.pages {
        let mut mesh = Mesh::default();
        let mut strokes = Vec::new();
        let mut group = None;
        each_stroke(plan, |placed| {
            if placed.deep {
                dropped_deep_ink += 1;
                return;
            }
            stroke_mesh.clear();
            stroke_mesh.append_points(&placed.stroke.points, placed.stroke.offset);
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
            add_run(&mut strokes, &mesh, &placed, &mut group, mark);
        });
        let embeds = placed_embeds(plan).map(|(embed, _)| embed).collect();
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
        .chain(pages.iter().flat_map(|page| &page.embeds).filter(|embed| !embed.damaged).map(|embed| embed.asset_id))
        .collect();
    let images = snapshot.meta.assets.iter().filter(|a| used.contains(&a.id)).map(|a| ExportImage {
        asset_id: a.id,
        jpeg: a.mime == ImageMime::Jpeg,
        width_px: a.width_px,
        height_px: a.height_px,
        bytes: a.bytes.to_vec(),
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

pub fn export_survey_of(
    handle: &ExportSnapshotHandle,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    format: ExportFormat,
    png_cap_px: u32,
) -> ExportSurvey {
    survey(&handle.0, range, page_from, page_to, format, png_cap_px)
}

pub fn export_geometry_of(
    handle: &ExportSnapshotHandle,
    range: ExportRange,
    page_from: Option<u32>,
    page_to: Option<u32>,
    unit: ExportUnit,
) -> ExportGeometry {
    geometry(&handle.0, range, page_from, page_to, unit)
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;
    use crate::api::{Core, CoverSpecOut, NewCanvasConfig, Tool};

    const VIEW: [f64; 2] = [1000.0, 800.0];

    fn draw(core: &mut Core, id: u64, points: &[[f64; 2]]) {
        core.pointer_down(id, points[0][0], points[0][1], None, 0);
        for (i, p) in points.iter().enumerate().skip(1) {
            core.pointer_move(id, p[0], p[1], None, i as u64 * 4_000);
        }
        core.pointer_up(id, points.len() as u64 * 4_000);
    }

    fn pen(core: &mut Core, color: u32) { core.set_pen_style(color, 3.0); }

    fn grow(boxes: &mut HashMap<u32, [f64; 4]>, color: u32, x: f64, y: f64) {
        let b = boxes.entry(color).or_insert([f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY]);
        *b = [b[0].min(x), b[1].min(y), b[2].max(x), b[3].max(y)];
    }

    fn clamp(b: [f64; 4], size: [f64; 2]) -> [f64; 4] {
        [b[0].clamp(0.0, size[0]), b[1].clamp(0.0, size[1]), b[2].clamp(0.0, size[0]), b[3].clamp(0.0, size[1])]
    }

    /// Each color's ink on screen, as screen pixel boxes cut to the view.
    fn screen_boxes(core: &mut Core) -> HashMap<u32, [f64; 4]> {
        core.invalidate_tiles();
        let frame = core.frame(VIEW[0], VIEW[1], 16_667);
        let mut boxes = HashMap::new();
        for tile in frame.tiles.iter().chain(frame.pages.iter().flat_map(|p| p.tiles.iter())) {
            let (mesh, runs) = (tile.changed_mesh.as_ref().unwrap(), tile.changed_styles.as_ref().unwrap());
            let t = tile.transform;
            for run in runs {
                for &i in &mesh.indices[run.index_start as usize..(run.index_start + run.index_count) as usize] {
                    let v = [mesh.vertices[i as usize * 2], mesh.vertices[i as usize * 2 + 1]];
                    grow(&mut boxes, run.color, f64::from(v[0] * t.scale + t.translate_x),
                        f64::from(v[1] * t.scale + t.translate_y));
                }
            }
        }
        boxes.into_iter().map(|(c, b)| (c, clamp(b, VIEW))).collect()
    }

    /// Each color's ink on an export page, as boxes in export units cut to the page.
    fn page_boxes(page: &ExportPage) -> HashMap<u32, [f64; 4]> {
        let mut boxes = HashMap::new();
        for run in &page.strokes {
            for &i in &page.mesh.indices[run.index_start as usize..(run.index_start + run.index_count) as usize] {
                grow(&mut boxes, run.color, f64::from(page.mesh.vertices[i as usize * 2]),
                    f64::from(page.mesh.vertices[i as usize * 2 + 1]));
            }
        }
        boxes.into_iter().map(|(c, b)| (c, clamp(b, [page.width, page.height]))).collect()
    }

    fn snapshot(core: &Core) -> ExportSnapshotHandle { core.export_snapshot(VIEW[0], VIEW[1]) }

    /// Compares the screen and the screen export in pixels and points; returns the colors compared.
    fn assert_placed_like_screen(core: &mut Core) -> Vec<u32> {
        let screen = screen_boxes(core);
        let handle = snapshot(core);
        for unit in [ExportUnit::Px, ExportUnit::Pt] {
            let g = export_geometry_of(&handle, ExportRange::Screen, None, None, unit);
            let k = g.unit_per_px;
            let page = &g.pages[0];
            assert_eq!([page.width, page.height], [VIEW[0] * k, VIEW[1] * k]);
            let exported = page_boxes(page);
            assert_eq!(exported.keys().collect::<std::collections::BTreeSet<_>>(),
                screen.keys().collect::<std::collections::BTreeSet<_>>(), "{unit:?}");
            for (color, b) in &screen {
                let e = exported[color];
                for axis in 0..4 {
                    assert!((e[axis] - b[axis] * k).abs() <= 0.1, "{unit:?} {color:x}: {e:?} vs {b:?}");
                }
            }
        }
        let mut colors: Vec<u32> = screen.into_keys().collect();
        colors.sort_unstable();
        colors
    }

    fn pinned_image(id: u32, at: [f64; 2], size: [f64; 2]) -> Embed {
        Embed {
            id,
            name: format!("Image {id}"),
            content: EmbedContent::Image { asset_id: id },
            place: crate::embed::EmbedPlace::Pinned {
                origin: CanvasPos::default().shifted(at),
                size,
            },
            damaged: false,
        }
    }

    #[test]
    fn page_export_keeps_pinned_order_and_sheet_clip_and_counts_all_floating_states() {
        use crate::embed::{EmbedPlace, FloatingState};
        let (tiles, camera, _, mut meta) = pages_core(2).snapshot_for_save();
        meta.pages[0].embeds = vec![
            pinned_image(2, [-16.0, 20.0], [64.0, 48.0]),
            pinned_image(1, [10.0, 30.0], [64.0, 48.0]),
            pinned_image(3, [20.0, 40.0], [0.001, 0.001]),
        ];
        for (id, state) in (4..).zip([FloatingState::Open, FloatingState::Minimized, FloatingState::Closed]) {
            let mut embed = pinned_image(id, [0.0; 2], [1.0; 2]);
            embed.place = EmbedPlace::Floating { rect: [10.0, 10.0, 1.0, 1.0], state };
            meta.floating_embeds.push(embed);
        }
        let snapshot = Snapshot { tiles, camera, viewport: VIEW, meta };
        let out = geometry(&snapshot, ExportRange::AllPages, None, None, ExportUnit::Px);
        let embeds = &out.pages[0].embeds;
        assert_eq!(embeds.iter().map(|e| e.asset_id).collect::<Vec<_>>(), [2, 1, 3]);
        assert_eq!(embeds[0].sheet, Some(0));
        assert!(embeds[0].overflow && !embeds[1].overflow);
        for (actual, expected) in [embeds[0].left, embeds[0].top, embeds[0].right, embeds[0].bottom]
            .into_iter().zip([-16.0, 20.0, 48.0, 68.0]) {
            assert!((actual - expected).abs() < 0.001);
        }
        assert!(out.pages[1].embeds.is_empty());
        assert_eq!(out.dropped_deep_ink, 0);
        let first = survey(&snapshot, ExportRange::PageRange, Some(1), Some(1), ExportFormat::Pdf, u32::MAX);
        assert!(first.has_ink && first.has_deep_embed);
        assert_eq!((first.deep_ink_count, first.floating_left_out), (1, 3));
        let second = survey(&snapshot, ExportRange::PageRange, Some(2), Some(2), ExportFormat::Svg, u32::MAX);
        assert!(!second.has_ink && !second.has_deep_embed);
        assert_eq!((second.deep_ink_count, second.floating_left_out), (0, 3));
        let copy = survey(&snapshot, ExportRange::WholeCanvas, None, None, ExportFormat::Canvelis, u32::MAX);
        assert!(copy.has_ink);
        assert_eq!(copy.floating_left_out, 0);
    }

    #[test]
    fn whole_infinite_canvas_frames_a_pinned_image_outside_the_saved_view() {
        let mut meta = DocumentMeta::infinite_default();
        meta.embeds.push(pinned_image(1, [5000.0, 5000.0], [64.0, 48.0]));
        let snapshot = Snapshot { tiles: vec![], camera: Camera::default(), viewport: VIEW, meta };
        let screen = geometry(&snapshot, ExportRange::Screen, None, None, ExportUnit::Px);
        assert!(screen.pages[0].embeds.is_empty());
        let whole = geometry(&snapshot, ExportRange::WholeCanvas, None, None, ExportUnit::Px);
        let page = &whole.pages[0];
        let [image] = page.embeds.as_slice() else { panic!("expected one exported image"); };
        assert!(image.left > 0.0 && image.top > 0.0 && image.right < page.width && image.bottom < page.height);
        assert!(((image.right - image.left) / (image.bottom - image.top) - 4.0 / 3.0).abs() < 1e-8);
    }

    #[test]
    fn strokes_two_levels_apart_land_where_the_screen_shows_them() {
        let mut core = Core::default();
        core.frame(VIEW[0], VIEW[1], 16_667);
        let [a, b, c] = [0xFF10_0000_u32, 0xFF00_2000, 0xFF00_0030];
        pen(&mut core, a);
        draw(&mut core, 1, &[[300.0, 400.0], [500.0, 420.0], [700.0, 400.0]]);
        assert_eq!(assert_placed_like_screen(&mut core), vec![a]);

        let edge = [500.0, 418.5];
        core.zoom_at(edge[0], edge[1], 65_536.0 * 4.0);
        assert_eq!(core.camera.view_level, 1);
        pen(&mut core, b);
        draw(&mut core, 2, &[[420.0, 300.0], [500.0, 260.0], [580.0, 300.0]]);
        core.zoom_at(edge[0], edge[1], 65_536.0);
        assert_eq!(core.camera.view_level, 2);
        pen(&mut core, c);
        draw(&mut core, 3, &[[450.0, 350.0], [520.0, 330.0], [550.0, 350.0]]);
        assert_eq!(assert_placed_like_screen(&mut core), vec![c, a], "level L and L+2 in one frame");

        core.pan(37.25, -12.5);
        assert_eq!(assert_placed_like_screen(&mut core), vec![c, a]);
        core.zoom_at(edge[0], edge[1], 1.0 / 65_536.0);
        let colors = assert_placed_like_screen(&mut core);
        assert!(colors.contains(&b) && colors.contains(&a), "{colors:x?}");
        assert_eq!(export_survey_of(&snapshot(&core), ExportRange::Screen, None, None, ExportFormat::Pdf, u32::MAX).deep_ink_count, 1,
            "the stroke drawn a level deeper is far too thin here");
    }

    #[test]
    fn deep_ink_at_a_thousandth_and_a_millionth_is_counted_and_left_out() {
        let mut core = Core::default();
        core.frame(VIEW[0], VIEW[1], 16_667);
        draw(&mut core, 1, &[[300.0, 400.0], [700.0, 400.0]]);
        core.zoom_at(500.0, 400.0, 1_000.0);
        draw(&mut core, 2, &[[450.0, 400.0], [550.0, 400.0]]);
        core.zoom_at(500.0, 400.0, 1_000.0);
        draw(&mut core, 3, &[[450.0, 400.0], [550.0, 400.0]]);
        core.zoom_at(500.0, 400.0, 1e-6);

        let handle = snapshot(&core);
        for range in [ExportRange::Screen, ExportRange::WholeCanvas] {
            for format in [ExportFormat::Pdf, ExportFormat::Svg, ExportFormat::Png] {
                let survey = export_survey_of(&handle, range, None, None, format, u32::MAX);
                assert!(survey.has_ink);
                assert_eq!(survey.deep_ink_count, 2, "{range:?} {format:?}");
            }
            let g = export_geometry_of(&handle, range, None, None, ExportUnit::Pt);
            assert_eq!(g.dropped_deep_ink, 2);
            assert_eq!(g.pages[0].strokes.len(), 1);
        }

        core.zoom_at(500.0, 400.0, 1_000.0);
        let deeper = snapshot(&core);
        assert_eq!(export_survey_of(&deeper, ExportRange::Screen, None, None, ExportFormat::Pdf, u32::MAX).deep_ink_count, 1,
            "at 1,000× only the millionth stroke is too thin");
        assert_eq!(export_geometry_of(&deeper, ExportRange::Screen, None, None, ExportUnit::Pt).pages[0].strokes.len(), 1,
            "the first and second strokes share a color and become one run");
    }

    #[test]
    fn erased_strokes_never_appear_and_undo_brings_them_back() {
        let mut core = Core::default();
        core.frame(VIEW[0], VIEW[1], 16_667);
        pen(&mut core, 0xFF11_1111);
        draw(&mut core, 1, &[[300.0, 300.0], [700.0, 300.0]]);
        pen(&mut core, 0xFF22_2222);
        draw(&mut core, 2, &[[300.0, 500.0], [700.0, 500.0]]);
        core.set_tool(Tool::EraseStroke);
        draw(&mut core, 3, &[[500.0, 280.0], [500.0, 320.0]]);

        let colors = |core: &Core| -> Vec<u32> {
            let g = export_geometry_of(&snapshot(core), ExportRange::WholeCanvas, None, None, ExportUnit::Px);
            g.pages[0].strokes.iter().map(|s| s.color).collect()
        };
        assert_eq!(colors(&core), vec![0xFF22_2222]);
        core.undo();
        assert_eq!(colors(&core), vec![0xFF11_1111, 0xFF22_2222]);
    }

    #[test]
    fn edits_after_the_snapshot_do_not_reach_the_export() {
        let mut core = Core::default();
        core.frame(VIEW[0], VIEW[1], 16_667);
        draw(&mut core, 1, &[[300.0, 300.0], [700.0, 300.0]]);
        let handle = snapshot(&core);
        let before = export_geometry_of(&handle, ExportRange::Screen, None, None, ExportUnit::Pt);
        let survey = export_survey_of(&handle, ExportRange::WholeCanvas, None, None, ExportFormat::Png, u32::MAX);

        draw(&mut core, 2, &[[300.0, 500.0], [700.0, 500.0]]);
        core.set_tool(Tool::EraseStroke);
        draw(&mut core, 3, &[[500.0, 280.0], [500.0, 320.0]]);
        core.pan(100.0, 50.0);
        core.zoom_at(500.0, 400.0, 3.0);

        assert_eq!(export_geometry_of(&handle, ExportRange::Screen, None, None, ExportUnit::Pt), before);
        assert_eq!(export_survey_of(&handle, ExportRange::WholeCanvas, None, None, ExportFormat::Png, u32::MAX), survey);
        assert_eq!(before.pages[0].strokes.len(), 1);
    }

    #[test]
    fn an_empty_canvas_has_no_ink_and_the_screen_image_is_twice_the_view() {
        let core = Core::default();
        let survey = export_survey_of(&snapshot(&core), ExportRange::Screen, None, None, ExportFormat::Png, u32::MAX);
        assert_eq!(survey, ExportSurvey { has_ink: false, deep_ink_count: 0, has_deep_embed: false,
            floating_left_out: 0, png_width: 2000, png_height: 1600,
            png_limited: false });
        let canvelis = export_survey_of(&snapshot(&core), ExportRange::Screen, None, None, ExportFormat::Canvelis, u32::MAX);
        assert!(!canvelis.has_ink);
    }

    #[test]
    fn whole_canvas_frames_the_ink_with_a_margin() {
        let mut core = Core::default();
        core.frame(VIEW[0], VIEW[1], 16_667);
        draw(&mut core, 1, &[[100.0, 100.0], [300.0, 150.0]]);
        draw(&mut core, 2, &[[600.0, 500.0], [900.0, 700.0]]);
        let g = export_geometry_of(&snapshot(&core), ExportRange::WholeCanvas, None, None, ExportUnit::Px);
        let page = &g.pages[0];
        let b = page_boxes(page)[&StrokeStyleDefault::COLOR];
        let margin = WHOLE_CANVAS_MARGIN_PX;
        assert!((b[0] - margin).abs() < 0.5 && (b[1] - margin).abs() < 0.5, "{b:?}");
        assert!((page.width - b[2] - margin).abs() < 0.5 && (page.height - b[3] - margin).abs() < 0.5, "{b:?} {page:?}");
        assert!(page.width.max(page.height) >= VIEW[0] - 1.0, "never smaller than the screen");
        assert!(page.infinite_paper.is_some() && page.desk.is_none());
    }

    struct StrokeStyleDefault;
    impl StrokeStyleDefault { const COLOR: u32 = crate::stroke::DEFAULT_PEN_COLOR; }

    #[test]
    fn whole_canvas_pages_fit_the_largest_pdf_page() {
        let mut core = Core::default();
        core.frame(VIEW[0], VIEW[1], 16_667);
        draw(&mut core, 1, &[[490.0, 400.0], [510.0, 400.0]]);
        core.zoom_at(500.0, 400.0, 1.0 / 5_000.0);
        draw(&mut core, 2, &[[100.0, 100.0], [900.0, 700.0]]);
        core.zoom_at(500.0, 400.0, 5_000.0 * 2_000.0);
        let g = export_geometry_of(&snapshot(&core), ExportRange::WholeCanvas, None, None, ExportUnit::Pt);
        assert!(g.pages[0].width.max(g.pages[0].height) <= MAX_PAGE_PT + 1e-6, "{} {}", g.pages[0].width, g.pages[0].height);
    }

    fn pages_core(count: usize) -> Core {
        let mut core = Core::default();
        core.new_configured_canvas(NewCanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpecOut { pattern: PaperPattern::Lined, ..PaperSpecOut::default() },
            cover: CoverSpecOut::none(),
            assets: Vec::new(),
        });
        for _ in 1..count { core.add_page(true); }
        core.jump_to_page(0, 1);
        core.frame(VIEW[0], VIEW[1], 16_667);
        core
    }

    fn first_sheet(core: &mut Core) -> [f64; 4] {
        let r = &core.frame(VIEW[0], VIEW[1], 16_667).pages[0].rect_screen;
        [r[0], r[1], r[2], r[3]].map(f64::from)
    }

    #[test]
    fn page_screen_export_is_the_view_on_a_white_desk_with_page_edges() {
        let mut core = pages_core(2);
        let r = first_sheet(&mut core);
        let at = |x: f64, y: f64| [r[0] + (r[2] - r[0]) * x, r[1] + (r[3] - r[1]) * y];
        pen(&mut core, 0xFF00_00AA);
        draw(&mut core, 1, &[at(0.2, 0.2), at(0.6, 0.3)]);
        pen(&mut core, 0xFFAA_0000);
        draw(&mut core, 2, &[at(0.8, 0.5), at(1.4, 0.55)]);
        assert_placed_like_screen(&mut core);

        let g = export_geometry_of(&snapshot(&core), ExportRange::Screen, None, None, ExportUnit::Pt);
        assert_eq!(g.pages.len(), 1);
        let page = &g.pages[0];
        assert_eq!([page.width, page.height], [VIEW[0] * 0.75, VIEW[1] * 0.75], "the page is the view itself");
        assert_eq!(page.desk, Some(0xFFFF_FFFF), "the desk is plain white whatever the theme");
        assert!(page.sheets.iter().all(|s| s.edge));
        assert!((page.sheets[0].left - r[0] * 0.75).abs() < 0.01 && (page.sheets[0].top - r[1] * 0.75).abs() < 0.01);
        let runs: Vec<_> = page.strokes.iter().map(|s| (s.color, s.sheet, s.overflow)).collect();
        assert_eq!(runs, vec![(0xFF00_00AA, Some(0), false), (0xFFAA_0000, Some(0), true)]);
    }

    #[test]
    fn all_pages_are_paper_sized_and_whole_canvas_is_one_page_holding_them_all() {
        let mut core = pages_core(2);
        let r = first_sheet(&mut core);
        draw(&mut core, 1, &[[r[0] + 20.0, r[1] + 30.0], [r[0] - 200.0, r[1] + 40.0]]);
        let handle = snapshot(&core);

        let all = export_geometry_of(&handle, ExportRange::AllPages, None, None, ExportUnit::Pt);
        assert_eq!(all.pages.len(), 2);
        for page in &all.pages {
            assert!((page.width - 210.0 / 25.4 * 72.0).abs() < 1e-6 && (page.height - 297.0 / 25.4 * 72.0).abs() < 1e-6);
            assert_eq!(page.sheets.len(), 1);
            assert!(!page.sheets[0].edge && page.desk.is_none());
            assert_eq!(page.sheets[0].paper.pattern, PaperPattern::Lined);
        }
        assert_eq!(all.pages[0].strokes.len(), 1);
        assert!(all.pages[1].strokes.is_empty());
        assert!((all.stack_height - (2.0 * all.pages[0].height + PAGE_GAP_PX * 0.75)).abs() < 1e-6);
        assert!((all.pages[1].top - (all.pages[0].height + PAGE_GAP_PX * 0.75)).abs() < 1e-6);

        let whole = export_geometry_of(&handle, ExportRange::WholeCanvas, None, None, ExportUnit::Pt);
        assert_eq!(whole.pages.len(), 1);
        let page = &whole.pages[0];
        assert_eq!(page.sheets.len(), 2);
        assert_eq!(page.desk, Some(EXPORT_DESK_COLOR));
        let ink = page_boxes(page).into_values().next().unwrap();
        let left = page.sheets.iter().map(|s| s.left).fold(f64::INFINITY, f64::min).min(ink[0]);
        let bottom = page.sheets.iter().map(|s| s.bottom).fold(0.0, f64::max);
        assert!(ink[0] < page.sheets[0].left, "overflow ink outside the page is kept");
        assert!(page.strokes[0].overflow);
        assert!(left > 1.0 && bottom < page.height - 1.0, "everything sits inside a margin");
        let gap = page.sheets[1].top - page.sheets[0].bottom;
        let height = page.sheets[0].bottom - page.sheets[0].top;
        assert!((gap / height - PAGE_GAP_PX / (297.0 * crate::document::PX_PER_MM)).abs() < 1e-6, "stacked with their gap");

        assert_eq!(export_survey_of(&handle, ExportRange::AllPages, None, None, ExportFormat::Pdf, u32::MAX).deep_ink_count, 0);
        let png = export_survey_of(&handle, ExportRange::AllPages, None, None, ExportFormat::Png, u32::MAX);
        assert_eq!(png.png_width, (all.pages[0].width / 0.75 * 2.0).ceil() as u32);
    }

    #[test]
    fn page_range_exports_only_the_chosen_pages_at_paper_size() {
        let mut core = pages_core(4);
        core.jump_to_page(1, 1);
        let r2 = core.frame(VIEW[0], VIEW[1], 16_667)
            .pages
            .iter()
            .find(|p| p.page_number == 2)
            .unwrap()
            .rect_screen
            .clone();
        pen(&mut core, 0xFF00_AA00);
        draw(&mut core, 1, &[
            [f64::from(r2[0]) + 20.0, f64::from(r2[1]) + 20.0],
            [f64::from(r2[0]) + 80.0, f64::from(r2[1]) + 40.0],
        ]);

        let handle = snapshot(&core);
        let sub = export_geometry_of(&handle, ExportRange::PageRange, Some(2), Some(3), ExportUnit::Pt);
        assert_eq!(sub.pages.len(), 2);
        assert_eq!(sub.pages[0].strokes.len(), 1);
        assert!(sub.pages[1].strokes.is_empty());
        assert!((sub.pages[1].top - (sub.pages[0].height + PAGE_GAP_PX * 0.75)).abs() < 1e-6);

        let sub_survey = export_survey_of(&handle, ExportRange::PageRange, Some(2), Some(3), ExportFormat::Png, u32::MAX);
        assert!(sub_survey.has_ink);
        let only_last_two = export_survey_of(&handle, ExportRange::PageRange, Some(3), Some(4), ExportFormat::Png, u32::MAX);
        assert!(!only_last_two.has_ink);

        let single = export_geometry_of(&handle, ExportRange::PageRange, Some(3), Some(3), ExportUnit::Pt);
        assert_eq!(single.pages.len(), 1);

        let clamped = export_geometry_of(&handle, ExportRange::PageRange, Some(10), Some(2), ExportUnit::Pt);
        assert_eq!(clamped.pages.len(), 1);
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
