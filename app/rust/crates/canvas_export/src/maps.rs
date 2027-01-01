use std::sync::Arc;

use canvas_model::embed::EmbedContent;
use canvas_model::mind_map::{MapContent, MapGeometry, MapItem, MindMap, MAX_MAP_ITEMS};

#[derive(Clone, Debug, PartialEq)]
pub struct ExportMap {
    pub map: Arc<MindMap>,
    pub geometry: MapGeometry,
}

impl ExportMap {
    pub(crate) fn from_content(
        content: &EmbedContent,
        [left, top, right, bottom]: [f64; 4],
        [width, height]: [f64; 2],
        preview: bool,
    ) -> Option<Self> {
        let EmbedContent::MindMap(source) = content else { return None };
        let geometry = source.geometry().ok()?;
        let scale = (right - left) / geometry.bounds[2];
        let mut map = Arc::clone(source);
        let mut next_id = source.next_id;
        let mut splits = (MAX_MAP_ITEMS - source.topics.iter().map(|t| t.items.len()).sum::<usize>())
            .min(crate::preview::MAX_MAP_PREVIEW_POINTS);
        for placed in &geometry.topics {
            let [x, y, w, h] = placed.rect;
            let dx = x - geometry.bounds[0];
            let dy = y - geometry.bounds[1];
            let visible = |[l, t, r, b]: [f64; 4]| {
                let x0 = left + (dx + l.max(0.)) * scale;
                let y0 = top + (dy + t.max(0.)) * scale;
                let x1 = left + (dx + r.min(w)) * scale;
                let y1 = top + (dy + b.min(h)) * scale;
                x0.max(0.) < x1.min(right).min(width) && y0.max(0.) < y1.min(bottom).min(height)
            };
            let topic = source.topic(placed.id)?;
            let [hx, hy] = topic.heading_at;
            let heading = visible([hx, hy, w, h]);
            let shown = visible([0., 0., w, h]);
            let clip = [
                (-left / scale - dx).max(0.),
                (-top / scale - dy).max(0.),
                ((right.min(width) - left) / scale - dx).min(w),
                ((bottom.min(height) - top) / scale - dy).min(h),
            ];
            let mut items = Vec::new();
            if shown {
                for item in &topic.items {
                    match &item.content {
                        MapContent::Text { rect, .. } | MapContent::Photo { rect, .. } => {
                            let [x, y, w, h] = *rect;
                            if visible([x, y, x + w, y + h]) { items.push(item.clone()); }
                        }
                        MapContent::Ink { style, points } => {
                            let mut first = true;
                            crate::map_ink::project(*style, points, clip, preview, |style, points| {
                                let id = if first {
                                    first = false;
                                    item.id
                                } else {
                                    if splits == 0 { return; }
                                    let Some(next) = next_id.checked_add(1) else { return };
                                    splits -= 1;
                                    next_id = next;
                                    next - 1
                                };
                                items.push(MapItem { id, content: MapContent::Ink { style, points } });
                            });
                        }
                    }
                }
            }
            if (heading || topic.heading.is_empty()) && items == topic.items { continue; }
            let topics = &mut Arc::make_mut(&mut map).topics;
            let clipped = Arc::make_mut(topics.iter_mut().find(|t| t.id == placed.id)?);
            if !heading { clipped.heading.clear(); }
            clipped.items = items;
        }
        if next_id != source.next_id { Arc::make_mut(&mut map).next_id = next_id; }
        Some(Self { geometry, map })
    }

    pub(crate) fn items(&self) -> impl DoubleEndedIterator<Item = &MapContent> {
        self.geometry.topics.iter()
            .filter_map(move |placed| self.map.topic(placed.id))
            .flat_map(|topic| topic.items.iter().map(|item| &item.content))
    }

    pub(crate) fn photos(&self) -> impl DoubleEndedIterator<Item = u32> + '_ {
        self.items().filter_map(|content| match content {
            MapContent::Photo { asset_id, .. } => Some(*asset_id),
            _ => None,
        })
    }
}
