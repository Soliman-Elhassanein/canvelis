mod clips;
pub mod images;
mod layers;
mod mind_map;
mod page;
mod pdf;
mod placing;
mod text;
mod visual;
mod web;

use canvas_model::document::Space;
use canvas_model::embed::{embed_name, valid_size, Embed, EmbedContent, EmbedCount, EmbedKind, EmbedPlace, FloatingState, TextEmbed};
use canvas_model::order::OrderKey;
use canvas_model::scene::{Change, InkTime, Scene};

use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;
pub(crate) use clips::CLONE_SHIFT_PX;
pub use clips::{Clip, ClipContent};
pub use mind_map::MindMapPlace;
pub use pdf::MarkChange;
use pdf::{restore_window, window_size};
pub use placing::{LayerRoom, LayerStep};
pub(crate) use web::{pins_as_picture, swap_picture};

#[derive(Default)]
pub struct EmbedState {
    drag: Option<(u32, EmbedPlace)>,
    text_at: Option<(u64, EmbedPlace)>,
    typed: Option<(Option<u32>, TextEmbed, [f64; 2])>,
    typed_page: Option<(u32, String, Vec<u32>, [f64; 2])>,
}

impl EmbedState {
    pub fn is_dragging(&self) -> bool { self.drag.is_some() }

    fn take_drag(&mut self, id: u32) -> Option<EmbedPlace> {
        self.drag.take().filter(|(drag, _)| *drag == id).map(|(_, start)| start)
    }

    pub(crate) fn undo_drag(&self, embeds: &mut [Embed]) {
        if let Some((id, start)) = &self.drag {
            if let Some(embed) = embeds.iter_mut().find(|e| e.id == *id) {
                embed.place = start.clone();
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct EmbedListItem {
    pub id: u32,
    pub name: String,
    pub floating: bool,
    pub page_index: Option<u32>,
    pub state: Option<FloatingState>,
    pub asset_id: u32,
    pub kind: EmbedKind,
    pub damaged: bool,
    pub layer_index: u32,
    pub layer_count: u32,
}

pub(crate) fn embed_lists<'a>(space: &'a Space, floating: &'a [Embed]) -> impl Iterator<Item = (Option<u64>, &'a [Embed])> {
    let (infinite, pages) = match space {
        Space::Infinite { scene, .. } => (Some((Some(0_u64), scene.embeds.as_slice())), &[][..]),
        Space::Pages { pages, .. } => (None, pages.as_slice()),
    };
    infinite.into_iter().chain(pages.iter().map(|p| (Some(p.id), p.scene.embeds.as_slice())))
        .chain(std::iter::once((None, floating)))
}

pub(crate) const WINDOW_HEADER_PX: f64 = 49.0;

fn page_width(width: f64, shown: f64) -> f64 { if (width - shown).abs() < 1e-6 { shown } else { width } }

fn header(window: Option<f64>, shown: f64) -> f64 { window.map_or(0.0, |width| WINDOW_HEADER_PX * (shown / width)) }

pub(crate) fn pinned_part([x, y, w, h]: [f64; 4], window: Option<f64>) -> [f64; 4] {
    let header = header(window, w);
    if h > header { [x, y + header, w, h - header] } else { [x, y, w, h] }
}

pub(crate) fn window_around([x, y, w, h]: [f64; 4], window: Option<f64>) -> [f64; 4] {
    let header = header(window, w);
    [x, y - header, w, h + header]
}

impl Session {
    pub fn embed_list_mut(&mut self, scene: Option<u64>) -> &mut Vec<Embed> {
        match scene {
            Some(pid) => &mut self.scene_by_id_mut(pid).unwrap().embeds,
            None => &mut self.document.floating_embeds,
        }
    }

    pub(crate) fn embeds_idle(&self) -> bool { self.idle() && !self.interaction.embeds.is_dragging() }

    pub fn find_embed(&self, id: u32) -> Option<(Option<u64>, usize)> {
        embed_lists(&self.document.space, &self.document.floating_embeds)
            .find_map(|(scene, list)| list.iter().position(|e| e.id == id).map(|i| (scene, i)))
    }

    pub fn list_embeds(&self) -> Vec<EmbedListItem> {
        let mut items = Vec::new();
        let groups = std::iter::once((None, None, self.document.floating_embeds.as_slice())).chain(
            embed_lists(&self.document.space, &[]).filter_map(|(scene, list)| scene.map(|_| list)).enumerate()
                .map(|(page, list)| (Some(page as u32), Some(()), list)));
        for (page, pinned, list) in groups {
            let open = |e: &Embed| pinned.is_some()
                || matches!(e.place, EmbedPlace::Floating { state: FloatingState::Open, .. });
            let count = list.iter().filter(|e| open(e)).count() as u32;
            let mut above = 0;
            for e in list.iter().rev() {
                let state = match e.place {
                    EmbedPlace::Floating { state, .. } => Some(state),
                    EmbedPlace::Pinned { .. } if self.view.minimized_recorders.contains(&e.id) => Some(FloatingState::Minimized),
                    EmbedPlace::Pinned { .. } => None,
                };
                let (layer_index, layer_count) = if open(e) { above += 1; (above - 1, count) } else { (0, 1) };
                items.push(EmbedListItem {
                    id: e.id, name: e.name.clone(), floating: pinned.is_none(),
                    page_index: page.filter(|_| matches!(self.document.space, Space::Pages { .. })),
                    state, asset_id: e.content.asset_id().unwrap_or(0), kind: e.content.kind(), damaged: e.damaged, layer_index, layer_count,
                });
            }
        }
        items
    }

    pub fn add_recorder(&mut self) -> Option<u32> {
        let [w, h] = self.view.viewport;
        let rect = [(w - 260.0) / 2.0, (h - 44.0) / 2.0, 260.0, 44.0];
        self.add_pinned("Recording", "", EmbedContent::Sound { key: 0, samples: 0 }, rect)
    }

    pub fn sound(&self, id: u32) -> Option<(u64, u64)> {
        embed_lists(&self.document.space, &[]).flat_map(|(_, list)| list).find_map(|e| match e.content {
            EmbedContent::Sound { key, samples } if e.id == id => Some((key, samples)),
            _ => None,
        })
    }

    pub fn finish_sound(&mut self, key: u64, samples: u64) -> bool {
        if key == 0 { return false; }
        let update = |content: &mut EmbedContent| {
            if let EmbedContent::Sound { key: held, samples: length } = content {
                if *held == key { *length = samples; }
            }
        };
        let mut changed = self.finish_laser(key, samples);
        let mut refresh = |scene: &mut Scene| {
            changed |= scene.clip_times(key, samples);
            for embed in &mut scene.embeds {
                if matches!(embed.content, EmbedContent::Sound { key: held, samples: old } if held == key && old != samples) {
                    update(&mut embed.content);
                    changed = true;
                }
            }
        };
        match &mut self.document.space {
            Space::Infinite { scene, .. } => refresh(scene),
            Space::Pages { pages, .. } => {
                for page in pages { refresh(&mut page.scene); }
            }
        }
        for action in self.history.undo.iter_mut().chain(&mut self.history.redo) {
            if let UndoAction::Edit { strokes, .. } = action {
                for (_, change) in strokes {
                    if let Change::Splice { removed, inserted, .. } = change {
                        for stroke in removed.iter_mut().chain(inserted) {
                            InkTime::clip(&mut stroke.time, key, samples);
                        }
                    }
                }
            }
            match action {
                UndoAction::Edit { embeds, .. } => for change in embeds {
                    match change {
                        EmbedChange::Shown { before, after, .. } => { update(before); update(after); }
                        EmbedChange::Added(_, _, e) | EmbedChange::Removed(_, _, e) => update(&mut e.content),
                        _ => {}
                    }
                },
                UndoAction::PageInserted { slot: Some(page), .. } | UndoAction::PageDeleted { slot: Some(page), .. } => {
                    page.scene.clip_times(key, samples);
                    for embed in &mut page.scene.embeds { update(&mut embed.content); }
                }
                _ => {}
            }
        }
        for clip in &mut self.clipboard {
            if let Clip::Ink(ink) = clip { InkTime::clip(&mut ink.time, key, samples); }
            if let Clip::Embed { content: ClipContent::Sound { key: held, samples: count }, .. } = clip {
                if *held == key { *count = samples; }
            }
        }
        if changed { self.publish(); }
        changed
    }

    pub fn set_sound(&mut self, id: u32, key: u64, samples: u64) -> bool {
        if key == 0 || !self.embeds_idle() { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let embed = &mut self.embed_list_mut(scene)[index];
        let after = EmbedContent::Sound { key, samples };
        if !matches!(embed.content, EmbedContent::Sound { .. }) || embed.content == after { return false; }
        let before = std::mem::replace(&mut embed.content, after.clone());
        self.record_edit(vec![], vec![EmbedChange::Shown { id, before, after }]);
        true
    }

    fn add_pinned(&mut self, label: &str, name: &str, content: EmbedContent, [x, y, width, height]: [f64; 4]) -> Option<u32> {
        if !x.is_finite() || !y.is_finite() || !valid_size([width, height]) { return None; }
        let page_id = match &self.document.space {
            Space::Infinite { .. } => 0,
            Space::Pages { .. } if content.kind() == EmbedKind::Sound => self.nearest_page([x + width / 2.0, y + height / 2.0])?,
            Space::Pages { .. } => self.hit_page_at(x, y)?.1,
        };
        self.insert_pinned(page_id, label, name, content, [x, y, width, height])
    }

    fn insert_pinned(
        &mut self, page_id: u64, label: &str, name: &str, content: EmbedContent, rect: [f64; 4],
    ) -> Option<u32> {
        let place = self.place_on_page(page_id, rect)?;
        self.insert_placed(page_id, label, name, content, place)
    }

    fn place_on_page(&self, page_id: u64, [x, y, width, height]: [f64; 4]) -> Option<EmbedPlace> {
        let camera = self.page_camera_for_id(page_id)?;
        let [vw, vh] = self.view.viewport;
        let origin = camera.screen_to_canvas(x, y, vw, vh).at_level(camera.view_level);
        Some(EmbedPlace::Pinned { origin, size: [width / camera.zoom, height / camera.zoom], window: width })
    }

    fn insert_placed(
        &mut self, page_id: u64, label: &str, name: &str, content: EmbedContent, place: EmbedPlace,
    ) -> Option<u32> {
        if !self.embeds_idle() || !self.can_add_embeds([content.kind()]) || !content.fits(&place) {
            return None;
        }
        let id = self.next_embed_id as u32;
        let order = self.scene_by_id(page_id)?.order_on_top()?;
        let embed = Embed { id, name: embed_name(label, name, id), content, place, order, damaged: false };
        self.next_embed_id += 1;
        let index = self.scene_by_id_mut(page_id).unwrap().place_embed(embed.clone());
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Added(Some(page_id), index, embed)] });
        Some(id)
    }

    fn can_add_floating(&self, kind: EmbedKind, rect: [f64; 4]) -> bool {
        self.embeds_idle() && self.can_add_embeds([kind])
            && rect.iter().all(|v| v.is_finite()) && valid_size([rect[2], rect[3]])
    }

    fn add_floating(&mut self, label: &str, name: &str, content: EmbedContent, rect: [f64; 4]) -> u32 {
        let id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let embed = Embed {
            id, name: embed_name(label, name, id), content,
            place: EmbedPlace::Floating { rect, window: rect[2], state: FloatingState::Open },
            order: OrderKey::default(), damaged: false,
        };
        let floating = &mut self.document.floating_embeds;
        let added = EmbedChange::Added(None, floating.len(), embed.clone());
        floating.push(embed);
        self.record_edit(vec![], vec![added]);
        id
    }

    pub fn clone_embed(&mut self, id: u32) -> Option<u32> {
        if !self.embeds_idle() { return None; }
        let (None, index) = self.find_embed(id)? else { return None; };
        if !self.can_add_embeds([self.document.floating_embeds[index].content.kind()]) { return None; }
        let mut copy = self.document.floating_embeds[index].clone();
        let EmbedPlace::Floating { rect, .. } = &mut copy.place else { return None; };
        rect[0] += CLONE_SHIFT_PX;
        rect[1] += CLONE_SHIFT_PX;
        copy.id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let index = self.document.floating_embeds.len();
        self.document.floating_embeds.push(copy.clone());
        let id = copy.id;
        self.record_edit(vec![], vec![EmbedChange::Added(None, index, copy)]);
        Some(id)
    }

    pub(crate) fn embed_count(&self) -> EmbedCount {
        EmbedCount::of(embed_lists(&self.document.space, &self.document.floating_embeds).flat_map(|(_, list)| list))
    }

    pub(crate) fn can_add_embeds(&self, kinds: impl IntoIterator<Item = EmbedKind>) -> bool {
        let mut count = self.embed_count();
        let mut last_id = self.next_embed_id;
        for kind in kinds {
            count.add(kind);
            last_id += 1;
        }
        count.fits() && last_id <= u64::from(u32::MAX) + 1
    }

    pub fn rename_embed(&mut self, id: u32, name: &str) -> bool {
        if !self.embeds_idle() || name.trim().is_empty() { return false; }
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let after = embed_name("", name, id);
        let before = std::mem::replace(&mut self.embed_list_mut(scene)[index].name, after.clone());
        if before == after { return false; }
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Renamed { id, before, after }] });
        true
    }

    pub fn delete_embed(&mut self, id: u32) -> bool {
        if !self.embeds_idle() { return false; }
        let found = embed_lists(&self.document.space, &self.document.floating_embeds)
            .find_map(|(scene, list)| list.iter().position(|e| e.id == id).map(|i| (scene, i)));
        let Some((scene, index)) = found else { return false; };
        self.interaction.embeds.typed = None;
        if self.interaction.embeds.typed_page.as_ref().is_some_and(|(page_id, ..)| *page_id == id) {
            self.interaction.embeds.typed_page = None;
        }
        self.deselect_embed(id);
        self.show_recorder(id);
        let embed = self.embed_list_mut(scene).remove(index);
        self.record_action(UndoAction::Edit {
            strokes: vec![], embeds: vec![EmbedChange::Removed(scene, index, embed)],
        });
        true
    }

    pub(crate) fn remove_pinned(&mut self, page_id: u64, ids: &[u32]) -> Vec<EmbedChange> {
        let mut removed = Vec::new();
        let Some(scene) = self.scene_by_id_mut(page_id) else { return removed; };
        for index in (0..scene.embeds.len()).rev() {
            if ids.contains(&scene.embeds[index].id) {
                removed.push(EmbedChange::Removed(Some(page_id), index, scene.embeds.remove(index)));
            }
        }
        removed
    }
}

#[cfg(test)]
mod tests {
    mod mind_map;

    use canvas_model::asset::{sha256, ImageMime};
    use canvas_model::order::MAX_ORDER_KEY_BYTES;
    use canvas_model::paper::{PaperSpec, SpaceKind};

    use super::*;
    use crate::embeds::images::{AddAt, IntakeItem};
    use crate::pages::{CanvasConfig, CoverRequest};
    use crate::Tool;

    const W: f64 = 1000.0;
    const H: f64 = 800.0;

    fn session() -> Session {
        let mut session = Session::default();
        session.set_viewport(W, H);
        session
    }

    fn pages_session() -> Session {
        let mut session = session();
        session.new_configured_canvas(CanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpec::default(),
            assets: vec![],
            cover: CoverRequest { has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None },
        });
        session.add_page(true);
        session.jump_to_page(0, 1);
        session
    }

    #[test]
    fn deleting_a_trail_page_restores_the_surviving_laser_fade() {
        for finish in [10, 11] {
            let mut s = pages_session();
            let id = s.add_recorder().unwrap();
            assert!(s.set_sound(id, 17, 0));
            let clock = std::sync::Arc::new(crate::Recording::new(17));
            s.recording = Some(clock.clone());
            for (page, start, base, end) in [(0, 100, 0, 2), (1, 5000, 8, finish), (0, 11000, 0, 2)] {
                s.jump_to_page(page, 1);
                for (dt, phase, x) in [(0, base, 450.), (10, base + 1, 550.), (20, end, 0.)] {
                    clock.update(start + dt);
                    s.record_laser(phase, x, H / 2.);
                }
            }
            clock.stop(60000);
            assert!(s.finish_sound(17, 60000));
            s.recording = None;
            assert_eq!(s.delete_page(1), None);
            let phases = |at| s.laser_replay(17, at).into_iter().map(|e| (e.0, e.1)).collect::<Vec<_>>();
            for at in [5010, 5020, 9000, 120] {
                assert_eq!(phases(at), [(0, 100), (1, 110), (2, 120)]);
            }
            assert_eq!(phases(11020), [(0, 11000), (1, 11010), (2, 11020)]);
            assert!(phases(31520).is_empty());
        }
    }

    #[test]
    fn red_trail_tracks_the_whole_gesture_across_page_margins() {
        for start in [W / 2., -W] {
            let mut s = pages_session();
            let clock = std::sync::Arc::new(crate::Recording::new(17));
            s.recording = Some(clock.clone());
            for (at, phase, x) in [(0, 8, start), (10, 9, -W - 1.), (20, 9, W / 2. + 10.), (30, 10, 0.)] {
                clock.update(at);
                s.record_laser(phase, x, H / 2.);
            }
            let events = s.laser_replay(17, 30);
            assert_eq!(events.iter().map(|e| (e.0, e.1)).collect::<Vec<_>>(), [(8, 0), (9, 10), (9, 20), (10, 30)]);
            for (event, x) in events.iter().zip([start, -W - 1., W / 2. + 10.]) {
                assert!((event.2 - x).abs() < 0.01);
            }
            assert_eq!(s.laser_replay(17, 15), events[..2]);
            assert!(s.jump_to_page(1, 1));
            assert!(s.laser_replay(17, 30).is_empty());
        }
    }

    #[test]
    fn laser_resumes_after_crossing_the_page_edge_until_lift_or_cancel() {
        let mut s = pages_session();
        let clock = std::sync::Arc::new(crate::Recording::new(17));
        s.recording = Some(clock.clone());
        s.record_laser(0, W / 2., H / 2.);
        clock.update(10);
        s.record_laser(1, -W, H / 2.);
        s.record_laser(1, -W, H / 2.);
        assert!(s.laser_replay(17, 10).is_empty());
        clock.update(20);
        s.record_laser(1, W / 2., H / 2.);
        s.record_laser(1, W / 2. + 10., H / 2.);
        let replay = s.laser_replay(17, 20);
        assert_eq!(replay.iter().map(|event| event.0).collect::<Vec<_>>(), [0, 1]);
        assert!(replay.iter().all(|event| event.1 == 20));
        assert!(s.laser_replay(17, 10).is_empty());
        for end in [2, 3] {
            s.record_laser(1, -W, H / 2.);
            s.record_laser(end, 0., 0.);
            s.record_laser(1, W / 2., H / 2.);
            assert!(s.laser_replay(17, 20).is_empty());
            s.record_laser(0, -W, H / 2.);
            s.record_laser(1, W / 2., H / 2.);
            assert_eq!(s.laser_replay(17, 20).len(), 1);
        }
    }

    #[test]
    fn replay_on_a_visible_neighbor_tracks_the_gesture_without_changing_pages() {
        for base in [0, 8] {
            let mut s = pages_session();
            s.zoom_at(W / 2., H / 2., 0.5);
            assert!(s.jump_to_page(0, 0));
            s.track_active_page();
            assert_eq!(s.view.active_page_idx, 0);
            assert_eq!(s.hit_page_at(W / 2., 700.).unwrap().0, 1);
            let clock = std::sync::Arc::new(crate::Recording::new(17));
            s.recording = Some(clock.clone());
            s.record_laser(base, 450., 700.);
            clock.update(100);
            s.record_laser(base + 1, 550., 700.);
            clock.update(200);
            s.record_laser(base + 2, 0., 0.);
            let replay = s.laser_replay(17, 200);
            assert_eq!(replay.iter().map(|e| e.0).collect::<Vec<_>>(), [base, base + 1, base + 2]);
            assert!((replay[0].3 - 700.).abs() < 0.01);
            assert!((replay[0].2 - 450.).abs() < 0.01);
            assert!((replay[1].2 - 550.).abs() < 0.01);
            if base == 8 { assert_eq!(s.laser_replay(17, 31400), replay); }
            assert_eq!(s.laser_replay(17, 100), replay[..2]);
            assert_eq!(s.laser_replay(17, 50), replay[..1]);
            assert_eq!(s.view.active_page_idx, 0);
            assert!(s.jump_to_page(0, 1));
            assert!(s.laser_replay(17, 200).is_empty());
            assert!(s.jump_to_page(1, 1));
            assert_eq!(s.laser_replay(17, 200).len(), 3);
        }
    }

    #[test]
    fn red_trail_from_an_offscreen_page_does_not_leak_across_the_margin() {
        let mut s = pages_session();
        s.pan(0., -200.);
        s.track_active_page();
        assert_eq!(s.hit_page_at(W / 2., 700.).unwrap().0, 1);
        s.recording = Some(std::sync::Arc::new(crate::Recording::new(17)));
        s.record_laser(8, W / 2., 700.);
        s.record_laser(9, W / 2., 350.);
        s.record_laser(10, 0., 0.);
        assert_eq!(s.laser_replay(17, 0).len(), 3);
        assert!(s.jump_to_page(0, 2));
        assert!(s.laser_replay(17, 0).is_empty());
    }

    #[test]
    fn laser_replay_stays_on_its_page_after_navigation() {
        let mut s = pages_session();
        let id = s.add_recorder().unwrap();
        assert!(s.set_sound(id, 17, 0));
        let clock = std::sync::Arc::new(crate::Recording::new(17));
        s.recording = Some(clock.clone());
        s.record_laser(0, W / 2., H / 2.);
        assert_eq!(s.laser_replay(17, 0).len(), 1);
        assert!(s.jump_to_page(1, 1));
        assert!(s.laser_replay(17, 0).is_empty());
        clock.update(10);
        s.record_laser(1, W / 2., H / 2.);
        let replay = s.laser_replay(17, 10);
        assert_eq!(replay.len(), 1);
        assert_eq!((replay[0].0, replay[0].1), (0, 10));
        clock.update(30);
        s.record_laser(2, 0., 0.);
        assert_eq!(s.laser_replay(17, 30).len(), 2);
        clock.stop(60000);
        assert!(s.finish_sound(17, 60000));
        s.recording = None;
        assert!(s.jump_to_page(0, 1));
        assert!(s.laser_replay(17, 10).is_empty());
        assert_eq!(s.laser_replay(17, 0).len(), 1);
        let mut legacy = (*s.snapshot()).clone();
        std::sync::Arc::make_mut(&mut legacy.laser).retain(|sample| sample.phase != 3);
        let mut migrated = session();
        migrated.load(s.view.camera.clone(), legacy);
        assert_eq!(migrated.delete_page(1), None);
        assert_eq!(s.delete_page(1), None);
        let mut reopened = session();
        reopened.load(s.view.camera.clone(), (*s.snapshot()).clone());
        for view in [&s, &reopened, &migrated] {
            for at in [10, 30, 59000, 9, 59000] {
                assert_eq!(view.laser_replay(17, at).len(), usize::from(at < 10));
            }
        }
    }

    #[test]
    fn recorder_is_centered_at_every_view_size() {
        for width in [375.0, 820.0, 1280.0] {
            let mut s = session();
            s.set_viewport(width, 800.0);
            s.add_recorder().unwrap();
            let (_, rect) = s.infinite_scene().embed_rects(&s.view.camera, s.view.viewport).next().unwrap();
            assert_eq!(rect, [(width - 260.0) / 2.0, 378.0, 260.0, 44.0]);
        }
        let mut s = pages_session();
        s.set_viewport(375.0, 800.0);
        assert!(s.add_recorder().is_some());
    }

    #[test]
    fn finishing_after_cut_updates_history_and_clipboard() {
        for mut s in [session(), pages_session()] {
            let id = s.add_recorder().unwrap();
            assert!(s.set_sound(id, 11, 0));
            s.select_embeds(&[id]);
            s.cut_selection();
            assert!(!s.finish_sound(11, 1234));
            s.undo();
            assert_eq!(s.sound(id), Some((11, 1234)));
            s.undo();
            assert_eq!(s.sound(id), Some((0, 0)));
            s.redo();
            s.paste(500.0, 400.0);
            assert_eq!(s.list_embeds().len(), 2);
            for item in s.list_embeds() { assert_eq!(s.sound(item.id), Some((11, 1234))); }
        }
    }

    #[test]
    fn hidden_recorder_passes_taps_and_lassos_to_visible_content() {
        let mut s = session();
        let below = s.add_recorder().unwrap();
        let above = s.add_recorder().unwrap();
        let [w, h] = s.view.viewport;
        let center = [w / 2.0, h / 2.0];
        assert!(s.set_floating_embed_state(above, FloatingState::Minimized));
        s.clear_selection();
        s.start_select(1, center);
        s.finish_select();
        assert_eq!(s.interaction().selected_embeds, [below]);
        s.clear_selection();
        s.start_select(2, [0.0, 0.0]);
        for point in [[w, 0.0], [w, h], [0.0, h], [0.0, 0.0]] { s.select_to(point); }
        s.finish_select();
        assert_eq!(s.interaction().selected_embeds, [below]);
    }

    #[test]
    fn only_visible_recorders_shield_older_ink_from_selection_and_erasing() {
        for mut s in [session(), pages_session()] {
            draw_line(&mut s, 1, 470.0, 400.0, 530.0, 400.0);
            let id = s.add_recorder().unwrap();
            let page = s.find_embed(id).unwrap().0.unwrap();
            for state in [None, Some(FloatingState::Minimized), Some(FloatingState::Open)] {
                if let Some(next) = state { assert!(s.set_floating_embed_state(id, next)); }
                let hidden = state == Some(FloatingState::Minimized);
                if page == 0 { assert_eq!(s.ink_above_embed(500.0, 400.0), hidden); }
                s.set_tool(Tool::Select);
                s.pointer_down(2, 500.0, 400.0, None, 0);
                s.pointer_up(2, 100);
                assert_eq!(s.interaction().selection.len(), usize::from(hidden));
                assert_eq!(s.interaction().selected_embeds.contains(&id), !hidden);
                s.clear_selection();
                s.start_select(3, [450.0, 380.0]);
                for point in [[550.0, 380.0], [550.0, 420.0], [450.0, 420.0], [450.0, 380.0]] { s.select_to(point); }
                s.finish_select();
                assert_eq!(s.interaction().selection.len(), usize::from(hidden));
                for tool in [Tool::ErasePart, Tool::EraseStroke] {
                    s.set_tool(tool);
                    let steps = s.history.undo.len();
                    s.pointer_down(4, 500.0, 400.0, None, 0);
                    s.pointer_up(4, 100);
                    assert_eq!(s.history.undo.len(), steps + usize::from(hidden));
                    let strokes = s.scene_by_id(page).unwrap().drawing_tiles().map(|tile| tile.strokes.len()).sum::<usize>();
                    assert_eq!(strokes, if !hidden { 1 } else if tool == Tool::ErasePart { 2 } else { 0 });
                    if hidden { s.undo(); }
                }
            }
        }
    }

    #[test]
    fn sound_history_and_shared_copies() {
        for mut s in [session(), pages_session()] {
            let id = s.add_recorder().unwrap();
            assert!(!s.float_embed(id));
            assert_eq!(s.sound(id), Some((0, 0)));
            assert!(s.set_sound(id, 11, 960));
            assert!(s.set_sound(id, 22, 1920));
            s.undo();
            assert_eq!(s.sound(id), Some((11, 960)));
            s.undo();
            assert_eq!(s.sound(id), Some((0, 0)));
            s.redo();
            s.redo();
            assert_eq!(s.sound(id), Some((22, 1920)));
            s.select_embeds(&[id]);
            assert!(s.copy_selection());
            s.clone_selection();
            s.paste(500.0, 400.0);
            assert_eq!(s.list_embeds().len(), 3);
            for item in s.list_embeds() { assert_eq!(s.sound(item.id), Some((22, 1920))); }
            s.clear_selection();
            assert!(s.delete_embed(id));
            assert_eq!(s.sound(id), None);
            s.undo();
            assert_eq!(s.sound(id), Some((22, 1920)));
            s.redo();
            assert_eq!(s.sound(id), None);
        }
    }

    fn image_item() -> IntakeItem {
        let bytes = include_bytes!("../../../../../test/fixtures/embeds/clean/opaque.png");
        IntakeItem { bytes: bytes.as_slice().into(), mime: ImageMime::Png, width_px: 64, height_px: 48, name: "pic.png".into(), sha256: sha256(bytes) }
    }

    fn add_image(session: &mut Session, x: f64, y: f64) -> u32 {
        let ticket = session.begin_add_images(AddAt::Point(x, y));
        session.add_images(&ticket, &[image_item()]).added[0]
    }

    fn add_text_at(session: &mut Session, x: f64, y: f64, words: &str) -> u32 {
        assert!(session.start_text(x, y));
        session.add_text(TextEmbed::new(words.into(), 0xFF11_2233, 20.0, 200.0), 80.0, 40.0).unwrap()
    }

    #[test]
    fn answer_placements_preserve_source_and_undo_individually() {
        let mut s = session();
        let source = "  α\r\n  *bold*\n";
        let rect = [40., 60., 360., 320.];
        let text = add_text_at(&mut s, 20., 30., source);
        let page = s.add_typed_page("Answer", source.into(), vec![], None, rect).unwrap();
        let visual = s.add_visual("Visual", "<html>Answer</html>", rect).unwrap();
        let image = add_image(&mut s, 300., 300.);
        for (id, previous) in [(image, visual), (visual, page), (page, text)] {
            s.undo();
            assert!(s.find_embed(id).is_none());
            assert!(s.find_embed(previous).is_some());
        }
        assert_eq!(s.text_embed(text).unwrap().text, source);
        s.undo();
        assert!(s.find_embed(text).is_none());
        s.redo();
        s.redo();
        assert_eq!(s.typed_page(page).unwrap().text, source);
    }

    fn draw_line(session: &mut Session, id: u64, x0: f64, y0: f64, x1: f64, y1: f64) {
        session.set_tool(Tool::Draw);
        let t = id * 1000;
        session.pointer_down(id, x0, y0, None, t);
        session.pointer_move(id, x1, y1, None, t + 100);
        session.pointer_up(id, t + 200);
    }

    fn embed_key(session: &Session, id: u32) -> OrderKey {
        let (scene, index) = session.find_embed(id).unwrap();
        match scene {
            Some(pid) => session.scene_by_id(pid).unwrap().embeds[index].order.clone(),
            None => session.document.floating_embeds[index].order.clone(),
        }
    }

    fn k(bytes: &[u8]) -> OrderKey {
        OrderKey::from_bytes(bytes).unwrap()
    }

    fn pinned_ids(session: &Session, pid: u64) -> Vec<u32> {
        session.scene_by_id(pid).unwrap().embeds.iter().map(|e| e.id).collect()
    }

    fn tile_keys(session: &Session, pid: u64) -> Vec<(OrderKey, usize)> {
        session.scene_by_id(pid).unwrap().tiles().iter().map(|t| (t.order.clone(), t.strokes.len())).collect()
    }

    #[test]
    fn new_pasted_and_duplicated_images_cover_earlier_ink() {
        let mut session = session();
        let original = add_image(&mut session, 500.0, 400.0);
        draw_line(&mut session, 1, 450.0, 380.0, 550.0, 420.0);
        let imported = add_image(&mut session, 500.0, 400.0);
        assert!(embed_key(&session, imported) > OrderKey::default());
        session.select_embeds(&[original]);
        assert!(session.copy_selection());
        session.paste(500.0, 400.0);
        let pasted = pinned_ids(&session, 0)[2];
        assert!(pasted > imported);
        assert!(embed_key(&session, pasted) > OrderKey::default());
        session.select_embeds(&[original]);
        session.clone_selection();
        let ids = pinned_ids(&session, 0);
        assert_eq!(ids[..3], [original, imported, pasted]);
        assert!(embed_key(&session, ids[3]) > OrderKey::default());
        session.undo();
        assert_eq!(pinned_ids(&session, 0), ids[..3]);
        session.redo();
        assert_eq!(pinned_ids(&session, 0), ids);
    }

    #[test]
    fn top_raises_embed_above_ink_and_bottom_lowers_to_lowest_or_default() {
        let mut session = session();
        draw_line(&mut session, 1, 450.0, 380.0, 550.0, 420.0);
        let a = add_image(&mut session, 500.0, 400.0);
        assert!(session.reorder_embed(a, LayerStep::Bottom));
        assert_eq!(embed_key(&session, a), OrderKey::default());
        assert_eq!(tile_keys(&session, 0), [(OrderKey::default(), 1)]);

        assert!(session.reorder_embed(a, LayerStep::Top));
        assert!(embed_key(&session, a) > OrderKey::default());
        let raised = embed_key(&session, a);
        assert!(!session.reorder_embed(a, LayerStep::Top));

        draw_line(&mut session, 2, 460.0, 390.0, 540.0, 410.0);
        assert_eq!(tile_keys(&session, 0), [(OrderKey::default(), 1), (raised.clone(), 1)]);
        assert!(session.reorder_embed(a, LayerStep::Top));
        assert!(embed_key(&session, a) > raised);
        let higher = embed_key(&session, a);

        session.undo();
        assert_eq!(embed_key(&session, a), raised);
        session.redo();
        assert_eq!(embed_key(&session, a), higher);

        assert!(session.reorder_embed(a, LayerStep::Bottom));
        assert_eq!(embed_key(&session, a), OrderKey::default());
        assert!(!session.reorder_embed(a, LayerStep::Bottom));

        session.undo();
        assert_eq!(embed_key(&session, a), higher);

        session.scene_by_id_mut(0).unwrap().embeds[0].order = k(&[0x70]);
        let b = add_image(&mut session, 500.0, 400.0);
        assert!(session.reorder_embed(b, LayerStep::Bottom));
        assert_eq!(embed_key(&session, b), k(&[0x70]));
        assert_eq!(pinned_ids(&session, 0), [b, a]);
    }

    #[test]
    fn up_and_down_take_passed_embeds_key_and_adjacent_place() {
        let mut session = session();
        let a = add_image(&mut session, 100.0, 100.0);
        let b = add_image(&mut session, 300.0, 100.0);
        let c = add_image(&mut session, 320.0, 100.0);
        draw_line(&mut session, 1, 340.0, 100.0, 360.0, 100.0);
        assert!(session.resize_pinned_embed(b, [270.0, 80.0, 45.0, 40.0], None, true));
        assert!(session.reorder_embed(c, LayerStep::Top));
        let top_key = embed_key(&session, c);
        assert!(session.resize_pinned_embed(c, [300.0, 80.0, 35.0, 40.0], None, true));

        assert!(session.reorder_embed(b, LayerStep::Up));
        assert_eq!(pinned_ids(&session, 0), [a, c, b]);
        assert_eq!(embed_key(&session, b), top_key);

        session.undo();
        assert_eq!(pinned_ids(&session, 0), [a, b, c]);
        assert_eq!(embed_key(&session, b), OrderKey::default());

        assert!(session.reorder_embed(c, LayerStep::Down));
        assert_eq!(pinned_ids(&session, 0), [a, c, b]);
        assert_eq!(embed_key(&session, c), OrderKey::default());

        session.undo();
        assert_eq!(pinned_ids(&session, 0), [a, b, c]);
        assert_eq!(embed_key(&session, c), top_key);
    }

    #[test]
    fn key_stays_through_move_resize_float_and_pin_also_across_pages() {
        let mut session = pages_session();
        let pages = session.list_pages();
        let [p0, p1] = [pages[0].page_id, pages[1].page_id];
        let a = add_image(&mut session, 500.0, 400.0);
        draw_line(&mut session, 1, 450.0, 380.0, 550.0, 420.0);
        assert!(session.reorder_embed(a, LayerStep::Top));
        let raised = embed_key(&session, a);

        session.select_embeds(&[a]);
        session.nudge_selection(15.0, -10.0);
        assert_eq!(embed_key(&session, a), raised);

        let rect = session.selected_embed_rects()[0].1;
        assert!(session.resize_pinned_embed(a, [rect[0], rect[1], rect[2] * 1.5, rect[3] * 1.5], None, true));
        assert_eq!(embed_key(&session, a), raised);

        assert!(session.float_embed(a));
        assert_eq!(embed_key(&session, a), raised);
        assert!(session.jump_to_page(1, 1));
        assert!(session.pin_embed(a, [450.0, 350.0, 80.0, 60.0], None));
        assert_eq!(session.find_embed(a).unwrap().0, Some(p1));
        assert_eq!(embed_key(&session, a), raised);

        session.undo();
        assert_eq!(embed_key(&session, a), raised);
        session.undo();
        assert_eq!(session.find_embed(a).unwrap().0, Some(p0));
        assert_eq!(embed_key(&session, a), raised);
    }

    #[test]
    fn pinning_floating_text_raises_it_over_new_ink_and_undo_restores_the_order() {
        let mut session = session();
        let id = add_text_at(&mut session, 500.0, 400.0, "Note");
        assert!(session.float_embed(id));
        let before = embed_key(&session, id);
        draw_line(&mut session, 1, 450.0, 410.0, 550.0, 410.0);
        assert!(session.pin_embed(id, [500.0, 400.0, 80.0, 40.0], None));
        let after = embed_key(&session, id);
        assert!(after > before);
        session.undo();
        assert_eq!(embed_key(&session, id), before);
        session.redo();
        assert_eq!(embed_key(&session, id), after);
    }

    #[test]
    fn text_starts_above_ink_and_edits_keep_its_layer_but_copies_rise() {
        let mut session = session();
        draw_line(&mut session, 1, 450.0, 410.0, 550.0, 410.0);
        let id = add_text_at(&mut session, 500.0, 400.0, "Note");
        assert!(embed_key(&session, id) > OrderKey::default());
        assert!(session.reorder_embed(id, LayerStep::Bottom));
        let before = embed_key(&session, id);
        assert_eq!(session.change_text(id, TextEmbed::new("Edited".into(), 0xFF11_2233, 20.0, 200.0), 80.0, 40.0), Some(true));
        assert_eq!(embed_key(&session, id), before);
        session.select_embeds(&[id]);
        assert!(session.copy_selection());
        session.clone_selection();
        session.paste(500.0, 400.0);
        let ids = pinned_ids(&session, 0);
        assert_eq!(ids.len(), 3);
        assert_eq!(ids[0], id);
        for copy in &ids[1..] {
            assert!(embed_key(&session, *copy) > OrderKey::default());
        }
    }

    #[test]
    fn images_and_text_join_the_top_even_away_from_other_embeds() {
        let mut session = session();
        let base = add_image(&mut session, 500.0, 400.0);
        draw_line(&mut session, 1, 450.0, 380.0, 550.0, 420.0);
        assert!(session.reorder_embed(base, LayerStep::Top));
        let raised = embed_key(&session, base);

        let img_on = add_image(&mut session, 500.0, 400.0);
        assert_eq!(embed_key(&session, img_on), raised);
        assert_eq!(pinned_ids(&session, 0), [base, img_on]);

        let img_off = add_image(&mut session, 100.0, 100.0);
        assert_eq!(embed_key(&session, img_off), raised);
        assert_eq!(pinned_ids(&session, 0), [base, img_on, img_off]);

        assert!(session.start_text(500.0, 400.0));
        session.keep_typed(None, TextEmbed::new("Typing".into(), 0xFF11_2233, 20.0, 200.0), 80.0, 40.0);
        let snap = session.snapshot_to_save();
        let typing_embed = snap.scene.embeds.iter().find(|e| e.content.text().is_some()).unwrap();
        assert_eq!(typing_embed.order, raised);

        let txt_on = session.add_text(TextEmbed::new("Note".into(), 0xFF11_2233, 20.0, 200.0), 80.0, 40.0).unwrap();
        assert_eq!(embed_key(&session, txt_on), raised);
        assert_eq!(pinned_ids(&session, 0), [base, img_on, img_off, txt_on]);

        let txt_off = add_text_at(&mut session, 100.0, 500.0, "Away");
        assert_eq!(embed_key(&session, txt_off), raised);
    }

    #[test]
    fn copy_and_paste_preserve_drawing_order_across_old_ink_raised_embed_and_new_ink() {
        let mut session = session();
        let under = add_image(&mut session, 280.0, 110.0);
        draw_line(&mut session, 1, 60.0, 100.0, 140.0, 120.0);
        let mid = add_image(&mut session, 120.0, 110.0);
        assert!(!session.reorder_embed(mid, LayerStep::Top));
        let mid_key = embed_key(&session, mid);
        draw_line(&mut session, 2, 110.0, 110.0, 150.0, 130.0);
        assert_eq!(embed_key(&session, under), OrderKey::default());

        session.set_tool(Tool::Select);
        session.set_select_mode(crate::SelectMode::Rectangle);
        session.pointer_down(3, 40.0, 40.0, None, 3000);
        session.pointer_move(3, 380.0, 200.0, None, 3100);
        session.pointer_up(3, 3200);
        assert_eq!(session.selection_count(), 4);
        assert!(session.copy_selection());

        assert!(matches!(session.clipboard[0], Clip::Embed { source_id, raised: true, .. } if source_id == under));
        assert!(matches!(session.clipboard[1], Clip::Ink(_)));
        assert!(matches!(session.clipboard[2], Clip::Embed { source_id, raised: true, .. } if source_id == mid));
        assert!(matches!(session.clipboard[3], Clip::Ink(_)));

        let old_tiles = session.scene_by_id(0).unwrap().tiles().len();
        session.paste(600.0, 400.0);
        let pasted_embeds: Vec<(u32, OrderKey)> = session.scene_by_id(0).unwrap().embeds.iter()
            .filter(|e| e.id != mid && e.id != under)
            .map(|e| (e.id, e.order.clone()))
            .collect();
        assert_eq!(pasted_embeds.len(), 2);
        assert!(pasted_embeds[0].1 > mid_key);
        assert!(pasted_embeds[1].1 > pasted_embeds[0].1);

        let tiles = session.scene_by_id(0).unwrap().tiles();
        assert!(tiles.len() >= old_tiles + 2);
        let pasted_old_ink_key = &tiles[old_tiles].order;
        let pasted_new_ink_key = &tiles[tiles.len() - 1].order;
        assert_eq!(pasted_old_ink_key, &pasted_embeds[0].1);
        assert_eq!(pasted_new_ink_key, &pasted_embeds[1].1);

        let undo_count = session.history.undo.len();
        session.undo();
        assert_eq!(session.scene_by_id(0).unwrap().embeds.len(), 2);
        assert_eq!(session.scene_by_id(0).unwrap().tiles().iter().map(|t| t.strokes.len()).sum::<usize>(), 2);
        session.redo();
        assert_eq!(session.history.undo.len(), undo_count);
        assert_eq!(session.scene_by_id(0).unwrap().embeds.len(), 4);

        assert!(session.float_embed(mid));
        assert!(session.copy_floating_embed(mid, false));
        assert!(matches!(session.clipboard[0], Clip::Embed { raised: true, .. }));
        let highest_before = session.scene_by_id(0).unwrap().highest_key();
        session.paste(800.0, 500.0);
        assert!(session.scene_by_id(0).unwrap().highest_key() > highest_before);
    }

    #[test]
    fn part_erase_stroke_erase_and_clone_keep_layer_order() {
        let mut session = session();
        draw_line(&mut session, 1, 100.0, 100.0, 260.0, 100.0);
        let mid = add_image(&mut session, 200.0, 100.0);
        assert!(!session.reorder_embed(mid, LayerStep::Top));
        assert!(session.resize_pinned_embed(mid, [500.0, 500.0, 64.0, 48.0], None, true));
        let mid_key = embed_key(&session, mid);
        draw_line(&mut session, 2, 100.0, 200.0, 260.0, 200.0);

        session.set_tool(Tool::ErasePart);
        session.pointer_down(3, 180.0, 90.0, None, 3000);
        session.pointer_move(3, 180.0, 110.0, None, 3100);
        session.pointer_up(3, 3200);
        assert_eq!(tile_keys(&session, 0)[0].0, OrderKey::default());
        assert_eq!(tile_keys(&session, 0)[1].0, mid_key);

        session.set_tool(Tool::Select);
        session.set_select_mode(crate::SelectMode::Rectangle);
        session.pointer_down(4, 90.0, 80.0, None, 4000);
        session.pointer_move(4, 270.0, 120.0, None, 4100);
        session.pointer_up(4, 4200);
        session.clone_selection();
        assert_eq!(embed_key(&session, mid), mid_key);
        assert!(session.scene_by_id(0).unwrap().tiles().last().unwrap().order >= mid_key);

        session.set_tool(Tool::EraseStroke);
        session.pointer_down(5, 120.0, 190.0, None, 5000);
        session.pointer_move(5, 120.0, 210.0, None, 5100);
        session.pointer_up(5, 5200);
        assert_eq!(embed_key(&session, mid), mid_key);
        assert_eq!(tile_keys(&session, 0)[1].0, mid_key);
    }

    #[test]
    fn key_at_1024_byte_limit_makes_top_and_paste_do_nothing() {
        let mut session = session();
        let a = add_image(&mut session, 200.0, 200.0);
        draw_line(&mut session, 1, 200.0, 200.0, 240.0, 220.0);
        assert!(session.reorder_embed(a, LayerStep::Top));
        let max_key = OrderKey::from_bytes(&[0xFF; MAX_ORDER_KEY_BYTES]).unwrap();
        session.scene_by_id_mut(0).unwrap().embeds[0].order = max_key.clone();
        draw_line(&mut session, 2, 200.0, 200.0, 240.0, 220.0);

        let steps = session.history.undo.len();
        assert!(!session.reorder_embed(a, LayerStep::Top));
        assert_eq!(embed_key(&session, a), max_key);
        assert_eq!(session.history.undo.len(), steps);

        session.select_embeds(&[a]);
        assert!(session.copy_selection());
        session.paste(500.0, 500.0);
        assert_eq!(session.scene_by_id(0).unwrap().embeds.len(), 1);
        assert_eq!(session.history.undo.len(), steps);
    }

    #[test]
    fn duplicate_page_keeps_layer_order() {
        let mut session = pages_session();
        let p0 = session.list_pages()[0].page_id;
        draw_line(&mut session, 1, 450.0, 380.0, 550.0, 420.0);
        let a = add_image(&mut session, 500.0, 400.0);
        assert!(!session.reorder_embed(a, LayerStep::Top));
        let raised = embed_key(&session, a);
        draw_line(&mut session, 2, 460.0, 390.0, 540.0, 410.0);

        assert!(session.duplicate_page(0));
        let copy_id = session.list_pages()[1].page_id;
        assert_eq!(tile_keys(&session, copy_id), tile_keys(&session, p0));
        assert_eq!(session.scene_by_id(copy_id).unwrap().embeds[0].order, raised);
    }

    #[test]
    fn a_full_length_pdf_steps_between_ink_and_remains_one_item_under_text() {
        use canvas_model::pdf::{PageRange, PdfLink};

        let mut s = session();
        draw_line(&mut s, 1, 400.0, 360.0, 500.0, 360.0);
        let rect = [200.0, 100.0, 540.0, 400.0];
        let link = PdfLink::Copy { file_name: "book.pdf".into() };
        let book = s.add_pdf("Book", link, vec![PageRange { first: 0, count: 500 }], rect).unwrap();
        assert!(s.pin_embed(book, rect, None));
        assert!(s.reorder_embed(book, LayerStep::Top));
        draw_line(&mut s, 2, 400.0, 620.0, 500.0, 620.0);
        let key = embed_key(&s, book);
        assert!(s.set_pdf_length(book, Some(371000.0)));
        assert_eq!(embed_key(&s, book), key);
        let note = add_text_at(&mut s, 800.0, 600.0, "Margin");
        assert!(s.resize_pinned_embed(note, [420.0, 680.0, 80.0, 40.0], None, true));
        let hit = |s: &Session| s.infinite_scene().embed_at(&s.view.camera, s.view.viewport, [450.0, 700.0]);
        assert_eq!(hit(&s), Some(note));
        assert!(s.set_text_background(note, Some(0xFFFF_FFFF)));
        let ink = |s: &Session| [360.0, 620.0].map(|y| s.ink_above_embed(450.0, y));
        assert_eq!(ink(&s), [false, true]);
        for step in [LayerStep::Up, LayerStep::Down, LayerStep::Top, LayerStep::Bottom] {
            assert!(s.reorder_embed(book, step));
            let above = matches!(step, LayerStep::Down | LayerStep::Bottom);
            assert_eq!(ink(&s), [above; 2]);
            assert_eq!(hit(&s), Some(if step == LayerStep::Top { book } else { note }));
            s.undo();
            assert_eq!(embed_key(&s, book), key);
            assert_eq!(ink(&s), [false, true]);
            assert_eq!(pinned_ids(&s, 0), [book, note]);
            assert_eq!(s.pdf_embed(book).unwrap().1[1], 371000.0);
        }
        assert!(s.set_pdf_length(book, None));
        assert_eq!(embed_key(&s, book), key);
    }

    #[test]
    fn one_step_crosses_an_entire_ink_run() {
        let mut session = session();
        let image = add_image(&mut session, 500.0, 400.0);
        for i in 1..=300 {
            draw_line(&mut session, i, 480.0, 400.0, 520.0, 400.0);
        }
        assert!(session.reorder_embed(image, LayerStep::Up));
        assert!(!session.layer_room(image).above);
        session.undo();
        assert!(!session.layer_room(image).below);
    }

    fn colors(session: &Session) -> Vec<u32> {
        session.infinite_scene().drawing_tiles().flat_map(|tile| tile.strokes.iter().map(|s| s.style.color & 255)).collect()
    }

    #[test]
    fn shape_can_cross_an_image_in_both_directions() {
        let mut session = session();
        let image = add_image(&mut session, 500.0, 400.0);
        session.set_tool(Tool::Shape);
        session.pointer_down(1, 480.0, 380.0, None, 0);
        session.pointer_move(1, 520.0, 420.0, None, 1000);
        session.pointer_up(1, 2000);
        session.clear_selection();
        session.moved_ink(vec![(0, 0)]);
        assert!(session.reorder_selection(LayerStep::Down));
        assert!(session.layer_room(image).below);
        assert_eq!(session.selection_count(), 1);
        assert!(session.reorder_selection(LayerStep::Up));
        assert!(session.layer_room(image).above);
        let count = session.history.undo.len();
        assert!(!session.reorder_selection(LayerStep::Top));
        assert_eq!(count, session.history.undo.len());
    }

    #[test]
    fn ink_skips_distant_strokes_and_splits_the_destination_tile() {
        let mut session = session();
        for (i, x) in [500.0, 100.0, 500.0, 500.0].into_iter().enumerate() {
            session.set_pen_style(i as u32, 4.0);
            draw_line(&mut session, i as u64 + 1, x, 400.0, x + 20.0, 400.0);
        }
        session.moved_ink(vec![(0, 0)]);
        assert!(session.reorder_selection(LayerStep::Up));
        assert_eq!(colors(&session), [1, 2, 0, 3]);
        assert!(session.reorder_selection(LayerStep::Bottom));
        assert_eq!(colors(&session), [0, 1, 2, 3]);
        let scene = session.infinite_scene();
        let cam = session.page_camera_for_id(0).unwrap();
        let polygon = [[0.0, 0.0], [W, 0.0], [W, H], [0.0, H]];
        let hits = scene.select(&cam, [W, H], &polygon);
        assert_eq!(hits.len(), 4);
        assert_eq!(hits.first(), session.layer_selection().strokes().first());
        assert_eq!(scene.pick_at(&cam, [W, H], [510.0, 400.0], 4.0), hits.last().copied());
        session.undo();
        assert_eq!(colors(&session), [1, 2, 0, 3]);
        session.redo();
        assert_eq!(colors(&session), [0, 1, 2, 3]);
    }

    #[test]
    fn mixed_block_keeps_the_image_between_its_strokes_and_undoes_once() {
        let mut session = session();
        session.set_pen_style(1, 3.0);
        draw_line(&mut session, 1, 480.0, 400.0, 520.0, 400.0);
        let image = add_image(&mut session, 500.0, 400.0);
        assert!(!session.reorder_embed(image, LayerStep::Top));
        for n in 2..=3 {
            session.set_pen_style(n, 3.0);
            draw_line(&mut session, n as u64, 480.0, 400.0, 520.0, 400.0);
        }
        session.select_embeds(&[image]);
        session.moved_ink(vec![(0, 0), (1, 0)]);
        assert!(session.reorder_selection(LayerStep::Top));
        assert_eq!(session.selection_count(), 3);
        assert_eq!(colors(&session), [3, 1, 2]);
        let key = embed_key(&session, image);
        let tiles = session.infinite_scene().tiles();
        assert!(tiles[2].order < key && tiles[3].order > key);
        session.undo();
        assert_eq!(colors(&session), [1, 2, 3]);
        assert_eq!(embed_key(&session, image), session.infinite_scene().tiles()[1].order);
    }

    #[test]
    fn undo_past_a_first_ink_step_puts_a_raised_image_back_over_all_ink() {
        let mut session = session();
        draw_line(&mut session, 1, 480.0, 400.0, 520.0, 400.0);
        session.infinite_scene_mut().start_fresh_tile();
        draw_line(&mut session, 2, 480.0, 400.0, 520.0, 400.0);
        let image = add_image(&mut session, 500.0, 400.0);
        assert!(!session.reorder_embed(image, LayerStep::Top));
        assert!(session.reorder_embed(image, LayerStep::Bottom));
        session.clear_selection();
        session.moved_ink(vec![(0, 0)]);
        assert!(session.reorder_selection(LayerStep::Up));
        session.undo();
        session.undo();
        assert!(!session.layer_room(image).above);
    }
}
