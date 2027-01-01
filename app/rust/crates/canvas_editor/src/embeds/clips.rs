use std::collections::HashMap;
use std::sync::Arc;

use canvas_model::coords::Camera;
use canvas_model::embed::{Embed, EmbedContent, EmbedKind, EmbedPlace, FloatingState, TextEmbed, TypedPageEmbed};
use canvas_model::mind_map::{MapContent, MindMap};
use canvas_model::order::OrderKey;
use canvas_model::pdf::PdfEmbed;
use canvas_model::scene::ScreenInstance;

use super::images::IntakeItem;
use crate::history::EmbedChange;
use crate::session::Session;

pub(crate) const CLONE_SHIFT_PX: f64 = 24.0;

pub enum Clip {
    Ink(ScreenInstance),
    FloatingWeb { name: String, address: Arc<str>, size: [f64; 2] },
    Embed { source_id: u32, name: String, rect: [f64; 4], window: f64, content: ClipContent, raised: bool },
}

pub enum ClipContent {
    Image(Option<IntakeItem>),
    Pdf(Arc<PdfEmbed>),
    Web { address: Arc<str>, picture: Option<IntakeItem> },
    Text(Arc<TextEmbed>),
    Visual { versions: Arc<[Arc<str>]>, shown: u8, picture: Option<IntakeItem> },
    Sound { key: u64, samples: u64 },
    MindMap { map: Arc<MindMap>, images: Vec<(u32, IntakeItem)> },
    Page { text: String, images: Vec<(u32, Option<IntakeItem>)>, paper_mm: Option<[f64; 2]> },
}

impl ClipContent {
    fn kind(&self) -> EmbedKind {
        match self {
            Self::Image(_) => EmbedKind::Image,
            Self::Pdf(_) => EmbedKind::Pdf,
            Self::Web { .. } => EmbedKind::Web,
            Self::Visual { .. } => EmbedKind::Visual,
            Self::Text(_) => EmbedKind::Text,
            Self::Sound { .. } => EmbedKind::Sound,
            Self::Page { .. } => EmbedKind::Page,
            Self::MindMap { .. } => EmbedKind::MindMap,
        }
    }
}

pub(crate) fn remap_asset_refs(text: &str, map: &HashMap<u32, u32>) -> String {
    if map.is_empty() || !text.contains("asset:") {
        return text.to_owned();
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find("asset:") {
        let prefix = &rest[..at + 6];
        let after = &rest[at + 6..];
        let digits = after.bytes().take_while(u8::is_ascii_digit).count();
        out.push_str(prefix);
        if digits > 0 {
            let num = &after[..digits];
            if let Ok(old) = num.parse::<u32>() {
                if let Some(&new) = map.get(&old) {
                    out.push_str(&new.to_string());
                } else {
                    out.push_str(num);
                }
            } else {
                out.push_str(num);
            }
            rest = &after[digits..];
        } else {
            rest = after;
        }
    }
    out.push_str(rest);
    out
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
        let clip = if let EmbedContent::Web { address, picture: None } = &embed.content {
            Clip::FloatingWeb { name: embed.name.clone(), address: Arc::clone(address), size: [width, height] }
        } else {
            let Some(clip) = self.embed_clip(embed, [0.0, 0.0, width, height], raised) else { return false; };
            clip
        };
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
        let picture_any = |asset_id: u32| self.document.assets.iter().find(|a| a.id == asset_id).map(|a| IntakeItem {
            bytes: a.bytes.clone(), mime: a.mime, width_px: a.width_px, height_px: a.height_px,
            name: embed.name.clone(), sha256: a.sha256,
        });
        let content = match &embed.content {
            EmbedContent::Image { asset_id } => ClipContent::Image(picture(*asset_id)),
            EmbedContent::Pdf(pdf) => ClipContent::Pdf(Arc::clone(pdf)),
            EmbedContent::Text(text) => ClipContent::Text(Arc::clone(text)),
            EmbedContent::Sound { key, samples } => ClipContent::Sound { key: *key, samples: *samples },
            EmbedContent::MindMap(map) => ClipContent::MindMap {
                map: map.clone(),
                images: map.asset_ids().into_iter().map(|id| Some((id, picture(id)?))).collect::<Option<_>>()?,
            },
            EmbedContent::Page(page) => ClipContent::Page {
                text: page.text.clone(),
                images: page.images.iter().map(|&id| (id, picture_any(id))).collect(),
                paper_mm: page.paper_mm,
            },
            EmbedContent::Web { address, picture: Some(shown) } => ClipContent::Web { address: Arc::clone(address), picture: picture(*shown) },
            EmbedContent::Visual { versions, shown, picture: asset } => ClipContent::Visual {
                versions: versions.clone(), shown: *shown, picture: asset.and_then(picture),
            },
            EmbedContent::Web { picture: None, .. } => return None,
        };
        let (EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. }) = embed.place;
        let raised = raised || matches!(content, ClipContent::Image(_) | ClipContent::Text(_) | ClipContent::Sound { .. }
            | ClipContent::Page { .. } | ClipContent::MindMap { .. });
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
            let place = EmbedPlace::Pinned { origin, size, window: *window };
            if let ClipContent::MindMap { map, images } = content {
                if !EmbedContent::MindMap(map.clone()).fits(&place)
                    || !images.iter().map(|(id, _)| *id).eq(map.asset_ids())
                    || images.iter().any(|(_, item)| !super::web::valid_picture(item) || canvas_model::asset::sha256(&item.bytes) != item.sha256)
                {
                    return None;
                }
            }
            places.push(PlacedClip { name, place, content });
        }
        if !places.is_empty() {
            if !self.can_add_embeds(places.iter().map(|clip| clip.content.kind())) { return None; }
            let incoming = places.iter()
                .flat_map(|clip| match clip.content {
                    ClipContent::Image(asset) | ClipContent::Visual { picture: asset, .. } | ClipContent::Web { picture: asset, .. } =>
                        asset.as_ref().into_iter().collect::<Vec<_>>(),
                    ClipContent::MindMap { images, .. } => images.iter().map(|(_, asset)| asset).collect(),
                    ClipContent::Page { images, .. } => images.iter().filter_map(|(_, asset)| asset.as_ref()).collect(),
                    ClipContent::Pdf(_) | ClipContent::Text(_) | ClipContent::Sound { .. } => Vec::new(),
                });
            if !self.images_fit(incoming) { return None; }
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
            ClipContent::Sound { key, samples } => EmbedContent::Sound { key: *key, samples: *samples },
            ClipContent::MindMap { map, images } => {
                let ids: HashMap<_, _> = images.iter().map(|(old, item)| (*old, self.clip_asset(Some(item)))).collect();
                let mut copy = map.clone();
                if ids.iter().any(|(old, new)| old != new) {
                    for topic in &mut Arc::make_mut(&mut copy).topics {
                        for item in &mut Arc::make_mut(topic).items {
                            if let MapContent::Photo { asset_id, .. } = &mut item.content {
                                *asset_id = ids[asset_id];
                            }
                        }
                    }
                }
                EmbedContent::MindMap(copy)
            }
            ClipContent::Page { text, images, paper_mm } => {
                let mut map = HashMap::new();
                let mut new_images = Vec::with_capacity(images.len());
                for (old_id, item) in images {
                    let new_id = self.clip_asset(item.as_ref());
                    if new_id != *old_id {
                        map.insert(*old_id, new_id);
                    }
                    if !new_images.contains(&new_id) {
                        new_images.push(new_id);
                    }
                }
                EmbedContent::Page(Arc::new(TypedPageEmbed::new(remap_asset_refs(text, &map), new_images, *paper_mm)))
            }
        };
        let id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let embed = Embed { id, name: name.to_string(), place, content, order, damaged };
        let index = self.scene_by_id_mut(page_id).unwrap().place_embed(embed.clone());
        EmbedChange::Added(Some(page_id), index, embed)
    }
}
