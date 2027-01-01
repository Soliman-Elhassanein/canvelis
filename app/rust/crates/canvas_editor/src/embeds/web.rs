use std::sync::Arc;

use canvas_model::asset::validate_image_params;
use canvas_model::embed::{valid_address, Embed, EmbedContent, EmbedKind};

use crate::embeds::embed_lists;
use crate::embeds::images::IntakeItem;
use crate::history::{EmbedChange, UndoAction};
use crate::session::{paper_asset_ids, Session};

pub(crate) fn pins_as_picture(embed: &Embed) -> bool { matches!(embed.content, EmbedContent::Web { .. }) }

pub(crate) fn swap_picture(embed: &mut Embed, picture: Option<u32>) -> Option<EmbedChange> {
    let EmbedContent::Web { address, .. } = &embed.content else { return None; };
    let after = EmbedContent::Web { address: Arc::clone(address), picture };
    embed.damaged = false;
    Some(EmbedChange::Shown { id: embed.id, before: std::mem::replace(&mut embed.content, after.clone()), after })
}

pub(super) fn valid_picture(picture: &IntakeItem) -> bool {
    validate_image_params(&picture.bytes, picture.width_px, picture.height_px, picture.mime).is_ok()
}

impl Session {
    pub(crate) fn show_content(&mut self, id: u32, content: &EmbedContent) {
        let Some((scene, index)) = self.find_embed(id) else { return; };
        let damaged = !matches!(content, EmbedContent::Page(_)) && content.asset_id().is_some_and(|asset| self.missing_asset_ids.contains(&asset));
        let embed = &mut self.embed_list_mut(scene)[index];
        embed.content = content.clone();
        embed.damaged = damaged;
    }

    pub fn pin_web(&mut self, id: u32, shown: [f64; 4], width: Option<f64>, picture: &IntakeItem) -> bool {
        if !valid_picture(picture) { return false; }
        self.with_staged_images(|session| {
            let asset = session.register_asset_internal(picture, false).ok()?;
            (session.check_picture(id, asset, false) && session.pin(id, shown, width, Some(asset))).then_some(())
        }).is_some()
    }

    pub(super) fn register_refresh(&mut self, id: u32, picture: &IntakeItem) -> Option<u32> {
        self.with_staged_images(|session| {
            let asset = session.register_asset_internal(picture, false).ok()?;
            session.check_picture(id, asset, true).then_some(asset)
        })
    }

    pub fn renew_web(&mut self, id: u32, address: &str, picture: &IntakeItem) -> bool {
        if !self.embeds_idle() || !valid_address(address) || !valid_picture(picture) { return false; }
        let Some((scene @ Some(_), index)) = self.find_embed(id) else { return false; };
        if !pins_as_picture(&self.embed_list_mut(scene)[index]) { return false; }
        let Some(asset_id) = self.register_refresh(id, picture) else { return false; };
        let after = EmbedContent::Web { address: address.into(), picture: Some(asset_id) };
        let embed = &mut self.embed_list_mut(scene)[index];
        embed.damaged = false;
        let before = std::mem::replace(&mut embed.content, after.clone());
        let mut embeds = self.history.take_resizes(id);
        if embeds.is_empty() && before == after { return false; }
        if embeds.is_empty() {
            self.forget_picture(before.asset_id());
        } else {
            if before != after { embeds.push(EmbedChange::Shown { id, before, after }); }
            self.history.undo.push(UndoAction::Edit { strokes: vec![], embeds });
        }
        self.publish();
        true
    }

    pub(super) fn forget_picture(&mut self, picture: Option<u32>) {
        let Some(picture) = picture else { return; };
        let used = self.embed_image_ids().contains(&picture) || paper_asset_ids(&self.document.space).contains(&picture)
            || self.history.holds(picture);
        if !used { self.document.assets.retain(|a| a.id != picture); }
    }

    pub fn add_web(&mut self, name: &str, address: &str, rect: [f64; 4]) -> Option<u32> {
        if !self.can_add_floating(EmbedKind::Web, rect) || !valid_address(address) { return None; }
        let content = EmbedContent::Web { address: address.into(), picture: None };
        Some(self.add_floating("Website", name, content, rect))
    }

    fn address_mut(&mut self, id: u32) -> Option<&mut Arc<str>> {
        let (scene, index) = self.find_embed(id)?;
        match &mut self.embed_list_mut(scene)[index].content {
            EmbedContent::Web { address, .. } => Some(address),
            _ => None,
        }
    }

    pub fn web_address(&self, id: u32) -> Option<&str> {
        let (_, list) = embed_lists(&self.document.space, &self.document.floating_embeds).find(|(_, list)| list.iter().any(|e| e.id == id))?;
        list.iter().find(|e| e.id == id).and_then(|e| match &e.content {
            EmbedContent::Web { address, .. } => Some(&**address),
            _ => None,
        })
    }

    pub fn set_web_address(&mut self, id: u32, address: &str) -> bool {
        let Some(kept) = self.address_mut(id) else { return false; };
        if **kept == *address || !valid_address(address) { return false; }
        *kept = address.into();
        self.publish();
        true
    }
}

#[cfg(test)]
mod tests {
    use canvas_model::asset::{sha256, ImageMime};

    use canvas_model::embed::{EmbedPlace, FloatingState};
    use super::*;

    const RECT: [f64; 4] = [10.0, 20.0, 400.0, 300.0];

    #[test]
    fn a_name_the_user_gave_is_one_undo_step_and_outlives_the_page() {
        let mut session = Session::default();
        let id = session.add_web("example.com", "https://example.com/", RECT).unwrap();
        let name = |session: &Session| session.list_embeds()[0].name.clone();
        for kept in ["", "  \t", "example.com", " example.com "] {
            assert!(!session.rename_embed(id, kept), "{kept:?}");
        }
        assert!(!session.rename_embed(id + 1, "nobody"));
        assert!(session.rename_embed(id, "  Lecture  "));
        assert_eq!((name(&session), session.snapshot().floating_embeds[0].name.clone()), ("Lecture".into(), "Lecture".into()));
        assert!(session.set_web_address(id, "https://example.com/next"));
        assert!(session.pin_web(id, RECT, None, &picture(1)));
        assert!(session.renew_web(id, "https://example.com/last", &picture(2)));
        assert_eq!(name(&session), "Lecture");
        session.undo();
        assert_eq!(name(&session), "Lecture");
        session.undo();
        assert_eq!((name(&session), session.list_embeds().len()), ("example.com".into(), 1));
        session.redo();
        assert_eq!(name(&session), "Lecture");
        assert!(session.rename_embed(id, &"é".repeat(200)));
        assert_eq!(name(&session), "é".repeat(127));
    }

    #[test]
    fn a_website_follows_its_page_and_requires_a_picture_to_pin() {
        let mut session = Session::default();
        assert_eq!(session.add_web("x", "file:///etc/passwd", RECT), None);
        let id = session.add_web("chatgpt.com", "https://chatgpt.com/", RECT).unwrap();
        assert!(session.set_web_address(id, "https://chatgpt.com/c/1"));
        assert!(!session.set_web_address(id, "https://chatgpt.com/c/1"));
        assert!(!session.set_web_address(id, "javascript:alert(1)"));
        assert_eq!(session.web_address(id), Some("https://chatgpt.com/c/1"));
        assert!(!session.pin_embed(id, RECT, None));
        let copy = session.clone_embed(id).unwrap();
        assert_eq!(session.web_address(copy), Some("https://chatgpt.com/c/1"));
        assert_eq!(session.list_embeds().len(), 2);
        session.undo();
        session.undo();
        assert_eq!(session.web_address(id), None);
        session.redo();
        assert!(session.web_address(id).is_some());
    }

    #[test]
    fn floating_web_clipboard_keeps_the_address_without_a_preview() {
        let mut session = Session::default();
        let url = "https://a.example/notes";
        let id = session.add_web("Notes", url, RECT).unwrap();
        assert!(session.copy_floating_embed(id, false));
        session.paste(20.0, 40.0);
        assert_eq!(session.list_embeds().len(), 2);
        assert!(session.copy_floating_embed(id, true));
        assert_eq!(session.web_address(id), None);
        session.paste(30.0, 60.0);
        assert_eq!(session.list_embeds().len(), 2);
        for item in session.list_embeds() {
            assert!(item.floating);
            assert_eq!(session.web_address(item.id), Some(url));
        }
        session.undo();
        session.undo();
        assert_eq!(session.web_address(id), Some(url));
    }

    fn picture(shade: u8) -> IntakeItem {
        let bytes: Arc<[u8]> = [b"\x89PNG\r\n\x1a\n".as_slice(), &[shade]].concat().into();
        IntakeItem { sha256: sha256(&bytes), bytes, mime: ImageMime::Png, width_px: 400, height_px: 251, name: String::new() }
    }

    #[test]
    fn a_pinned_website_is_a_picture_until_it_floats_again() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let id = session.add_web("a.example", "https://a.example/", RECT).unwrap();
        let shown = |session: &Session| {
            let item = &session.list_embeds()[0];
            (item.floating, session.snapshot().assets.iter().find(|a| a.id == item.asset_id).map(|a| a.bytes[8]))
        };
        assert!(session.pin_web(id, RECT, None, &picture(1)));
        assert_eq!(shown(&session), (false, Some(1)));
        assert_eq!(session.infinite_scene().embeds[0].place, EmbedPlace::Pinned {
            origin: session.view.camera.screen_to_canvas(10.0, 69.0, 1000.0, 800.0).at_level(session.view.camera.view_level),
            size: [400.0, 251.0],
            window: 400.0,
        });
        assert!(session.float_embed(id));
        assert_eq!(shown(&session), (true, None));
        assert!(session.snapshot().assets.is_empty());
        assert_eq!(session.web_address(id), Some("https://a.example/"));
        assert!(session.pin_web(id, RECT, None, &picture(2)));
        session.undo();
        assert_eq!(shown(&session), (true, None));
        session.undo();
        assert_eq!(shown(&session), (false, Some(1)));
        session.undo();
        session.undo();
        assert!(session.list_embeds().is_empty());
        for expected in [(true, None), (false, Some(1)), (true, None), (false, Some(2))] {
            session.redo();
            assert_eq!(shown(&session), expected);
        }
    }

    #[test]
    fn resizing_a_visual_keeps_size_and_picture_in_one_step() {
        for pinned in [true, false] {
            let mut session = Session::default();
            session.view.viewport = [1000.0, 800.0];
            let id = session.add_visual("Test", "a", RECT).unwrap();
            assert!(session.set_visual_picture(id, &picture(1)));
            if pinned { assert!(session.pin_embed(id, RECT, None)); }
            let shown = |session: &Session| session.list_embeds()[0].asset_id;
            let before = shown(&session);
            let changed = [10.0, 69.0, 400.0, 410.0];
            if pinned {
                assert!(session.resize_pinned_embed(id, changed, Some(400.0), true));
            } else {
                assert!(session.move_floating_embed(id, changed, Some(400.0), true));
            }
            assert!(session.set_visual_picture(id, &picture(2)));
            let after = shown(&session);
            assert_ne!(after, before);
            session.undo();
            assert_eq!(shown(&session), before);
            session.redo();
            assert_eq!(shown(&session), after);
        }
    }

    #[test]
    fn visual_picture_follows_copy_float_and_code_history_without_a_separate_step() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let id = session.add_visual("Example", "a", RECT).unwrap();
        assert!(session.set_visual_picture(id, &picture(1)));
        assert!(session.add_visual_version(id, "b").unwrap());
        assert!(session.set_visual_picture(id, &picture(2)));
        let shown = session.list_embeds()[0].asset_id;
        session.undo();
        assert_eq!(session.visual(id), Some(("a", 0, 1)));
        assert_ne!(session.list_embeds()[0].asset_id, shown);
        session.redo();
        assert_eq!(session.list_embeds()[0].asset_id, shown);
        assert!(session.pin_embed(id, RECT, None));
        session.select_embeds(&[id]);
        assert!(session.copy_selection());
        session.paste(500.0, 400.0);
        let copy = session.list_embeds().into_iter().find(|e| e.id != id).unwrap();
        assert_eq!(copy.asset_id, shown);
        assert_eq!(session.visual(copy.id), Some(("b", 1, 2)));
        session.undo();
        assert!(session.visual(copy.id).is_none());
        session.redo();
        assert!(session.float_embed(copy.id));
        assert_eq!(session.snapshot().floating_embeds[0].content.asset_id(), Some(shown));
    }

    #[test]
    fn a_pinned_website_is_cut_and_pasted_with_its_picture_and_address() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let id = session.add_web("a.example", "https://a.example/", RECT).unwrap();
        assert!(session.pin_web(id, RECT, None, &picture(1)));
        session.select_embeds(&[id]);
        session.cut_selection();
        assert!(session.list_embeds().is_empty());
        session.paste(500.0, 400.0);
        let pasted = session.list_embeds()[0].clone();
        assert_eq!((pasted.kind, pasted.floating, pasted.damaged), (EmbedKind::Web, false, false));
        assert_eq!(page_width(&session, pasted.id), 400.0);
        assert!(session.float_embed(pasted.id));
        assert_eq!(session.web_address(pasted.id), Some("https://a.example/"));
    }

    fn page_width(session: &Session, id: u32) -> f64 {
        match session.infinite_scene().embeds.iter().find(|e| e.id == id).unwrap().place {
            EmbedPlace::Pinned { window: width, .. } => width,
            _ => panic!("a pinned website"),
        }
    }

    #[test]
    fn a_used_website_gets_its_new_picture_and_address_without_an_undo_step_and_keeps_its_place() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        session.view.camera.zoom = 2.0;
        let id = session.add_web("a.example", "https://a.example/", RECT).unwrap();
        assert!(!session.renew_web(id, "https://a.example/b", &picture(2)), "a floating website has no picture");
        assert!(session.pin_web(id, RECT, None, &picture(1)));
        assert_eq!(page_width(&session, id), 400.0, "the page keeps the width it was laid out at, whatever the zoom");
        let place = session.infinite_scene().embeds[0].place.clone();
        let shown = |session: &Session| {
            let asset = session.list_embeds()[0].asset_id;
            (session.web_address(id).unwrap().to_owned(), session.snapshot().assets.iter().find(|a| a.id == asset).unwrap().bytes[8])
        };
        let steps = session.history.undo.len();
        assert!(!session.renew_web(id, "https://a.example/", &picture(1)), "nothing changed, so there is nothing to save");
        assert!(!session.renew_web(id, "file:///etc/passwd", &picture(2)));
        assert!(session.renew_web(id, "https://a.example/b", &picture(2)));
        assert_eq!(shown(&session), ("https://a.example/b".into(), 2));
        assert_eq!(session.infinite_scene().embeds[0].place, place);
        assert_eq!(session.history.undo.len(), steps);
    }

    #[test]
    fn a_pinned_website_that_moves_on_keeps_its_picture_and_adds_no_undo_step() {
        let (mut session, id) = pinned("https://a.example/");
        let steps = session.history.undo.len();
        assert!(session.set_web_address(id, "https://a.example/b"));
        assert!(!session.set_web_address(id, "https://a.example/b"), "nothing changed, so there is nothing to save");
        let saved = session.snapshot();
        let EmbedContent::Web { address, picture } = &saved.scene.embeds[0].content else { panic!("a website") };
        assert_eq!((&**address, picture.is_some(), saved.assets[0].bytes[8]), ("https://a.example/b", true, 1));
        assert_eq!((session.history.undo.len(), session.can_redo()), (steps, false));
        session.select_embeds(&[id]);
        assert!(session.copy_selection());
        session.paste(500.0, 400.0);
        let copy = session.list_embeds().iter().find(|e| e.id != id).unwrap().id;
        assert_eq!(session.web_address(copy), Some("https://a.example/b"));
    }

    #[test]
    fn a_new_picture_keeps_the_redo_steps_and_only_the_pictures_undo_needs() {
        let (mut session, id) = pinned("https://a.example/");
        assert!(session.rename_embed(id, "Lecture"));
        session.undo();
        for shade in 2..9 {
            assert!(session.renew_web(id, "https://a.example/b", &picture(shade)));
        }
        let kept: Vec<_> = session.document.assets.iter().map(|a| a.bytes[8]).collect();
        assert_eq!(kept, [1, 8], "the picture it was pinned with, for undo, and the one shown now");
        session.redo();
        assert_eq!(session.list_embeds()[0].name, "Lecture");
        assert!(session.resize_pinned_embed(id, [10.0, 69.0, 600.0, 320.0], Some(600.0), true));
        assert!(session.renew_web(id, "https://a.example/b", &picture(9)));
        for _ in 0..3 { session.undo(); }
        assert!(session.list_embeds()[0].floating);
        for _ in 0..3 { session.redo(); }
        assert_eq!(session.list_embeds()[0].name, "Lecture");
        let item = &session.list_embeds()[0];
        assert_eq!(session.document.assets.iter().find(|a| a.id == item.asset_id).unwrap().bytes[8], 9);
    }

    fn pinned(address: &str) -> (Session, u32) {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        session.view.camera.zoom = 2.0;
        let id = session.add_web("a.example", address, RECT).unwrap();
        assert!(session.pin_web(id, RECT, None, &picture(1)));
        (session, id)
    }

    fn rect(session: &Session, id: u32) -> [f64; 4] {
        session.infinite_scene().embed_rects(&session.view.camera, session.view.viewport)
            .find(|(e, _)| e.id == id).unwrap().1.map(f64::round)
    }

    #[test]
    fn a_corner_drag_on_a_pinned_website_is_one_step_and_is_not_saved_before_it_ends() {
        let (mut session, id) = pinned("https://a.example/");
        let steps = session.history.undo.len();
        assert!(session.resize_pinned_embed(id, [10.0, 69.0, 500.0, 300.0], Some(500.0), false));
        assert!(session.resize_pinned_embed(id, [10.0, 69.0, 600.0, 320.0], Some(600.0), false));
        assert_eq!((rect(&session, id), page_width(&session, id)), ([10.0, 69.0, 600.0, 320.0], 600.0));
        assert!(!session.can_undo());
        session.publish();
        let saved = session.snapshot().scene.embeds[0].place.clone();
        assert!(matches!(saved, EmbedPlace::Pinned { window: 400.0, .. }), "a save during the drag keeps the old size");
        assert!(session.resize_pinned_embed(id, [10.0, 69.0, 600.0, 320.0], Some(600.0), true));
        assert_eq!(session.history.undo.len(), steps + 1);
        session.undo();
        assert_eq!((rect(&session, id), page_width(&session, id)), ([10.0, 69.0, 400.0, 251.0], 400.0));
        session.redo();
        assert_eq!((rect(&session, id), page_width(&session, id)), ([10.0, 69.0, 600.0, 320.0], 600.0));
        for (bad, width) in [([f64::NAN, 0.0, 9.0, 9.0], 9.0), ([0.0, 0.0, 0.0, 9.0], 9.0), ([0.0, 0.0, 9.0, 9.0], 0.0)] {
            assert!(!session.resize_pinned_embed(id, bad, Some(width), true));
        }
        assert!(session.float_embed(id));
        assert!(!session.resize_pinned_embed(id, [10.0, 69.0, 500.0, 300.0], Some(500.0), true), "a floating window has its own sizes");
    }

    #[test]
    fn one_undo_brings_back_the_old_size_and_the_old_picture_of_a_resized_website() {
        let (mut session, id) = pinned("https://a.example/");
        let shown = |session: &Session| {
            let asset = session.list_embeds()[0].asset_id;
            (rect(session, id), page_width(session, id), session.snapshot().assets.iter().find(|a| a.id == asset).unwrap().bytes[8])
        };
        let first = shown(&session);
        assert!(session.resize_pinned_embed(id, [20.0, 80.0, 400.0, 251.0], Some(400.0), true));
        let moved = shown(&session);
        assert!(session.resize_pinned_embed(id, [20.0, 80.0, 600.0, 320.0], Some(600.0), true));
        assert!(session.resize_pinned_embed(id, [320.0, 80.0, 300.0, 160.0], Some(600.0), true));
        assert!(session.renew_web(id, "https://a.example/", &picture(2)));
        let last = shown(&session);
        session.undo();
        assert_eq!(shown(&session), moved);
        session.undo();
        assert_eq!(shown(&session), first);
        session.redo();
        session.redo();
        assert_eq!(shown(&session), last);
    }

    #[test]
    fn a_website_resized_and_put_back_never_rests_at_a_size_its_picture_does_not_fit() {
        let (mut session, id) = pinned("https://a.example/");
        let steps = session.history.undo.len();
        assert!(session.resize_pinned_embed(id, [10.0, 69.0, 600.0, 320.0], Some(600.0), true));
        assert!(session.resize_pinned_embed(id, [10.0, 69.0, 400.0, 251.0], Some(400.0), true));
        assert!(session.renew_web(id, "https://a.example/", &picture(1)));
        assert_eq!(session.history.undo.len(), steps + 1);
        session.undo();
        assert_eq!((rect(&session, id), page_width(&session, id)), ([10.0, 69.0, 400.0, 251.0], 400.0));
    }

    fn floating(session: &Session, id: u32) -> ([f64; 4], f64) {
        match session.document.floating_embeds.iter().find(|e| e.id == id).unwrap().place {
            EmbedPlace::Floating { rect, window: width, .. } => (rect, width),
            _ => panic!("a floating website"),
        }
    }

    #[test]
    fn a_scaled_floating_website_keeps_its_scale_when_it_is_pinned_floated_cloned_minimized_and_undone() {
        let scaled = [170.0, 20.0, 240.0, 180.0];
        for zoom in [1.0, 1.37, 0.3] {
            let mut session = Session::default();
            session.view.viewport = [1000.0, 800.0];
            session.view.camera.zoom = zoom;
            let id = session.add_web("a.example", "https://a.example/", RECT).unwrap();
            assert_eq!(floating(&session, id), (RECT, 400.0));
            assert!(session.move_floating_embed(id, [100.0, 20.0, 310.0, 232.5], Some(400.0), false));
            assert!(session.move_floating_embed(id, scaled, Some(400.0), true));
            session.undo();
            assert_eq!(floating(&session, id), (RECT, 400.0));
            session.redo();
            assert_eq!(floating(&session, id), (scaled, 400.0));
            let copy = session.clone_embed(id).unwrap();
            assert_eq!(floating(&session, copy), ([194.0, 44.0, 240.0, 180.0], 400.0));
            for state in [FloatingState::Minimized, FloatingState::Closed, FloatingState::Open] {
                assert!(session.set_floating_embed_state(id, state));
                assert_eq!(floating(&session, id), (scaled, 400.0));
            }
            assert!(session.pin_web(id, scaled, Some(400.0), &picture(1)));
            let bar = 49.0 * 0.6;
            let shown = session.infinite_scene().embed_rects(&session.view.camera, session.view.viewport).next().unwrap().1;
            assert!(shown.iter().zip([170.0, 20.0 + bar, 240.0, 180.0 - bar]).all(|(a, b)| (a - b).abs() < 1e-6), "{shown:?}");
            assert_eq!(page_width(&session, id), 400.0);
            assert!(session.float_embed(id));
            let (rect, width) = floating(&session, id);
            assert_eq!(width, 400.0);
            assert!(rect.iter().zip(scaled).all(|(a, b)| (a - b).abs() < 1e-6), "{rect:?}");
            session.undo();
            assert_eq!(page_width(&session, id), 400.0);
            session.redo();
            assert_eq!(floating(&session, id), (rect, width));
        }
    }

    #[test]
    fn a_floating_website_at_its_own_size_is_not_scaled_by_rounding_and_wrong_page_widths_are_refused() {
        for zoom in [1.0, 1.37, 0.3, 0.7] {
            let mut session = Session::default();
            session.view.viewport = [1000.0, 800.0];
            session.view.camera.zoom = zoom;
            let id = session.add_web("a.example", "https://a.example/", RECT).unwrap();
            assert!(session.pin_web(id, RECT, None, &picture(1)));
            assert!(session.float_embed(id));
            let (rect, width) = floating(&session, id);
            assert_eq!(rect[2], width, "{zoom}");
            assert!(session.move_floating_embed(id, RECT, Some(RECT[2] + 1e-12), true));
            assert_eq!(floating(&session, id), (RECT, RECT[2]));
            assert!(session.move_floating_embed(id, rect, Some(width), true));
            for bad in [0.0, -1.0, f64::NAN, f64::INFINITY, 1e9] {
                assert!(!session.move_floating_embed(id, RECT, Some(bad), true), "{bad}");
            }
            assert_eq!(floating(&session, id), (rect, width));
        }
    }
}
