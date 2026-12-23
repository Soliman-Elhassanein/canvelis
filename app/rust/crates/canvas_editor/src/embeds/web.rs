use std::sync::Arc;

use canvas_model::asset::validate_image_params;
use canvas_model::embed::{embed_name, valid_address, valid_page_size, valid_size, Embed, EmbedContent, EmbedPlace, FloatingState, WebPicture};

use crate::embeds::embed_lists;
use crate::embeds::images::IntakeItem;
use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;

pub(crate) fn pins_as_picture(embed: &Embed) -> bool { matches!(embed.content, EmbedContent::Web { .. }) }

pub(crate) fn swap_picture(embed: &mut Embed, picture: Option<WebPicture>) -> Option<EmbedChange> {
    let EmbedContent::Web { address, .. } = &embed.content else { return None; };
    let after = EmbedContent::Web { address: Arc::clone(address), picture };
    embed.damaged = false;
    Some(EmbedChange::Shown { id: embed.id, before: std::mem::replace(&mut embed.content, after.clone()), after })
}

pub(crate) fn web_picture(asset_id: Option<u32>, page_width: f64, size: [f64; 2]) -> Result<Option<WebPicture>, ()> {
    if asset_id.is_some() && !valid_page_size(page_width, size) { return Err(()); }
    Ok(asset_id.map(|asset_id| WebPicture { asset_id, page_width }))
}

fn valid_picture(picture: &IntakeItem) -> bool {
    validate_image_params(&picture.bytes, picture.width_px, picture.height_px, picture.mime).is_ok()
}

impl Session {
    pub(crate) fn show_content(&mut self, id: u32, content: &EmbedContent) {
        let Some((scene, index)) = self.find_embed(id) else { return; };
        let damaged = content.asset_id().is_some_and(|asset| self.missing_asset_ids.contains(&asset));
        let embed = &mut self.embed_list_mut(scene)[index];
        embed.content = content.clone();
        embed.damaged = damaged;
    }

    pub fn pin_web(&mut self, id: u32, shown: [f64; 4], picture: &IntakeItem) -> bool {
        if !valid_picture(picture) { return false; }
        let Ok(picture) = self.register_asset_internal(picture, false) else { return false; };
        self.pin(id, shown, Some(picture))
    }

    pub fn renew_web(&mut self, id: u32, address: &str, picture: &IntakeItem) -> bool {
        if !self.embeds_idle() || !valid_address(address) || !valid_picture(picture) { return false; }
        let Some((scene @ Some(_), index)) = self.find_embed(id) else { return false; };
        let EmbedContent::Web { picture: Some(shown), .. } = self.embed_list_mut(scene)[index].content else { return false; };
        let Ok(asset_id) = self.register_asset_internal(picture, false) else { return false; };
        let after = EmbedContent::Web { address: address.into(), picture: Some(WebPicture { asset_id, ..shown }) };
        let embed = &mut self.embed_list_mut(scene)[index];
        if embed.content == after { return false; }
        embed.damaged = false;
        let before = std::mem::replace(&mut embed.content, after.clone());
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Shown { id, before, after }] });
        true
    }

    pub fn add_web(&mut self, name: &str, address: &str, rect: [f64; 4]) -> Option<u32> {
        if !self.embeds_idle() || !self.can_add_embed_copies(1) || !valid_address(address)
            || !rect.iter().all(|v| v.is_finite()) || !valid_size([rect[2], rect[3]])
        {
            return None;
        }
        let id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let embed = Embed {
            id, name: embed_name("Website", name, id), content: EmbedContent::Web { address: address.into(), picture: None },
            place: EmbedPlace::Floating { rect, state: FloatingState::Open }, damaged: false,
        };
        let floating = &mut self.document.floating_embeds;
        let added = EmbedChange::Added(None, floating.len(), embed.clone());
        floating.push(embed);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![added] });
        Some(id)
    }

    fn address_mut(&mut self, id: u32) -> Option<&mut Arc<str>> {
        self.document.floating_embeds.iter_mut().find(|e| e.id == id).and_then(|e| match &mut e.content {
            EmbedContent::Web { address, .. } => Some(address),
            _ => None,
        })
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
    use canvas_model::embed::EmbedKind;

    use super::*;

    const RECT: [f64; 4] = [10.0, 20.0, 400.0, 300.0];

    #[test]
    fn a_website_floats_follows_its_page_and_never_reaches_the_canvas_or_clipboard() {
        let mut session = Session::default();
        assert_eq!(session.add_web("x", "file:///etc/passwd", RECT), None);
        let id = session.add_web("chatgpt.com", "https://chatgpt.com/", RECT).unwrap();
        assert!(session.set_web_address(id, "https://chatgpt.com/c/1"));
        assert!(!session.set_web_address(id, "https://chatgpt.com/c/1"));
        assert!(!session.set_web_address(id, "javascript:alert(1)"));
        assert_eq!(session.web_address(id), Some("https://chatgpt.com/c/1"));
        assert!(!session.pin_embed(id, RECT));
        assert!(!session.copy_floating_embed(id, true));
        let copy = session.clone_embed(id).unwrap();
        assert_eq!(session.web_address(copy), Some("https://chatgpt.com/c/1"));
        assert_eq!(session.list_embeds().len(), 2);
        session.undo();
        session.undo();
        assert_eq!(session.web_address(id), None);
        session.redo();
        assert!(session.web_address(id).is_some());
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
        assert!(session.pin_web(id, RECT, &picture(1)));
        assert_eq!(shown(&session), (false, Some(1)));
        assert_eq!(session.infinite_scene().embeds[0].place, EmbedPlace::Pinned {
            origin: session.view.camera.screen_to_canvas(10.0, 69.0, 1000.0, 800.0).at_level(session.view.camera.view_level),
            size: [400.0, 251.0],
        });
        assert!(session.float_embed(id));
        assert_eq!(shown(&session), (true, None));
        assert!(session.snapshot().assets.is_empty());
        assert_eq!(session.web_address(id), Some("https://a.example/"));
        assert!(session.pin_web(id, RECT, &picture(2)));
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
    fn a_pinned_website_is_cut_and_pasted_with_its_picture_and_address() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let id = session.add_web("a.example", "https://a.example/", RECT).unwrap();
        assert!(session.pin_web(id, RECT, &picture(1)));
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
        match session.infinite_scene().embeds.iter().find(|e| e.id == id).unwrap().content {
            EmbedContent::Web { picture: Some(shown), .. } => shown.page_width,
            _ => panic!("a pinned website"),
        }
    }

    #[test]
    fn a_used_website_gets_its_new_picture_and_address_in_one_step_and_keeps_its_place() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        session.view.camera.zoom = 2.0;
        let id = session.add_web("a.example", "https://a.example/", RECT).unwrap();
        assert!(!session.renew_web(id, "https://a.example/b", &picture(2)), "a floating website has no picture");
        assert!(session.pin_web(id, RECT, &picture(1)));
        assert_eq!(page_width(&session, id), 400.0, "the page keeps the width it was laid out at, whatever the zoom");
        let place = session.infinite_scene().embeds[0].place.clone();
        let shown = |session: &Session| {
            let asset = session.list_embeds()[0].asset_id;
            (session.web_address(id).unwrap().to_owned(), session.snapshot().assets.iter().find(|a| a.id == asset).unwrap().bytes[8])
        };
        assert!(!session.renew_web(id, "https://a.example/", &picture(1)), "nothing changed, so there is nothing to undo");
        assert!(!session.renew_web(id, "file:///etc/passwd", &picture(2)));
        assert!(session.renew_web(id, "https://a.example/b", &picture(2)));
        assert_eq!(shown(&session), ("https://a.example/b".into(), 2));
        assert_eq!(session.infinite_scene().embeds[0].place, place);
        session.undo();
        assert_eq!(shown(&session), ("https://a.example/".into(), 1));
        session.redo();
        assert_eq!(shown(&session), ("https://a.example/b".into(), 2));
    }
}
