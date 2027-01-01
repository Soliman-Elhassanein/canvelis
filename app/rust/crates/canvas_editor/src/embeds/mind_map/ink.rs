use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::document::Space;
use canvas_model::embed::MAX_WINDOW_SIDE;
use canvas_model::erase::Eraser;
use canvas_model::mind_map::{MapContent, MapEdit, MindMap, MAX_MAP_ITEMS, MAX_MAP_POINTS};
use canvas_model::paper::page_camera_for;
use canvas_model::scene::Scene;
use canvas_model::stroke::{BrushKind, Stroke, StrokeStyle};

use crate::session::{page_rects_for, Session};
use crate::{Tool, ERASER_RADIUS_PX};

impl Session {
    pub fn mind_map_hit(&self, x: f64, y: f64) -> Option<(u32, u32)> {
        let viewport @ [w, h] = self.view.viewport;
        if !(0.0..w).contains(&x) || !(0.0..h).contains(&y) { return None; }
        let visible = |id| !self.view.minimized_recorders.contains(&id);
        let hit = |scene: &Scene, camera: &Camera| {
            if scene.pick_at_with_visibility(camera, viewport, [x, y], 0., visible).is_some() {
                return Some(None);
            }
            let id = scene.embed_at_with_visibility(camera, viewport, [x, y], visible)?;
            let topic = scene.embeds.iter().find(|e| e.id == id).and_then(|embed| {
                let geometry = embed.content.mind_map()?.geometry().ok()?;
                let [px, py, width, _] = embed.pinned_rect(camera, viewport)?;
                let [l, t, logical, _] = geometry.bounds;
                let scale = logical / width;
                geometry.hit([l + (x - px) * scale, t + (y - py) * scale])
            });
            Some(topic.map(|topic| (id, topic)))
        };
        match &self.document.space {
            Space::Infinite { scene, .. } => hit(scene, &self.view.camera)?,
            Space::Pages { pages, .. } => {
                if let Some((index, _, rect)) = self.hit_page_at(x, y) {
                    return hit(&pages[index].scene, &page_camera_for(&self.view.camera, rect))?;
                }
                pages.iter().zip(page_rects_for(pages)).rev().find_map(|(page, rect)| {
                    hit(&page.scene, &page_camera_for(&self.view.camera, rect))
                })?
            }
        }
    }

    pub fn mind_map_ink(
        &self, topic: u32, scale: f64, samples: &[([f64; 2], Option<f32>, u64)],
    ) -> Option<MapEdit> {
        let (kind, (color, width)) = match self.tools.tool {
            Tool::Draw => (BrushKind::Pen, self.tools.pen),
            Tool::Highlight => (BrushKind::Highlight, self.tools.highlighter),
            _ => return None,
        };
        let width = (f64::from(width) / scale) as f32;
        if samples.is_empty() || samples.len() > MAX_MAP_POINTS || !scale.is_finite() || width <= 0. || width > MAX_WINDOW_SIDE as f32 {
            return None;
        }
        let mut stroke = Stroke::new(CanvasPos::default(), width, scale)
            .styled(StrokeStyle { kind, color, ..StrokeStyle::DEFAULT_PEN })
            .smoothed(self.tools.smoothing);
        if kind == BrushKind::Pen { stroke = stroke.with_pen(self.tools.pen_kind); }
        for &([x, y], pressure, time) in samples {
            if ![x, y].iter().all(|v| v.abs() <= MAX_WINDOW_SIDE) || pressure.is_some_and(|p| !p.is_finite()) {
                return None;
            }
            stroke.push(x as f32, y as f32, pressure.filter(|p| *p > 0.), time);
            if stroke.points().len() > MAX_MAP_POINTS { return None; }
        }
        Some(MapEdit::Add { topic, content: MapContent::Ink { style: stroke.style, points: stroke.into_points() } })
    }

    pub fn mind_map_erase(
        &self, map: &MindMap, topic: u32, scale: f64, path: &[[f64; 2]],
    ) -> Option<Vec<MapEdit>> {
        let whole = match self.tools.tool {
            Tool::EraseStroke => true,
            Tool::ErasePart => false,
            _ => return None,
        };
        let radius = ERASER_RADIUS_PX / scale;
        if !radius.is_finite() || radius <= 0. || path.is_empty() || path.len() > MAX_MAP_POINTS
            || path.iter().flatten().any(|v| !v.is_finite())
        {
            return None;
        }
        let mut edits = Vec::new();
        for item in &map.topic(topic)?.items {
            if !matches!(item.content, MapContent::Ink { .. }) { continue; }
            let mut pieces = vec![item.content.clone()];
            let mut next = Vec::new();
            let mut touched = false;
            let mut a = path[0];
            for &b in path.iter().skip(usize::from(path.len() > 1)) {
                let eraser = Eraser { a, b, radius };
                for piece in pieces.drain(..) {
                    let MapContent::Ink { style, ref points } = piece else { return None; };
                    let keep = |dash, points: Vec<_>| MapContent::Ink {
                        style: StrokeStyle { dash, fill_opacity: 0, ..style }, points: points.into(),
                    };
                    let cut = if let Some(dash) = style.dash {
                        dash.erase_with(points, eraser, &[], whole, keep)
                    } else if whole {
                        eraser.hits(points, &[]).then(Vec::new)
                    } else {
                        eraser.cut(points, &[]).map(|parts| parts.into_iter().map(|p| keep(None, p)).collect())
                    };
                    if let Some(parts) = cut {
                        touched = true;
                        next.extend(parts);
                    } else {
                        next.push(piece);
                    }
                    if next.len() > MAX_MAP_ITEMS { return None; }
                }
                std::mem::swap(&mut next, &mut pieces);
                if pieces.is_empty() { break; }
                a = b;
            }
            if touched { edits.push(MapEdit::SplitInk { topic, item: item.id, fragments: pieces }); }
        }
        Some(edits)
    }
}
