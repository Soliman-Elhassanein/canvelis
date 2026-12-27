use std::sync::Arc;

use canvas_model::embed::{embed_name, Embed, EmbedContent, EmbedKind, MAX_VISUAL_BYTES, MAX_VISUAL_VERSIONS};

use super::{embed_lists, images::IntakeItem, web::valid_picture};
use crate::history::{resized_window, EmbedChange, UndoAction};
use crate::session::Session;

fn checked_code(code: &str) -> Result<Arc<str>, String> {
    if code.len() > MAX_VISUAL_BYTES { return Err("Visual code exceeds 200 KB".into()); }
    Ok(code.into())
}

impl Session {
    pub fn add_visual(&mut self, name: &str, code: &str, rect: [f64; 4]) -> Result<u32, String> {
        let versions = Arc::from([checked_code(code)?]);
        if !self.can_add_floating(EmbedKind::Visual, rect) { return Err("Cannot add visual".into()); }
        Ok(self.add_floating("Visual", name, EmbedContent::Visual { versions, shown: 0, picture: None }, rect))
    }

    pub fn add_visual_draft(&mut self, rect: [f64; 4]) -> Option<u32> {
        if !self.can_add_floating(EmbedKind::Visual, rect) { return None; }
        let (page, place) = self.pinned_place(rect, rect[2])?;
        let order = self.scene_by_id(page)?.order_on_top()?;
        let content = EmbedContent::Visual { versions: Arc::from([Arc::from("")]), shown: 0, picture: None };
        if !content.fits(&place) { return None; }
        let id = self.next_embed_id as u32;
        let embed = Embed { id, name: embed_name("Visual", "", id), content, place, order, damaged: false };
        let index = self.scene_by_id_mut(page)?.place_embed(embed.clone());
        self.next_embed_id += 1;
        self.record_edit(vec![], vec![EmbedChange::Added(Some(page), index, embed)]);
        Some(id)
    }

    pub fn visual(&self, id: u32) -> Option<(&str, u8, u8)> {
        let embed = embed_lists(&self.document.space, &self.document.floating_embeds).flat_map(|(_, list)| list).find(|e| e.id == id)?;
        let EmbedContent::Visual { versions, shown, .. } = &embed.content else { return None; };
        Some((&versions[*shown as usize], *shown, versions.len() as u8))
    }

    fn edit_visual(&mut self, id: u32, edit: impl FnOnce(&mut Arc<[Arc<str>]>, &mut u8)) -> bool {
        if !self.embeds_idle() { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let embed = &mut self.embed_list_mut(scene)[index];
        let before = embed.content.clone();
        let EmbedContent::Visual { versions, shown, .. } = &mut embed.content else { return false; };
        edit(versions, shown);
        if before == embed.content { return false; }
        if matches!(&before, EmbedContent::Visual { versions, .. } if versions.len() == 1 && versions[0].is_empty()) {
            let content = embed.content.clone();
            for step in self.history.undo.iter_mut().rev() {
                let UndoAction::Edit { embeds, .. } = step else { continue; };
                if let Some(added) = embeds.iter_mut().find_map(|change| match change {
                    EmbedChange::Added(Some(_), _, added) if added.id == id => Some(added),
                    _ => None,
                }) {
                    added.content = content;
                    self.history.redo.clear();
                    self.publish();
                    return true;
                }
            }
        }
        let change = EmbedChange::Shown { id, before, after: self.embed_list_mut(scene)[index].content.clone() };
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![change] });
        true
    }

    pub fn set_visual_code(&mut self, id: u32, code: &str) -> Result<bool, String> {
        let code = checked_code(code)?;
        Ok(self.edit_visual(id, |versions, shown| Arc::make_mut(versions)[*shown as usize] = code))
    }

    pub fn add_visual_version(&mut self, id: u32, code: &str) -> Result<bool, String> {
        let code = checked_code(code)?;
        Ok(self.edit_visual(id, |versions, shown| {
            let start = usize::from(versions.len() == MAX_VISUAL_VERSIONS);
            *versions = versions[start..].iter().cloned().chain([code]).collect();
            *shown = versions.len() as u8 - 1;
        }))
    }

    pub fn choose_visual_version(&mut self, id: u32, version: u8) -> bool {
        self.edit_visual(id, |versions, shown| {
            if usize::from(version) < versions.len() { *shown = version; }
        })
    }

    pub fn set_visual_picture(&mut self, id: u32, picture: &IntakeItem) -> bool {
        if !self.embeds_idle() || !valid_picture(picture) { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let EmbedContent::Visual { picture: old, .. } = self.embed_list_mut(scene)[index].content else { return false; };
        let Ok(asset) = self.register_asset_internal(picture, false) else { return false; };
        if old == Some(asset) { return false; }
        let embed = &mut self.embed_list_mut(scene)[index];
        let previous = embed.content.clone();
        let EmbedContent::Visual { picture, .. } = &mut embed.content else { unreachable!() };
        *picture = Some(asset);
        embed.damaged = false;
        let current = embed.clone();
        for (steps, undo) in [(&mut self.history.undo, true), (&mut self.history.redo, false)] {
            for step in steps.iter_mut().rev() {
                let UndoAction::Edit { embeds, .. } = step else { continue; };
                if let Some(content) = embeds.iter_mut().find_map(|change| match change {
                    EmbedChange::Shown { id: changed, before, after } if *changed == id => Some(if undo { after } else { before }),
                    EmbedChange::Added(_, _, e) | EmbedChange::Removed(_, _, e) if e.id == id => {
                        e.damaged = false;
                        Some(&mut e.content)
                    }
                    _ => None,
                }) {
                    *content = current.content.clone();
                    break;
                }
                if embeds.iter().any(|change| matches!(change,
                    EmbedChange::Placed { id: changed, before, after, before_scene, after_scene, .. }
                        if *changed == id && before_scene.is_some() == after_scene.is_some() && resized_window(before, after)
                )) {
                    if undo {
                        embeds.push(EmbedChange::Shown { id, before: previous.clone(), after: current.content.clone() });
                    }
                    break;
                }
            }
        }
        self.forget_picture(old);
        self.publish();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_visual_uses_the_shared_box_limit_and_placement_history() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let rect = [10.0, 20.0, 400.0, 300.0];
        let id = session.add_visual("", "", rect).unwrap();
        let copy = session.clone_embed(id).unwrap();
        assert!(session.rename_embed(copy, "Copy"));
        assert!(session.move_floating_embed(copy, [20.0, 20.0, 300.0, 200.0], None, true));
        assert!(session.reorder_embed(copy, crate::embeds::LayerStep::Bottom));
        assert!(session.pin_embed(copy, rect, None));
        assert!(session.resize_pinned_embed(copy, [50.0, 30.0, 500.0, 250.0], None, true));
        assert!(session.delete_embed(copy));
        session.undo();
        assert_eq!(session.visual(copy), Some(("", 0, 1)));
        for _ in 2..200 { session.clone_embed(id).unwrap(); }
        assert!(session.add_visual("", "", rect).is_err());
        assert!(session.clone_embed(id).is_none());
    }

    #[test]
    fn visual_edits_check_utf8_bytes_and_keep_the_last_five_versions() {
        let mut session = Session::default();
        let rect = [10.0, 20.0, 400.0, 300.0];
        let code = "é".repeat(100_000);
        let long = format!("{code}!");
        assert!(session.add_visual("", &long, rect).is_err());
        let id = session.add_visual("", &code, rect).unwrap();
        assert!(session.set_visual_code(id, "one").unwrap());
        assert!(session.set_visual_code(id, &long).is_err());
        assert!(session.add_visual_version(id, &long).is_err());
        session.undo();
        assert_eq!(session.visual(id), Some((code.as_str(), 0, 1)));
        session.redo();
        for version in ["two", "three", "four", "five", "six"] {
            assert!(session.add_visual_version(id, version).unwrap());
        }
        assert_eq!(session.visual(id), Some(("six", 4, 5)));
        assert!(!session.choose_visual_version(id, 5));
        assert!(session.choose_visual_version(id, 0));
        assert_eq!(session.visual(id), Some(("two", 0, 5)));
        session.undo();
        assert_eq!(session.visual(id), Some(("six", 4, 5)));
        session.undo();
        assert!(session.choose_visual_version(id, 0));
        assert_eq!(session.visual(id), Some(("one", 0, 5)));
    }
}
