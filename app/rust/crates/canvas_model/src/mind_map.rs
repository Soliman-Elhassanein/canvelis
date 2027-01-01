use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use crate::stroke::{Point, StrokeStyle};

mod fit;

pub use fit::heading_size;

pub const MAX_TOPICS: usize = 512;
pub const MAX_DEPTH: usize = 32;
pub const MAX_CHILDREN: usize = 128;
pub const MAX_MAP_ITEMS: usize = 4096;
pub const MAX_MAP_IMAGES: usize = 200;
pub const MAX_MAP_POINTS: usize = 200_000;
pub const MAX_MAP_TEXT_BYTES: usize = 200_000;
const MAX_MAP_SIDE: f64 = 16384.;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MapLayout {
    TwoSided,
    Horizontal,
    Vertical,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BranchSide {
    Left,
    Right,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MindMap {
    pub root: u32,
    pub next_id: u32,
    pub layout: MapLayout,
    pub fitted: bool,
    pub topics: Vec<Arc<Topic>>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Topic {
    pub id: u32,
    pub heading: String,
    pub heading_at: [f64; 2],
    pub centered: bool,
    pub size: [f64; 2],
    pub manual: Option<[f64; 2]>,
    pub side: BranchSide,
    pub collapsed: bool,
    pub children: Vec<u32>,
    pub items: Vec<MapItem>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapItem {
    pub id: u32,
    pub content: MapContent,
}

#[derive(Clone, Debug, PartialEq)]
pub enum MapContent {
    Text { text: String, rect: [f64; 4] },
    Photo { asset_id: u32, rect: [f64; 4] },
    Ink { style: StrokeStyle, points: Arc<[Point]> },
}

#[derive(Clone, Debug, PartialEq)]
pub enum MapEdit {
    Insert { parent: u32, index: usize, side: BranchSide },
    InsertAt { parent: u32, index: usize, side: BranchSide, at: [f64; 2] },
    Heading { id: u32, text: String },
    MoveHeading { id: u32, at: [f64; 2] },
    Resize { id: u32, size: [f64; 2] },
    Place { id: u32, manual: Option<[f64; 2]> },
    Reparent { id: u32, parent: u32, index: usize, side: BranchSide },
    Duplicate(u32),
    Delete(u32),
    Collapse { id: u32, collapsed: bool },
    Layout(MapLayout),
    Add { topic: u32, content: MapContent },
    Replace { topic: u32, item: u32, content: MapContent },
    SplitInk { topic: u32, item: u32, fragments: Vec<MapContent> },
    Remove { topic: u32, item: u32 },
}

#[derive(Clone, Debug, PartialEq)]
pub struct MapGeometry {
    pub bounds: [f64; 4],
    pub topics: Vec<TopicBox>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TopicBox {
    pub id: u32,
    pub rect: [f64; 4],
    pub depth: usize,
    pub side: BranchSide,
    pub connector: Option<[[f64; 2]; 2]>,
}

impl MapGeometry {
    pub(crate) fn projected(&self, [x, y, width, _]: [f64; 4]) -> impl Iterator<Item = [f64; 4]> + '_ {
        let [left, top, logical, _] = self.bounds;
        let scale = width / logical;
        self.topics.iter().map(move |topic| {
            let [l, t, w, h] = topic.rect;
            [x + (l - left) * scale, y + (t - top) * scale, w * scale, h * scale]
        })
    }

    pub fn hit(&self, [x, y]: [f64; 2]) -> Option<u32> {
        self.topics.iter().rev().find_map(|t| {
            let [l, u, w, h] = t.rect;
            (x >= l && y >= u && x <= l + w && y <= u + h).then_some(t.id)
        })
    }
}

impl Topic {
    fn blank(id: u32, side: BranchSide, size: Option<[f64; 2]>) -> Self {
        Self {
            id,
            side,
            heading: String::new(),
            heading_at: [12., 12.],
            centered: size.is_some(),
            size: size.unwrap_or([200., 120.]),
            manual: None,
            collapsed: false,
            children: vec![],
            items: vec![],
        }
    }
}

impl Default for MindMap {
    fn default() -> Self {
        Self {
            root: 1,
            next_id: 2,
            layout: MapLayout::TwoSided,
            fitted: true,
            topics: vec![Arc::new(Topic::blank(1, BranchSide::Right, Some(fit::size("", 0))))],
        }
    }
}

fn valid_ink(style: StrokeStyle, points: &[Point]) -> bool {
    !points.is_empty()
        && style.fill_opacity <= 100
        && (style.fill_opacity == 0 || points.len() >= 4 && points.first() == points.last())
        && style
            .dash
            .is_none_or(|d| (0.0..6.0).contains(&d.phase) && d.solid_from.is_none_or(|i| (i as usize) < points.len()))
        && points.iter().all(|p| {
            p.x.abs() <= MAX_MAP_SIDE as f32
                && p.y.abs() <= MAX_MAP_SIDE as f32
                && p.width > 0.
                && p.width <= MAX_MAP_SIDE as f32
        })
}

fn inside([x, y, w, h]: [f64; 4], size: [f64; 2]) -> bool {
    x >= 0. && y >= 0. && w > 0. && h > 0. && x + w <= size[0] && y + h <= size[1]
}

impl MindMap {
    pub fn topic(&self, id: u32) -> Option<&Topic> {
        self.topics.iter().find(|t| t.id == id).map(Arc::as_ref)
    }

    pub fn parent(&self, id: u32) -> Option<u32> {
        self.topics.iter().find(|t| t.children.contains(&id)).map(|t| t.id)
    }

    fn depth(&self, id: u32) -> usize {
        std::iter::successors(self.parent(id), |&parent| self.parent(parent)).count()
    }

    fn is_fitted(&self, id: u32) -> bool {
        self.topic(id)
            .is_some_and(|t| t.centered && t.items.is_empty() && t.size == fit::size(&t.heading, self.depth(id)))
    }

    fn fit(&mut self, id: u32, exact: bool) -> Result<(), String> {
        let depth = self.depth(id);
        let t = self.change(id)?;
        if t.centered {
            let [w, h] = fit::size(&t.heading, depth);
            t.size = if exact { [w, h] } else { [w.max(t.size[0]), h.max(t.size[1])] };
        }
        Ok(())
    }

    fn rows(&self, id: u32) -> usize {
        self.topic(id)
            .filter(|t| !t.collapsed && !t.children.is_empty())
            .map_or(1, |t| t.children.iter().map(|&child| self.rows(child)).sum())
    }

    pub fn lighter_side(&self) -> BranchSide {
        let weight = |side| {
            let children = self.topic(self.root).map_or(&[][..], |t| &t.children);
            children.iter().filter(|&&id| self.topic(id).is_some_and(|t| t.side == side)).map(|&id| self.rows(id)).sum()
        };
        let (left, right): (usize, usize) = (weight(BranchSide::Left), weight(BranchSide::Right));
        if right <= left { BranchSide::Right } else { BranchSide::Left }
    }

    pub fn balance(&mut self) {
        let Some(root) = self.topic(self.root) else { return };
        let mut rows: Vec<_> = root.children.iter().map(|&id| (self.rows(id), id)).collect();
        rows.sort_by_key(|&(rows, _)| std::cmp::Reverse(rows));
        let (mut left, mut right) = (0, 0);
        for (rows, id) in rows {
            let (side, total) =
                if right <= left { (BranchSide::Right, &mut right) } else { (BranchSide::Left, &mut left) };
            *total += rows;
            if let Ok(topic) = self.change(id) {
                topic.side = side;
            }
        }
    }

    pub fn asset_ids(&self) -> Vec<u32> {
        let mut seen = HashSet::new();
        self.topics
            .iter()
            .flat_map(|t| &t.items)
            .filter_map(|item| match item.content {
                MapContent::Photo { asset_id, .. } if seen.insert(asset_id) => Some(asset_id),
                _ => None,
            })
            .collect()
    }

    pub fn validate(&self) -> Result<(), String> {
        self.geometry().map(drop)
    }

    fn checked_topics(&self) -> Result<HashMap<u32, &Topic>, String> {
        if self.topics.is_empty() || self.topics.len() > MAX_TOPICS {
            return Err("Invalid topic count".into());
        }
        let mut topics = HashMap::new();
        let mut ids = HashSet::new();
        let mut unique = |id| id != 0 && id < self.next_id && ids.insert(id);
        let (mut items, mut images, mut points, mut bytes) = (0, 0, 0, 0);
        for t in &self.topics {
            let [x, y] = t.heading_at;
            if !unique(t.id)
                || t.children.len() > MAX_CHILDREN
                || t.items.len() > MAX_MAP_ITEMS - items
                || t.size.iter().any(|s| !(1.0..=MAX_MAP_SIDE).contains(s))
                || !(0.0..t.size[0]).contains(&x)
                || !(0.0..t.size[1]).contains(&y)
                || t.manual.is_some_and(|pos| {
                    t.id == self.root || pos.iter().any(|v| !v.is_finite() || v.abs() > MAX_MAP_SIDE)
                })
            {
                return Err("Invalid map topic".into());
            }
            topics.insert(t.id, t.as_ref());
            items += t.items.len();
            bytes += t.heading.len();
            if bytes > MAX_MAP_TEXT_BYTES {
                return Err("Too much map text".into());
            }
            for item in &t.items {
                if !unique(item.id) {
                    return Err("Invalid map item id".into());
                }
                let valid = match &item.content {
                    MapContent::Text { text, rect } => {
                        bytes += text.len();
                        bytes <= MAX_MAP_TEXT_BYTES && inside(*rect, t.size)
                    }
                    MapContent::Photo { asset_id, rect } => {
                        images += 1;
                        images <= MAX_MAP_IMAGES && *asset_id != 0 && inside(*rect, t.size)
                    }
                    MapContent::Ink { style, points: path } => {
                        points += path.len();
                        points <= MAX_MAP_POINTS && valid_ink(*style, path)
                    }
                };
                if !valid {
                    return Err("Invalid map content or map limit exceeded".into());
                }
            }
        }
        let mut seen = HashSet::new();
        let mut pending = vec![(self.root, 0)];
        while let Some((id, depth)) = pending.pop() {
            let topic = topics.get(&id).ok_or("Missing topic")?;
            if !seen.insert(id) || depth > MAX_DEPTH {
                return Err("Repeated topic or branch too deep".into());
            }
            pending.extend(topic.children.iter().map(|&child| (child, depth + 1)));
        }
        if seen.len() != topics.len() {
            return Err("Disconnected topic".into());
        }
        Ok(topics)
    }

    pub fn geometry(&self) -> Result<MapGeometry, String> {
        self.layout_excluding(&HashSet::new(), None)
    }

    fn layout_excluding(&self, moving: &HashSet<u32>, required: Option<u32>) -> Result<MapGeometry, String> {
        let by = self.checked_topics()?;
        if !self.topics.iter().any(|t| t.collapsed && !t.children.is_empty()) {
            return self.arrange(&by, true, moving);
        }
        let mut full = self.arrange(&by, true, moving)?;
        if let Ok(compact) = self.arrange(&by, false, moving) {
            if required.is_none_or(|id| compact.topics.iter().any(|t| t.id == id)) {
                return Ok(compact);
            }
            return Ok(full);
        }
        let mut shown = HashSet::from([self.root]);
        for t in &full.topics {
            if shown.contains(&t.id) && !by[&t.id].collapsed {
                shown.extend(&by[&t.id].children);
            }
        }
        if required.is_some_and(|id| !shown.contains(&id)) {
            return Ok(full);
        }
        full.topics.retain(|t| shown.contains(&t.id));
        full.bounds = bounds(&full.topics, self.margin());
        Ok(full)
    }

    fn margin(&self) -> f64 {
        if self.fitted { 24. } else { 0. }
    }

    fn spacing(&self, parent: u32) -> (f64, f64) {
        match (self.fitted, parent == self.root) {
            (false, _) => (56., 24.),
            (true, true) => (102., 72.),
            (true, false) => (69., 30.),
        }
    }

    fn arrange(&self, by: &HashMap<u32, &Topic>, expanded: bool, moving: &HashSet<u32>) -> Result<MapGeometry, String> {
        let main = usize::from(self.layout == MapLayout::Vertical);
        let cross = 1 - main;
        let mut visible = vec![self.root];
        let mut occupied = Vec::new();
        let mut cursor = 0;
        while let Some(&id) = visible.get(cursor) {
            let t = by[&id];
            if id == self.root || t.manual.is_some() {
                let [x, y] = t.manual.unwrap_or_default();
                let rect = [x, y, t.size[0], t.size[1]];
                if occupied.iter().any(|&r| overlap(rect, r)) {
                    return Err("Overlapping manual topics".into());
                }
                occupied.push(rect);
            }
            if expanded || !t.collapsed {
                visible.extend(t.children.iter().copied().filter(|child| !moving.contains(child)));
            }
            cursor += 1;
        }
        let mut spans = HashMap::new();
        for &id in visible.iter().rev() {
            let t = by[&id];
            let mut span = 0.;
            let (_, gap) = self.spacing(id);
            if expanded || !t.collapsed {
                for child in &t.children {
                    if by[child].manual.is_none() {
                        span += spans[child] + gap;
                    }
                }
            }
            spans.insert(id, t.size[cross].max(span - gap));
        }
        let root = occupied[0];
        let mut topics = vec![TopicBox { id: self.root, rect: root, depth: 0, side: BranchSide::Right, connector: None }];
        let mut directions = vec![false];
        occupied.sort_by(|a, b| a[cross].total_cmp(&b[cross]));
        for i in 0..visible.len() {
            let parent = by[&topics[i].id];
            if !expanded && parent.collapsed {
                continue;
            }
            let (p, depth) = (topics[i].rect, topics[i].depth + 1);
            let (reach, gap) = self.spacing(parent.id);
            for negative in [false, true] {
                let children = parent
                    .children
                    .iter()
                    .filter(|id| !moving.contains(*id))
                    .map(|id| by[id])
                    .filter(|child| {
                        let left = if parent.id == self.root {
                            self.layout == MapLayout::TwoSided && child.side == BranchSide::Left
                        } else {
                            directions[i]
                        };
                        left == negative
                    })
                    .collect::<Vec<_>>();
                let total =
                    children.iter().filter(|t| t.manual.is_none()).map(|t| spans[&t.id] + gap).sum::<f64>() - gap;
                let mut start = p[cross] + (p[cross + 2] - total) / 2.;
                for t in children {
                    let mut rect = [0., 0., t.size[0], t.size[1]];
                    if let Some(at) = t.manual {
                        rect[..2].copy_from_slice(&at);
                    } else {
                        rect[main] = if negative { p[main] - t.size[main] - reach } else { p[main] + p[main + 2] + reach };
                        rect[cross] = start + (spans[&t.id] - t.size[cross]) / 2.;
                        for &other in &occupied {
                            if overlap(rect, other) {
                                rect[cross] = other[cross] + other[cross + 2] + gap;
                            }
                        }
                        let index = occupied.partition_point(|r| r[cross] < rect[cross]);
                        occupied.insert(index, rect);
                        start = rect[cross] + (spans[&t.id] + t.size[cross]) / 2. + gap;
                    }
                    let before = center(rect)[main] < center(p)[main];
                    let negative = if self.fitted && t.manual.is_some() { before } else { negative };
                    let side = match self.layout {
                        MapLayout::TwoSided if negative => BranchSide::Left,
                        MapLayout::TwoSided => BranchSide::Right,
                        _ => t.side,
                    };
                    let connector = Some(anchors(p, rect, self.layout == MapLayout::Vertical));
                    topics.push(TopicBox { id: t.id, rect, depth, side, connector });
                    directions.push(negative);
                }
            }
        }
        let bounds = bounds(&topics, self.margin());
        if bounds[2].max(bounds[3]) > MAX_MAP_SIDE {
            return Err("Map too large".into());
        }
        Ok(MapGeometry { bounds, topics })
    }

    pub fn apply(&mut self, edit: MapEdit) -> Result<u32, String> {
        self.checked_topics()?;
        let mut next = self.clone();
        let moving = match edit {
            MapEdit::Reparent { id, .. } | MapEdit::Place { id, manual: None } => Some(id),
            _ => None,
        };
        let placed = matches!(edit, MapEdit::InsertAt { .. });
        let focus = next.edit(edit)?;
        if let Some(id) = moving.filter(|_| next != *self) {
            next.restore_offsets(self, id)?;
        } else if let Err(error) = next.validate() {
            if !placed {
                return Err(error);
            }
            next.change(focus)?.manual = None;
            next.validate()?;
        }
        *self = next;
        Ok(focus)
    }

    fn branch_position(&self, id: u32, moving: &HashSet<u32>) -> Result<([f64; 4], f64), String> {
        let layout = self.layout_excluding(moving, Some(id))?;
        let rect = |key| layout.topics.iter().find(|t| t.id == key).map(|t| t.rect).ok_or("Missing branch");
        let topic = rect(id)?;
        let parent = rect(self.parent(id).ok_or("Missing parent")?)?;
        let dx = (topic[0] + topic[2] / 2.) - (parent[0] + parent[2] / 2.);
        Ok((topic, dx))
    }

    fn restore_offsets(&mut self, before: &Self, id: u32) -> Result<(), String> {
        let moving: HashSet<_> = self
            .branch(id)?
            .into_iter()
            .skip(1)
            .filter(|&key| self.topic(key).is_some_and(|t| t.manual.is_some()))
            .collect();
        if moving.is_empty() {
            return self.validate();
        }
        let ([old_x, old_y, width, _], old_dx) = before.branch_position(id, &HashSet::new())?;
        let (target, new_dx) = self.branch_position(id, &moving)?;
        let mirror = self.layout != MapLayout::Vertical && old_dx * new_dx < 0.;
        for key in moving {
            let child = self.change(key)?;
            if let Some([x, y]) = child.manual {
                let dx = x - old_x;
                let offset = if mirror { width - dx - child.size[0] } else { dx };
                child.manual = Some([target[0] + offset, target[1] + (y - old_y)]);
            }
        }
        if self.branch_position(id, &HashSet::new())?.0 != target {
            return Err("Branch conflicts with manual topics".into());
        }
        Ok(())
    }

    fn fresh(&mut self) -> Result<u32, String> {
        let id = self.next_id;
        self.next_id = id.checked_add(1).ok_or("Map ids exhausted")?;
        Ok(id)
    }

    fn change(&mut self, id: u32) -> Result<&mut Topic, String> {
        self.topics.iter_mut().find(|t| t.id == id).map(Arc::make_mut).ok_or_else(|| "Unknown topic".into())
    }

    fn branch(&self, id: u32) -> Result<Vec<u32>, String> {
        if id == self.root {
            return Err("Cannot move, duplicate or remove root".into());
        }
        let mut ids = vec![id];
        let mut i = 0;
        while let Some(&key) = ids.get(i) {
            ids.extend_from_slice(&self.topic(key).ok_or("Unknown topic")?.children);
            i += 1;
        }
        Ok(ids)
    }

    fn detach(&mut self, id: u32) -> Result<u32, String> {
        let parent = self.parent(id).ok_or("Missing parent")?;
        self.change(parent)?.children.retain(|&c| c != id);
        Ok(parent)
    }

    fn attach(&mut self, parent: u32, index: usize, id: u32) -> Result<(), String> {
        let t = self.change(parent)?;
        if index > t.children.len() {
            return Err("Invalid insertion index".into());
        }
        t.children.insert(index, id);
        t.collapsed = false;
        Ok(())
    }

    fn duplicate(&mut self, id: u32) -> Result<u32, String> {
        let branch = self.branch(id)?;
        let parent = self.parent(id).ok_or("Missing parent")?;
        let index = self.change(parent)?.children.iter().position(|&child| child == id).ok_or("Missing topic")?;
        let mut fresh = HashMap::new();
        for &key in &branch {
            fresh.insert(key, self.fresh()?);
        }
        for key in branch {
            let mut t = self.topic(key).ok_or("Unknown topic")?.clone();
            t.id = fresh[&key];
            t.manual = None;
            for item in &mut t.items {
                item.id = self.fresh()?;
            }
            for child in &mut t.children {
                *child = fresh[child];
            }
            self.topics.push(Arc::new(t));
        }
        self.attach(parent, index + 1, fresh[&id])?;
        Ok(fresh[&id])
    }

    fn edit(&mut self, edit: MapEdit) -> Result<u32, String> {
        use MapEdit::*;
        Ok(match edit {
            Insert { parent, index, side } => {
                let id = self.fresh()?;
                self.attach(parent, index, id)?;
                let size = self.fitted.then(|| fit::size("", self.depth(id)));
                self.topics.push(Arc::new(Topic::blank(id, side, size)));
                id
            }
            InsertAt { parent, index, side, at } => {
                if at.iter().any(|v| !v.is_finite() || v.abs() > MAX_MAP_SIDE) {
                    return Err("Invalid topic position".into());
                }
                let id = self.edit(Insert { parent, index, side })?;
                self.change(id)?.manual = Some(at);
                id
            }
            Heading { id, text } => {
                let exact = self.is_fitted(id);
                self.change(id)?.heading = text;
                self.fit(id, exact)?;
                id
            }
            MoveHeading { id, at } => {
                let t = self.change(id)?;
                t.heading_at = at;
                t.centered = false;
                id
            }
            Resize { id, size } => {
                self.change(id)?.size = size;
                id
            }
            Place { id, manual } => {
                let branch = self.branch(id)?;
                if let Some([x, y]) = manual {
                    let old = self.geometry()?.topics.into_iter().find(|t| t.id == id).ok_or("Hidden topic")?.rect;
                    for key in branch.into_iter().skip(1) {
                        if let Some([a, b]) = self.change(key)?.manual.as_mut() {
                            *a += x - old[0];
                            *b += y - old[1];
                        }
                    }
                }
                self.change(id)?.manual = manual;
                id
            }
            Reparent { id, parent, index, side } => {
                let branch = self.branch(id)?;
                if branch.contains(&parent) {
                    return Err("Cannot create a cycle".into());
                }
                let fitted: Vec<_> = branch.into_iter().filter(|&key| self.is_fitted(key)).collect();
                self.detach(id)?;
                self.attach(parent, index, id)?;
                let t = self.change(id)?;
                t.side = side;
                t.manual = None;
                for key in fitted {
                    self.fit(key, true)?;
                }
                id
            }
            Duplicate(id) => self.duplicate(id)?,
            Delete(id) => {
                let branch = self.branch(id)?;
                let parent = self.detach(id)?;
                self.topics.retain(|t| !branch.contains(&t.id));
                parent
            }
            Collapse { id, collapsed } => {
                self.change(id)?.collapsed = collapsed;
                id
            }
            Layout(layout) => {
                self.layout = layout;
                self.root
            }
            Add { topic, content } => {
                let id = self.fresh()?;
                self.change(topic)?.items.push(MapItem { id, content });
                topic
            }
            Replace { topic, item, content } => {
                self.change(topic)?.items.iter_mut().find(|i| i.id == item).ok_or("Unknown map item")?.content =
                    content;
                topic
            }
            SplitInk { topic, item, fragments } => {
                if fragments.len() > MAX_MAP_ITEMS || fragments.iter().any(|c| !matches!(c, MapContent::Ink { .. })) {
                    return Err("Invalid ink fragments".into());
                }
                let index = self
                    .change(topic)?
                    .items
                    .iter()
                    .position(|t| t.id == item && matches!(t.content, MapContent::Ink { .. }))
                    .ok_or("Unknown map ink")?;
                let mut items = Vec::with_capacity(fragments.len());
                for (i, content) in fragments.into_iter().enumerate() {
                    items.push(MapItem { id: if i == 0 { item } else { self.fresh()? }, content });
                }
                self.change(topic)?.items.splice(index..=index, items);
                topic
            }
            Remove { topic, item } => {
                let items = &mut self.change(topic)?.items;
                let i = items.iter().position(|t| t.id == item).ok_or("Unknown map item")?;
                items.remove(i);
                topic
            }
        })
    }
}

fn bounds(topics: &[TopicBox], margin: f64) -> [f64; 4] {
    let (mut l, mut t, mut r, mut b) = (0_f64, 0_f64, 0_f64, 0_f64);
    for topic in topics {
        let [x, y, w, h] = topic.rect;
        l = l.min(x);
        t = t.min(y);
        r = r.max(x + w);
        b = b.max(y + h);
    }
    [l - margin, t - margin, r - l + 2. * margin, b - t + 2. * margin]
}

fn overlap(a: [f64; 4], b: [f64; 4]) -> bool {
    (0..2).all(|i| a[i] < b[i] + b[i + 2] && b[i] < a[i] + a[i + 2])
}

fn center([x, y, w, h]: [f64; 4]) -> [f64; 2] {
    [x + w / 2., y + h / 2.]
}

fn anchors(parent: [f64; 4], child: [f64; 4], prefer_vertical: bool) -> [[f64; 2]; 2] {
    let (from, to) = (center(parent), center(child));
    let apart = |i: usize| (to[i] - from[i]).abs() > (parent[i + 2] + child[i + 2]) / 2.;
    let axis = usize::from(if prefer_vertical { apart(1) } else { !apart(0) });
    let direction = (to[axis] - from[axis]).signum();
    let (mut start, mut end) = (from, to);
    start[axis] += direction * parent[axis + 2] * 0.4;
    end[axis] -= direction * child[axis + 2] * 0.4;
    [start, end]
}
