mod clips;
pub mod images;
mod pdf;
mod placing;
mod text;
mod web;

use canvas_model::document::Space;
use canvas_model::embed::{embed_name, valid_size, Embed, EmbedContent, EmbedCount, EmbedKind, EmbedPlace, FloatingState, TextEmbed};

use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;
pub(crate) use clips::CLONE_SHIFT_PX;
pub use clips::{Clip, ClipContent};
pub use pdf::MarkChange;
pub use placing::LayerStep;
pub(crate) use web::{pins_as_picture, swap_picture};

#[derive(Default)]
pub struct EmbedState {
    drag: Option<(u32, EmbedPlace)>,
    text_at: Option<(u64, EmbedPlace)>,
    typed: Option<(Option<u32>, TextEmbed, [f64; 2])>,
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
                    EmbedPlace::Pinned { .. } => None,
                };
                let (layer_index, layer_count) = if open(e) { above += 1; (above - 1, count) } else { (0, 1) };
                items.push(EmbedListItem {
                    id: e.id, name: e.name.clone(), floating: state.is_some(),
                    page_index: page.filter(|_| matches!(self.document.space, Space::Pages { .. })),
                    state, asset_id: e.content.asset_id().unwrap_or(0), kind: e.content.kind(), damaged: e.damaged, layer_index, layer_count,
                });
            }
        }
        items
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
            place: EmbedPlace::Floating { rect, window: rect[2], state: FloatingState::Open }, damaged: false,
        };
        let floating = &mut self.document.floating_embeds;
        let added = EmbedChange::Added(None, floating.len(), embed.clone());
        floating.push(embed);
        self.record_edit(vec![], vec![added]);
        id
    }

    pub fn clone_embed(&mut self, id: u32) -> Option<u32> {
        if !self.embeds_idle() || !self.can_add_embeds([EmbedKind::Web]) { return None; }
        let (None, index) = self.find_embed(id)? else { return None; };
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
        self.deselect_embed(id);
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
