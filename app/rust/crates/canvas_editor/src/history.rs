use std::collections::HashMap;

use canvas_model::document::{AssistantPin, DocumentBookmark, Page, Space};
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
    AssistantPin(Option<AssistantPin>),
    Edit { strokes: Vec<(u64, Change)>, embeds: Vec<EmbedChange> },
    Paper {
        edits: Vec<(u64, PaperSpec, PaperSpec)>,
        default_change: Option<(PaperSpec, PaperSpec)>,
    },
    PageInserted {
        index: usize,
        slot: Option<Page>,
        removed_bookmarks: Vec<(usize, DocumentBookmark)>,
        removed_pin: Option<AssistantPin>,
    },
    PageDeleted {
        index: usize,
        slot: Option<Page>,
        removed_bookmarks: Vec<(usize, DocumentBookmark)>,
        removed_pin: Option<AssistantPin>,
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
                slot.iter().any(|page| page.paper.image_asset_id == Some(asset)
                    || page.scene.embeds.iter().any(|embed| shows(&embed.content))),
            UndoAction::Paper { edits, default_change } => {
                let uses = |spec: &PaperSpec| spec.image_asset_id == Some(asset);
                edits.iter().any(|(_, before, after)| uses(before) || uses(after))
                    || default_change.iter().any(|(before, after)| uses(before) || uses(after))
            }
            _ => false,
        })
    }
}

impl Session {
    pub fn can_undo(&self) -> bool { self.embeds_idle() && !self.history.undo.is_empty() }
    pub fn can_redo(&self) -> bool { self.embeds_idle() && !self.history.redo.is_empty() }

    pub(crate) fn apply_stroke_changes(&mut self, changes: &[(u64, Change)], forward: bool) {
        let Some(&(first_pid, _)) = changes.first() else { return; };
        if changes.iter().all(|(pid, _)| *pid == first_pid) {
            if let Some(scene) = self.scene_by_id_mut(first_pid) {
                scene.apply_all_refs(changes.iter().map(|(_, ch)| ch), forward);
            }
            return;
        }
        let mut by_page: HashMap<u64, Vec<&Change>> = HashMap::new();
        for (pid, ch) in changes {
            by_page.entry(*pid).or_default().push(ch);
        }
        for (pid, list) in by_page {
            if let Some(scene) = self.scene_by_id_mut(pid) {
                scene.apply_all_refs(list, forward);
            }
        }
    }

    fn replay_embed(&mut self, change: &mut EmbedChange, forward: bool) {
        let leaving = match change {
            EmbedChange::Shown { id, before, after } => Some((*id, if forward { before } else { after })),
            EmbedChange::Added(_, _, e) if !forward => Some((e.id, &mut e.content)),
            EmbedChange::Removed(_, _, e) if forward => Some((e.id, &mut e.content)),
            _ => None,
        };
        if let Some((id, content)) = leaving.filter(|(_, c)| matches!(c, EmbedContent::Web { .. })) {
            if let Some((scene, index)) = self.find_embed(id) {
                *content = self.embed_list_mut(scene)[index].content.clone();
            }
        }
        self.apply_embed_change(change, forward);
    }

    pub(crate) fn apply_undo_action(&mut self, action: &mut UndoAction, forward: bool) {
        let inserted = matches!(action, UndoAction::PageInserted { .. });
        match action {
            UndoAction::AssistantPin(pin) => std::mem::swap(pin, &mut self.document.assistant_pin),
            UndoAction::Edit { strokes, embeds } => {
                self.apply_stroke_changes(strokes, forward);
                if forward {
                    for change in embeds.iter_mut() { self.replay_embed(change, true); }
                } else {
                    for change in embeds.iter_mut().rev() { self.replay_embed(change, false); }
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
            UndoAction::PageInserted { index, slot, removed_bookmarks, removed_pin }
            | UndoAction::PageDeleted { index, slot, removed_bookmarks, removed_pin } => {
                let target = if forward == inserted {
                    let page = slot.take().expect(if forward {
                        "slot missing on redo insert"
                    } else {
                        "slot missing on undo delete"
                    });
                    let Space::Pages { pages, .. } = &mut self.document.space else { return; };
                    let at = (*index).min(pages.len());
                    pages.insert(at, page);
                    if let Some(pin) = removed_pin.take() { self.document.assistant_pin = Some(pin); }
                    self.restore_bookmarks(&std::mem::take(removed_bookmarks));
                    at
                } else {
                    let Space::Pages { pages, .. } = &mut self.document.space else { return; };
                    if *index >= pages.len() || (forward && pages.len() == 1) { return; }
                    let removed = pages.remove(*index);
                    let target = (*index).min(pages.len().saturating_sub(1));
                    self.scene_events.push(SceneEvent::PageRemoved(removed.id));
                    *removed_pin = self.document.assistant_pin.take_if(|pin| pin.page_id == removed.id);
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

#[cfg(test)]
mod tests {
    use super::*;
    use canvas_model::asset::{sha256, ImageMime};
    use canvas_model::coords::CanvasPos;
    use canvas_model::paper::SpaceKind;
    use canvas_model::scene::{Scene, TileStroke};
    use canvas_model::stroke::{Point, StrokeStyle};

    use crate::embeds::images::{AddAt, IntakeItem};
    use crate::embeds::LayerStep;
    use crate::pages::{CanvasConfig, CoverRequest};
    use crate::tools::{SelectMode, Tool};

    fn line_stroke(group: u32, y: f32, color: u32) -> TileStroke {
        let style = StrokeStyle { color, ..StrokeStyle::DEFAULT_PEN };
        let pts = [Point { x: 0.0, y, width: 2.0 }, Point { x: 40.0, y, width: 2.0 }];
        TileStroke::new(style, group, pts.into(), [0.0, 0.0], 1.0)
    }

    fn key(bytes: &[u8]) -> OrderKey {
        OrderKey::from_bytes(bytes).unwrap()
    }

    type TileDigest = (CanvasPos, OrderKey, Vec<(u32, u32)>);
    type SceneDigest = (Vec<usize>, Vec<TileDigest>, Vec<(u32, OrderKey, EmbedPlace)>);

    fn scene_digest(scene: &Scene) -> SceneDigest {
        let drawing_ids = scene.drawing_ids().collect();
        let tiles = scene
            .tiles()
            .iter()
            .map(|tile| {
                let strokes = tile.strokes.iter().map(|s| (s.group, s.style.color)).collect();
                (tile.origin.clone(), tile.order.clone(), strokes)
            })
            .collect();
        let embeds = scene.embeds.iter().map(|e| (e.id, e.order.clone(), e.place.clone())).collect();
        (drawing_ids, tiles, embeds)
    }

    #[test]
    fn apply_stroke_changes_reverses_per_page_and_ignores_missing_pages() {
        let mut session = Session::default();
        session.set_viewport(1280.0, 800.0);
        session.new_configured_canvas(CanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: Default::default(),
            cover: CoverRequest {
                has_cover: false,
                built_in_design: None,
                show_title: false,
                image_asset_id: None,
                pdf_page_index: None,
            },
            assets: Vec::new(),
        });
        session.add_page(false);
        let pages = session.list_pages();
        let p0 = pages[0].page_id;
        let p1 = pages[1].page_id;

        for (pid, base_group) in [(p0, 1u32), (p1, 101u32)] {
            let scene = session.scene_by_id_mut(pid).unwrap();
            let o = CanvasPos::default();
            scene.insert_with(&o, |_| line_stroke(base_group, 10.0, 0xFF00_0000));
            scene.insert_with(&o, |_| line_stroke(base_group + 1, 20.0, 0xFF00_0000));
            scene.start_fresh_tile();
            scene.insert_with(&o, |_| line_stroke(base_group + 2, 30.0, 0xFF00_0000));
        }

        let k0 = session.scene_by_id(p0).unwrap().tiles()[1].order.clone();
        let k1 = key(&[0x70]);
        let k2 = key(&[0x60]);
        let o0 = session.scene_by_id(p0).unwrap().tiles()[0].origin.clone();
        let o1 = o0.shifted([12.0, 4.0]);
        let o2 = o1.shifted([8.0, -6.0]);
        let p0_orig1 = session.scene_by_id(p0).unwrap().tiles()[0].strokes[0].clone();
        let p1_orig1 = session.scene_by_id(p1).unwrap().tiles()[0].strokes[0].clone();
        let p0_ins = line_stroke(50, 50.0, 0xFF11_1111);
        let p0_rep = line_stroke(51, 60.0, 0xFF22_2222);
        let p1_ins = line_stroke(150, 50.0, 0xFF33_3333);

        let before_p0 = session.scene_by_id(p0).unwrap().clone();
        let before_p1 = session.scene_by_id(p1).unwrap().clone();
        let before_d0 = scene_digest(&before_p0);
        let before_d1 = scene_digest(&before_p1);

        let missing_change = Change::MoveTile { tile: 0, origins: Box::new((o0.clone(), o1.clone())) };
        session.apply_stroke_changes(&[], true);
        session.apply_stroke_changes(&[], false);
        session.apply_stroke_changes(&[(999_999, missing_change.clone())], true);
        assert_eq!(scene_digest(session.scene_by_id(p0).unwrap()), before_d0);
        assert_eq!(scene_digest(session.scene_by_id(p1).unwrap()), before_d1);

        let changes = vec![
            (p0, Change::ReorderTile { tile: 1, before: k0.clone(), after: k1.clone() }),
            (p1, Change::Splice { tile: 0, index: 0, removed: vec![], inserted: vec![p1_ins] }),
            (999_999, missing_change),
            (p0, Change::MoveTile { tile: 0, origins: Box::new((o0.clone(), o1.clone())) }),
            (p0, Change::Splice { tile: 0, index: 0, removed: vec![], inserted: vec![p0_ins] }),
            (p1, Change::Splice { tile: 0, index: 1, removed: vec![p1_orig1], inserted: vec![] }),
            (p0, Change::ReorderTile { tile: 1, before: k1, after: k2.clone() }),
            (p0, Change::MoveTile { tile: 0, origins: Box::new((o1, o2.clone())) }),
            (p0, Change::Splice { tile: 0, index: 1, removed: vec![p0_orig1], inserted: vec![p0_rep] }),
        ];

        session.apply_stroke_changes(&changes, true);
        let after_p0 = session.scene_by_id(p0).unwrap().clone();
        let after_p1 = session.scene_by_id(p1).unwrap().clone();
        let after_d0 = scene_digest(&after_p0);
        let after_d1 = scene_digest(&after_p1);

        assert_eq!(after_p0.tiles()[1].order, k2);
        assert_eq!(after_p0.tiles()[0].origin, o2);
        assert_eq!(after_p0.drawing_ids().collect::<Vec<_>>(), vec![1, 0]);
        assert_eq!(after_p0.tiles()[0].strokes.iter().map(|s| s.group).collect::<Vec<_>>(), vec![50, 51, 2]);
        assert_eq!(after_p1.tiles()[0].strokes.iter().map(|s| s.group).collect::<Vec<_>>(), vec![150, 102]);
        assert_eq!(scene_digest(&before_p0), before_d0);
        assert_eq!(scene_digest(&before_p1), before_d1);

        session.apply_stroke_changes(&changes, false);
        assert_eq!(scene_digest(session.scene_by_id(p0).unwrap()), before_d0);
        assert_eq!(scene_digest(session.scene_by_id(p1).unwrap()), before_d1);
        assert_eq!(scene_digest(&after_p0), after_d0);
        assert_eq!(scene_digest(&after_p1), after_d1);
    }

    #[test]
    fn mixed_commands_and_merged_restyle_preserve_undo_order_and_snapshots() {
        let mut session = Session::default();
        session.set_viewport(1280.0, 800.0);

        for (id, y) in [(1u64, 240.0), (2u64, 290.0)] {
            session.pointer_down(id, 300.0, y, None, 0);
            session.pointer_move(id, 500.0, y, None, 4_000);
            session.pointer_up(id, 8_000);
        }
        let png = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
        let ticket = session.begin_add_images(AddAt::Center);
        let added = session.add_images(&ticket, &[IntakeItem {
            bytes: png.as_slice().into(),
            width_px: 64,
            height_px: 48,
            mime: ImageMime::Png,
            name: "photo.png".into(),
            sha256: sha256(png),
        }]);
        assert_eq!(added.added.len(), 1);
        session.pointer_down(3, 450.0, 219.0, None, 0);
        for step in 1..=10 {
            session.pointer_move(3, 850.0 + step as f64 * 30.0, 219.0, None, step * 4_000);
        }
        session.pointer_up(3, 44_000);

        session.set_tool(Tool::Select);
        session.set_select_mode(SelectMode::Rectangle);
        session.pointer_down(4, 200.0, 180.0, None, 0);
        session.pointer_move(4, 800.0, 480.0, None, 4_000);
        session.pointer_up(4, 8_000);
        assert_eq!(session.selection_count(), 3);

        let before_transform = session.snapshot();
        session.transform_selection([400.0, 300.0], 1.1, 0.0, [25.0, -15.0]);
        let after_transform = session.snapshot();
        assert!(session.reorder_selection(LayerStep::Up));
        let after_reorder = session.snapshot();

        let undo_len_before_restyle = session.history.undo.len();
        session.restyle_selection(false, Some(0xFFAA_0000), None, false);
        session.restyle_selection(false, Some(0xFF00_AA00), None, true);
        assert_eq!(session.history.undo.len(), undo_len_before_restyle + 1);
        let after_restyle = session.snapshot();

        let visible_digest = |scene: &Scene| {
            let drawing_ids: Vec<usize> = scene
                .drawing_ids()
                .filter(|&id| !scene.tiles()[id].strokes.is_empty())
                .collect();
            let tiles: Vec<_> = scene
                .tiles()
                .iter()
                .filter(|tile| !tile.strokes.is_empty())
                .map(|tile| {
                    let strokes: Vec<_> = tile.strokes.iter().map(|s| (s.group, s.style.color)).collect();
                    (tile.origin.clone(), tile.order.clone(), strokes)
                })
                .collect();
            let embeds: Vec<_> = scene
                .embeds
                .iter()
                .map(|e| (e.id, e.order.clone(), e.place.clone()))
                .collect();
            (drawing_ids, tiles, embeds)
        };

        let states = [
            visible_digest(&before_transform.scene),
            visible_digest(&after_transform.scene),
            visible_digest(&after_reorder.scene),
            visible_digest(&after_restyle.scene),
        ];
        assert_ne!(states[2], states[3]);
        assert_ne!(states[1], states[2]);
        assert_ne!(states[0], states[1]);
        let snaps = [before_transform, after_transform, after_reorder, after_restyle];

        for expected in states[..3].iter().rev() {
            session.undo();
            assert_eq!(&visible_digest(&session.snapshot().scene), expected);
            for (snap, state) in snaps.iter().zip(&states) {
                assert_eq!(&visible_digest(&snap.scene), state);
            }
        }
        for expected in &states[1..] {
            session.redo();
            assert_eq!(&visible_digest(&session.snapshot().scene), expected);
            for (snap, state) in snaps.iter().zip(&states) {
                assert_eq!(&visible_digest(&snap.scene), state);
            }
        }
    }
}
