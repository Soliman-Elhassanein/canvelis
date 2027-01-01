mod ink;

use std::sync::Arc;

use canvas_model::asset::sha256;
use canvas_model::coords::{CanvasPos, LEVEL_SCALE};
use canvas_model::document::Space;
use canvas_model::embed::{valid_size, EmbedContent, EmbedPlace, MAX_IMAGES_PER_ADD};
use canvas_model::mind_map::{MapContent, MapEdit, MindMap, MAX_MAP_ITEMS};

use super::images::IntakeItem;
use super::web::valid_picture;
use crate::history::EmbedChange;
use crate::session::Session;

impl Session {
    pub fn mind_map(&self, id: u32) -> Option<&Arc<MindMap>> {
        let (Some(pid), index) = self.find_embed(id)? else { return None; };
        let EmbedContent::MindMap(map) = &self.scene_by_id(pid)?.embeds[index].content else { return None; };
        Some(map)
    }

    pub fn add_mind_map(&mut self, name: &str, map: MindMap) -> Option<u32> {
        self.add_mind_map_at(name, map, None)
    }

    pub fn add_mind_map_at(&mut self, name: &str, map: MindMap, at: Option<[f64; 2]>) -> Option<u32> {
        let [w, h] = self.view.viewport;
        if !valid_size([w, h]) || at.iter().flatten().any(|v| !v.is_finite()) { return None; }
        let [left, top, width, height] = map.geometry().ok()?.bounds;
        if !map.asset_ids().is_empty() { return None; }
        let [rw, rh] = map.topic(map.root)?.size;
        let center = at.unwrap_or([w / 2.0, h / 2.0]);
        let (pid, [x, y]) = match self.document.space {
            Space::Infinite { .. } => (0, center),
            Space::Pages { .. } => {
                let pid = self.nearest_page(center)?;
                let (_, [l, t, r, b]) = self.page_rect_by_id(pid)?;
                let project = |point| self.view.camera.canvas_to_screen(&CanvasPos::default().shifted(point), w, h);
                let [x0, y0] = project([l, t]);
                let [x1, y1] = project([r, b]);
                let (l, t, r, b) = (x0.max(0.0), y0.max(0.0), x1.min(w), y1.min(h));
                if l >= r || t >= b { return None; }
                (pid, at.map_or([(l + r) / 2.0, (t + b) / 2.0], |[x, y]| [x.clamp(l, r), y.clamp(t, b)]))
            }
        };
        let rect = [x - rw / 2.0 + left, y - rh / 2.0 + top, width, height];
        self.insert_pinned(pid, "Mind map", name, EmbedContent::MindMap(Arc::new(map)), rect)
    }

    pub fn edit_mind_map(
        &mut self, id: u32, expected: &Arc<MindMap>, edits: Vec<MapEdit>, images: &[IntakeItem],
    ) -> Option<u32> {
        if !self.embeds_idle() || edits.is_empty() || edits.len() > MAX_MAP_ITEMS || images.len() > MAX_IMAGES_PER_ADD
            || !Arc::ptr_eq(self.mind_map(id)?, expected)
        {
            return None;
        }
        self.with_staged_images(|session| session.apply_map_edits(id, expected, edits, images))
    }

    fn apply_map_edits(
        &mut self, id: u32, original: &MindMap, edits: Vec<MapEdit>, images: &[IntakeItem],
    ) -> Option<u32> {
        let mut map = original.clone();
        let known = original.asset_ids();
        let mut photos = images.iter();
        let mut imported = Vec::new();
        let mut focus = map.root;
        for mut edit in edits {
            if let MapEdit::Add { content, .. } | MapEdit::Replace { content, .. } = &mut edit {
                if let MapContent::Photo { asset_id, .. } = content {
                    if *asset_id == 0 {
                        let photo = photos.next()?;
                        if !valid_picture(photo) || sha256(&photo.bytes) != photo.sha256 { return None; }
                        *asset_id = self.register_asset_internal(photo, false).ok()?;
                        imported.push(*asset_id);
                    } else if !known.contains(asset_id) {
                        return None;
                    }
                }
            }
            focus = map.apply(edit).ok()?;
        }
        if photos.next().is_some() || map == *original { return None; }
        let ids = map.asset_ids();
        if imported.iter().any(|id| !ids.contains(id)) || ids.iter().any(|id| self.image_asset_info(*id).is_none())
            || (!imported.is_empty() && self.checked_images(Some(id), &ids).is_none())
        {
            return None;
        }
        let (scene, index) = self.find_embed(id)?;
        let embed = &mut self.embed_list_mut(scene)[index];
        let EmbedPlace::Pinned { origin, size, window } = &embed.place else { return None; };
        let old @ [left, top, ..] = original.geometry().ok()?.bounds;
        let [x, y, width, height] = map.geometry().ok()?.bounds;
        let mut scale = size[0] / window;
        let mut origin = origin.clone();
        if x != left || y != top {
            while scale < 1.0 && origin.level < 4000 {
                origin.refine(origin.level + 1);
                scale *= LEVEL_SCALE;
            }
        }
        let shift = [(x - left) * scale, (y - top) * scale];
        if !shift.iter().all(|v| v.is_finite()) { return None; }
        let place = if old == [x, y, width, height] {
            embed.place.clone()
        } else {
            EmbedPlace::Pinned { origin: origin.shifted(shift), size: [width * scale, height * scale], window: width }
        };
        let after = EmbedContent::MindMap(Arc::new(map));
        if !after.fits(&place) { return None; }
        let before = std::mem::replace(&mut embed.content, after.clone());
        let mut changes = vec![EmbedChange::Shown { id, before, after }];
        if place != embed.place {
            changes.push(EmbedChange::Placed {
                id, before: std::mem::replace(&mut embed.place, place.clone()), after: place,
                before_order: embed.order.clone(), after_order: embed.order.clone(),
                before_scene: scene, after_scene: scene, before_index: index, after_index: index,
            });
        }
        self.record_edit(vec![], changes);
        Some(focus)
    }
}
