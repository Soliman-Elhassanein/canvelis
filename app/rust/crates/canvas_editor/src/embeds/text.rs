use std::sync::Arc;

use canvas_model::coords::cell_scale;
use canvas_model::document::{DocumentSnapshot, Space};
use canvas_model::embed::{embed_name, valid_size, Embed, EmbedContent, EmbedKind, EmbedPlace, TextEmbed};

use crate::embeds::embed_lists;
use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;

impl Session {
    pub fn text_embed(&self, id: u32) -> Option<&TextEmbed> {
        embed_lists(&self.document.space, &self.document.floating_embeds).flat_map(|(_, list)| list).find(|e| e.id == id).and_then(|e| e.content.text())
    }

    pub fn add_text_box(&mut self, text: TextEmbed, rect: [f64; 4]) -> Option<u32> {
        if !text.is_valid() || self.interaction.embeds.typed.is_some() { return None; }
        self.add_pinned("Text", "", EmbedContent::Text(Arc::new(text)), rect)
    }

    pub fn start_text(&mut self, x: f64, y: f64) -> bool {
        self.interaction.embeds.text_at = None;
        self.interaction.embeds.typed = None;
        if !self.embeds_idle() || !x.is_finite() || !y.is_finite() || !self.can_add_embeds([EmbedKind::Text]) { return false; }
        let page_id = match &self.document.space {
            Space::Infinite { .. } => 0,
            Space::Pages { .. } => match self.hit_page_at(x, y) {
                Some((_, page_id, _)) => page_id,
                None => return false,
            },
        };
        let Some(camera) = self.page_camera_for_id(page_id) else { return false; };
        let [w, h] = self.view.viewport;
        let origin = camera.screen_to_canvas(x, y, w, h).at_level(camera.view_level);
        self.interaction.embeds.text_at = Some((page_id, EmbedPlace::Pinned { origin, size: [1.0 / camera.zoom; 2], window: 1.0 }));
        true
    }

    pub fn text_place(&self, id: Option<u32>) -> Option<[f64; 3]> {
        let (page_id, place) = match id {
            None => self.interaction.embeds.text_at.as_ref().map(|(page_id, place)| (*page_id, place))?,
            Some(id) => embed_lists(&self.document.space, &[]).find_map(|(page_id, list)| {
                list.iter().find(|e| e.id == id).map(|e| (page_id.unwrap_or(0), &e.place))
            })?,
        };
        let EmbedPlace::Pinned { origin, size, window } = place else { return None; };
        let camera = self.page_camera_for_id(page_id)?;
        let [w, h] = self.view.viewport;
        let [x, y] = camera.canvas_to_screen(origin, w, h);
        Some([x, y, size[0] / window * cell_scale(origin.level, camera.view_level, camera.zoom)])
    }

    fn new_text(&self, text: TextEmbed, window: f64, height: f64) -> Option<(u64, Embed)> {
        if !self.can_add_embeds([EmbedKind::Text]) || !text.is_valid() || !valid_size([window, height]) { return None; }
        let (page_id, EmbedPlace::Pinned { origin, size: [unit, _], .. }) = self.interaction.embeds.text_at.clone()? else { return None; };
        self.page_camera_for_id(page_id)?;
        let place = EmbedPlace::Pinned { origin, size: [window * unit, height * unit], window };
        let content = EmbedContent::Text(Arc::new(text));
        let id = self.next_embed_id as u32;
        let order = self.scene_by_id(page_id)?.order_on_top()?;
        content.fits(&place).then(|| (page_id, Embed {
            id, name: embed_name("Text", "", id), content, place, order, damaged: false,
        }))
    }

    pub fn add_text(&mut self, text: TextEmbed, window: f64, height: f64) -> Option<u32> {
        if !self.embeds_idle() { return None; }
        let (page_id, embed) = self.new_text(text, window, height)?;
        self.interaction.embeds.text_at = None;
        self.interaction.embeds.typed = None;
        self.next_embed_id += 1;
        let id = embed.id;
        let index = self.scene_by_id_mut(page_id).unwrap().place_embed(embed.clone());
        let added = EmbedChange::Added(Some(page_id), index, embed);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![added] });
        Some(id)
    }

    pub fn set_text_background(&mut self, id: u32, background: Option<u32>) -> bool {
        if !self.embeds_idle() { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let embed = &mut self.embed_list_mut(scene)[index];
        let Some(text) = embed.content.text() else { return false; };
        let after = EmbedContent::Text(Arc::new(text.clone().with_background(background)));
        if embed.content == after { return false; }
        let before = std::mem::replace(&mut embed.content, after.clone());
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Shown { id, before, after }] });
        true
    }

    fn changed_text(embed: &Embed, text: TextEmbed, window: f64, height: f64) -> Option<(EmbedContent, EmbedPlace)> {
        let text = text.with_background(embed.content.text()?.background);
        let place = match &embed.place {
            EmbedPlace::Pinned { origin, size, window: shown } => {
                let scale = size[0] / shown;
                EmbedPlace::Pinned { origin: origin.clone(), size: [window * scale, height * scale], window }
            }
            EmbedPlace::Floating { rect: [x, y, w, _], window: shown, state } => {
                let scale = w / shown;
                EmbedPlace::Floating { rect: [*x, *y, window * scale, height * scale], window, state: *state }
            }
        };
        let valid = text.is_valid() && valid_size([window, height]);
        let content = EmbedContent::Text(Arc::new(text));
        (valid && content.fits(&place)).then_some((content, place))
    }

    pub fn change_text(&mut self, id: u32, text: TextEmbed, window: f64, height: f64) -> Option<bool> {
        if !self.idle() { return None; }
        let (scene, index) = self.find_embed(id)?;
        let (content, after) = Self::changed_text(&self.embed_list_mut(scene)[index], text, window, height)?;
        self.interaction.embeds.typed = None;
        let started = self.interaction.embeds.drag.take_if(|(drag, _)| *drag == id).map(|(_, start)| start);
        let embed = &mut self.embed_list_mut(scene)[index];
        let before = started.unwrap_or_else(|| embed.place.clone());
        embed.place = after.clone();
        let shown = std::mem::replace(&mut embed.content, content.clone());
        let mut embeds = Vec::new();
        if shown != content { embeds.push(EmbedChange::Shown { id, before: shown, after: content }); }
        if before != after {
            let order = embed.order.clone();
            embeds.push(EmbedChange::Placed {
                id, before, after, before_order: order.clone(), after_order: order,
                before_scene: scene, after_scene: scene, before_index: index, after_index: index,
            });
        }
        if embeds.is_empty() { return Some(false); }
        self.record_action(UndoAction::Edit { strokes: vec![], embeds });
        Some(true)
    }

    pub fn keep_typed(&mut self, id: Option<u32>, text: TextEmbed, window: f64, height: f64) {
        self.interaction.embeds.typed = Some((id, text, [window, height]));
    }

    pub fn snapshot_to_save(&self) -> Arc<DocumentSnapshot> {
        let mut document = self.snapshot();
        if !Arc::ptr_eq(&document.laser, &self.laser.samples) {
            Arc::make_mut(&mut document).laser = self.laser.samples.clone();
        }
        if let Some((id, text, images, [width, height])) = self.interaction.embeds.typed_page.clone() {
            if let (Some((scene, index)), Some(used)) = (self.find_embed(id), self.checked_images(Some(id), &images)) {
                let saved = Arc::make_mut(&mut document);
                let embed = match scene {
                    None => &mut saved.floating_embeds[index],
                    Some(pid) => &mut saved.scenes_mut().find(|(page, _)| *page == pid).unwrap().1.embeds[index],
                };
                if let Some((content, place)) = Self::changed_page(embed, text, images, width, height) {
                    embed.content = content;
                    embed.place = place;
                    saved.assets = self.document.assets.iter().filter(|a| used.contains(&a.id)).cloned().collect();
                }
            }
        }
        let Some((id, text, [window, height])) = self.interaction.embeds.typed.clone() else { return document; };
        match id {
            None => if let Some((page_id, embed)) = self.new_text(text, window, height) {
                if let Some(scene) = Arc::make_mut(&mut document).scenes_mut().find(|(page, _)| *page == page_id).map(|(_, scene)| scene) {
                    scene.place_embed(embed);
                }
            },
            Some(id) => {
                let Some((scene, index)) = self.find_embed(id) else { return document; };
                let saved = Arc::make_mut(&mut document);
                let embed = match scene {
                    None => &mut saved.floating_embeds[index],
                    Some(pid) => &mut saved.scenes_mut().find(|(page, _)| *page == pid).unwrap().1.embeds[index],
                };
                if let Some((content, place)) = Self::changed_text(embed, text, window, height) {
                    embed.content = content;
                    embed.place = place;
                }
            }
        }
        document
    }
}

#[cfg(test)]
mod tests {
    use canvas_model::embed::{EmbedKind, MAX_EMBEDS};
    use canvas_model::paper::{PaperSpec, SpaceKind};

    use super::*;
    use crate::pages::{CanvasConfig, CoverRequest};

    fn text(words: &str) -> TextEmbed { TextEmbed::new(words.into(), 0xFF1B_2340, 20.0, 400.0) }

    fn session() -> Session {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        session.view.camera.zoom = 2.0;
        session
    }

    fn add(session: &mut Session, words: &str, [x, y, w, h]: [f64; 4]) -> Option<u32> {
        assert!(session.start_text(x, y));
        session.add_text(text(words), w, h)
    }

    fn rect(session: &Session, id: u32) -> [f64; 4] {
        session.infinite_scene().embed_rects(&session.view.camera, session.view.viewport)
            .find(|(e, _)| e.id == id).unwrap().1.map(f64::round)
    }

    #[test]
    fn text_background_is_one_step_and_survives_edit_and_paste() {
        let mut session = session();
        let id = add(&mut session, "First", [100.0, 50.0, 60.0, 35.0]).unwrap();
        let white = Some(0xFFFF_FFFF);
        assert!(session.set_text_background(id, white));
        assert!(!session.set_text_background(id, white));
        session.undo();
        assert_eq!(session.text_embed(id).unwrap().background, None);
        session.redo();
        assert_eq!(session.text_embed(id).unwrap().background, white);
        assert_eq!(session.change_text(id, text("Second"), 120.0, 35.0), Some(true));
        session.select_embeds(&[id]);
        session.copy_selection();
        session.paste(500.0, 400.0);
        assert_eq!(session.list_embeds().len(), 2);
        for item in session.list_embeds() {
            assert_eq!(session.text_embed(item.id).unwrap(), &text("Second").with_background(white));
        }
    }

    #[test]
    fn a_text_box_is_added_changed_and_undone_in_one_step_each_and_keeps_its_scale() {
        let mut session = session();
        let id = add(&mut session, "Hello", [100.0, 50.0, 60.0, 35.0]).unwrap();
        assert_eq!((rect(&session, id), session.list_embeds()[0].name.as_str()), ([100.0, 50.0, 60.0, 35.0], "Text 1"));
        session.view.camera.zoom = 4.0;
        let [x, y, ..] = rect(&session, id);
        assert_eq!(session.change_text(id, text("Hello there"), 120.0, 62.0), Some(true));
        assert_eq!(rect(&session, id), [x, y, 240.0, 124.0], "a box twice as big on screen stays twice as big");
        assert_eq!(session.text_embed(id).unwrap().text, "Hello there");
        assert_eq!(session.change_text(id, text("Hello there"), 120.0, 62.0), Some(false), "nothing changed, so there is no step");
        session.undo();
        assert_eq!((rect(&session, id), session.text_embed(id).unwrap().text.as_str()), ([x, y, 120.0, 70.0], "Hello"));
        session.undo();
        assert!(session.list_embeds().is_empty() && !session.can_undo());
        session.redo();
        session.redo();
        assert_eq!((rect(&session, id), session.text_embed(id).unwrap().text.as_str()), ([x, y, 240.0, 124.0], "Hello there"));
    }

    #[test]
    fn a_box_being_typed_stays_at_its_place_while_the_view_moves_and_is_no_step_before_it_is_added() {
        let mut session = session();
        assert!(session.start_text(100.0, 50.0));
        assert_eq!(session.text_place(None), Some([100.0, 50.0, 1.0]));
        session.view.camera.zoom = 4.0;
        session.view.camera.pan(10.0, 0.0);
        let [x, y, scale] = session.text_place(None).unwrap();
        assert_eq!(scale, 2.0);
        assert!(!session.can_undo() && session.list_embeds().is_empty());
        let id = session.add_text(text("Hello"), 60.0, 35.0).unwrap();
        assert_eq!(rect(&session, id), [x.round(), y.round(), 120.0, 70.0]);
        assert_eq!(session.text_place(Some(id)), Some([x, y, scale]), "the box is where it was typed, also out of view");
        assert_eq!((session.text_place(None), session.add_text(text("Again"), 60.0, 35.0)), (None, None));
    }

    #[test]
    fn a_width_drag_that_ends_in_a_change_is_one_step_back_to_where_it_started() {
        let mut session = session();
        let id = add(&mut session, "Hello there", [100.0, 50.0, 120.0, 35.0]).unwrap();
        assert!(session.resize_pinned_embed(id, [100.0, 50.0, 80.0, 62.0], Some(80.0), false));
        assert!(session.resize_pinned_embed(id, [100.0, 50.0, 60.0, 62.0], Some(60.0), false));
        assert_eq!(session.change_text(id, TextEmbed { wrap: 0.0, ..text("Hello there") }, 60.0, 62.0), Some(true));
        assert_eq!(rect(&session, id), [100.0, 50.0, 60.0, 62.0]);
        session.undo();
        assert_eq!((rect(&session, id), session.text_embed(id).unwrap().wrap), ([100.0, 50.0, 120.0, 35.0], 400.0));
        session.undo();
        assert!(session.list_embeds().is_empty());
    }

    #[test]
    fn empty_or_oversized_text_is_refused() {
        let mut session = session();
        for bad in ["", " \n", &"a".repeat(canvas_model::embed::MAX_TEXT_BYTES + 1)] {
            assert_eq!(add(&mut session, bad, [0.0, 0.0, 60.0, 35.0]), None);
        }
        let id = add(&mut session, "Hello", [0.0, 0.0, 60.0, 35.0]).unwrap();
        assert_eq!(session.change_text(id, text(""), 60.0, 35.0), None);
        assert_eq!(session.list_embeds().len(), 1);
    }

    #[test]
    fn floating_text_keeps_its_words_and_each_placement_undoes_separately() {
        let mut session = session();
        let id = add(&mut session, "Hello", [100.0, 50.0, 120.0, 35.0]).unwrap();
        let original = session.snapshot();
        assert!(session.float_embed(id));
        let floated = session.snapshot();
        assert_eq!(session.text_embed(id), Some(&text("Hello")));
        assert!(session.move_floating_embed(id, [200.0, 80.0, 120.0, 35.0], None, true));
        let moved = session.snapshot();
        let shown = [200.0, 80.0, 240.0, 70.0];
        assert!(session.move_floating_embed(id, shown, None, true));
        let resized = session.snapshot();
        assert!(session.pin_embed(id, shown, None));
        assert_eq!(rect(&session, id), shown);
        let pinned = session.snapshot();
        for state in [&resized, &moved, &floated, &original] {
            session.undo();
            assert!(session.snapshot().all_embeds().eq(state.all_embeds()));
        }
        for state in [&floated, &moved, &resized, &pinned] {
            session.redo();
            assert!(session.snapshot().all_embeds().eq(state.all_embeds()));
        }
        assert!(session.float_embed(id));
        session.keep_typed(Some(id), text("Saved"), 120.0, 70.0);
        assert_eq!(session.snapshot_to_save().floating_embeds[0].content.text().unwrap().text, "Saved");
        assert_eq!(session.change_text(id, text("Edited"), 120.0, 70.0), Some(true));
        assert!(session.copy_floating_embed(id, false));
        session.paste(500.0, 400.0);
        assert_eq!(session.infinite_scene().embeds[0].content.text(), Some(&text("Edited")));
        let clone = session.clone_embed(id).unwrap();
        assert_eq!(session.text_embed(clone), Some(&text("Edited")));
    }

    fn saved(session: &Session) -> Vec<(u32, String, [f64; 2])> {
        session.snapshot_to_save().all_embeds().filter_map(|e| {
            let EmbedPlace::Pinned { size, .. } = &e.place else { return None; };
            Some((e.id, e.content.text()?.text.clone(), *size))
        }).collect()
    }

    #[test]
    fn words_being_typed_are_only_in_what_is_saved_until_typing_ends() {
        for pages in [false, true] {
            let mut session = session();
            if pages {
                session.new_configured_canvas(CanvasConfig {
                    space_kind: SpaceKind::Pages, page_width_mm: 210.0, page_height_mm: 297.0, infinite_zoom: true,
                    default_paper: PaperSpec::default(), assets: vec![],
                    cover: CoverRequest { has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None },
                });
            }
            assert!(session.start_text(300.0, 200.0));
            let before = session.snapshot();
            session.keep_typed(None, text("Hel"), 60.0, 35.0);
            session.keep_typed(None, text("Hello"), 60.0, 35.0);
            let typed = saved(&session);
            assert_eq!((typed.len(), typed[0].1.as_str()), (1, "Hello"));
            assert!(Arc::ptr_eq(&session.snapshot(), &before) && session.list_embeds().is_empty() && !session.can_undo());
            session.keep_typed(None, text(" "), 60.0, 35.0);
            assert!(saved(&session).is_empty(), "an empty box is not saved");
            session.keep_typed(None, text("Hello"), 60.0, 35.0);
            let id = session.add_text(text("Hello"), 60.0, 35.0).unwrap();
            assert_eq!(saved(&session), typed, "the box is where it was saved while typing");

            session.keep_typed(Some(id), text("Hello there"), 120.0, 35.0);
            assert_eq!((saved(&session)[0].1.as_str(), session.text_embed(id).unwrap().text.as_str()), ("Hello there", "Hello"));
            session.keep_typed(Some(id), text(""), 60.0, 35.0);
            assert_eq!(saved(&session), typed, "words are never saved away before the box is deleted");
            session.keep_typed(Some(id), text("Hello there"), 120.0, 35.0);
            assert_eq!(session.change_text(id, text("Hello"), 60.0, 35.0), Some(false));
            assert_eq!(saved(&session), typed, "what was typed and taken back is gone");
            session.keep_typed(Some(id), text("Hello there"), 120.0, 35.0);
            assert!(session.delete_embed(id));
            session.undo();
            assert_eq!(saved(&session), typed);
            session.undo();
            assert!(saved(&session).is_empty() && !session.can_undo());
        }
    }

    #[test]
    fn a_change_during_another_press_is_refused_and_a_window_being_dragged_keeps_its_start() {
        let mut session = session();
        let id = add(&mut session, "Hello", [100.0, 50.0, 60.0, 35.0]).unwrap();
        session.pointer_down(1, 500.0, 400.0, None, 0);
        assert_eq!(session.change_text(id, text("Hello there"), 120.0, 35.0), None);
        session.cancel_stroke();
        let start = [0.0, 0.0, 400.0, 300.0];
        let page = session.add_web("a", "https://a.example/", start).unwrap();
        let moved = [50.0, 0.0, 400.0, 300.0];
        let place = |session: &Session| match session.document.floating_embeds[0].place {
            EmbedPlace::Floating { rect, .. } => rect,
            _ => unreachable!(),
        };
        assert!(session.move_floating_embed(page, moved, None, false));
        assert_eq!(session.change_text(id, text("Hello there"), 120.0, 35.0), Some(true));
        assert!(session.move_floating_embed(page, moved, None, true));
        session.undo();
        assert_eq!((place(&session), session.text_embed(id).unwrap().text.as_str()), (start, "Hello there"));
        session.undo();
        assert_eq!(session.text_embed(id).unwrap().text, "Hello");
    }

    #[test]
    fn a_text_box_is_cut_pasted_and_picked_like_an_image() {
        let mut session = session();
        let id = add(&mut session, "# Title", [100.0, 50.0, 60.0, 35.0]).unwrap();
        assert_eq!(session.infinite_scene().embed_at(&session.view.camera, session.view.viewport, [120.0, 60.0]), Some(id));
        session.select_embeds(&[id]);
        session.cut_selection();
        assert!(session.list_embeds().is_empty());
        session.paste(500.0, 400.0);
        let pasted = session.list_embeds()[0].clone();
        assert_eq!((pasted.kind, session.text_embed(pasted.id).unwrap()), (EmbedKind::Text, &text("# Title")));
        assert_eq!(rect(&session, pasted.id)[2..], [60.0, 35.0]);
    }

    #[test]
    fn text_boxes_have_a_limit_of_their_own() {
        let mut session = session();
        for _ in 0..MAX_EMBEDS + 1 {
            assert!(add(&mut session, "a", [0.0, 0.0, 20.0, 35.0]).is_some());
        }
        assert_eq!(session.add_budget().embeds_left, MAX_EMBEDS as u32);
        let rect = [0.0, 0.0, 400.0, 300.0];
        for _ in 0..MAX_EMBEDS {
            assert!(session.add_web("a", "https://a.example/", rect).is_some());
        }
        assert!(session.add_web("a", "https://a.example/", rect).is_none());
        assert!(add(&mut session, "a", [0.0, 0.0, 20.0, 35.0]).is_some());
    }

    #[test]
    fn many_text_boxes_all_show_on_the_minimap_and_leave_room_for_the_ink() {
        let mut session = session();
        session.pointer_down(1, 10.0, 10.0, None, 0);
        for i in 1..3000 { session.pointer_move(1, 10.0 + f64::from(i % 900), 10.0 + f64::from(i % 700), None, i as u64 * 1000); }
        session.pointer_up(1, 4_000_000);
        let ink = |session: &mut Session| session.minimap_update(1.4, 0).snapshot.unwrap().strokes.iter()
            .filter(|s| s.color != 0xFF80_8080).map(|s| s.points.len()).sum::<usize>();
        let alone = ink(&mut session);
        for i in 0..2000 {
            assert!(add(&mut session, "a", [f64::from(i % 50) * 20.0, f64::from(i / 50) * 20.0, 18.0, 18.0]).is_some());
        }
        let strokes = session.minimap_update(1.4, 0).snapshot.unwrap().strokes;
        assert_eq!(strokes.iter().filter(|s| s.color == 0xFF80_8080).count(), 2000);
        assert!(ink(&mut session) * 2 >= alone, "{alone}");
    }

    #[test]
    fn only_a_dot_at_the_press_is_taken_back() {
        let mut session = session();
        session.set_tool(crate::Tool::Draw);
        let draw = |session: &mut Session, to: f64| {
            session.pointer_down(1, 300.0, 200.0, None, 0);
            if to > 0.0 { session.pointer_move(1, 300.0 + to, 200.0, None, 9_000); }
            session.pointer_up(1, 20_000);
        };
        draw(&mut session, 40.0);
        assert!(!session.take_back_dot([300.0, 200.0]));
        draw(&mut session, 0.0);
        assert!(!session.take_back_dot([320.0, 200.0]));
        assert!(session.take_back_dot([301.0, 200.0]));
        assert!(!session.can_redo());
        assert!(!session.take_back_dot([301.0, 200.0]));
        session.undo();
        assert!(!session.can_undo());
    }
}
