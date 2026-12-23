use std::sync::Arc;

use canvas_model::embed::{embed_name, valid_address, valid_size, Embed, EmbedContent, EmbedPlace, FloatingState};

use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;

impl Session {
    pub fn add_web(&mut self, name: &str, address: &str, rect: [f64; 4]) -> Option<u32> {
        if !self.embeds_idle() || !self.can_add_embed_copies(1) || !valid_address(address)
            || !rect.iter().all(|v| v.is_finite()) || !valid_size([rect[2], rect[3]])
        {
            return None;
        }
        let id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let embed = Embed {
            id, name: embed_name("Website", name, id), content: EmbedContent::Web(address.into()),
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
            EmbedContent::Web(address) => Some(address),
            _ => None,
        })
    }

    pub fn web_address(&self, id: u32) -> Option<&str> {
        self.document.floating_embeds.iter().find(|e| e.id == id).and_then(|e| match &e.content {
            EmbedContent::Web(address) => Some(&**address),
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
}
