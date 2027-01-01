use std::sync::Arc;

use canvas_model::asset::{validate_image_params, ImageMime};
use canvas_model::coords::cell_scale;
use canvas_model::embed::{valid_size, Embed, EmbedContent, EmbedKind, EmbedPlace, TypedPageEmbed};
use canvas_model::exact::ExactView;

use crate::embeds::embed_lists;
use crate::embeds::images::IntakeItem;
use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;

impl Session {
    pub fn typed_page(&self, id: u32) -> Option<&TypedPageEmbed> {
        embed_lists(&self.document.space, &self.document.floating_embeds)
            .flat_map(|(_, list)| list)
            .find(|e| e.id == id)
            .and_then(|e| e.content.page())
    }

    pub fn typed_page_images(&self, id: u32) -> Option<Vec<u32>> {
        Some(self.typed_page(id)?.images.clone())
    }

    pub fn typed_page_stamp(&self, id: u32) -> Option<u32> {
        Some(self.typed_page(id)?.stamp)
    }

    pub fn typed_page_place(&self, id: u32) -> Option<[f64; 3]> {
        let (page_id, place) = embed_lists(&self.document.space, &[]).find_map(|(page_id, list)| {
            list.iter().find(|e| e.id == id && e.content.page().is_some()).map(|e| (page_id.unwrap_or(0), &e.place))
        })?;
        let EmbedPlace::Pinned { origin, size, window } = place else { return None; };
        let camera = self.page_camera_for_id(page_id)?;
        let [w, h] = self.view.viewport;
        let [x, y] = ExactView::new(&camera, origin, w, h).screen_origin();
        Some([x, y, size[0] / window * cell_scale(origin.level, camera.view_level, camera.zoom)])
    }

    pub fn add_typed_page(
        &mut self,
        name: &str,
        text: String,
        images: Vec<u32>,
        paper_mm: Option<[f64; 2]>,
        [x, y, width, height]: [f64; 4],
    ) -> Option<u32> {
        let page = TypedPageEmbed::new(text, images, paper_mm);
        if !page.is_valid() || self.checked_images(None, &page.images).is_none() {
            return None;
        }
        self.add_pinned("Page", name, EmbedContent::Page(Arc::new(page)), [x, y, width, height])
    }

    pub(crate) fn changed_page(
        embed: &Embed,
        text: String,
        images: Vec<u32>,
        width: f64,
        height: f64,
    ) -> Option<(EmbedContent, EmbedPlace)> {
        let paper_mm = embed.content.page()?.paper_mm;
        let page = TypedPageEmbed::new(text, images, paper_mm);
        let valid = page.is_valid() && valid_size([width, height]);
        let place = match &embed.place {
            EmbedPlace::Pinned { origin, size, window: shown } => {
                let scale = size[0] / shown;
                EmbedPlace::Pinned { origin: origin.clone(), size: [width * scale, height * scale], window: width }
            }
            EmbedPlace::Floating { .. } => embed.place.clone(),
        };
        let content = EmbedContent::Page(Arc::new(page));
        (valid && content.fits(&place)).then_some((content, place))
    }

    pub fn change_typed_page(
        &mut self,
        id: u32,
        text: String,
        images: Vec<u32>,
        width: f64,
        height: f64,
    ) -> Option<bool> {
        if !self.idle() {
            return None;
        }
        self.checked_images(Some(id), &images)?;
        let (scene, index) = self.find_embed(id)?;
        let (content, after) = Self::changed_page(&self.embed_list_mut(scene)[index], text, images, width, height)?;
        if self.interaction.embeds.typed_page.as_ref().is_some_and(|(page_id, ..)| *page_id == id) {
            self.interaction.embeds.typed_page = None;
        }
        let started = self.interaction.embeds.drag.take_if(|(drag, _)| *drag == id).map(|(_, start)| start);
        let embed = &mut self.embed_list_mut(scene)[index];
        let before = started.unwrap_or_else(|| embed.place.clone());
        embed.place = after.clone();
        let shown = std::mem::replace(&mut embed.content, content.clone());
        let mut embeds = Vec::new();
        if shown != content {
            embeds.push(EmbedChange::Shown { id, before: shown, after: content });
        }
        if before != after {
            let order = embed.order.clone();
            embeds.push(EmbedChange::Placed {
                id, before, after, before_order: order.clone(), after_order: order,
                before_scene: scene, after_scene: scene, before_index: index, after_index: index,
            });
        }
        if embeds.is_empty() {
            return Some(false);
        }
        self.record_action(UndoAction::Edit { strokes: vec![], embeds });
        Some(true)
    }

    pub fn keep_typed_page(&mut self, id: u32, text: String, images: Vec<u32>, width: f64, height: f64) {
        if self.checked_images(Some(id), &images).is_some() {
            self.interaction.embeds.typed_page = Some((id, text, images, [width, height]));
        }
    }

    pub fn image_asset_info(&self, asset_id: u32) -> Option<(u32, u32, bool)> {
        self.document
            .assets
            .iter()
            .find(|a| a.id == asset_id)
            .map(|a| (a.width_px, a.height_px, a.mime == ImageMime::Jpeg))
    }

    pub fn register_page_images(&mut self, items: &[IntakeItem]) -> Vec<u32> {
        let mut bytes_left = canvas_model::embed::MAX_EMBED_BYTES;
        let mut hashes = std::collections::HashSet::new();
        let mut ids = Vec::with_capacity(items.len());
        for item in items {
            if validate_image_params(&item.bytes, item.width_px, item.height_px, item.mime).is_err() {
                continue;
            }
            if !hashes.contains(&item.sha256) {
                if item.bytes.len() > bytes_left { continue; }
                hashes.insert(item.sha256);
                bytes_left -= item.bytes.len();
            }
            if let Ok(id) = self.register_asset_internal(item, false) {
                ids.push(id);
            }
        }
        ids
    }

    pub fn convert_text_to_page(&mut self, id: u32, width: f64, height: f64) -> Option<bool> {
        if !self.embeds_idle() || !valid_size([width, height]) || !self.can_add_embeds([EmbedKind::Page]) {
            return None;
        }
        let (scene, index) = self.find_embed(id)?;
        let embed = &self.embed_list_mut(scene)[index];
        let text = embed.content.text()?;
        let after_content = EmbedContent::Page(Arc::new(TypedPageEmbed::new(text.text.clone(), Vec::new(), None)));
        let after_place = match &embed.place {
            EmbedPlace::Pinned { origin, size, window } => {
                let scale = size[0] / window;
                EmbedPlace::Pinned { origin: origin.clone(), size: [width * scale, height * scale], window: width }
            }
            EmbedPlace::Floating { rect: [x, y, _, _], state, .. } => {
                EmbedPlace::Floating { rect: [*x, *y, width, height], window: width, state: *state }
            }
        };
        if !after_content.fits(&after_place) {
            return None;
        }
        self.interaction.embeds.typed = None;
        let embed = &mut self.embed_list_mut(scene)[index];
        let before_place = std::mem::replace(&mut embed.place, after_place.clone());
        let before_content = std::mem::replace(&mut embed.content, after_content.clone());
        let order = embed.order.clone();
        let mut embeds = vec![EmbedChange::Shown { id, before: before_content, after: after_content }];
        if before_place != after_place {
            embeds.push(EmbedChange::Placed {
                id, before: before_place, after: after_place, before_order: order.clone(), after_order: order,
                before_scene: scene, after_scene: scene, before_index: index, after_index: index,
            });
        }
        self.record_action(UndoAction::Edit { strokes: vec![], embeds });
        Some(true)
    }
}

#[cfg(test)]
mod tests {
    use canvas_model::asset::{sha256, ImageMime};
    use canvas_model::embed::MAX_EMBEDS;

    use super::*;
    use crate::embeds::images::{AddAt, IntakeItem};

    fn session() -> Session {
        let mut session = Session::default();
        session.view.viewport = [1280.0, 800.0];
        session.view.camera.zoom = 2.0;
        session
    }

    fn png(tag: u8) -> IntakeItem {
        let mut bytes = include_bytes!("../../../../../test/fixtures/embeds/clean/opaque.png").to_vec();
        bytes.push(tag);
        let sha = sha256(&bytes);
        IntakeItem { bytes: bytes.into(), mime: ImageMime::Png, width_px: 1, height_px: 1, name: format!("p{tag}.png"), sha256: sha }
    }

    #[test]
    fn typed_page_add_edit_floating_scroll_and_undo() {
        let mut s = session();
        let id = s.add_typed_page("Notes", "".into(), vec![], None, [100.0, 80.0, 400.0, 200.0]).unwrap();
        assert_eq!(s.list_embeds()[0].name, "Notes");
        assert_eq!(s.list_embeds()[0].kind, EmbedKind::Page);
        assert_eq!(s.typed_page(id).unwrap().text, "");
        assert_eq!(s.typed_page_place(id), Some([100.0, 80.0, 1.0]));

        assert_eq!(s.change_typed_page(id, "Hello".into(), vec![], 400.0, 320.0), Some(true));
        let pinned_rect = s.infinite_scene().embed_rects(&s.view.camera, s.view.viewport).next().unwrap().1;
        assert_eq!(pinned_rect.map(f64::round), [100.0, 80.0, 400.0, 320.0]);
        assert_eq!(s.change_typed_page(id, "Hello".into(), vec![], 400.0, 320.0), Some(false));

        assert!(s.float_embed(id));
        let before_float = s.document.floating_embeds[0].place.clone();
        assert_eq!(s.change_typed_page(id, "Much longer\ntext".into(), vec![], 400.0, 900.0), Some(true));
        assert_eq!(s.document.floating_embeds[0].place, before_float);

        s.keep_typed_page(id, "Autosaved".into(), vec![], 400.0, 950.0);
        assert_eq!(s.snapshot_to_save().floating_embeds[0].content.page().unwrap().text, "Autosaved");
        assert_eq!(s.typed_page(id).unwrap().text, "Much longer\ntext");

        s.undo();
        assert_eq!(s.typed_page(id).unwrap().text, "Hello");
        s.undo();
        assert_eq!(s.document.floating_embeds.len(), 0);
        s.undo();
        assert_eq!(s.typed_page(id).unwrap().text, "");
        s.undo();
        assert!(s.list_embeds().is_empty());
    }

    #[test]
    fn convert_text_to_page_keeps_words_position_and_undoes_once() {
        let mut s = session();
        assert!(s.start_text(120.0, 90.0));
        let tid = s.add_text(canvas_model::embed::TextEmbed::new("# Title\nBody".into(), 0xFF1B_2340, 20.0, 400.0), 180.0, 70.0).unwrap();
        let before_rect = s.infinite_scene().embed_rects(&s.view.camera, s.view.viewport).next().unwrap().1;
        assert_eq!(s.convert_text_to_page(tid, 340.0, 200.0), Some(true));
        assert_eq!(s.list_embeds()[0].kind, EmbedKind::Page);
        assert_eq!(s.typed_page(tid).unwrap().text, "# Title\nBody");
        assert_eq!(s.typed_page(tid).unwrap().paper_mm, None);
        let after_rect = s.infinite_scene().embed_rects(&s.view.camera, s.view.viewport).next().unwrap().1;
        assert_eq!((after_rect[0].round(), after_rect[1].round(), after_rect[2].round(), after_rect[3].round()),
            (before_rect[0].round(), before_rect[1].round(), 340.0, 200.0));
        s.undo();
        assert_eq!(s.list_embeds()[0].kind, EmbedKind::Text);
        assert_eq!(s.text_embed(tid).unwrap().text, "# Title\nBody");
        s.redo();
        assert_eq!(s.list_embeds()[0].kind, EmbedKind::Page);

        assert!(s.float_embed(tid));
        assert_eq!(s.convert_text_to_page(tid, 340.0, 200.0), None);

        assert!(s.start_text(200.0, 200.0));
        let f_id = s.add_text(canvas_model::embed::TextEmbed::new("Float".into(), 0xFF1B_2340, 20.0, 200.0), 120.0, 40.0).unwrap();
        assert!(s.float_embed(f_id));
        assert_eq!(s.convert_text_to_page(f_id, 340.0, 220.0), Some(true));
        assert_eq!(s.typed_page(f_id).unwrap().text, "Float");
        s.undo();
        assert_eq!(s.text_embed(f_id).unwrap().text, "Float");
    }

    #[test]
    fn page_assets_are_retained_cloned_remapped_and_limited() {
        let mut s = session();
        let ticket = s.begin_add_images(AddAt::Point(100.0, 100.0));
        let a1 = s.register_asset_internal(&png(1), false).unwrap();
        let a2 = s.register_asset_internal(&png(2), false).unwrap();
        drop(ticket);
        let md = format!("![a](asset:{a1})\n![b](asset:{a2})");
        let id = s.add_typed_page("Pics", md.clone(), vec![a1, a2], Some([210.0, 297.0]), [100.0, 80.0, 400.0, 300.0]).unwrap();
        assert!(s.embed_image_ids().contains(&a1) && s.embed_image_ids().contains(&a2));
        assert_eq!(s.snapshot().assets.len(), 2);

        assert!(s.float_embed(id));
        let cloned = s.clone_embed(id).unwrap();
        assert_eq!(s.typed_page(cloned).unwrap().images, vec![a1, a2]);
        assert_eq!(s.typed_page(cloned).unwrap().text, md);

        assert!(s.delete_embed(id));
        assert!(s.snapshot().assets.len() == 2);
        assert!(s.delete_embed(cloned));
        assert!(s.snapshot().assets.is_empty());
        s.undo();
        assert_eq!(s.snapshot().assets.len(), 2);

        assert!(s.pin_embed(cloned, [100.0, 100.0, 400.0, 300.0], Some(400.0)));
        s.select_embeds(&[cloned]);
        assert!(s.copy_selection());
        s.paste(300.0, 200.0);
        let pasted = s.list_embeds().last().unwrap().id;
        assert_eq!(s.typed_page(pasted).unwrap().images, vec![a1, a2]);

        let mut full = session();
        for _ in 0..MAX_EMBEDS {
            assert!(full.add_typed_page("", "".into(), vec![], None, [0.0, 0.0, 200.0, 200.0]).is_some());
        }
        assert!(full.add_typed_page("", "".into(), vec![], None, [0.0, 0.0, 200.0, 200.0]).is_none());
        assert!(full.start_text(50.0, 50.0));
        let extra_text = full.add_text(canvas_model::embed::TextEmbed::new("x".into(), 0xFF00_0000, 20.0, 0.0), 60.0, 40.0).unwrap();
        assert_eq!(full.convert_text_to_page(extra_text, 340.0, 200.0), None);
    }

    #[test]
    fn paste_remaps_missing_and_cyclic_asset_ids_without_collision() {
        let mut map = std::collections::HashMap::new();
        map.insert(1, 2);
        map.insert(2, 1);
        assert_eq!(crate::embeds::clips::remap_asset_refs("![a](asset:1) ![b](asset:2) ![c](asset:12)", &map),
            "![a](asset:2) ![b](asset:1) ![c](asset:12)");
    }

    #[test]
    fn register_page_images_validates_deduplicates_and_reports_info() {
        let mut s = session();
        let first = png(7);
        let duplicate = first.clone();
        let bad = IntakeItem { bytes: vec![1, 2, 3].into(), width_px: 10, height_px: 10, ..png(8) };
        let ids = s.register_page_images(&[first, duplicate, bad]);
        assert_eq!(ids.len(), 2);
        assert_eq!(ids[0], ids[1]);
        assert_eq!(s.image_asset_info(ids[0]), Some((1, 1, false)));
        assert_eq!(s.image_asset_info(999), None);
        let page_id = s.add_typed_page("With pic", "![a](asset:1)".into(), vec![ids[0]], None, [0.0, 0.0, 200.0, 200.0]).unwrap();
        assert_eq!(s.typed_page_images(page_id), Some(vec![ids[0]]));
        assert_eq!(s.typed_page_stamp(page_id), Some(s.typed_page(page_id).unwrap().stamp));
        assert_eq!(s.typed_page_images(9999), None);
        assert_eq!(s.typed_page_stamp(9999), None);
    }
}
