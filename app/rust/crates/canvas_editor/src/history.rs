use std::collections::HashMap;

use canvas_model::document::{DocumentBookmark, Page, Space};
use canvas_model::embed::{Embed, EmbedContent, EmbedPlace};
use canvas_model::order::OrderKey;
use canvas_model::paper::PaperSpec;
use canvas_model::scene::Change;

use crate::embeds::MarkChange;
use crate::session::{move_slot, History, SceneEvent, Session};

pub enum EmbedChange {
    Marked(MarkChange),
    Shown { id: u32, before: EmbedContent, after: EmbedContent },
    Added(Option<u64>, usize, Embed),
    Removed(Option<u64>, usize, Embed),
    Placed {
        id: u32, before: EmbedPlace, after: EmbedPlace,
        before_order: OrderKey, after_order: OrderKey,
        before_scene: Option<u64>, after_scene: Option<u64>,
        before_index: usize, after_index: usize,
    },
    Reordered {
        id: u32, scene: Option<u64>, from: usize, to: usize,
        before_order: OrderKey, after_order: OrderKey,
    },
    Renamed { id: u32, before: String, after: String },
}

pub enum UndoAction {
    Outside(u64),
    Edit { strokes: Vec<(u64, Change)>, embeds: Vec<EmbedChange> },
    Paper {
        edits: Vec<(u64, PaperSpec, PaperSpec)>,
        default_change: Option<(PaperSpec, PaperSpec)>,
    },
    PageInserted {
        index: usize,
        slot: Option<Page>,
        removed_bookmarks: Vec<(usize, DocumentBookmark)>,
    },
    PageDeleted {
        index: usize,
        slot: Option<Page>,
        removed_bookmarks: Vec<(usize, DocumentBookmark)>,
    },
    PageMoved {
        from: usize,
        to: usize,
    },
}


impl History {
    pub(crate) fn take_resizes(&mut self, id: u32) -> Vec<EmbedChange> {
        let window = |place: &EmbedPlace| match place { EmbedPlace::Pinned { window, .. } => Some(*window), _ => None };
        let steps = self.undo.iter().rev().map_while(|step| match step {
            UndoAction::Edit { strokes, embeds } if strokes.is_empty() => match embeds.as_slice() {
                [EmbedChange::Placed { id: placed, before, after, before_scene: Some(_), after_scene: Some(_), .. }] if *placed == id =>
                    Some(window(before) != window(after)),
                _ => None,
            },
            _ => None,
        });
        let count = steps.enumerate().filter(|(_, resized)| *resized).last().map_or(0, |(index, _)| index + 1);
        self.undo.split_off(self.undo.len() - count).into_iter().flat_map(|step| match step {
            UndoAction::Edit { embeds, .. } => embeds,
            _ => vec![],
        }).collect()
    }

    pub(crate) fn holds(&self, asset: u32) -> bool {
        let shows = |content: &EmbedContent| content.asset_id() == Some(asset);
        self.undo.iter().chain(&self.redo).any(|step| match step {
            UndoAction::Edit { embeds, .. } => embeds.iter().any(|change| match change {
                EmbedChange::Shown { before, after, .. } => shows(before) || shows(after),
                EmbedChange::Added(_, _, embed) | EmbedChange::Removed(_, _, embed) => shows(&embed.content),
                _ => false,
            }),
            UndoAction::PageInserted { slot, .. } | UndoAction::PageDeleted { slot, .. } =>
                slot.iter().any(|page| page.scene.embeds.iter().any(|embed| shows(&embed.content))),
            _ => false,
        })
    }
}

impl Session {
    pub fn can_undo(&self) -> bool { self.embeds_idle() && !self.history.undo.is_empty() }
    pub fn can_redo(&self) -> bool { self.embeds_idle() && !self.history.redo.is_empty() }

    pub(crate) fn apply_stroke_changes(&mut self, changes: &[(u64, Change)], forward: bool) {
        let mut by_page: HashMap<u64, Vec<Change>> = HashMap::new();
        for (pid, ch) in changes {
            by_page.entry(*pid).or_default().push(ch.clone());
        }
        for (pid, list) in by_page {
            if let Some(scene) = self.scene_by_id_mut(pid) {
                scene.apply_all(&list, forward);
            }
        }
    }

    pub(crate) fn apply_undo_action(&mut self, action: &mut UndoAction, forward: bool) {
        match action {
            UndoAction::Outside(step) => self.history.outside_steps.push((*step, forward)),
            UndoAction::Edit { strokes, embeds } => {
                self.apply_stroke_changes(strokes, forward);
                if forward {
                    for change in embeds.iter() { self.apply_embed_change(change, true); }
                } else {
                    for change in embeds.iter().rev() { self.apply_embed_change(change, false); }
                }
            }
            UndoAction::Paper { edits, default_change } => {
                for (pid, before, after) in edits.iter() {
                    let target = if forward { after } else { before };
                    match &mut self.document.space {
                        Space::Infinite { paper, .. } if *pid == 0 => {
                            *paper = target.clone();
                            self.scene_events.push(SceneEvent::PaperChanged(0));
                        }
                        Space::Pages { pages, .. } => {
                            if let Some(page) = pages.iter_mut().find(|p| p.id == *pid) {
                                page.paper = target.clone();
                                self.scene_events.push(SceneEvent::PaperChanged(page.id));
                            }
                        }
                        _ => {}
                    }
                }
                if let (Some((before, after)), Space::Pages { default_paper, .. }) =
                    (default_change.as_ref(), &mut self.document.space)
                {
                    *default_paper = if forward { after.clone() } else { before.clone() };
                }
            }
            UndoAction::PageInserted { index, slot, removed_bookmarks } => {
                if forward {
                    let taken = slot.take().expect("slot missing on redo insert");
                    let at = {
                        let Space::Pages { pages, .. } = &mut self.document.space else { return; };
                        let at = (*index).min(pages.len());
                        pages.insert(at, taken);
                        at
                    };
                    let restored_bm = std::mem::take(removed_bookmarks);
                    self.restore_bookmarks(&restored_bm);
                    self.view.active_page_idx = at;
                    self.frame_page_internal(at, 0, false);
                } else {
                    let removed_and_len = {
                        let Space::Pages { pages, .. } = &mut self.document.space else { return; };
                        (*index < pages.len()).then(|| (pages.remove(*index), pages.len()))
                    };
                    if let Some((removed, new_len)) = removed_and_len {
                        self.scene_events.push(SceneEvent::PageRemoved(removed.id));
                        *removed_bookmarks = self.remove_bookmarks_for_page(removed.id);
                        *slot = Some(removed);
                        let target = (*index).min(new_len.saturating_sub(1));
                        self.view.active_page_idx = target;
                        self.frame_page_internal(target, 0, false);
                    }
                }
            }
            UndoAction::PageDeleted { index, slot, removed_bookmarks } => {
                if forward {
                    let removed_and_len = {
                        let Space::Pages { pages, .. } = &mut self.document.space else { return; };
                        (*index < pages.len() && pages.len() > 1)
                            .then(|| (pages.remove(*index), pages.len()))
                    };
                    if let Some((removed, new_len)) = removed_and_len {
                        self.scene_events.push(SceneEvent::PageRemoved(removed.id));
                        *removed_bookmarks = self.remove_bookmarks_for_page(removed.id);
                        *slot = Some(removed);
                        let target = (*index).min(new_len - 1);
                        self.view.active_page_idx = target;
                        self.frame_page_internal(target, 0, false);
                    }
                } else {
                    let restored = slot.take().expect("slot missing on undo delete");
                    let at = if let Space::Pages { pages, .. } = &mut self.document.space {
                        let at = (*index).min(pages.len());
                        pages.insert(at, restored);
                        at
                    } else {
                        return;
                    };
                    let restored_bm = std::mem::take(removed_bookmarks);
                    self.restore_bookmarks(&restored_bm);
                    self.view.active_page_idx = at;
                    self.frame_page_internal(at, 0, false);
                }
            }
            UndoAction::PageMoved { from, to } => {
                let (src, dst) = if forward { (*from, *to) } else { (*to, *from) };
                if let Space::Pages { pages, .. } = &mut self.document.space {
                    if src < pages.len() && dst < pages.len() && src != dst {
                        move_slot(pages, src, dst);
                        self.view.active_page_idx = dst;
                        self.frame_page_internal(dst, 0, false);
                    }
                }
            }
        }
    }

    pub fn undo(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        self.clear_selection();
        if let Some(mut action) = self.history.undo.pop() {
            self.apply_undo_action(&mut action, false);
            self.history.redo.push(action);
            self.bump_nav();
            self.publish();
        }
    }

    pub fn redo(&mut self) {
        if !self.embeds_idle() {
            return;
        }
        self.clear_selection();
        if let Some(mut action) = self.history.redo.pop() {
            self.apply_undo_action(&mut action, true);
            self.history.undo.push(action);
            self.bump_nav();
            self.publish();
        }
    }


    pub fn record_outside_change(&mut self) -> u64 {
        self.history.outside_count += 1;
        let step = self.history.outside_count;
        self.record_action(UndoAction::Outside(step));
        step
    }

    pub fn take_outside_steps(&mut self) -> Vec<(u64, bool)> { std::mem::take(&mut self.history.outside_steps) }

    pub(crate) fn record_strokes(&mut self, changes: Vec<(u64, Change)>) {
        if changes.is_empty() {
            self.history.restyled = false;
            return;
        }
        self.record_action(UndoAction::Edit { strokes: changes, embeds: vec![] });
    }

    pub(crate) fn record_edit(&mut self, strokes: Vec<(u64, Change)>, embeds: Vec<EmbedChange>) {
        if embeds.is_empty() {
            return self.record_strokes(strokes);
        }
        self.record_action(UndoAction::Edit { strokes, embeds });
    }

    pub(crate) fn record_action(&mut self, action: UndoAction) {
        self.history.restyled = false;
        self.history.undo.push(action);
        self.history.redo.clear();
        self.bump_nav();
        self.publish();
    }

}
