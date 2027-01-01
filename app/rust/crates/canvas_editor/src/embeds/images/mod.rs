pub mod intake;
mod references;

pub(crate) use references::References;

use std::collections::HashSet;
use std::sync::Arc;

use canvas_model::asset::{validate_image_params, ImageAsset, ImageMime, MAX_IMAGE_ASSETS};
use canvas_model::coords::{cell_scale, CanvasPos};
use canvas_model::document::Space;
use canvas_model::embed::{
    embed_name, image_page_width, Embed, EmbedContent, EmbedPlace, MAX_EMBEDS, MAX_EMBED_BYTES, MAX_IMAGES_PER_ADD,
};
use canvas_model::paper::PX_PER_MM;

use super::embed_lists;
use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;
use intake::{AddBudget, SkipReason};

const MAX_STORED_IMAGES: usize = MAX_IMAGE_ASSETS + MAX_EMBEDS;

pub enum AddAt {
    Center,
    Point(f64, f64),
}

#[derive(Clone)]
pub struct AddTicket {
    canvas_generation: u64,
    pub target_page_id: Option<u64>,
    anchor: CanvasPos,
    view_level: i64,
    zoom: f64,
    viewport: [f64; 2],
    pub budget: AddBudget,
}

#[derive(Clone)]
pub struct IntakeItem {
    pub bytes: Arc<[u8]>,
    pub mime: ImageMime,
    pub width_px: u32,
    pub height_px: u32,
    pub name: String,
    pub sha256: [u8; 32],
}

impl From<intake::Image> for IntakeItem {
    fn from(image: intake::Image) -> Self {
        let intake::Image { bytes, mime, width_px, height_px, name, sha256 } = image;
        Self { bytes, mime, width_px, height_px, name, sha256 }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum AddStatus { Added, Stale, Busy, Failed }

pub struct AddOutcome {
    pub status: AddStatus,
    pub added: Vec<u32>,
    pub skipped: Vec<(SkipReason, u32)>,
}

impl AddOutcome {
    fn empty(status: AddStatus) -> Self {
        Self { status, added: vec![], skipped: vec![] }
    }
}

pub(crate) fn embed_asset_ids<'a>(embeds: impl IntoIterator<Item = &'a Embed>) -> HashSet<u32> {
    embeds.into_iter().flat_map(|e| e.content.asset_ids()).collect()
}

#[derive(Default)]
struct IntakeBudget {
    stored: HashSet<[u8; 32]>,
    embedded: HashSet<[u8; 32]>,
    slots: usize,
    bytes: usize,
}

impl IntakeBudget {
    fn remaining(assets: &[ImageAsset], images: &HashSet<u32>, paper: &HashSet<u32>) -> Result<Self, String> {
        let mut budget = IntakeBudget {
            stored: HashSet::new(), embedded: HashSet::new(), slots: MAX_STORED_IMAGES, bytes: MAX_EMBED_BYTES,
        };
        for asset in assets {
            let embedded = images.contains(&asset.id);
            if embedded {
                budget.bytes = budget.bytes.checked_sub(asset.bytes.len()).ok_or("Total image size in this canvas is too large")?;
                budget.embedded.insert(asset.sha256);
            }
            if embedded || paper.contains(&asset.id) {
                budget.slots = budget.slots.checked_sub(1).ok_or("Too many images in this canvas")?;
                budget.stored.insert(asset.sha256);
            }
        }
        Ok(budget)
    }

    fn accept(&mut self, item: &IntakeItem) -> Result<(), SkipReason> {
        if self.embedded.contains(&item.sha256) { return Ok(()); }
        if !self.stored.contains(&item.sha256) && self.slots == 0 { return Err(SkipReason::EmbedLimit); }
        if item.bytes.len() > self.bytes { return Err(SkipReason::ByteLimit); }
        if self.stored.insert(item.sha256) { self.slots -= 1; }
        self.embedded.insert(item.sha256);
        self.bytes -= item.bytes.len();
        Ok(())
    }
}

impl Session {
    pub(super) fn with_staged_images<T>(&mut self, apply: impl FnOnce(&mut Self) -> Option<T>) -> Option<T> {
        let assets = self.document.assets.len();
        let next = self.next_asset_id;
        let result = apply(self);
        if result.is_none() {
            self.document.assets.truncate(assets);
            self.next_asset_id = next;
        }
        result
    }

    pub fn add_budget(&self) -> AddBudget {
        let budget = self.intake_budget();
        AddBudget {
            embeds_left: (MAX_EMBEDS - self.embed_count().others) as u32,
            bytes_left: budget.bytes as u32,
            hashes: budget.embedded.into_iter().map(|hash| hash.to_vec()).collect(),
        }
    }

    pub(crate) fn embed_image_ids(&self) -> HashSet<u32> {
        embed_asset_ids(embed_lists(&self.document.space, &self.document.floating_embeds).flat_map(|(_, list)| list))
    }

    fn intake_budget(&self) -> IntakeBudget {
        let images = self.embed_image_ids();
        let paper = crate::session::paper_asset_ids(&self.document.space);
        IntakeBudget::remaining(&self.document.assets, &images, &paper).unwrap_or_default()
    }

    pub(super) fn images_fit<'a>(&self, mut incoming: impl Iterator<Item = &'a IntakeItem>) -> bool {
        let mut budget = self.intake_budget();
        incoming.all(|item| budget.accept(item).is_ok())
    }

    pub fn begin_add_images(&self, at: AddAt) -> AddTicket {
        let [w, h] = self.view.viewport;
        let point = match at {
            AddAt::Point(x, y) if x.is_finite() && y.is_finite() => [x, y],
            _ => [w / 2.0, h / 2.0],
        };
        let target_page_id = self.nearest_page(point);
        let camera = target_page_id.and_then(|id| self.page_camera_for_id(id)).unwrap_or_else(|| self.view.camera.clone());
        AddTicket {
            canvas_generation: self.canvas_generation,
            target_page_id,
            anchor: camera.screen_to_canvas(point[0], point[1], w, h).at_level(camera.view_level),
            view_level: camera.view_level,
            zoom: camera.zoom,
            viewport: self.view.viewport,
            budget: self.add_budget(),
        }
    }

    pub fn add_images(&mut self, ticket: &AddTicket, items: &[IntakeItem]) -> AddOutcome {
        if ticket.canvas_generation != self.canvas_generation { return AddOutcome::empty(AddStatus::Stale); }
        if !self.idle() { return AddOutcome::empty(AddStatus::Busy); }
        if !canvas_model::embed::valid_size(ticket.viewport) || items.len() > MAX_IMAGES_PER_ADD
            || items.iter().any(|i| validate_image_params(&i.bytes, i.width_px, i.height_px, i.mime).is_err())
        {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let mut area = ticket.viewport.map(|v| v * 0.6);
        let mut page_size = None;
        let pid = if let Some(id) = ticket.target_page_id {
            let Some((idx, _)) = self.page_rect_by_id(id).or_else(|| {
                self.page_rect_by_id(self.nearest_page(self.view.viewport.map(|v| v / 2.0))?)
            }) else { return AddOutcome::empty(AddStatus::Failed); };
            let Space::Pages { pages, .. } = &self.document.space else { return AddOutcome::empty(AddStatus::Failed); };
            let page = &pages[idx];
            let scale = cell_scale(0, ticket.view_level, ticket.zoom);
            let size = [page.width_mm, page.height_mm].map(|mm| mm * PX_PER_MM * scale);
            area = [area[0].min(size[0]), area[1].min(size[1])];
            page_size = Some(size);
            page.id
        } else { 0 };

        if !canvas_model::embed::valid_size(area) || !ticket.zoom.is_finite() || ticket.zoom <= 0.0 {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let mut budget = self.intake_budget();
        let mut embeds_left = MAX_EMBEDS - self.embed_count().others;
        let mut accepted = Vec::new();
        let mut outcome = AddOutcome::empty(AddStatus::Added);
        let (mut over_count, mut over_bytes) = (0, 0);
        let mut width = 0.0_f64;
        let mut height = 0.0_f64;
        for item in items {
            if embeds_left == 0 {
                over_count += 1;
                continue;
            }
            if let Err(reason) = budget.accept(item) {
                if reason == SkipReason::ByteLimit { over_bytes += 1; } else { over_count += 1; }
                continue;
            }
            embeds_left -= 1;
            let w = f64::from(item.width_px);
            let h = f64::from(item.height_px);
            let scale = (48.0 / w.max(h)).max(1.0);
            width += w * scale;
            height = height.max(h * scale);
            accepted.push((item, w * scale, h * scale));
        }
        if over_count > 0 { outcome.skipped.push((SkipReason::EmbedLimit, over_count)); }
        if over_bytes > 0 { outcome.skipped.push((SkipReason::ByteLimit, over_bytes)); }
        if accepted.is_empty() { return outcome; }
        if self.next_embed_id + accepted.len() as u64 > u64::from(u32::MAX) + 1 {
            return AddOutcome::empty(AddStatus::Failed);
        }
        let scale = (area[0] / width).min(area[1] / height).min(1.0);
        let half = [width * scale / 2.0, height * scale / 2.0];
        let mut center = ticket.anchor.clone();
        if let Some(size) = page_size {
            let pos = center.relative_to(&CanvasPos::default(), ticket.view_level, ticket.zoom);
            let delta = std::array::from_fn(|i| {
                (pos[i].max(half[i]).min(size[i] - half[i]) - pos[i]) / ticket.zoom
            });
            center = center.shifted(delta);
        }
        let Some(order) = self.scene_by_id(pid).unwrap().order_on_top() else { return AddOutcome::empty(AddStatus::Failed); };
        let mut x = -half[0];
        let mut changes = vec![];
        for (item, w, h) in accepted {
            let asset_id = self.register_asset_internal(item, false).expect("validated embed image");
            let id = self.next_embed_id as u32;
            self.next_embed_id += 1;
            let size = [w * scale / ticket.zoom, h * scale / ticket.zoom];
            let origin = center.shifted([x / ticket.zoom, -size[1] / 2.0]);
            x += w * scale;
            let place = EmbedPlace::Pinned { origin, size, window: image_page_width(w * scale) };
            let scene = self.scene_by_id_mut(pid).unwrap();
            let embed = Embed {
                id, name: embed_name("Image", &item.name, id), content: EmbedContent::Image { asset_id },
                place, order: order.clone(), damaged: false,
            };
            let index = scene.place_embed(embed.clone());
            changes.push(EmbedChange::Added(Some(pid), index, embed));
            outcome.added.push(id);
        }
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: changes });
        outcome
    }
}
