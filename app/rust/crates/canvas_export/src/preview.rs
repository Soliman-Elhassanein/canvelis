use std::sync::Arc;

use canvas_format::{DocumentClass, DocumentStroke, DocumentTile, ParsedDocument};
use canvas_model::asset::ImageAsset;
use canvas_model::coords::{cell_scale, Camera, CanvasPos, LEVEL_SCALE};
use canvas_model::embed::{Embed, EmbedPlace, TextEmbed, TypedPageEmbed};
use canvas_model::mind_map::MapContent;
use canvas_model::order::OrderKey;
use canvas_model::paper::{CoverKind, PaperSpec, SpaceKind, PX_PER_MM};
use canvas_model::stroke::BrushKind;

use crate::ExportMap;

pub(super) const MAX_MAP_PREVIEW_POINTS: usize = 600;
const REF_WIDTH: f64 = 1000.0;
const REF_HEIGHT: f64 = 1292.0;

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewStroke {
    pub points: Vec<f32>,
    pub color: u32,
    pub is_highlighter: bool,
    pub width_norm: f32,
    pub is_fill: bool,
    pub group: u32,
}

struct Candidate<'a> {
    order: &'a OrderKey,
    points: Vec<[f32; 2]>,
    color: u32,
    is_highlighter: bool,
    width_norm: f32,
    fill: Option<u32>,
    dashes: Box<[Vec<[f32; 2]>]>,
    group: u32,
}

const CLOSED_SAMPLES: usize = 9;
const MAX_SHAPE_COST: usize = 3 * CLOSED_SAMPLES;

impl Candidate<'_> {
    fn cost(&self) -> usize {
        let count = self.points.len();
        if self.fill.is_none() { return count; }
        count + if self.dashes.is_empty() { count } else { self.dashes.iter().map(Vec::len).sum() }
    }

    fn minimum_points(&self, budget: usize) -> usize {
        if self.fill.is_some() {
            let contour = self.points.len().min(CLOSED_SAMPLES);
            let runs = self.dashes.len();
            if runs == 0 || runs > CLOSED_SAMPLES { return contour * 2; }
            return contour + (3 * runs).min(2 * CLOSED_SAMPLES).min(self.cost() - self.points.len());
        }
        let closed = self.points.len() > 2 && self.points.first() == self.points.last()
            && self.points.iter().any(|p| *p != self.points[0]);
        self.points.len().min(if closed { CLOSED_SAMPLES } else { 2 }).min(budget)
    }

    fn emit_shape(&self, color: u32, cost: usize, keep: usize, mut emit: impl FnMut(PreviewStroke)) {
        let pts = &self.points;
        let runs = &self.dashes;
        let contour = pts.len().min(CLOSED_SAMPLES);
        let endpoints = 2 * runs.len();
        let dashed = !runs.is_empty() && keep >= contour + endpoints;
        let limit = if dashed {
            let outline = (3 * runs.len()).min(cost - pts.len());
            keep.saturating_sub(outline).max(contour)
        } else {
            keep / 2
        };
        let count = if limit >= pts.len() { pts.len() } else { 1 + (limit - 1) / 4 * 4 };
        let flat = sampled(pts, count);
        let area = flat.windows(4).step_by(2).map(|p| {
            f64::from(p[0]) * f64::from(p[3]) - f64::from(p[1]) * f64::from(p[2])
        }).sum::<f64>();
        if area == 0.0 { return; }
        if dashed {
            emit(PreviewStroke { color, is_fill: true, ..self.preview(flat) });
            let mut available = cost - pts.len() - endpoints;
            let mut extra = (keep - count - endpoints).min(available);
            for run in runs {
                let interior = run.len() - 2;
                let add = (extra as u64 * interior as u64 / available.max(1) as u64) as usize;
                emit(self.preview(sampled(run, 2 + add)));
                extra -= add;
                available -= interior;
            }
        } else {
            emit(PreviewStroke { color, is_fill: true, ..self.preview(flat.clone()) });
            emit(self.preview(flat));
        }
    }

    fn preview(&self, points: Vec<f32>) -> PreviewStroke {
        PreviewStroke {
            points,
            color: self.color,
            is_highlighter: self.is_highlighter,
            width_norm: self.width_norm,
            is_fill: false,
            group: self.group,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewEmbed {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
    pub image: Option<u32>,
    pub text: Option<TextEmbed>,
    pub page: Option<TypedPageEmbed>,
    pub mind_map: Option<ExportMap>,
    pub sound: Option<(String, u64)>,
    pub page_images: Vec<(u32, u32)>,
    pub page_width: f64,
    pub ink_from: u32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewOut {
    pub ok: bool,
    pub newer_version: bool,
    pub strokes: Vec<PreviewStroke>,
    pub embeds: Vec<PreviewEmbed>,
    pub embed_images: Vec<Vec<u8>>,
    pub message: Option<String>,
    pub space_kind: SpaceKind,
    pub page_count: u32,
    pub page_width_mm: f64,
    pub page_height_mm: f64,
    pub paper: PaperSpec,
    pub cover: CoverKind,
    pub cover_image_bytes: Option<Vec<u8>>,
    pub paper_image_bytes: Option<Vec<u8>>,
}

fn error_preview(newer_version: bool, message: &str) -> PreviewOut {
    PreviewOut {
        ok: false,
        newer_version,
        strokes: Vec::new(),
        embeds: Vec::new(),
        embed_images: Vec::new(),
        message: Some(message.to_string()),
        space_kind: SpaceKind::Infinite,
        page_count: 0,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        paper: PaperSpec::default(),
        cover: CoverKind::None,
        cover_image_bytes: None,
        paper_image_bytes: None,
    }
}

fn asset_bytes(assets: &[ImageAsset], id: Option<u32>) -> Option<Vec<u8>> {
    let target = id?;
    assets.iter().find(|a| a.id == target).map(|a| a.bytes.to_vec())
}

struct PreviewLayers {
    strokes: Vec<PreviewStroke>,
    embeds: Vec<PreviewEmbed>,
    embed_images: Vec<Vec<u8>>,
}

fn preview_layers(
    embeds: &[Embed],
    assets: &[ImageAsset],
    camera: &Camera,
    [w, h]: [f64; 2],
    candidates: Vec<Candidate<'_>>,
    budget: usize,
    kind: SpaceKind,
) -> PreviewLayers {
    const MAX_IMAGES: usize = 16;
    const MAX_BYTES: usize = 32 * 1024 * 1024;
    let mut reference = PreviewOrigin::new(&camera.pos);
    let mut visible: Vec<_> = reference.pinned_rects(embeds, camera, [w, h])
        .filter_map(|(embed, [x, y, width, height])| {
            let height = embed.content.pdf_window(width).map_or(height, |size| size[1]);
            let (right, bottom) = (x + width, y + height);
            let (EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. }) = embed.place;
            if embed.content.mind_map().is_some() && (x / w >= right / w || y / h >= bottom / h) {
                return None;
            }
            (x < w && y < h && right > 0.0 && bottom > 0.0
                && right.is_finite() && bottom.is_finite()).then_some((embed, PreviewEmbed {
                left: x / w, top: y / h, right: right / w, bottom: bottom / h, image: None,
                text: embed.content.text().cloned(),
                page: embed.content.page().cloned(),
                mind_map: None,
                sound: embed.sound_label(),
                page_images: Vec::new(),
                page_width: window,
                ink_from: 0,
            }))
        }).collect();
    let mut image_ids = Vec::new();
    let mut images = Vec::new();
    let mut used_bytes = 0;
    let mut accept_new_assets = true;
    for (embed, preview) in visible.iter_mut().rev() {
        if embed.damaged { continue; }
        let mut take_asset = |asset_id: u32| -> Option<u32> {
            if let Some(i) = image_ids.iter().position(|id| *id == asset_id) {
                return Some(i as u32);
            }
            if accept_new_assets && images.len() < MAX_IMAGES {
                let asset = assets.iter().find(|a| a.id == asset_id)?;
                if asset.bytes.len() > MAX_BYTES - used_bytes {
                    accept_new_assets = false;
                    return None;
                }
                let idx = images.len() as u32;
                used_bytes += asset.bytes.len();
                image_ids.push(asset_id);
                images.push(asset.bytes.to_vec());
                return Some(idx);
            }
            None
        };
        let target = [preview.left * w, preview.top * h, preview.right * w, preview.bottom * h];
        if let Some(map) = ExportMap::from_content(&embed.content, target, [w, h], true) {
            for asset_id in map.photos().rev() {
                if let Some(idx) = take_asset(asset_id) {
                    if !preview.page_images.contains(&(asset_id, idx)) {
                        preview.page_images.push((asset_id, idx));
                    }
                }
            }
            preview.mind_map = Some(map);
        } else if let Some(asset_id) = embed.content.asset_id() {
            preview.image = take_asset(asset_id);
        } else if let Some(page) = embed.content.page() {
            for &asset_id in &page.images {
                if let Some(idx) = take_asset(asset_id) {
                    preview.page_images.push((asset_id, idx));
                }
            }
        }
    }
    let map_points = if visible.iter().any(|(_, preview)| preview.mind_map.is_some()) {
        let paper_cost = candidates.iter().map(Candidate::cost).sum::<usize>();
        let available = budget - paper_cost.min(budget / 2);
        sample_maps(&mut visible, available.min(MAX_MAP_PREVIEW_POINTS))
    } else {
        0
    };
    let (strokes, stroke_orders) = decimate_candidates(candidates, budget - map_points, kind);
    let embeds = visible.into_iter().map(|(embed, mut preview)| {
        preview.ink_from = stroke_orders.partition_point(|&order| order < &embed.order) as u32;
        preview
    }).collect();
    PreviewLayers { strokes, embeds, embed_images: images }
}

struct PreviewOrigin<'a> {
    base: &'a CanvasPos,
    refined: Vec<CanvasPos>,
}

impl<'a> PreviewOrigin<'a> {
    fn new(base: &'a CanvasPos) -> Self {
        Self { base, refined: Vec::new() }
    }

    fn screen_position(&mut self, camera: &Camera, pos: &CanvasPos, [w, h]: [f64; 2]) -> [f64; 2] {
        let [x, y] = pos.relative_to(self.for_level(pos.level), camera.view_level, camera.zoom);
        [x + w / 2., y + h / 2.]
    }

    fn pinned_rects<'b, 'c>(
        &'b mut self,
        embeds: &'c [Embed],
        camera: &Camera,
        size: [f64; 2],
    ) -> impl Iterator<Item = (&'c Embed, [f64; 4])> + use<'a, 'b, 'c> {
        let mut aligned = camera.clone();
        embeds.iter().filter_map(move |embed| {
            let EmbedPlace::Pinned { origin, .. } = &embed.place else { return None; };
            if aligned.pos.level != origin.level.max(self.base.level) {
                aligned.pos.clone_from(self.for_level(origin.level));
            }
            Some((embed, embed.pinned_rect(&aligned, size)?))
        })
    }

    fn for_level(&mut self, level: i64) -> &CanvasPos {
        if level <= self.base.level { return self.base; }
        if let Some(i) = self.refined.iter().position(|p| p.level == level) {
            return &self.refined[i];
        }
        let mut pos = self.base.clone();
        while pos.level < level && pos.offset != [0.; 2] {
            pos.refine(pos.level + 1);
        }
        if pos.level < level {
            let shift = 16 * (level - pos.level) as usize;
            for cell in &mut pos.cell { *cell <<= shift; }
            pos.level = level;
        }
        if self.refined.len() == 4 { self.refined.remove(0); }
        self.refined.push(pos);
        self.refined.last().unwrap()
    }
}

fn infinite_preview_camera(tiles: &[DocumentTile], embeds: &[Embed], saved: Camera) -> Camera {
    let origins = tiles.iter().filter(|t| !t.strokes.is_empty()).map(|t| &t.origin)
        .chain(embeds.iter().filter_map(|embed| match &embed.place {
            EmbedPlace::Pinned { origin, .. } => Some(origin),
            EmbedPlace::Floating { .. } => None,
        }));
    let Some(origin) = origins.clone().min_by_key(|pos| pos.level) else { return saved; };
    const SAFE_BITS: u64 = f64::MAX_EXP as u64 - 3;
    let mut level = origin.level;
    let mut reference = PreviewOrigin::new(origin);
    for pos in origins {
        if pos.cell.iter().chain(&origin.cell).all(|v| v.bits() <= SAFE_BITS) { continue; }
        let aligned = reference.for_level(pos.level);
        for (cell, base) in pos.cell.iter().zip(&aligned.cell) {
            let excess = (cell - base).bits().saturating_sub(SAFE_BITS);
            level = level.min(pos.level - excess.div_ceil(16) as i64);
        }
    }
    let mut left = f64::INFINITY;
    let mut top = f64::INFINITY;
    let mut right = f64::NEG_INFINITY;
    let mut bottom = f64::NEG_INFINITY;
    let mut include = |l: f64, t: f64, r: f64, b: f64| {
        if [l, t, r, b].iter().all(|v| v.is_finite()) {
            left = left.min(l);
            top = top.min(t);
            right = right.max(r);
            bottom = bottom.max(b);
        }
    };
    for tile in tiles {
        let scale = cell_scale(tile.origin.level, level, 1.);
        let [x, y] = tile.origin.relative_to(reference.for_level(tile.origin.level), level, 1.);
        for stroke in &tile.strokes {
            let radius = stroke.points.iter().map(|p| p.width).fold(0., f32::max) as f64 * scale / 2.;
            let [dx, dy] = stroke.offset.map(f64::from);
            for p in stroke.points.iter() {
                let px = x + (f64::from(p.x) + dx) * scale;
                let py = y + (f64::from(p.y) + dy) * scale;
                include(px - radius, py - radius, px + radius, py + radius);
            }
        }
    }
    let bounds_camera = Camera { pos: origin.clone(), view_level: level, zoom: 1. };
    for (embed, [x, y, w, h]) in reference.pinned_rects(embeds, &bounds_camera, [0., 0.]) {
        let height = embed.content.pdf_window(w).map_or(h, |size| size[1]);
        include(x, y, x + w, y + height);
    }
    const FILL: f64 = 0.9;
    if left > right || top > bottom { return saved; }
    let zoom = cell_scale(level, saved.view_level, saved.zoom);
    let [x, y] = saved.pos.relative_to(origin, level, 1.);
    if zoom > 0. && (x - left).max(right - x) * zoom <= REF_WIDTH * FILL / 2.
        && (y - top).max(bottom - y) * zoom <= REF_HEIGHT * FILL / 2. {
        return saved;
    }
    let center = [left / 2. + right / 2., top / 2. + bottom / 2.];
    let fit = FILL * (REF_WIDTH / (right - left)).min(REF_HEIGHT / (bottom - top));
    let mut camera = Camera { pos: origin.shifted_from_level(center, level), view_level: level, zoom: 1. };
    camera.zoom_at(REF_WIDTH / 2., REF_HEIGHT / 2., fit, REF_WIDTH, REF_HEIGHT);
    camera
}

fn collect_candidates<'a>(
    tiles: &'a [DocumentTile],
    ref_w: f64,
    ref_h: f64,
    mut dash_points: usize,
    mut project_tile: impl FnMut(&DocumentTile) -> (f64, [f64; 2]),
) -> Vec<Candidate<'a>> {
    let mut tiles: Vec<_> = tiles.iter().collect();
    tiles.sort_by(|a, b| a.order.cmp(&b.order));
    let mut candidates = Vec::new();
    for tile in tiles {
        let (scale, origin) = project_tile(tile);
        if !scale.is_finite() || scale <= 0.0 || !origin[0].is_finite() || !origin[1].is_finite() {
            continue;
        }
        for DocumentStroke { style, group, offset, points: pts, .. } in &tile.strokes {
            if pts.is_empty() {
                continue;
            }
            let project = |pts: &[canvas_model::stroke::Point]| {
                let mut min_x = f32::INFINITY;
                let mut min_y = f32::INFINITY;
                let mut max_x = f32::NEG_INFINITY;
                let mut max_y = f32::NEG_INFINITY;
                let mut mapped = Vec::with_capacity(pts.len());
                for p in pts.iter() {
                    let nx = (((f64::from(p.x) + f64::from(offset[0])) * scale + origin[0]) / ref_w) as f32;
                    let ny = (((f64::from(p.y) + f64::from(offset[1])) * scale + origin[1]) / ref_h) as f32;
                    if !nx.is_finite() || !ny.is_finite() {
                        continue;
                    }
                    min_x = min_x.min(nx);
                    min_y = min_y.min(ny);
                    max_x = max_x.max(nx);
                    max_y = max_y.max(ny);
                    mapped.push([nx, ny]);
                }
                (max_x >= -0.05 && min_x <= 1.05 && max_y >= -0.05 && min_y <= 1.05).then(|| {
                    let mean_width = pts.iter().map(|p| f64::from(p.width)).sum::<f64>() / pts.len() as f64;
                    Candidate {
                        order: &tile.order,
                        points: mapped,
                        color: style.color,
                        fill: style.fill_color(),
                        dashes: Box::default(),
                        is_highlighter: style.kind == BrushKind::Highlight,
                        width_norm: (mean_width * scale / ref_w) as f32,
                        group: *group,
                    }
                })
            };
            if let Some(dash) = style.dash.filter(|_| style.fill_color().is_none()) {
                dash.preview_runs(pts, &mut dash_points, |run| candidates.extend(project(run)));
            } else if let Some(mut shape) = project(pts) {
                if let Some(dash) = style.dash {
                    let mut runs = Vec::new();
                    dash.preview_runs(pts, &mut dash_points, |run| {
                        if std::ptr::eq(run, pts.as_ref()) || run.len() < 2 { return; }
                        if let Some(line) = project(run).filter(|line| line.points.len() >= 2) {
                            runs.push(line.points);
                        }
                    });
                    shape.dashes = runs.into_boxed_slice();
                }
                candidates.push(shape);
            }
        }
    }
    candidates
}

fn sample_maps(visible: &mut [(&Embed, PreviewEmbed)], budget: usize) -> usize {
    let cost: usize = visible.iter().filter_map(|(_, preview)| preview.mind_map.as_ref())
        .flat_map(ExportMap::items)
        .map(|item| match item {
            MapContent::Ink { points, .. } => points.len(),
            _ => 0,
        }).sum();
    if cost <= budget { return cost; }
    let mut used = 0;
    let mut credit = 0;
    for map in visible.iter_mut().filter_map(|(_, preview)| preview.mind_map.as_mut()) {
        let topics = &mut Arc::make_mut(&mut map.map).topics;
        for placed in &map.geometry.topics {
            let Some(topic) = topics.iter_mut().find(|t| t.id == placed.id) else { continue };
            if !topic.items.iter().any(|i| matches!(i.content, MapContent::Ink { .. })) { continue; }
            Arc::make_mut(topic).items.retain_mut(|item| {
                let MapContent::Ink { style, points } = &mut item.content else { return true };
                let count = points.len();
                credit += count as u64 * budget as u64;
                let keep = (credit / cost as u64).min(count as u64) as usize;
                if keep == 0 || (style.fill_opacity > 0 && keep < count) { return false; }
                credit -= keep as u64 * cost as u64;
                used += keep;
                if keep == count { return true; }
                let span = if keep == 2 && points.first() == points.last() { count / 2 + 1 } else { count };
                if let Some(dash) = &mut style.dash {
                    dash.solid_from = dash.solid_from.and_then(|start| {
                        sample_indices(span, keep).position(|i| i >= start as usize).map(|i| i as u32)
                    });
                }
                *points = sample_indices(span, keep).map(|i| points[i]).collect();
                true
            });
        }
    }
    used
}

fn sample_indices(count: usize, keep: usize) -> impl ExactSizeIterator<Item = usize> {
    (0..keep).map(move |i| (i as u64 * (count - 1) as u64 / (keep - 1).max(1) as u64) as usize)
}

fn sampled(points: &[[f32; 2]], keep: usize) -> Vec<f32> {
    if keep == points.len() { return points.as_flattened().to_vec(); }
    let mut flat = Vec::with_capacity(keep * 2);
    for index in sample_indices(points.len(), keep) {
        flat.extend(points[index]);
    }
    flat
}

fn sample_regions(candidates: &mut Vec<Candidate<'_>>, budget: usize, cost: usize) -> usize {
    const SIDE: usize = 16;
    const CELLS: usize = SIDE * SIDE;
    let bucket = |stroke: &Candidate<'_>| {
        let [x, y] = stroke.points[0];
        let [u, v] = stroke.points[stroke.points.len() - 1];
        let [x, y] = [x + u, y + v].map(|sum| ((sum * 0.5 * SIDE as f32) as usize).min(SIDE - 1));
        (stroke.minimum_points(budget) - 1) * CELLS + x * SIDE + y
    };
    let mut offsets = vec![0usize; 2 * CELLS];
    for stroke in candidates.iter() {
        let index = bucket(stroke);
        if index >= offsets.len() { offsets.resize((index / CELLS + 1) * CELLS, 0usize); }
        offsets[index] += 1;
    }
    let mut counts = [0usize; MAX_SHAPE_COST];
    for (count, cells) in counts.iter_mut().zip(offsets.as_chunks::<CELLS>().0) {
        *count = cells.iter().sum();
    }
    let mut remaining = budget;
    let mut slots = [0; MAX_SHAPE_COST];
    let mut reserve: usize = counts.iter().enumerate().filter(|&(_, &n)| n > 0).map(|(i, _)| i + 1).sum();
    if reserve > budget { reserve = 0; }
    for (i, &count) in counts.iter().enumerate().rev() {
        if count == 0 { continue; }
        let share = ((count as u64 * budget as u64 + cost as u64 / 2) / cost as u64) as usize;
        reserve = reserve.saturating_sub(i + 1);
        slots[i] = share.max(1).min((remaining - reserve) / (i + 1));
        remaining -= slots[i] * (i + 1);
    }
    for (i, &count) in counts.iter().enumerate() {
        let extra = (count - slots[i]).min(remaining / (i + 1));
        slots[i] += extra;
        remaining -= extra * (i + 1);
    }
    let mut selected = vec![false; candidates.len()];
    let mut start = 0;
    for (cells, (count, slots)) in offsets.chunks_mut(CELLS).zip(counts.into_iter().zip(slots)) {
        if count == 0 { continue; }
        let occupied = cells.iter().filter(|&&n| n > 0).count();
        let mut reserve = if slots >= occupied { occupied } else { 0 };
        let mut samples = sample_indices(count, slots).map(move |index| start + index).peekable();
        for cell in cells {
            let end = start + *cell;
            *cell = start;
            if start == end { continue; }
            let mut next = start;
            let required = reserve > 0;
            reserve = reserve.saturating_sub(1);
            while next < end && samples.len() > reserve {
                if (!required || next > start) && samples.peek().is_some_and(|&i| i >= end) { break; }
                let index = samples.next().unwrap().clamp(next, end - 1);
                selected[index] = true;
                next = index + 1;
            }
            start = end;
        }
    }
    candidates.retain(|stroke| {
        let offset = &mut offsets[bucket(stroke)];
        *offset += 1;
        selected[*offset - 1]
    });
    budget - remaining
}

fn decimate_candidates<'a>(
    mut candidates: Vec<Candidate<'a>>,
    budget: usize,
    kind: SpaceKind,
) -> (Vec<PreviewStroke>, Vec<&'a OrderKey>) {
    if budget == 0 {
        return (Vec::new(), Vec::new());
    }
    if budget < MAX_SHAPE_COST {
        candidates.retain(|c| c.fill.is_none() || c.minimum_points(budget) <= budget);
    }
    let total: usize = candidates.iter().map(Candidate::cost).sum();
    let mut strokes = Vec::new();
    let mut orders = Vec::new();
    let reserve = kind == SpaceKind::Infinite || candidates.iter().any(|c| c.fill.is_some());
    let mut remaining = budget;
    let mut reserved = 0;
    if total > budget && reserve && budget > 1 {
        reserved = candidates.iter().map(|c| c.minimum_points(budget)).sum();
        if reserved > budget {
            reserved = sample_regions(&mut candidates, budget, reserved);
        }
    }
    for candidate in candidates {
        if remaining == 0 { break; }
        let pts = &candidate.points;
        let cost = candidate.cost();
        let keep = if total <= budget {
            cost
        } else {
            let minimum = if reserve { candidate.minimum_points(budget) } else { pts.len().min(2) };
            reserved = reserved.saturating_sub(minimum);
            let share = (cost as u64 * budget as u64 / total as u64) as usize;
            share.max(minimum).min(remaining - reserved).min(cost)
        };
        let mut emit = |stroke: PreviewStroke| {
            remaining -= stroke.points.len() / 2;
            orders.push(candidate.order);
            strokes.push(stroke);
        };
        if let Some(color) = candidate.fill {
            candidate.emit_shape(color, cost, keep, emit);
        } else {
            let span = if kind == SpaceKind::Infinite && keep == 2 && pts.first() == pts.last() {
                pts.len() / 2 + 1
            } else {
                pts.len()
            };
            emit(candidate.preview(sampled(&pts[..span], keep)));
        }
    }
    (strokes, orders)
}

pub fn preview_strokes(bytes: &[u8], max_points: u32) -> PreviewOut {
    match canvas_format::classify(bytes) {
        DocumentClass::NewerVersion => return error_preview(true, "made by a newer version"),
        DocumentClass::Corrupt => return error_preview(false, "corrupt canvas"),
        DocumentClass::Readable => {}
    }

    let Ok(ParsedDocument { mut camera, mut tiles, mut meta, .. }) = canvas_format::parse(bytes) else {
        return error_preview(false, "corrupt canvas");
    };

    let budget = max_points as usize;
    match meta.space_kind {
        SpaceKind::Infinite => {
            let origins = std::iter::once(&mut camera.pos)
                .chain(tiles.iter_mut().map(|tile| &mut tile.origin))
                .chain(meta.embeds.iter_mut().filter_map(|embed| match &mut embed.place {
                    EmbedPlace::Pinned { origin, .. } => Some(origin),
                    EmbedPlace::Floating { .. } => None,
                }));
            for origin in origins {
                if origin.offset.iter().any(|v| v.abs() > f32::MAX / LEVEL_SCALE as f32) {
                    origin.normalize();
                }
            }
            let camera = infinite_preview_camera(&tiles, &meta.embeds, camera);
            let candidates = if budget == 0 {
                Vec::new()
            } else {
                let mut reference = PreviewOrigin::new(&camera.pos);
                collect_candidates(&tiles, REF_WIDTH, REF_HEIGHT, budget, |tile| {
                    let screen = reference.screen_position(&camera, &tile.origin, [REF_WIDTH, REF_HEIGHT]);
                    let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
                    (scale.max(f64::MIN_POSITIVE), screen)
                })
            };
            let PreviewLayers { strokes, embeds, embed_images } = preview_layers(
                &meta.embeds, &meta.assets, &camera, [REF_WIDTH, REF_HEIGHT], candidates, budget, meta.space_kind,
            );
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes,
                embeds,
                embed_images,
                message: None,
                space_kind: SpaceKind::Infinite,
                page_count: 0,
                page_width_mm: meta.page_width_mm,
                page_height_mm: meta.page_height_mm,
                paper: meta.default_paper,
                cover: CoverKind::None,
                cover_image_bytes: None,
                paper_image_bytes: None,
            }
        }
        SpaceKind::Pages => {
            let first = &meta.pages[0];
            let page_w_px = (first.width_mm * PX_PER_MM).max(1.0);
            let page_h_px = (first.height_mm * PX_PER_MM).max(1.0);
            let origin_zero = CanvasPos::default();
            let candidates = if budget == 0 {
                Vec::new()
            } else {
                collect_candidates(&first.tiles, page_w_px, page_h_px, budget, |tile| {
                    (
                        cell_scale(tile.origin.level, 0, 1.0),
                        tile.origin.relative_to(&origin_zero, 0, 1.0),
                    )
                })
            };
            let cover_asset = match meta.cover {
                CoverKind::Image { asset_id } => Some(asset_id),
                _ => None,
            };
            let paper_image_bytes = asset_bytes(&meta.assets, first.paper.image_asset_id);
            let cover_image_bytes = asset_bytes(&meta.assets, cover_asset);
            let page_camera = Camera {
                pos: origin_zero.shifted([page_w_px / 2.0, page_h_px / 2.0]),
                view_level: 0,
                zoom: 1.0,
            };
            let visible = if meta.cover == CoverKind::None { first.embeds.as_slice() } else { &[] };
            let PreviewLayers { strokes, embeds, embed_images } = preview_layers(
                visible, &meta.assets, &page_camera, [page_w_px, page_h_px], candidates, budget, meta.space_kind,
            );
            PreviewOut {
                ok: true,
                newer_version: false,
                strokes,
                embeds,
                embed_images,
                message: None,
                space_kind: SpaceKind::Pages,
                page_count: meta.pages.len() as u32,
                page_width_mm: first.width_mm,
                page_height_mm: first.height_mm,
                paper: first.paper.clone(),
                cover: meta.cover,
                cover_image_bytes,
                paper_image_bytes,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_reuses_exact_references_across_interleaved_tile_levels() {
        let mut base = CanvasPos { level: -16, offset: [0.375, f32::from_bits(1)], ..CanvasPos::default() };
        base.cell[0] = canvas_model::coords::BigInt::from(-1) << 1024usize;
        let mut reference = PreviewOrigin::new(&base);
        for level in [-16, -15, 64, 0, 64, -15] {
            assert_eq!(reference.for_level(level), &base.at_level(level));
        }
        assert_eq!(reference.refined.len(), 3);
        for level in [240, -14, 64, -15] {
            assert_eq!(reference.for_level(level), &base.at_level(level));
        }
        assert_eq!(reference.refined.len(), 4);
        assert_eq!(reference.for_level(-17), &base);
    }

    #[test]
    fn pinned_text_reuses_the_aligned_origin_for_bounds_and_rendering() {
        use canvas_model::embed::{pinned_rects, EmbedContent};
        let mut camera = Camera::default();
        camera.pos.level = -256;
        camera.pos.cell[0] = 1.into();
        camera.pos.offset = [0.375, 0.25];
        camera.view_level = -256;
        let mut embeds: Vec<_> = (1..=32).map(|id| {
            let mut embed = pinned_preview(id, 1, f64::from(id));
            embed.content = EmbedContent::Text(TextEmbed::new(format!("T{id}"), 0, 16., 0.).into());
            embed
        }).collect();
        for level in [-256, -255, 0] {
            for embed in &mut embeds {
                let EmbedPlace::Pinned { origin, .. } = &mut embed.place else { unreachable!() };
                origin.level = level;
            }
            for size in [[0., 0.], [REF_WIDTH, REF_HEIGHT]] {
                let mut reference = PreviewOrigin::new(&camera.pos);
                let actual: Vec<_> = reference.pinned_rects(&embeds, &camera, size).collect();
                assert_eq!(actual.len(), embeds.len());
                assert_eq!(actual, pinned_rects(&embeds, &camera, size).collect::<Vec<_>>());
                assert_eq!(reference.refined.len(), usize::from(level > camera.pos.level));
            }
        }
    }

    #[test]
    fn exact_preview_embeds_share_the_aligned_camera_without_rounding_origins() {
        use canvas_model::embed::pinned_rects;
        let camera = Camera {
            pos: CanvasPos { level: -256, ..CanvasPos::default() }.shifted([1.375, -0.25]),
            view_level: -256,
            zoom: 1.75,
        };
        let mut embeds: Vec<_> = (1..=32).map(|id| pinned_preview(id, 1, f64::from(id))).collect();
        for (levels, cached) in [(&[0][..], 1), (&[0, -256, -255, -254, 0][..], 3)] {
            for (embed, &level) in embeds.iter_mut().zip(levels.iter().cycle()) {
                let EmbedPlace::Pinned { origin, .. } = &mut embed.place else { unreachable!() };
                *origin = camera.pos.at_level(level).shifted([f64::from(embed.id) + 0.125, -0.375]);
            }
            for size in [[0., 0.], [REF_WIDTH, REF_HEIGHT]] {
                let mut reference = PreviewOrigin::new(&camera.pos);
                let actual: Vec<_> = reference.pinned_rects(&embeds, &camera, size).collect();
                assert_eq!(actual.len(), embeds.len());
                assert_eq!(actual, pinned_rects(&embeds, &camera, size).collect::<Vec<_>>());
                assert_eq!(reference.refined.len(), cached);
            }
        }
    }

    #[test]
    fn saved_infinite_preview_fits_broad_highlights_including_their_caps() {
        use canvas_model::stroke::{Point, StrokeStyle};
        for (x, y, level) in [(1800., 0., 0), (0., 2200., 0), (940., 0., 0), (0., 1240., 0), (1800., 0., -4000)] {
            let stroke = DocumentStroke {
                time: None,
                sample_offsets: None,
                style: StrokeStyle { kind: BrushKind::Highlight, ..StrokeStyle::DEFAULT_PEN },
                group: 1,
                offset: [-x / 2., -y / 2.],
                drawn_zoom: 1.,
                points: [Point { x: 0., y: 0., width: 96. }, Point { x, y, width: 96. }].into(),
            };
            let origin = CanvasPos { level, ..CanvasPos::default() };
            let tile = DocumentTile { origin: origin.clone(), order: Default::default(), strokes: vec![stroke] };
            let doc = canvas_format::snapshot_of(vec![tile], vec![], canvas_format::DocumentMeta::infinite_default());
            let mut centered = None;
            for pan in [0., 5000.] {
                let camera = Camera { pos: origin.shifted([pan, -pan]), view_level: level, zoom: 1. };
                let bytes = canvas_format::serialize(&doc, &camera, &[7; 16]).unwrap();
                let out = preview_strokes(&bytes, 600);
                assert_eq!(out.strokes.len(), 1, "{:?}", out.message);
                let ink = &out.strokes[0];
                assert_eq!(centered.get_or_insert_with(|| ink.clone()), ink);
                let radius = f64::from(ink.width_norm) * REF_WIDTH / 2.;
                assert!(ink.is_highlighter && radius > 0.);
                for point in ink.points.as_chunks::<2>().0 {
                    for (v, side) in [(point[0], REF_WIDTH), (point[1], REF_HEIGHT)] {
                        assert!(f64::from(v.min(1. - v)) * side > radius, "{ink:?}");
                    }
                }
                let span = ((ink.points[2] - ink.points[0]) * REF_WIDTH as f32)
                    .hypot((ink.points[3] - ink.points[1]) * REF_HEIGHT as f32);
                assert!((f64::from(span) / (2. * radius) - f64::from(x + y) / 96.).abs() < 1e-4);
            }
        }
    }

    #[test]
    fn refitted_preview_spreads_a_limited_budget_across_the_drawing() {
        let strokes = (0..=300).map(|i| mark(i, i == 300, false)).collect();
        let bytes = saved_marks(vec![DocumentTile { origin: Default::default(), order: Default::default(), strokes }]);
        for budget in [600, 12] {
            let out = preview_strokes(&bytes, budget);
            assert!(out.ok, "{:?}", out.message);
            assert!(out.strokes.last().unwrap().is_highlighter);
            assert!(out.strokes.iter().all(|s| s.points.len() == 4));
            assert_eq!(out.strokes.len() * 2, budget as usize);
            assert_eq!(out.strokes[0].group, 0);
            assert!(out.strokes.windows(2).all(|w| w[0].group < w[1].group && w[1].group - w[0].group <= 60));
        }
    }

    fn mark(group: u32, highlight: bool, dot: bool) -> DocumentStroke {
        use canvas_model::stroke::{Point, StrokeStyle};
        let kind = if highlight { BrushKind::Highlight } else { BrushKind::Pen };
        let points = [0., 80.].map(|x| Point { x, y: 0., width: 12. });
        DocumentStroke {
            time: None,
            sample_offsets: None,
            style: StrokeStyle { kind, ..StrokeStyle::DEFAULT_PEN },
            group,
            offset: [if highlight { 0. } else { -2000. }, group as f32],
            drawn_zoom: 1.,
            points: points[..if dot { 1 } else { 2 }].into(),
        }
    }

    fn saved_marks(tiles: Vec<DocumentTile>) -> Vec<u8> {
        let doc = canvas_format::snapshot_of(tiles, vec![], canvas_format::DocumentMeta::infinite_default());
        canvas_format::serialize(&doc, &Camera::default(), &[7; 16]).unwrap()
    }

    #[test]
    fn finite_extreme_offsets_fit_like_normalized_cells_across_levels() {
        for offset in [[f32::MAX, 0.], [f32::MIN, 0.], [0., f32::MAX], [0., f32::MIN]] {
            let mut tiles = [0, 1].map(|level| DocumentTile {
                origin: CanvasPos { level, ..Default::default() },
                order: Default::default(),
                strokes: vec![mark(level as u32, true, false)],
            });
            tiles[0].origin.offset = offset;
            let bytes = saved_marks(tiles.to_vec());
            assert_eq!(canvas_format::parse(&bytes).unwrap().tiles[0].origin.offset, offset);
            tiles[0].origin.normalize();
            let normalized = saved_marks(tiles.into());
            for budget in [0, 600] {
                let out = preview_strokes(&bytes, budget);
                assert!(out.ok, "{:?}", out.message);
                assert_eq!(out.strokes.len(), if budget == 0 { 0 } else { 2 });
                assert_eq!(out.strokes, preview_strokes(&normalized, budget).strokes);
            }
        }
    }

    #[test]
    fn extreme_saved_camera_and_pinned_offsets_are_safe_before_refinement() {
        let mut camera = Camera::default();
        camera.pos.level = -1;
        camera.pos.offset = [f32::MIN, 0.];
        let mut meta = canvas_format::DocumentMeta::infinite_default();
        let mut embed = pinned_preview(1, 1, 0.);
        embed.content = canvas_model::embed::EmbedContent::Text(TextEmbed::new("T".into(), 0, 16., 0.).into());
        let EmbedPlace::Pinned { origin, .. } = &mut embed.place else { unreachable!() };
        origin.offset = [0., f32::MAX];
        meta.embeds.push(embed);
        let tile = DocumentTile {
            origin: CanvasPos { level: 1, ..Default::default() },
            order: Default::default(),
            strokes: vec![mark(1, true, false)],
        };
        let doc = canvas_format::snapshot_of(vec![tile], vec![], meta);
        let bytes = canvas_format::serialize(&doc, &camera, &[7; 16]).unwrap();
        let out = preview_strokes(&bytes, 600);
        assert!(out.ok, "{:?}", out.message);
        assert_eq!(out.strokes.len(), 1);
        assert_eq!(out.embeds.len(), 1);
    }

    #[test]
    fn closed_shapes_keep_their_area_among_many_distant_lines() {
        use canvas_model::figure::ShapeKind;
        for kind in [ShapeKind::Rectangle, ShapeKind::Ellipse] {
            let figure = kind.between([-300.; 2], [300.; 2], false);
            let mut shape = mark(0, false, false);
            shape.offset = [0.; 2];
            shape.points = figure.points(12., 1.).into();
            let mut strokes = vec![shape];
            strokes.extend((1..300).map(|i| mark(i, false, false)));
            let bytes = saved_marks(vec![DocumentTile { origin: Default::default(), order: Default::default(), strokes }]);
            let out = preview_strokes(&bytes, 600);
            assert!(out.ok, "{:?}", out.message);
            assert!(out.strokes.iter().map(|s| s.points.len() / 2).sum::<usize>() <= 600);
            assert!(out.strokes.windows(2).all(|w| w[0].group < w[1].group));
            assert_eq!(out.strokes[0].group, 0);
            let points = out.strokes[0].points.as_chunks::<2>().0;
            assert_eq!(points.first(), points.last());
            let area = points.windows(2).map(|p| p[0][0] * p[1][1] - p[1][0] * p[0][1]).sum::<f32>().abs() / 2.;
            assert!(area > 0.025, "{kind:?}: {points:?}");
        }
    }

    #[test]
    fn mixed_previews_spend_the_budget_on_both_regions_in_drawing_order() {
        for (count, swap) in [(600, true), (599, false), (600, false)] {
            let strokes = (0..count).map(|group| {
                let highlight = (group % 2 == 1) ^ (swap && group >= 598);
                mark(group, highlight, !highlight)
            }).collect();
            let bytes = saved_marks(vec![DocumentTile { origin: Default::default(), order: Default::default(), strokes }]);
            for budget in [600, 599, 601] {
                let out = preview_strokes(&bytes, budget);
                let points: usize = out.strokes.iter().map(|s| s.points.len() / 2).sum();
                assert_eq!(points, budget as usize);
                assert!(out.strokes.windows(2).all(|w| w[0].group < w[1].group));
                assert!(out.strokes.iter().filter(|s| s.is_highlighter && s.points[0] > 0.8).count() >= 190);
                assert!(out.strokes.iter().filter(|s| s.points.len() == 2 && s.points[0] < 0.2).count() >= 190);
            }
        }
    }

    #[test]
    fn isolated_penultimate_highlight_survives_sampling() {
        let strokes = (0..=300).map(|i| mark(i, i == 299, false)).collect();
        let bytes = saved_marks(vec![DocumentTile { origin: Default::default(), order: Default::default(), strokes }]);
        let out = preview_strokes(&bytes, 600);
        assert_eq!(out.strokes.len(), 300);
        assert!(out.strokes.iter().any(|s| s.is_highlighter));
    }

    #[test]
    fn distant_cells_fit_before_conversion_to_screen_coordinates() {
        for bits in [1024, 1025, 2048] {
            let tiles = (0..2).map(|group| {
                let mut origin = CanvasPos::default();
                origin.cell[0] = canvas_model::coords::BigInt::from(group) << bits as usize;
                DocumentTile { origin, order: Default::default(), strokes: vec![mark(group, true, false)] }
            }).collect();
            let out = preview_strokes(&saved_marks(tiles), 600);
            assert!(out.ok, "{:?}", out.message);
            assert_eq!(out.strokes.len(), 2);
            for (stroke, x) in out.strokes.iter().zip([0.05, 0.95]) {
                assert!((stroke.points[0] - x).abs() < 1e-5);
            }
        }
    }

    #[test]
    fn dense_filled_thumbnails_keep_outlines_with_their_interiors() {
        use canvas_model::figure::ShapeKind;
        for kind in [ShapeKind::Rectangle, ShapeKind::Ellipse] {
            for dashed in [false, true] {
                let strokes = (0..76).map(|group| {
                    let mut stroke = mark(group, false, false);
                    stroke.style.fill_opacity = 25;
                    stroke.style.dash = dashed.then(Default::default);
                    stroke.offset = [(group % 12) as f32 * 24., (group / 12) as f32 * 24.];
                    stroke.points = kind.between([0.; 2], [20.; 2], false).points(3., 1.).into();
                    stroke
                }).collect();
                let tiles = [DocumentTile { origin: Default::default(), order: Default::default(), strokes }];
                for space in [SpaceKind::Infinite, SpaceKind::Pages] {
                    let candidates = collect_candidates(&tiles, 300., 200., 600, |_| (1., [0.; 2]));
                    let (out, orders) = decimate_candidates(candidates, 600, space);
                    assert_eq!(orders.len(), out.len());
                    assert!(out.iter().map(|s| s.points.len() / 2).sum::<usize>() <= 600);
                    assert!(out.windows(2).all(|w| w[0].group <= w[1].group));
                    let shapes = || out.chunk_by(|a, b| a.group == b.group);
                    assert!(shapes().count() >= 20);
                    if dashed { assert!(shapes().any(|shape| shape.len() > 2)); }
                    for shape in shapes() {
                        let (fill, outline) = shape.split_first().unwrap();
                        assert!(fill.is_fill && !outline.is_empty());
                        assert!(outline.iter().all(|s| !s.is_fill && s.points.len() >= 4));
                        let points = fill.points.as_chunks::<2>().0;
                        assert_eq!(points.first(), points.last());
                        let twice_area = points.windows(2).map(|p| p[0][0] * p[1][1] - p[1][0] * p[0][1]).sum::<f32>();
                        assert!(twice_area.abs() > 0.008);
                        if !dashed || outline.len() == 1 {
                            assert_eq!(outline.len(), 1);
                            assert_eq!(fill.points, outline[0].points);
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn only_infinite_sampling_reserves_later_dots_and_endpoints() {
        let order = OrderKey::default();
        let candidates = || [1000, 1, 2].into_iter().map(|len| Candidate {
            order: &order,
            points: vec![[0., 0.]; len],
            color: 0,
            is_highlighter: false,
            fill: None,
            dashes: Box::default(),
            width_norm: 0.01,
            group: 0,
        }).collect();
        let lengths = |kind| decimate_candidates(candidates(), 6, kind).0.into_iter()
            .map(|s| s.points.len() / 2).collect::<Vec<_>>();
        assert_eq!(lengths(SpaceKind::Infinite), [3, 1, 2]);
        assert_eq!(lengths(SpaceKind::Pages), [5, 1]);
    }

    #[test]
    fn thumbnail_bounds_dash_runs_and_shows_the_rest_as_solid_lines() {
        use canvas_model::stroke::{Point, StrokeStyle};
        let style = StrokeStyle { dash: Some(Default::default()), ..StrokeStyle::DEFAULT_PEN };
        let points = |group| [0., if group == 0 { 60. } else { 196_608. }].map(|x| Point { x, y: 0., width: 1. });
        let strokes = (0..8).map(|group| DocumentStroke {
            sample_offsets: None, time: None,
            style, group, offset: [0.; 2], drawn_zoom: 1., points: points(group).into(),
        }).collect();
        let tiles = [DocumentTile { origin: Default::default(), order: Default::default(), strokes }];
        let candidates = collect_candidates(&tiles, 200_000., 100., 32, |_| (1., [0.; 2]));
        assert_eq!(candidates.len(), 10 + 7);
    }

    fn pinned_preview(id: u32, asset_id: u32, x: f64) -> Embed {
        Embed {
            id,
            name: format!("Image {id}"),
            content: canvas_model::embed::EmbedContent::Image { asset_id },
            place: canvas_model::embed::EmbedPlace::Pinned {
                origin: CanvasPos::default().shifted([x, 0.0]),
                size: [20.0, 10.0],
                window: 340.0,
            },
            order: canvas_model::order::OrderKey::default(),
            damaged: false,
        }
    }

    fn preview_asset(id: u32, bytes: std::sync::Arc<[u8]>) -> ImageAsset {
        let see_through = canvas_model::asset::may_be_see_through(canvas_model::asset::ImageMime::Png, &bytes);
        ImageAsset {
            id,
            mime: canvas_model::asset::ImageMime::Png,
            width_px: 64,
            height_px: 48,
            bytes,
            sha256: [0; 32],
            see_through,
        }
    }

    #[test]
    fn saved_preview_keeps_draw_order_and_returns_shared_asset_only_once() {
        let png = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
        let mut meta = canvas_format::DocumentMeta::infinite_default();
        meta.assets.push(preview_asset(1, png.as_slice().into()));
        meta.embeds = vec![pinned_preview(1, 1, 0.0), pinned_preview(2, 1, 10.0),
            pinned_preview(3, 1, REF_WIDTH)];
        let document = canvas_format::snapshot_of(vec![], vec![], meta);
        let bytes = canvas_format::serialize(&document, &Camera::default(), &[7; 16]).unwrap();
        let out = preview_strokes(&bytes, 0);
        assert!(out.ok, "{:?}", out.message);
        assert_eq!(out.embed_images, [png.to_vec()]);
        assert_eq!(out.embeds.len(), 3);
        assert!(out.embeds.iter().all(|e| e.image == Some(0)));
        assert!(out.embeds[0].left > 0. && out.embeds[2].right < 1.);
        let step = out.embeds[1].left - out.embeds[0].left;
        assert!(step > 0.);
        assert!((out.embeds[2].left - out.embeds[0].left - step * 100.).abs() < 1e-8);
    }

    #[test]
    fn preview_image_caps_favor_the_front_and_keep_boxes_for_the_rest() {
        let embeds: Vec<_> = (1..=17).map(|id| pinned_preview(id, id, f64::from(id))).collect();
        let assets: Vec<_> = (1..=17).map(|id| preview_asset(id, vec![id as u8].into())).collect();
        let PreviewLayers { embeds: rects, embed_images: images, .. } = preview_layers(
            &embeds, &assets, &Camera::default(),
            [REF_WIDTH, REF_HEIGHT], vec![], 0, SpaceKind::Infinite,
        );
        assert_eq!(images.len(), 16);
        assert_eq!(images[0], [17]);
        assert_eq!(rects[0].image, None);
        assert_eq!(rects[16].image, Some(0));

        let large: std::sync::Arc<[u8]> = vec![0; 16 * 1024 * 1024].into();
        let assets: Vec<_> = (1..=3).map(|id| preview_asset(id, large.clone())).collect();
        let PreviewLayers { embeds: rects, embed_images: images, .. } = preview_layers(
            &embeds[..3], &assets, &Camera::default(),
            [REF_WIDTH, REF_HEIGHT], vec![], 0, SpaceKind::Infinite,
        );
        assert_eq!(images.iter().map(Vec::len).sum::<usize>(), 32 * 1024 * 1024);
        assert_eq!(rects.iter().map(|r| r.image).collect::<Vec<_>>(), [None, Some(1), Some(0)]);
    }

    #[test]
    fn preview_skips_map_when_projected_edges_coincide() {
        use canvas_model::mind_map::{MapEdit, MindMap};
        let mut map = MindMap::default();
        let content = MapContent::Photo { asset_id: 1, rect: [0., 0., 32., 32.] };
        map.apply(MapEdit::Add { topic: 1, content }).unwrap();
        let mut pinned = pinned_preview(1, 1, 0.);
        pinned.content = canvas_model::embed::EmbedContent::MindMap(map.into());
        pinned.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [200., 120.], window: 200. };
        let camera = Camera { view_level: -4, ..Camera::default() };
        let layers = preview_layers(
            &[pinned], &[preview_asset(1, vec![1].into())], &camera, [800., 600.], vec![], 600, SpaceKind::Infinite,
        );
        assert!(layers.embeds.is_empty());
        assert!(layers.embed_images.is_empty());
    }

    #[test]
    fn map_thumbnails_share_front_image_slots_and_bound_dash_samples() {
        use canvas_model::embed::EmbedContent;
        use canvas_model::mind_map::{MapEdit, MindMap};
        use canvas_model::stroke::{Point, StrokeStyle};

        let mut map = MindMap::default();
        for asset_id in 1..=17 {
            let content = MapContent::Photo { asset_id, rect: [0., 0., 40., 20.] };
            map.apply(MapEdit::Add { topic: 1, content }).unwrap();
        }
        let dash = canvas_model::dash::Dash { solid_from: Some(1199), ..Default::default() };
        let style = StrokeStyle { dash: Some(dash), ..StrokeStyle::DEFAULT_PEN };
        let points = (0..1200).map(|i| Point { x: i as f32 / 10., y: 1., width: 2. }).collect();
        map.apply(MapEdit::Add { topic: 1, content: MapContent::Ink { style, points } }).unwrap();
        let mut pinned = pinned_preview(1, 1, 0.);
        pinned.content = EmbedContent::MindMap(map.into());
        pinned.place = EmbedPlace::Pinned { origin: CanvasPos::default(), size: [200., 120.], window: 200. };
        let assets: Vec<_> = (1..=18).map(|id| preview_asset(id, vec![id as u8].into())).collect();
        let layers = preview_layers(
            &[pinned, pinned_preview(2, 18, 0.)], &assets, &Camera::default(),
            [REF_WIDTH, REF_HEIGHT], vec![], 200_000, SpaceKind::Infinite,
        );
        assert_eq!(layers.embed_images.len(), 16);
        assert_eq!(layers.embeds[1].image, Some(0));
        assert_eq!(layers.embeds[0].page_images, (3..=17).rev().map(|id| (id, 18 - id)).collect::<Vec<_>>());
        let rendered = layers.embeds[0].mind_map.as_ref().unwrap();
        let MapContent::Ink { style, points } = rendered.items().next_back().unwrap() else { panic!() };
        assert_eq!(points.len(), 600);
        assert_eq!(style.dash.unwrap().solid_from, Some(599));
    }

    #[test]
    fn preview_collects_inline_typed_page_images() {
        let png = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
        let page = Embed {
            id: 4,
            name: "Notes".into(),
            content: canvas_model::embed::EmbedContent::Page(std::sync::Arc::new(TypedPageEmbed::new(
                "![p](asset:9)".into(), vec![9], Some([210.0, 297.0]),
            ))),
            place: EmbedPlace::Pinned {
                origin: CanvasPos::default(),
                size: [400.0, 500.0],
                window: 400.0,
            },
            order: OrderKey::default(),
            damaged: false,
        };
        let PreviewLayers { embeds: rects, embed_images: images, .. } = preview_layers(
            &[page], &[preview_asset(9, png.as_slice().into())], &Camera::default(),
            [REF_WIDTH, REF_HEIGHT], vec![], 0, SpaceKind::Infinite,
        );
        assert_eq!(rects.len(), 1);
        assert_eq!(rects[0].page_images, vec![(9, 0)]);
        assert_eq!(rects[0].page.as_ref().unwrap().paper_mm, Some([210.0, 297.0]));
        assert_eq!(images, vec![png.to_vec()]);
    }
}
