use super::{Reader, Writer};
use canvas_model::dash::Dash;
use canvas_model::mind_map::{
    BranchSide, MapContent, MapItem, MapLayout, MindMap, Topic, MAX_CHILDREN, MAX_MAP_IMAGES,
    MAX_MAP_ITEMS, MAX_MAP_POINTS, MAX_MAP_TEXT_BYTES, MAX_TOPICS,
};
use std::sync::Arc;

const FITTED: u8 = 4;

impl Writer {
    pub(super) fn mind_map(&mut self, map: &MindMap) {
        self.u32(map.root);
        self.u32(map.next_id);
        let layout = match map.layout {
            MapLayout::TwoSided => 0,
            MapLayout::Horizontal => 1,
            MapLayout::Vertical => 2,
        };
        self.u8(if map.fitted { layout | FITTED } else { layout });
        self.u32(map.topics.len() as u32);
        for topic in &map.topics {
            self.u32(topic.id);
            self.text(&topic.heading);
            for v in topic.heading_at.into_iter().chain(topic.size) { self.f64(v); }
            if map.fitted { self.bool(topic.centered); }
            self.bool(topic.manual.is_some());
            if let Some([x, y]) = topic.manual {
                self.f64(x);
                self.f64(y);
            }
            self.bool(topic.side == BranchSide::Right);
            self.bool(topic.collapsed);
            self.u32(topic.children.len() as u32);
            for &id in &topic.children { self.u32(id); }
            self.u32(topic.items.len() as u32);
            for item in &topic.items {
                self.u32(item.id);
                match &item.content {
                    MapContent::Text { text, rect } => {
                        self.u8(0);
                        self.text(text);
                        for &v in rect { self.f64(v); }
                    }
                    MapContent::Photo { asset_id, rect } => {
                        self.u8(1);
                        self.u32(*asset_id);
                        for &v in rect { self.f64(v); }
                    }
                    MapContent::Ink { style, points } => {
                        self.u8(2);
                        self.style(*style);
                        self.u8(style.fill_opacity);
                        self.bool(style.dash.is_some());
                        if let Some(dash) = style.dash {
                            self.f64(dash.phase);
                            self.bool(dash.fitted);
                            self.bool(dash.solid_from.is_some());
                            if let Some(i) = dash.solid_from { self.u32(i); }
                        }
                        self.points(points.len(), points.iter().copied());
                    }
                }
            }
        }
    }
}

impl Reader<'_> {
    fn map_count(&mut self, remaining: &mut usize) -> Result<usize, String> {
        let count = self.u32()? as usize;
        *remaining = remaining.checked_sub(count).ok_or("Map limit exceeded")?;
        Ok(count)
    }

    fn map_text(&mut self, remaining: &mut usize) -> Result<String, String> {
        let len = self.map_count(remaining)?;
        String::from_utf8(self.take(len)?.to_vec()).map_err(|_| "Invalid map text".into())
    }

    fn map_rect(&mut self) -> Result<[f64; 4], String> {
        Ok([self.f64()?, self.f64()?, self.f64()?, self.f64()?])
    }

    pub(super) fn mind_map(&mut self) -> Result<MindMap, String> {
        let root = self.u32()?;
        let next_id = self.u32()?;
        let layout = self.u8()?;
        let fitted = layout & FITTED != 0;
        let layout = match layout & !FITTED {
            0 => MapLayout::TwoSided,
            1 => MapLayout::Horizontal,
            2 => MapLayout::Vertical,
            _ => return Err("Unknown map layout".into()),
        };
        let count = self.u32()? as usize;
        if !(1..=MAX_TOPICS).contains(&count) { return Err("Invalid topic count".into()); }
        let mut topics = Vec::with_capacity(count);
        let mut edges = count - 1;
        let mut text_left = MAX_MAP_TEXT_BYTES;
        let mut items_left = MAX_MAP_ITEMS;
        let mut photos_left = MAX_MAP_IMAGES;
        let mut points_left = MAX_MAP_POINTS;
        for _ in 0..count {
            let id = self.u32()?;
            let heading = self.map_text(&mut text_left)?;
            let heading_at = [self.f64()?, self.f64()?];
            let size = [self.f64()?, self.f64()?];
            let centered = fitted && self.bool()?;
            let manual = if self.bool()? { Some([self.f64()?, self.f64()?]) } else { None };
            let side = if self.bool()? { BranchSide::Right } else { BranchSide::Left };
            let collapsed = self.bool()?;
            let n = self.map_count(&mut edges)?;
            if n > MAX_CHILDREN { return Err("Too many map children".into()); }
            let children = (0..n).map(|_| self.u32()).collect::<Result<_, _>>()?;
            let n = self.map_count(&mut items_left)?;
            let mut items = Vec::with_capacity(n);
            for _ in 0..n {
                let id = self.u32()?;
                let content = match self.u8()? {
                    0 => MapContent::Text { text: self.map_text(&mut text_left)?, rect: self.map_rect()? },
                    1 => {
                        photos_left = photos_left.checked_sub(1).ok_or("Too many map photos")?;
                        MapContent::Photo { asset_id: self.u32()?, rect: self.map_rect()? }
                    }
                    2 => {
                        let mut style = self.style()?;
                        style.fill_opacity = self.u8()?;
                        if self.bool()? {
                            style.dash = Some(Dash {
                                phase: self.f64()?,
                                fitted: self.bool()?,
                                solid_from: self.bool()?.then(|| self.u32()).transpose()?,
                            });
                        }
                        let count = self.map_count(&mut points_left)?;
                        MapContent::Ink { style, points: self.points(count)? }
                    }
                    _ => return Err("Unknown map item".into()),
                };
                items.push(MapItem { id, content });
            }
            topics.push(Arc::new(Topic { id, heading, heading_at, centered, size, manual, side, collapsed, children, items }));
        }
        Ok(MindMap { root, next_id, layout, fitted, topics })
    }
}
