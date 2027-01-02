use canvas_model::dash::Dash;
use canvas_model::embed::MAX_IMAGES_PER_ADD;
use canvas_model::mind_map::{
    heading_size, MapContent, MapEdit, MapGeometry, MindMap, MAX_MAP_IMAGES, MAX_MAP_ITEMS, MAX_MAP_POINTS, MAX_MAP_TEXT_BYTES,
};
use canvas_model::stroke::{BrushKind, Point, StrokeStyle};

use crate::api::{
    MapContentData, MapDashData, MapEditIn, MapEditKind, MapInkData, MapItemOut, MapPhotoData, MapTextData,
    MapTopicOut, MindMapOut,
};

impl From<canvas_export::ExportMap> for MindMapOut {
    fn from(value: canvas_export::ExportMap) -> Self {
        visible(&value.map, value.geometry)
    }
}

pub(crate) fn shown_size(map: &MindMap, depth: usize) -> f64 {
    if map.fitted { heading_size(depth) } else { 20. }
}

pub(crate) fn visible(map: &MindMap, geometry: MapGeometry) -> MindMapOut {
    let visible_ids: std::collections::HashSet<_> = geometry.topics.iter().map(|b| b.id).collect();
    let topics = geometry.topics.into_iter().filter_map(|b| {
        let topic = map.topic(b.id)?;
        Some(MapTopicOut {
            id: topic.id,
            heading: topic.heading.clone(),
            heading_at: topic.heading_at.into(),
            heading_size: shown_size(map, b.depth),
            centered: topic.centered,
            rect: b.rect.into(),
            connector_endpoints: b.connector.map(|[a, b]| (a.into(), b.into())),
            side: b.side,
            manual: topic.manual.map(Into::into),
            collapsed: topic.collapsed,
            child_count: topic.children.len() as u32,
            children: topic.children.iter().copied().filter(|id| visible_ids.contains(id)).collect(),
            items: topic.items.iter().map(|item| MapItemOut { id: item.id, content: (&item.content).into() }).collect(),
        })
    }).collect();
    MindMapOut { root: map.root, layout: map.layout, bounds: geometry.bounds.into(), topics }
}

impl From<&MapContent> for MapContentData {
    fn from(value: &MapContent) -> Self {
        let mut data = Self { text: None, photo: None, ink: None };
        match value {
            MapContent::Text { text, rect } => data.text = Some(MapTextData { text: text.clone(), rect: (*rect).into() }),
            MapContent::Photo { asset_id, rect } => data.photo = Some(MapPhotoData { asset_id: *asset_id, rect: (*rect).into() }),
            MapContent::Ink { style, points } => data.ink = Some(MapInkData {
                color: style.color,
                highlighter: style.kind == BrushKind::Highlight,
                fill_opacity: style.fill_opacity,
                dash: style.dash.map(|d| MapDashData { phase: d.phase, solid_from: d.solid_from, fitted: d.fitted }),
                points: points.iter().flat_map(|p| [p.x, p.y, p.width]).collect(),
            }),
        }
        data
    }
}

#[derive(Default)]
struct Budget {
    photos: usize,
    imports: usize,
    bytes: usize,
    points: usize,
}

impl Budget {
    fn text(&mut self, text: String) -> Option<String> {
        self.bytes = self.bytes.checked_add(text.len())?;
        (self.bytes <= MAX_MAP_TEXT_BYTES).then_some(text)
    }

    fn content(&mut self, data: MapContentData) -> Option<MapContent> {
        match (data.text, data.photo, data.ink) {
            (Some(text), None, None) => Some(MapContent::Text { text: self.text(text.text)?, rect: text.rect.into() }),
            (None, Some(photo), None) => {
                self.photos += 1;
                self.imports += usize::from(photo.asset_id == 0);
                (self.photos <= MAX_MAP_IMAGES).then(|| MapContent::Photo { asset_id: photo.asset_id, rect: photo.rect.into() })
            }
            (None, None, Some(ink)) => {
                let (triples, remainder) = ink.points.as_chunks::<3>();
                self.points += triples.len();
                if triples.is_empty() || !remainder.is_empty() || self.points > MAX_MAP_POINTS { return None; }
                let style = StrokeStyle {
                    kind: if ink.highlighter { BrushKind::Highlight } else { BrushKind::Pen },
                    color: ink.color,
                    fill_opacity: ink.fill_opacity,
                    dash: ink.dash.map(|d| Dash { phase: d.phase, solid_from: d.solid_from, fitted: d.fitted }),
                };
                let points = triples.iter().map(|&[x, y, width]| Point { x, y, width }).collect();
                Some(MapContent::Ink { style, points })
            }
            _ => None,
        }
    }

    fn edit(&mut self, mut data: MapEditIn) -> Option<MapEdit> {
        use MapEditKind::*;
        let edit = match data.kind {
            Insert => {
                let (parent, index, side) = (data.parent.take()?, data.index.take()? as usize, data.side.take()?);
                match data.at.take() {
                    Some(at) => MapEdit::InsertAt { parent, index, side, at: at.into() },
                    None => MapEdit::Insert { parent, index, side },
                }
            }
            Heading => MapEdit::Heading { id: data.topic.take()?, text: self.text(data.text.take()?)? },
            MoveHeading => MapEdit::MoveHeading { id: data.topic.take()?, at: data.at.take()?.into() },
            Resize => MapEdit::Resize { id: data.topic.take()?, size: data.size.take()?.into() },
            Place => MapEdit::Place { id: data.topic.take()?, manual: data.at.take().map(Into::into) },
            Reparent => MapEdit::Reparent {
                id: data.topic.take()?, parent: data.parent.take()?, index: data.index.take()? as usize, side: data.side.take()?,
            },
            Duplicate => MapEdit::Duplicate(data.topic.take()?),
            Delete => MapEdit::Delete(data.topic.take()?),
            Collapse => MapEdit::Collapse { id: data.topic.take()?, collapsed: data.collapsed.take()? },
            Layout => MapEdit::Layout(data.layout.take()?),
            Add => MapEdit::Add { topic: data.topic.take()?, content: self.content(data.content.take()?)? },
            Replace => MapEdit::Replace {
                topic: data.topic.take()?, item: data.item.take()?, content: self.content(data.content.take()?)?,
            },
            Remove => MapEdit::Remove { topic: data.topic.take()?, item: data.item.take()? },
        };
        let clean = matches!(data, MapEditIn {
            kind: _, topic: None, parent: None, index: None, side: None, text: None, at: None,
            size: None, collapsed: None, layout: None, item: None, content: None,
        });
        clean.then_some(edit)
    }
}

pub(crate) fn batch(edits: Vec<MapEditIn>, images: usize) -> Option<Vec<MapEdit>> {
    if edits.is_empty() || edits.len() > MAX_MAP_ITEMS || images > MAX_IMAGES_PER_ADD { return None; }
    let mut budget = Budget::default();
    let edits = edits.into_iter().map(|edit| budget.edit(edit)).collect::<Option<_>>()?;
    (budget.imports == images).then_some(edits)
}

pub(crate) fn populated(headings: Vec<String>) -> Option<MindMap> {
    use canvas_model::mind_map::MAX_CHILDREN;

    if headings.len() > MAX_CHILDREN + 1 || headings.iter().any(|s| s.trim().is_empty()) {
        return None;
    }
    let mut budget = Budget::default();
    let mut headings = headings.into_iter();
    let mut map = MindMap::default();
    let parent = map.root;
    map.apply(MapEdit::Heading { id: parent, text: budget.text(headings.next()?)? }).ok()?;
    for (index, text) in headings.enumerate() {
        let side = map.lighter_side();
        let id = map.apply(MapEdit::Insert { parent, index, side }).ok()?;
        map.apply(MapEdit::Heading { id, text: budget.text(text)? }).ok()?;
    }
    Some(map)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn populated_map_preserves_order_and_requires_every_heading() {
        let map = populated(vec!["Plants".into(), "Roots".into(), "Leaves".into()]).unwrap();
        let root = map.topic(map.root).unwrap();
        assert_eq!(root.heading, "Plants");
        assert_eq!(root.children.len(), 2);
        assert_eq!(map.topic(root.children[1]).unwrap().heading, "Leaves");
        assert!(populated(vec![]).is_none());
        assert!(populated(vec!["Plants".into(), " ".into()]).is_none());
        assert!(populated(vec!["Plants".into(), "x".repeat(MAX_MAP_TEXT_BYTES)]).is_none());
    }
}
