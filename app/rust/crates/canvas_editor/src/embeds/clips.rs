use std::collections::HashSet;

use canvas_model::coords::Camera;
use canvas_model::embed::{Embed, EmbedContent, EmbedPlace, FloatingState};
use canvas_model::scene::ScreenInstance;

use super::images::IntakeItem;
use crate::history::EmbedChange;
use crate::session::Session;

pub(crate) const CLONE_SHIFT_PX: f64 = 24.0;

pub enum Clip {
    Ink(ScreenInstance),
    Embed { source_id: u32, name: String, rect: [f64; 4], asset: Option<IntakeItem> },
}

pub(crate) struct PlacedClip<'a> {
    name: &'a str,
    place: EmbedPlace,
    asset: Option<&'a IntakeItem>,
}

impl Session {
    pub fn copy_floating_embed(&mut self, id: u32, cut: bool) -> bool {
        if !self.embeds_idle() {
            return false;
        }
        let Some(embed) = self.document.floating_embeds.iter().find(|embed| embed.id == id) else {
            return false;
        };
        let EmbedPlace::Floating { rect: [_, _, width, height], state: FloatingState::Open } = embed.place else {
            return false;
        };
        let clip = self.embed_clip(embed, [0.0, 0.0, width, height]);
        if cut && !self.delete_embed(id) {
            return false;
        }
        self.clipboard = vec![clip];
        true
    }

    pub(crate) fn embed_clip(&self, embed: &Embed, rect: [f64; 4]) -> Clip {
        let EmbedContent::Image { asset_id } = embed.content;
        let asset = self.document.assets.iter().find(|a| a.id == asset_id && !embed.damaged).map(|a| IntakeItem {
            bytes: a.bytes.clone(), mime: a.mime, width_px: a.width_px, height_px: a.height_px,
            name: embed.name.clone(), sha256: a.sha256,
        });
        Clip::Embed { source_id: embed.id, name: embed.name.clone(), rect, asset }
    }

    pub(crate) fn place_embed_clips<'a>(&self, clips: &'a [Clip], at: [f64; 2], cam: &Camera) -> Option<Vec<PlacedClip<'a>>> {
        let [w, h] = self.view.viewport;
        let mut places = Vec::new();
        for clip in clips {
            let Clip::Embed { name, rect: [x, y, width, height], asset, .. } = clip else { continue; };
            let point = [at[0] + x, at[1] + y];
            let size = [width / cam.zoom, height / cam.zoom];
            if !point.iter().all(|v| v.is_finite()) || !canvas_model::embed::valid_size(size) { return None; }
            let origin = cam.screen_to_canvas(point[0], point[1], w, h).at_level(cam.view_level);
            places.push(PlacedClip { name, place: EmbedPlace::Pinned { origin, size }, asset: asset.as_ref() });
        }
        if !places.is_empty() {
            if !self.can_add_embed_copies(places.len()) { return None; }
            let budget = self.add_budget();
            let mut hashes: HashSet<_> = budget.hashes.into_iter().collect();
            let bytes: usize = places.iter().filter_map(|clip| clip.asset)
                .filter(|a| hashes.insert(a.sha256.to_vec())).map(|a| a.bytes.len()).sum();
            if bytes > budget.bytes_left as usize { return None; }
        }
        Some(places)
    }

    pub(crate) fn add_embed_clips(&mut self, page_id: u64, places: Vec<PlacedClip>) -> Vec<EmbedChange> {
        let mut added = Vec::new();
        for PlacedClip { name, place, asset } in places {
            let asset_id = if let Some(asset) = asset {
                self.register_asset_internal(asset, false).expect("validated clipboard image")
            } else {
                let id = self.allocate_asset_id();
                self.missing_asset_ids.insert(id);
                id
            };
            let id = self.next_embed_id as u32;
            self.next_embed_id += 1;
            let embed = Embed {
                id, name: name.to_string(), place, content: EmbedContent::Image { asset_id }, damaged: asset.is_none(),
            };
            let list = self.embed_list_mut(Some(page_id));
            added.push(EmbedChange::Added(Some(page_id), list.len(), embed.clone()));
            list.push(embed);
        }
        added
    }
}
