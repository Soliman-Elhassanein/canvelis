use std::collections::HashSet;
use std::sync::Arc;

use canvas_model::coords::Camera;
use canvas_model::embed::{Embed, EmbedContent, EmbedKind, EmbedPlace, FloatingState, TextEmbed};
use canvas_model::order::OrderKey;
use canvas_model::pdf::PdfEmbed;
use canvas_model::scene::ScreenInstance;

use super::images::IntakeItem;
use crate::history::EmbedChange;
use crate::session::Session;

pub(crate) const CLONE_SHIFT_PX: f64 = 24.0;

pub enum Clip {
    Ink(ScreenInstance),
    Embed { source_id: u32, name: String, rect: [f64; 4], window: f64, content: ClipContent, raised: bool },
}

pub enum ClipContent {
    Image(Option<IntakeItem>),
    Pdf(Arc<PdfEmbed>),
    Web { address: Arc<str>, picture: Option<IntakeItem> },
    Text(Arc<TextEmbed>),
    Visual { versions: Arc<[Arc<str>]>, shown: u8, picture: Option<IntakeItem> },
}

impl ClipContent {
    fn kind(&self) -> EmbedKind {
        match self {
            Self::Image(_) => EmbedKind::Image,
            Self::Pdf(_) => EmbedKind::Pdf,
            Self::Web { .. } => EmbedKind::Web,
            Self::Visual { .. } => EmbedKind::Visual,
            Self::Text(_) => EmbedKind::Text,
        }
    }
}

pub(crate) struct PlacedClip<'a> {
    name: &'a str,
    pub(crate) place: EmbedPlace,
    content: &'a ClipContent,
}

impl Session {
    pub fn copy_floating_embed(&mut self, id: u32, cut: bool) -> bool {
        if !self.embeds_idle() {
            return false;
        }
        let Some(embed) = self.document.floating_embeds.iter().find(|embed| embed.id == id) else {
            return false;
        };
        let EmbedPlace::Floating { rect: [_, _, width, height], state: FloatingState::Open, .. } = embed.place else {
            return false;
        };
        let raised = embed.order > OrderKey::default();
        let Some(clip) = self.embed_clip(embed, [0.0, 0.0, width, height], raised) else { return false; };
        if cut && !self.delete_embed(id) {
            return false;
        }
        self.clipboard = vec![clip];
        true
    }

    pub(crate) fn embed_clip(&self, embed: &Embed, rect: [f64; 4], raised: bool) -> Option<Clip> {
        let picture = |asset_id: u32| self.document.assets.iter().find(|a| a.id == asset_id && !embed.damaged).map(|a| IntakeItem {
            bytes: a.bytes.clone(), mime: a.mime, width_px: a.width_px, height_px: a.height_px,
            name: embed.name.clone(), sha256: a.sha256,
        });
        let content = match &embed.content {
            EmbedContent::Image { asset_id } => ClipContent::Image(picture(*asset_id)),
            EmbedContent::Pdf(pdf) => ClipContent::Pdf(Arc::clone(pdf)),
            EmbedContent::Text(text) => ClipContent::Text(Arc::clone(text)),
            EmbedContent::Web { address, picture: Some(shown) } => ClipContent::Web { address: Arc::clone(address), picture: picture(*shown) },
            EmbedContent::Visual { versions, shown, picture: asset } => ClipContent::Visual {
                versions: versions.clone(), shown: *shown, picture: asset.and_then(picture),
            },
            EmbedContent::Web { picture: None, .. } => return None,
        };
        let (EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. }) = embed.place;
        let raised = raised || matches!(content, ClipContent::Image(_) | ClipContent::Text(_));
        Some(Clip::Embed { source_id: embed.id, name: embed.name.clone(), rect, window, content, raised })
    }

    pub(crate) fn place_embed_clips<'a>(&self, clips: &'a [Clip], at: [f64; 2], cam: &Camera) -> Option<Vec<PlacedClip<'a>>> {
        let [w, h] = self.view.viewport;
        let mut places = Vec::new();
        for clip in clips {
            let Clip::Embed { name, rect: [x, y, width, height], window, content, .. } = clip else { continue; };
            if matches!(content, ClipContent::Pdf(pdf) if pdf.window_size.is_some())
                && matches!(self.document.space, canvas_model::document::Space::Pages { .. }) { return None; }
            let point = [at[0] + x, at[1] + y];
            let size = [width / cam.zoom, height / cam.zoom];
            if !point.iter().all(|v| v.is_finite()) || !canvas_model::embed::valid_size(size) { return None; }
            let origin = cam.screen_to_canvas(point[0], point[1], w, h).at_level(cam.view_level);
            places.push(PlacedClip { name, place: EmbedPlace::Pinned { origin, size, window: *window }, content });
        }
        if !places.is_empty() {
            if !self.can_add_embeds(places.iter().map(|clip| clip.content.kind())) { return None; }
            let budget = self.add_budget();
            let mut hashes: HashSet<_> = budget.hashes.into_iter().collect();
            let bytes: usize = places.iter()
                .filter_map(|clip| match clip.content {
                    ClipContent::Image(asset) | ClipContent::Visual { picture: asset, .. } | ClipContent::Web { picture: asset, .. } => asset.as_ref(),
                    ClipContent::Pdf(_) | ClipContent::Text(_) => None,
                })
                .filter(|a| hashes.insert(a.sha256.to_vec())).map(|a| a.bytes.len()).sum();
            if bytes > budget.bytes_left as usize { return None; }
        }
        Some(places)
    }

    fn clip_asset(&mut self, picture: Option<&IntakeItem>) -> u32 {
        if let Some(picture) = picture {
            return self.register_asset_internal(picture, false).expect("validated clipboard image");
        }
        let asset_id = self.allocate_asset_id();
        self.missing_asset_ids.insert(asset_id);
        asset_id
    }

    pub(crate) fn add_embed_clip(&mut self, page_id: u64, PlacedClip { name, place, content }: PlacedClip, order: OrderKey) -> EmbedChange {
        let damaged = matches!(content, ClipContent::Image(None) | ClipContent::Web { picture: None, .. });
        let content = match content {
            ClipContent::Image(picture) => EmbedContent::Image { asset_id: self.clip_asset(picture.as_ref()) },
            ClipContent::Web { address, picture } => EmbedContent::Web {
                address: Arc::clone(address),
                picture: Some(self.clip_asset(picture.as_ref())),
            },
            ClipContent::Visual { versions, shown, picture } => EmbedContent::Visual {
                versions: versions.clone(), shown: *shown, picture: picture.as_ref().map(|item| self.clip_asset(Some(item))),
            },
            ClipContent::Pdf(pdf) => EmbedContent::Pdf(Arc::clone(pdf)),
            ClipContent::Text(text) => EmbedContent::Text(Arc::clone(text)),
        };
        let id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let embed = Embed { id, name: name.to_string(), place, content, order, damaged };
        let index = self.scene_by_id_mut(page_id).unwrap().place_embed(embed.clone());
        EmbedChange::Added(Some(page_id), index, embed)
    }
}
