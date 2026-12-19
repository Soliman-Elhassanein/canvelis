use std::collections::{BTreeMap, HashMap, HashSet};

use canvas_model::coords::{cell_scale, Camera, CanvasPos};
use canvas_model::document::DocumentSnapshot;
use canvas_model::exact::ExactView;
use canvas_model::paper::{page_camera_for, page_rects, SpaceKind, PX_PER_MM};
use canvas_model::scene::{large_enough, Scene, TileData, TileRevision};

use crate::{
    Floating, FrameInput, PlacedStroke, Placement, PlannedTile, RenderPlan, ScenePlan, TileJob, TileProducer, Transform,
};

const MAGNIFIED: f64 = 1024.0;
/// Tile meshes are centered on their ink, so a tile whose ink reaches at most this far from its
/// center on screen keeps every vertex within 2^-24 of it: f32 places it within 1/256 px.
const F32_SAFE_PX: f64 = 65_536.0;

const REUSE_MARGIN: f64 = 0.5;
/// A page whose rectangle comes this close to the screen is planned.
const PAGE_MARGIN_PX: f64 = 48.0;

fn within_budget(kept: usize, needed: usize) -> bool {
    kept <= 4 * needed + 64
}

fn holds(kept: &[usize], needed: &[usize]) -> bool {
    let mut kept = kept.iter();
    needed.iter().all(|want| kept.any(|have| have == want))
}

/// What the renderer last got for each tile of one scene.
#[derive(Default)]
pub struct TileCache {
    tiles: Vec<CachedTile>,
    /// Tiles whose content is not built while another source draws them; they stay uncached, so
    /// the first frame after leaving this set sends their content.
    deferred: HashSet<u64>,
    /// The newest revision when `deferred` was set: a tile changed after it is drawn again.
    deferred_at: TileRevision,
}

#[derive(Default)]
struct CachedTile {
    revision: TileRevision,
    visible: Vec<usize>,
    /// The scale the cached content was built at.
    scale: f64,
    cached: bool,
}

impl CachedTile {
    /// The renderer no longer holds this tile's content, so nothing about it is kept.
    fn release(&mut self) {
        self.cached = false;
        self.visible = Vec::new();
    }
}

impl TileCache {
    fn defer(&mut self, tiles: impl IntoIterator<Item = u64>) {
        self.deferred = tiles.into_iter().collect();
        self.deferred_at = TileRevision::latest();
    }

    fn invalidate(&mut self) {
        self.tiles.iter_mut().for_each(CachedTile::release);
    }

    /// The scene left the plan and the renderer dropped all it got for it; deferral still holds.
    fn drop_tiles(&mut self) {
        self.tiles = Vec::new();
    }

    fn sent(&self, id: usize, tile: &TileData) -> Option<&CachedTile> {
        self.tiles.get(id).filter(|entry| entry.cached && entry.revision == tile.revision)
    }
}

/// Strokes a frame leaves out because a drag draws them elsewhere: one flag per stroke, by tile.
struct Hidden(BTreeMap<usize, Vec<bool>>);

static NOTHING_HIDDEN: Hidden = Hidden(BTreeMap::new());

impl Hidden {
    fn new(strokes: &[(usize, usize)]) -> Self {
        let mut tiles: BTreeMap<usize, Vec<bool>> = BTreeMap::new();
        for &(tile, index) in strokes {
            let flags = tiles.entry(tile).or_default();
            if flags.len() <= index {
                flags.resize(index + 1, false);
            }
            flags[index] = true;
        }
        Self(tiles)
    }

    fn of(&self, tile: usize) -> &[bool] {
        self.0.get(&tile).map_or(&[], Vec::as_slice)
    }
}

/// The selection drag the scheduler has seen: its id, the dragged strokes plans leave out, and
/// what floats in their place until a frame takes it.
struct Lift<C> {
    id: u64,
    hidden: Hidden,
    floating: Option<Floating<C>>,
}

/// Plans frames for one canvas: keeps, per scene (by page id, 0 for the infinite canvas), what
/// the renderer last got, and asks its producer only for tiles that need new content.
pub struct Scheduler<P: TileProducer> {
    caches: HashMap<u64, TileCache>,
    producer: P,
    lift: Option<Lift<P::Content>>,
}

impl<P: TileProducer + Default> Default for Scheduler<P> {
    fn default() -> Self {
        Self::new(P::default())
    }
}

impl<P: TileProducer> Scheduler<P> {
    pub fn new(producer: P) -> Self {
        Self { caches: HashMap::new(), producer, lift: None }
    }

    pub fn producer(&self) -> &P {
        &self.producer
    }

    /// The scenes with a cache, by page id.
    pub fn caches(&self) -> &HashMap<u64, TileCache> {
        &self.caches
    }

    /// The document was replaced: page ids may repeat in the new one.
    pub fn clear(&mut self) {
        self.caches.clear();
    }

    /// A page left the document.
    pub fn forget(&mut self, page: u64) {
        self.caches.remove(&page);
    }

    /// Every tile of `page` is sent again, as after its paper changed.
    pub fn invalidate_page(&mut self, page: u64) {
        self.caches.entry(page).or_default().invalidate();
    }

    /// Every tile of every scene is sent again.
    pub fn invalidate(&mut self, input: &FrameInput) {
        self.sync(input);
        for cache in self.caches.values_mut() {
            cache.invalidate();
        }
    }

    /// Content for these tiles is not built until they leave the set; page tiles by composite id.
    pub fn defer(&mut self, input: &FrameInput, tiles: Vec<u64>) {
        self.sync(input);
        let document = input.document;
        if document.space_kind == SpaceKind::Infinite {
            self.caches.entry(0).or_default().defer(tiles);
            return;
        }
        let mut deferred: HashMap<u64, Vec<u64>> = document.pages.iter().map(|p| (p.id, Vec::new())).collect();
        for composite in tiles {
            let page_id = composite >> 32;
            let page = if page_id == 0 {
                document.pages.first()
            } else {
                document.pages.iter().find(|p| (p.id & 0xFFFF_FFFF) == page_id)
            };
            if let Some(page) = page {
                deferred.entry(page.id).or_default().push(composite & 0xFFFF_FFFF);
            }
        }
        for (page_id, tiles) in deferred {
            self.caches.entry(page_id).or_default().defer(tiles);
        }
    }

    /// Catches up with the interaction: when a new selection drag has begun, lifts its strokes
    /// out of the plans and decides what floats in their place. Call before any cache is read.
    pub fn sync(&mut self, input: &FrameInput) {
        let interaction = input.interaction;
        let Some(drag) = &interaction.drag else {
            self.lift = None;
            return;
        };
        if self.lift.as_ref().is_some_and(|lift| lift.id == drag.id) {
            return;
        }
        let viewport = input.view.viewport;
        let selection = &interaction.selection;
        let floating = selection_scene(input).map(|(scene, camera)| {
            let lifted = match self.caches.get(&interaction.selection_page) {
                Some(cache) if input.document.space_kind == SpaceKind::Infinite => {
                    sent_whole_tiles(&self.producer, scene, cache, &camera, viewport, selection)
                }
                _ => None,
            };
            lifted.map(Floating::Lifted).unwrap_or_else(|| {
                let strokes = scene.screen_strokes(&camera, viewport, selection, drag.pivot);
                let placed: Vec<PlacedStroke> = strokes
                    .iter()
                    .map(|stroke| PlacedStroke { style: stroke.style, group: stroke.group, points: &stroke.points })
                    .collect();
                Floating::Content(self.producer.floating(&placed, drag.pivot))
            })
        });
        self.lift = Some(Lift { id: drag.id, hidden: Hidden::new(&interaction.hidden), floating });
    }

    /// What the drag in progress shows in place of its strokes, once per drag.
    pub fn take_floating(&mut self) -> Option<Floating<P::Content>> {
        self.lift.as_mut().and_then(|lift| lift.floating.take())
    }

    /// The frame: the infinite canvas, or every page near the screen, with new content for each
    /// tile whose last content is missing or stale.
    pub fn plan(&mut self, input: &FrameInput) -> RenderPlan<P::Content> {
        self.sync(input);
        let document = input.document;
        let view = input.view;
        let [width, height] = view.viewport;
        if document.space_kind == SpaceKind::Infinite {
            let tiles = self.plan_scene(input, 0, &document.scene, &view.camera, None);
            let screen = [0.0, 0.0, width, height];
            return RenderPlan { scenes: vec![ScenePlan { page: 0, index: 0, screen, camera: view.camera.clone(), tiles }] };
        }
        let cam = &view.camera;
        let rects = page_rects(document.pages.iter().map(|page| (page.width_mm, page.height_mm)));
        let scale_0 = cell_scale(0, cam.view_level, cam.zoom);
        let origin_zero = CanvasPos::default();
        let margin = PAGE_MARGIN_PX;
        let mut scenes = Vec::new();
        for (index, (page, rect)) in document.pages.iter().zip(rects).enumerate() {
            let page_cam = page_camera_for(cam, rect);
            let w_px = page.width_mm * PX_PER_MM;
            let h_px = page.height_mm * PX_PER_MM;
            let tl = cam.canvas_to_screen(&origin_zero.shifted([rect[0], rect[1]]), width, height);
            let br = [tl[0] + (rect[2] - rect[0]) * scale_0, tl[1] + (rect[3] - rect[1]) * scale_0];
            let normal_visible = [tl[0], tl[1], br[0], br[1]].iter().all(|v| v.is_finite())
                && br[0] >= -margin
                && tl[0] <= width + margin
                && br[1] >= -margin
                && tl[1] <= height + margin;
            let vp_tl = page_cam.screen_to_canvas(-margin, -margin, width, height).relative_to(&origin_zero, 0, 1.0);
            let vp_br =
                page_cam.screen_to_canvas(width + margin, height + margin, width, height).relative_to(&origin_zero, 0, 1.0);
            let inverse_visible = [vp_tl[0], vp_tl[1], vp_br[0], vp_br[1]].iter().all(|v| v.is_finite())
                && vp_br[0] >= 0.0
                && vp_tl[0] <= w_px
                && vp_br[1] >= 0.0
                && vp_tl[1] <= h_px;
            if !normal_visible && !inverse_visible && page.scene.visible_embeds(&page_cam, view.viewport).is_empty() {
                if let Some(cache) = self.caches.get_mut(&page.id) {
                    cache.drop_tiles();
                }
                continue;
            }
            let tiles = self.plan_scene(input, page.id, &page.scene, &page_cam, Some(page.id));
            scenes.push(ScenePlan { page: page.id, index, screen: [tl[0], tl[1], br[0], br[1]], camera: page_cam, tiles });
        }
        RenderPlan { scenes }
    }

    /// The tiles of every scene at the view, page tiles by composite id, with any new content.
    pub fn tiles(&mut self, input: &FrameInput) -> Vec<PlannedTile<P::Content>> {
        self.sync(input);
        let document = input.document;
        let camera = &input.view.camera;
        if document.space_kind == SpaceKind::Infinite {
            return self.plan_scene(input, 0, &document.scene, camera, None);
        }
        let rects = page_rects(document.pages.iter().map(|page| (page.width_mm, page.height_mm)));
        let mut tiles = Vec::new();
        for (page, rect) in document.pages.iter().zip(rects) {
            tiles.extend(self.plan_scene(input, page.id, &page.scene, &page_camera_for(camera, rect), Some(page.id)));
        }
        tiles
    }

    fn plan_scene(&mut self, input: &FrameInput, page: u64, scene: &Scene, camera: &Camera, composite: Option<u64>)
        -> Vec<PlannedTile<P::Content>> {
        let hidden = match &self.lift {
            Some(lift) if input.interaction.selection_page == page => &lift.hidden,
            _ => &NOTHING_HIDDEN,
        };
        let prefix = composite.map_or(0, |page| (page & 0xFFFF_FFFF) << 32);
        let cache = self.caches.entry(page).or_default();
        plan_tiles(&mut self.producer, cache, hidden, scene, camera, input.view.viewport, prefix)
    }
}

/// The scene a selection belongs to and the camera it is seen with.
fn selection_scene<'a>(input: &FrameInput<'a>) -> Option<(&'a Scene, Camera)> {
    let document: &'a DocumentSnapshot = input.document;
    let camera = &input.view.camera;
    if document.space_kind == SpaceKind::Infinite {
        return Some((&document.scene, camera.clone()));
    }
    let rects = page_rects(document.pages.iter().map(|page| (page.width_mm, page.height_mm)));
    document
        .pages
        .iter()
        .zip(rects)
        .find(|(page, _)| page.id == input.interaction.selection_page)
        .map(|(page, rect)| (&page.scene, page_camera_for(camera, rect)))
}

fn placement(tile: &TileData, camera: &Camera) -> (f64, [f32; 2], bool) {
    let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
    let center =
        std::array::from_fn(|axis| ((f64::from(tile.bounds[axis]) + f64::from(tile.bounds[axis + 2])) / 2.0) as f32);
    let reach = (0..2).map(|axis| f64::from(tile.bounds[axis + 2]) - f64::from(tile.bounds[axis])).fold(0.0, f64::max) / 2.0;
    (scale, center, scale > MAGNIFIED && reach * scale > F32_SAFE_PX)
}

fn screen_center(tile: &TileData, center: [f32; 2], camera: &Camera, width: f64, height: f64) -> [f64; 2] {
    camera.canvas_to_screen(&tile.origin.shifted_from_level(center.map(f64::from), tile.origin.level), width, height)
}

/// The selected tiles at their transforms, when the selection is exactly every stroke of tiles
/// whose last sent content holds all of them at this view; otherwise `None`.
fn sent_whole_tiles<P: TileProducer>(producer: &P, scene: &Scene, cache: &TileCache, camera: &Camera,
    [width, height]: [f64; 2], selection: &[(usize, usize)]) -> Option<Vec<PlannedTile<P::Content>>> {
    let mut picked: BTreeMap<usize, Vec<usize>> = BTreeMap::new();
    for &(tile, index) in selection {
        picked.entry(tile).or_default().push(index);
    }
    if picked.is_empty() {
        return None;
    }
    picked.into_iter().map(|(id, mut indices)| {
        let tile = scene.tiles().get(id)?;
        let sent = cache.sent(id, tile)?;
        indices.sort_unstable();
        indices.dedup();
        if indices.len() != tile.strokes.len() || indices.iter().any(|&i| i >= tile.strokes.len()) {
            return None;
        }
        let (scale, center, exact) = placement(tile, camera);
        let drawn: Vec<usize> = tile.strokes.iter().enumerate()
            .filter_map(|(i, stroke)| large_enough(stroke.bounds, scale).then_some(i))
            .collect();
        if exact || drawn.is_empty() || sent.visible != drawn || producer.rebuilds_for_scale(sent.scale, scale) {
            return None;
        }
        let offset = screen_center(tile, center, camera, width, height);
        let ink: [f64; 4] = std::array::from_fn(|i| f64::from(tile.bounds[i]) - f64::from(center[i % 2]));
        Some(PlannedTile {
            id: id as u64,
            transform: Transform::new(scale, offset)?,
            bounds: std::array::from_fn(|i| (ink[i] * scale + offset[i % 2]) as f32),
            content: None,
        })
    }).collect()
}

/// The tiles of `scene` to draw at `camera`, with new content for each one whose cached content
/// is missing or stale. Strokes flagged in `hidden` are left out. Ids are tile indices under `prefix`.
fn plan_tiles<P: TileProducer>(producer: &mut P, cache: &mut TileCache, hidden: &Hidden, scene: &Scene,
    camera: &Camera, [width, height]: [f64; 2], prefix: u64) -> Vec<PlannedTile<P::Content>> {
    let mut output = Vec::new();
    cache.tiles.resize_with(scene.tiles().len(), CachedTile::default);
    let TileCache { tiles: entries, deferred, deferred_at, .. } = cache;
    for (id, (tile, entry)) in scene.tiles().iter().zip(entries.iter_mut()).enumerate() {
        let tile_id = prefix | (id as u64 & 0xFFFF_FFFF);
        if entry.revision != tile.revision {
            entry.revision = tile.revision;
            entry.release();
        }
        let hidden = hidden.of(id);
        let is_hidden = |i: usize| hidden.get(i).copied().unwrap_or(false);
        let (scale, center, exact) = placement(tile, camera);
        if exact {
            entry.release();
            let view = ExactView::new(camera, &tile.origin, width, height);
            if !view.overlaps(tile.bounds) {
                continue;
            }
            let strokes: Vec<usize> = (0..tile.strokes.len())
                .filter(|&i| !is_hidden(i) && view.overlaps(tile.strokes[i].bounds))
                .collect();
            if strokes.is_empty() {
                continue;
            }
            let screen = [0.0, 0.0, width as f32, height as f32];
            if tile.revision <= *deferred_at && deferred.contains(&(id as u64)) {
                output.push(PlannedTile { id: tile_id, transform: Transform::IDENTITY, bounds: screen, content: None });
                continue;
            }
            let job = TileJob {
                id: tile_id, revision: tile.revision, tile, placement: Placement::Exact(&view), scale, strokes: &strokes,
            };
            let content = producer.produce(&job);
            if producer.is_blank(&content) {
                continue;
            }
            output.push(PlannedTile {
                id: tile_id,
                transform: Transform::IDENTITY,
                bounds: screen,
                content: Some(content),
            });
            continue;
        }
        if !large_enough(tile.bounds, scale) {
            entry.release();
            continue;
        }
        let offset = screen_center(tile, center, camera, width, height);
        let centered = |b: [f32; 4]| std::array::from_fn(|i| f64::from(b[i]) - f64::from(center[i % 2]));
        let within = |b: [f32; 4], margin: f64| {
            let b: [f64; 4] = centered(b);
            b[2] * scale + offset[0] >= -margin * width && b[3] * scale + offset[1] >= -margin * height
                && b[0] * scale + offset[0] <= (1.0 + margin) * width && b[1] * scale + offset[1] <= (1.0 + margin) * height
        };
        let shown = |b: [f32; 4]| within(b, 0.0);
        if !shown(tile.bounds) {
            entry.release();
            continue;
        }
        let Some(transform) = Transform::new(scale, offset) else {
            entry.release();
            continue;
        };
        let drawable = |i: usize| !is_hidden(i) && large_enough(tile.strokes[i].bounds, scale);
        let needed: Vec<_> = tile.strokes.iter().enumerate().filter_map(|(i, stroke)| {
            (drawable(i) && shown(stroke.bounds)).then_some(i)
        }).collect();
        if needed.is_empty() {
            entry.release();
            continue;
        }
        let ink: [f64; 4] = centered(tile.bounds);
        let bounds = std::array::from_fn(|i| (ink[i] * scale + offset[i % 2]) as f32);
        let changed = !(entry.cached && within_budget(entry.visible.len(), needed.len())
            && holds(&entry.visible, &needed) && entry.visible.iter().all(|&i| drawable(i))
            && !producer.rebuilds_for_scale(entry.scale, scale));
        if changed && tile.revision <= *deferred_at && deferred.contains(&(id as u64)) {
            entry.release();
            output.push(PlannedTile { id: tile_id, transform, bounds, content: None });
            continue;
        }
        let content = changed.then(|| {
            let roomy: Vec<_> = tile.strokes.iter().enumerate().filter_map(|(i, stroke)| {
                (drawable(i) && within(stroke.bounds, REUSE_MARGIN)).then_some(i)
            }).collect();
            let visible = if within_budget(roomy.len(), needed.len()) { roomy } else { needed };
            let job = TileJob {
                id: tile_id, revision: tile.revision, tile, placement: Placement::Centered { center }, scale, strokes: &visible,
            };
            let content = producer.produce(&job);
            entry.visible = visible;
            entry.scale = scale;
            entry.cached = true;
            content
        });
        output.push(PlannedTile { id: tile_id, transform, bounds, content });
    }
    output
}

#[cfg(test)]
mod tests;
