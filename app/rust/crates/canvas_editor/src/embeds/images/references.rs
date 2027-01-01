use std::collections::{HashMap, HashSet};

use canvas_model::asset::{ImageAsset, MAX_IMAGE_ASSETS, MAX_IMAGE_ASSET_BYTES, MAX_TOTAL_ASSET_BYTES};
use canvas_model::document::{Document, Page, Space};
use canvas_model::embed::{Embed, MAX_EMBED_BYTES};
use canvas_model::paper::CoverKind;

use super::{IntakeBudget, MAX_STORED_IMAGES};
use crate::embeds::embed_lists;
use crate::history::{resized_window, EmbedChange, UndoAction};
use crate::session::{move_slot, Session};

#[derive(Clone, Default)]
pub(crate) struct References {
    pages: Vec<u64>,
    sheets: HashMap<u64, Option<u32>>,
    default: Option<u32>,
    cover: Option<u32>,
    embeds: HashMap<u32, (Option<u64>, Vec<u32>)>,
}

impl References {
    pub(crate) fn of(document: &Document) -> Self {
        let mut refs = Self::default();
        match &document.space {
            Space::Infinite { paper, .. } => { refs.sheets.insert(0, paper.image_asset_id); }
            Space::Pages { pages, default_paper, cover, .. } => {
                refs.default = default_paper.image_asset_id;
                if let CoverKind::Image { asset_id } = cover { refs.cover = Some(*asset_id); }
                for page in pages {
                    refs.pages.push(page.id);
                    refs.sheets.insert(page.id, page.paper.image_asset_id);
                }
            }
        }
        for (pid, list) in embed_lists(&document.space, &document.floating_embeds) {
            for embed in list { refs.add(pid, embed); }
        }
        refs
    }

    fn add(&mut self, page: Option<u64>, embed: &Embed) {
        self.embeds.insert(embed.id, (page, embed.content.asset_ids().collect()));
    }

    pub(crate) fn set_paper(&mut self, active: usize, all: bool, id: u32) {
        if self.pages.is_empty() {
            self.sheets.insert(0, Some(id));
        } else if all {
            self.default = Some(id);
            for sheet in self.sheets.values_mut() { *sheet = Some(id); }
        } else {
            self.sheets.insert(self.pages[active.min(self.pages.len() - 1)], Some(id));
        }
    }

    fn paper(&self) -> HashSet<u32> {
        self.sheets.values().copied().flatten().chain(self.default).chain(self.cover).collect()
    }

    fn images(&self) -> HashSet<u32> {
        self.embeds.values().flat_map(|(_, ids)| ids.iter().copied()).collect()
    }

    pub(crate) fn check(&self, assets: &[ImageAsset]) -> Result<(), String> {
        let paper = self.paper();
        let images = self.images();
        IntakeBudget::remaining(assets, &images, &paper)?;
        let mut paper_bytes = 0;
        for asset in assets.iter().filter(|a| paper.contains(&a.id)) {
            if asset.bytes.len() > MAX_IMAGE_ASSET_BYTES { return Err("Images must be at most 4 MiB".into()); }
            paper_bytes += asset.bytes.len();
        }
        if paper.len() > MAX_IMAGE_ASSETS { return Err(format!("Maximum of {MAX_IMAGE_ASSETS} images reached")); }
        if paper_bytes > MAX_TOTAL_ASSET_BYTES {
            return Err("Total image size in this canvas is too large".into());
        }
        Ok(())
    }

    fn change(&mut self, change: &EmbedChange, forward: bool) {
        match change {
            EmbedChange::Added(scene, _, e) | EmbedChange::Removed(scene, _, e) => {
                if forward == matches!(change, EmbedChange::Added(..)) { self.add(*scene, e); }
                else { self.embeds.remove(&e.id); }
            }
            EmbedChange::Shown { id, before, after } => {
                if let Some((_, ids)) = self.embeds.get_mut(id) {
                    *ids = (if forward { after } else { before }).asset_ids().collect();
                }
            }
            EmbedChange::Placed { id, before_scene, after_scene, .. } => {
                if let Some((scene, _)) = self.embeds.get_mut(id) {
                    *scene = if forward { *after_scene } else { *before_scene };
                }
            }
            _ => {}
        }
    }

    fn toggle_page(&mut self, index: usize, slot: Option<&Page>) {
        if let Some(page) = slot {
            self.pages.insert(index, page.id);
            self.sheets.insert(page.id, page.paper.image_asset_id);
            for embed in &page.scene.embeds { self.add(Some(page.id), embed); }
        } else {
            let id = self.pages.remove(index);
            self.sheets.remove(&id);
            self.embeds.retain(|_, (page, _)| *page != Some(id));
        }
    }

    fn replay(&mut self, action: &UndoAction, forward: bool) -> bool {
        match action {
            UndoAction::Edit { embeds, .. } => {
                if embeds.is_empty() { return false; }
                if forward {
                    for change in embeds { self.change(change, true); }
                } else {
                    for change in embeds.iter().rev() { self.change(change, false); }
                }
            }
            UndoAction::Paper { edits, default_change } => {
                for (pid, before, after) in edits {
                    self.sheets.insert(*pid, (if forward { after } else { before }).image_asset_id);
                }
                if let Some((before, after)) = default_change {
                    self.default = (if forward { after } else { before }).image_asset_id;
                }
            }
            UndoAction::PageInserted { index, slot, .. } | UndoAction::PageDeleted { index, slot, .. } =>
                self.toggle_page(*index, slot.as_ref()),
            UndoAction::PageMoved { from, to } => {
                if forward { move_slot(&mut self.pages, *from, *to); }
                else { move_slot(&mut self.pages, *to, *from); }
                return false;
            }
            UndoAction::AssistantPin(_) => return false,
        }
        true
    }

    fn check_refresh(&self, session: &Session, picture: Option<u32>) -> Result<(), String> {
        let assets = &session.document.assets;
        self.check(assets)?;
        let bytes = assets.iter().map(|a| a.bytes.len()).sum::<usize>();
        if assets.len() <= MAX_STORED_IMAGES && bytes <= MAX_EMBED_BYTES
            && (picture.is_some() || (assets.len() <= MAX_IMAGE_ASSETS && bytes <= MAX_TOTAL_ASSET_BYTES))
        {
            return Ok(());
        }
        for (steps, forward) in [(&session.history.undo, false), (&session.history.redo, true)] {
            let mut refs = self.clone();
            for step in steps.iter().rev() {
                if let (Some(id), UndoAction::Edit { embeds, .. }) = (picture, step) {
                    if embeds.iter().any(|change| match change {
                        EmbedChange::Shown { id: changed, .. } => *changed == id,
                        EmbedChange::Added(_, _, e) | EmbedChange::Removed(_, _, e) => e.id == id,
                        EmbedChange::Placed { id: changed, before, after, before_scene, after_scene, .. } =>
                            !forward && *changed == id && before_scene.is_some() == after_scene.is_some()
                                && resized_window(before, after) && session.visual(id).is_some(),
                        _ => false,
                    }) { break; }
                }
                if refs.replay(step, forward) {
                    if picture.is_some_and(|id| !refs.embeds.contains_key(&id)) { break; }
                    refs.check(assets)?;
                }
            }
        }
        Ok(())
    }
}

impl Session {
    pub(crate) fn check_cover(&self, asset: u32) -> Result<(), String> {
        let mut refs = References::of(&self.document);
        refs.cover = Some(asset);
        refs.check_refresh(self, None)
    }

    pub(in crate::embeds) fn check_picture(&self, id: u32, asset: u32, refresh: bool) -> bool {
        let mut refs = References::of(&self.document);
        let Some((_, ids)) = refs.embeds.get_mut(&id) else { return false; };
        *ids = vec![asset];
        if refresh { refs.check_refresh(self, Some(id)).is_ok() } else { refs.check(&self.document.assets).is_ok() }
    }

    pub(in crate::embeds) fn checked_images(&self, id: Option<u32>, ids: &[u32]) -> Option<HashSet<u32>> {
        let mut refs = References::of(&self.document);
        if ids.iter().any(|asset| !self.missing_asset_ids.contains(asset) && self.image_asset_info(*asset).is_none()) {
            return None;
        }
        refs.embeds.insert(id.unwrap_or(0), (None, ids.to_vec()));
        refs.check(&self.document.assets).ok()?;
        let mut used = refs.images();
        used.extend(refs.paper());
        Some(used)
    }
}
