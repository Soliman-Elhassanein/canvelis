use std::collections::HashMap;

use canvas_model::document::{DocumentBookmark, Page, Space};
use canvas_model::embed::{Embed, EmbedContent, EmbedPlace};
use canvas_model::order::OrderKey;
use canvas_model::paper::PaperSpec;
use canvas_model::scene::Change;

use crate::embeds::MarkChange;
use crate::session::{move_slot, History, SceneEvent, Session};

const DOT_REACH_PX: f32 = 4.0;

pub enum EmbedChange {
    Outside(u64),
    Marked(MarkChange),
    PdfLength { id: u32, window_size: [f64; 2], full_height: f64, expand: bool },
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


pub(crate) fn resized_window(before: &EmbedPlace, after: &EmbedPlace) -> bool {
    let layout = |place: &EmbedPlace| match *place {
        EmbedPlace::Pinned { size: [w, h], window, .. } => (window, h * window / w),
        EmbedPlace::Floating { rect: [_, _, w, h], window, .. } => (window, h * window / w),
    };
    let (w, h) = layout(before);
    let (width, height) = layout(after);
    w != width || (h - height).abs() > 1e-6
}

impl History {
    pub(crate) fn take_resizes(&mut self, id: u32) -> Vec<EmbedChange> {
        let steps = self.undo.iter().rev().map_while(|step| match step {
            UndoAction::Edit { strokes, embeds } if strokes.is_empty() => match embeds.as_slice() {
                [EmbedChange::Placed { id: placed, before, after, before_scene: Some(_), after_scene: Some(_), .. }] if *placed == id =>
                    Some(resized_window(before, after)),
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
        let shows = |content: &EmbedContent| content.has_asset(asset);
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
        let inserted = matches!(action, UndoAction::PageInserted { .. });
        match action {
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
            UndoAction::PageInserted { index, slot, removed_bookmarks }
            | UndoAction::PageDeleted { index, slot, removed_bookmarks } => {
                let target = if forward == inserted {
                    let page = slot.take().expect(if forward {
                        "slot missing on redo insert"
                    } else {
                        "slot missing on undo delete"
                    });
                    let Space::Pages { pages, .. } = &mut self.document.space else { return; };
                    let at = (*index).min(pages.len());
                    pages.insert(at, page);
                    self.restore_bookmarks(&std::mem::take(removed_bookmarks));
                    at
                } else {
                    let Space::Pages { pages, .. } = &mut self.document.space else { return; };
                    if *index >= pages.len() || (forward && pages.len() == 1) { return; }
                    let removed = pages.remove(*index);
                    let target = (*index).min(pages.len().saturating_sub(1));
                    self.scene_events.push(SceneEvent::PageRemoved(removed.id));
                    *removed_bookmarks = self.remove_bookmarks_for_page(removed.id);
                    *slot = Some(removed);
                    target
                };
                self.view.active_page_idx = target;
                self.frame_page_internal(target, 0, false);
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

    pub fn take_back_dot(&mut self, at: [f64; 2]) -> bool {
        let Some(UndoAction::Edit { strokes, embeds }) = self.history.undo.last() else { return false; };
        let [(page_id, change @ Change::Splice { removed, inserted, .. })] = strokes.as_slice() else { return false; };
        if !self.idle() || !self.can_undo() || !embeds.is_empty() || !removed.is_empty() || inserted.len() != 1 { return false; }
        let (Some(scene), Some(camera)) = (self.scene_by_id(*page_id), self.page_camera_for_id(*page_id)) else { return false; };
        let lines = scene.screen_lines(&camera, self.view.viewport, &[change.tile_index()], at);
        if lines.is_empty() || lines.iter().flatten().any(|p| p.x.hypot(p.y) > DOT_REACH_PX) { return false; }
        self.undo();
        self.history.redo.pop();
        true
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


    pub(crate) fn outside_change(&mut self) -> (u64, EmbedChange) {
        self.history.outside_count += 1;
        let step = self.history.outside_count;
        (step, EmbedChange::Outside(step))
    }

    pub fn record_outside_change(&mut self) -> u64 {
        let (step, change) = self.outside_change();
        self.record_edit(vec![], vec![change]);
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
