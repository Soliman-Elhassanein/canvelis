use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

static NEXT_CONTENT_GENERATION: AtomicU64 = AtomicU64::new(1);

use canvas_model::coords::{cell_scale, Camera, CanvasPos};
use canvas_model::document::{DocumentRevision, DocumentSnapshot};
use canvas_model::exact::ExactView;
use canvas_model::interaction::DragState;
use canvas_model::paper::{page_camera_for, page_rects, SpaceKind, PX_PER_MM};
use canvas_model::scene::{large_enough, Scene, ScreenStroke, TileData, TileRevision};
use canvas_model::stroke::Point;

use crate::changed::Drawn;
use crate::{
    Floating, FrameInput, PlacedStroke, Placement, PlannedTile, RenderPlan, ScenePlan, TileJob, TileProducer, Transform,
};

const MAGNIFIED: f64 = 1024.0;
const F32_SAFE_PX: f64 = 65_536.0;

const REUSE_MARGIN: f64 = 0.5;
const PAGE_MARGIN_PX: f64 = 48.0;
const MAX_ADDED_STROKES: usize = 64;

fn within_budget(kept: usize, needed: usize) -> bool {
    kept <= 4 * needed + 64
}

fn holds(kept: &[usize], needed: &[usize]) -> bool {
    let mut kept = kept.iter();
    needed.iter().all(|want| kept.any(|have| have == want))
}

#[derive(Default)]
pub struct TileCache {
    tiles: Vec<CachedTile>,
    deferred: HashSet<u64>,
    deferred_at: TileRevision,
    followed: bool,
}

const MAX_BUILT_IDENTITIES: usize = 4;

struct BuiltIdentity {
    ink: Option<u64>,
    all_strokes: bool,
    visible: Vec<usize>,
    center: [f32; 2],
    scale: f64,
    generation: u64,
}

#[derive(Default)]
struct CachedTile {
    revision: TileRevision,
    geometry_revision: TileRevision,
    content_generation: u64,
    visible: Vec<usize>,
    scale: f64,
    min_stroke_extent: f64,
    all_strokes: bool,
    cached: bool,
    lifted_retained: bool,
    last_built: Vec<BuiltIdentity>,
    seen: Option<Seen>,
    base: TileRevision,
}

struct Seen {
    revision: TileRevision,
    strokes: usize,
    fingerprint: Option<u64>,
}

struct Added {
    from: usize,
    base: TileRevision,
}

impl CachedTile {
    fn follow(&mut self, tile: &TileData, followed: bool) -> Option<Added> {
        if self.seen.as_ref().is_some_and(|seen| seen.revision == tile.revision) {
            return None;
        }
        let base = std::mem::replace(&mut self.base, tile.revision);
        let strokes = tile.strokes.len();
        let fingerprint = tile.fingerprint(strokes);
        let now = Seen { revision: tile.revision, strokes, fingerprint };
        let added = match self.seen.replace(now) {
            Some(before) => {
                let prefix = if before.strokes == strokes { fingerprint } else { tile.fingerprint(before.strokes) };
                (prefix == before.fingerprint).then_some(Added { from: before.strokes, base })
            }
            None => Some(Added { from: 0, base: tile.revision }),
        };
        added.filter(|_| followed)
    }

    fn release(&mut self) {
        self.cached = false;
        self.lifted_retained = false;
        self.all_strokes = false;
        self.min_stroke_extent = 0.0;
        self.content_generation = 0;
        self.visible = Vec::new();
    }

    fn invalidate(&mut self) {
        self.release();
        self.last_built.clear();
    }
}

impl TileCache {
    fn defer(&mut self, tiles: impl IntoIterator<Item = u64>) {
        self.deferred = tiles.into_iter().collect();
        self.deferred_at = TileRevision::latest();
    }

    fn invalidate(&mut self) {
        self.tiles.iter_mut().for_each(CachedTile::invalidate);
    }

    fn drop_tiles(&mut self) {
        self.tiles = Vec::new();
        self.followed = false;
    }

    fn sent(&self, id: usize, tile: &TileData) -> Option<&CachedTile> {
        self.tiles.get(id).filter(|entry| entry.cached && entry.revision == tile.revision)
    }
}

pub(crate) struct Hidden(BTreeMap<usize, Vec<bool>>);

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

    pub(crate) fn of(&self, tile: usize) -> &[bool] {
        self.0.get(&tile).map_or(&[], Vec::as_slice)
    }
}

struct Lift<C> {
    id: u64,
    revision: DocumentRevision,
    page: u64,
    camera: Camera,
    viewport: [f64; 2],
    pivot: [f64; 2],
    selection: Arc<[(usize, usize)]>,
    hidden_indices: Arc<[(usize, usize)]>,
    reshape: Option<Reshape>,
    stretch: Option<[f64; 2]>,
    hidden: Hidden,
    floating: Option<Floating<C>>,
}

impl<C> Lift<C> {
    fn matches(&self, input: &FrameInput, drag: &DragState) -> bool {
        self.id == drag.id && self.revision == input.document.revision && self.page == input.interaction.selection_page
            && self.camera == input.view.camera && self.viewport == input.view.viewport && self.pivot == drag.pivot
            && self.stretch.is_some() == drag.stretch.is_some()
            && Arc::ptr_eq(&self.selection, &input.interaction.selection)
            && Arc::ptr_eq(&self.hidden_indices, &input.interaction.hidden)
    }
}

struct Reshape {
    originals: Vec<ScreenStroke>,
    points: Vec<Point>,
}

impl Reshape {
    fn preview<P: TileProducer>(&mut self, producer: &mut P, pivot: [f64; 2], [sx, sy]: [f64; 2]) -> Floating<P::Content> {
        self.points.clear();
        for stroke in &self.originals {
            self.points.extend(stroke.points.iter().map(|p| Point {
                x: (f64::from(p.x) * sx) as f32,
                y: (f64::from(p.y) * sy) as f32,
                width: p.width,
            }));
        }
        let mut remaining = self.points.as_slice();
        let placed: Vec<_> = self.originals.iter().map(|stroke| {
            let (line, rest) = remaining.split_at(stroke.points.len());
            remaining = rest;
            PlacedStroke { style: stroke.style, group: stroke.group, points: line }
        }).collect();
        Floating::Content(producer.floating(&placed, pivot))
    }
}

pub struct Scheduler<P: TileProducer> {
    caches: HashMap<u64, TileCache>,
    retained_acks: HashMap<u64, u64>,
    producer: P,
    lift: Option<Lift<P::Content>>,
    replay: HashMap<u64, Hidden>,
    drawn: Drawn,
}

impl<P: TileProducer + Default> Default for Scheduler<P> {
    fn default() -> Self {
        Self::new(P::default())
    }
}

impl<P: TileProducer> Scheduler<P> {
    pub fn new(producer: P) -> Self {
        Self { caches: HashMap::new(), retained_acks: HashMap::new(), producer, lift: None, replay: HashMap::new(), drawn: Drawn::default() }
    }

    pub fn acknowledge_retained_tiles(&mut self, acks: &[(u64, u64)]) {
        self.retained_acks.clear();
        for &(id, generation) in acks {
            if generation != 0 {
                self.retained_acks.insert(id, generation);
            }
        }
    }

    pub fn producer(&self) -> &P {
        &self.producer
    }

    pub fn caches(&self) -> &HashMap<u64, TileCache> {
        &self.caches
    }

    pub fn clear(&mut self) {
        self.lift = None;
        self.caches.clear();
        self.retained_acks.clear();
        self.producer.clear();
        self.drawn = Drawn::default();
    }

    pub fn history_stepped(&mut self) {
        self.caches.values_mut().for_each(|cache| cache.followed = false);
    }

    pub fn forget(&mut self, page: u64) {
        self.caches.remove(&page);
        let page_prefix = (page & 0xFFFF_FFFF) << 32;
        self.retained_acks.retain(|&id, _| (id & 0xFFFF_FFFF_0000_0000) != page_prefix);
    }

    pub fn invalidate_page(&mut self, page: u64) {
        self.drawn.invalidate();
        self.caches.entry(page).or_default().invalidate();
        if page == 0 {
            self.retained_acks.clear();
        } else {
            let page_prefix = (page & 0xFFFF_FFFF) << 32;
            self.retained_acks.retain(|&id, _| (id & 0xFFFF_FFFF_0000_0000) != page_prefix);
        }
    }

    pub fn invalidate(&mut self, input: &FrameInput) {
        self.drawn.invalidate();
        self.sync(input);
        for cache in self.caches.values_mut() {
            cache.invalidate();
        }
        self.retained_acks.clear();
    }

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

    pub fn hide_replay(&mut self, strokes: HashMap<u64, Vec<(usize, usize)>>) {
        self.replay = strokes.into_iter().map(|(page, indices)| (page, Hidden::new(&indices))).collect();
        self.drawn.invalidate();
    }

    pub fn sync(&mut self, input: &FrameInput) {
        let interaction = input.interaction;
        let Some(drag) = &interaction.drag else {
            self.lift = None;
            return;
        };
        if let Some(lift) = self.lift.as_mut().filter(|lift| lift.matches(input, drag)) {
            if let Some(stretch) = drag.stretch.filter(|_| lift.stretch != drag.stretch) {
                lift.floating = lift.reshape.as_mut().map(|shape| shape.preview(&mut self.producer, drag.pivot, stretch));
                lift.stretch = Some(stretch);
            }
            return;
        }
        let viewport = input.view.viewport;
        let selection = &interaction.selection;
        let mut reshape = None;
        let floating = selection_scene(input).map(|(scene, camera)| {
            let lifted = match self.caches.get(&interaction.selection_page) {
                Some(cache) if self.replay.is_empty() && input.document.space_kind == SpaceKind::Infinite && drag.stretch.is_none() => {
                    sent_whole_tiles(&self.producer, scene, cache, &camera, viewport, selection)
                }
                _ => None,
            };
            lifted.map(Floating::Lifted).unwrap_or_else(|| {
                let strokes = scene.screen_strokes(&camera, viewport, selection, drag.pivot);
                if let Some(stretch) = drag.stretch {
                    let points = Vec::with_capacity(strokes.iter().map(|s| s.points.len()).sum());
                    let shape = reshape.insert(Reshape { originals: strokes, points });
                    return shape.preview(&mut self.producer, drag.pivot, stretch);
                }
                let placed: Vec<PlacedStroke> = strokes
                    .iter()
                    .map(|stroke| PlacedStroke { style: stroke.style, group: stroke.group, points: &stroke.points })
                    .collect();
                Floating::Content(self.producer.floating(&placed, drag.pivot))
            })
        });
        self.lift = Some(Lift {
            id: drag.id, revision: input.document.revision, page: interaction.selection_page,
            camera: input.view.camera.clone(), viewport, pivot: drag.pivot,
            selection: Arc::clone(selection), hidden_indices: Arc::clone(&interaction.hidden),
            reshape, stretch: drag.stretch, hidden: Hidden::new(&interaction.hidden), floating,
        });
    }

    pub fn take_floating(&mut self) -> Option<Floating<P::Content>> {
        self.lift.as_mut().and_then(|lift| lift.floating.take())
    }

    pub fn plan(&mut self, input: &FrameInput) -> RenderPlan<P::Content> {
        self.sync(input);
        let scenes = self.plan_scenes(input);
        let hidden = self.lift.as_ref().map_or(&NOTHING_HIDDEN, |lift| &lift.hidden);
        let changed = self.drawn.follow(input, hidden, |source, id| {
            scenes.iter().any(|scene| {
                if tile_prefix(scene.page) != id & !0xFFFF_FFFF { return false; }
                let key = |id: u64| (&source.tiles()[id as u32 as usize].order, id);
                scene.tiles.binary_search_by_key(&key(id), |tile| key(tile.id)).is_ok_and(|at| scene.tiles[at].added_after.is_some())
            })
        });
        RenderPlan { scenes, changed }
    }

    fn plan_scenes(&mut self, input: &FrameInput) -> Vec<ScenePlan<P::Content>> {
        let document = input.document;
        let view = input.view;
        let [width, height] = view.viewport;
        if document.space_kind == SpaceKind::Infinite {
            let tiles = self.plan_scene(input, 0, &document.scene, &view.camera, None);
            let screen = [0.0, 0.0, width, height];
            return vec![ScenePlan { page: 0, index: 0, screen, camera: view.camera.clone(), tiles }];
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
        scenes
    }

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
        let mut combined;
        let hidden = match self.replay.get(&page) {
            None => hidden,
            Some(mask) if hidden.0.is_empty() => mask,
            Some(mask) => {
                combined = Hidden(mask.0.clone());
                for (tile, flags) in &hidden.0 {
                    let target = combined.0.entry(*tile).or_default();
                    target.resize(target.len().max(flags.len()), false);
                    for (a, b) in target.iter_mut().zip(flags) { *a |= *b; }
                }
                &combined
            }
        };
        let prefix = composite.map_or(0, tile_prefix);
        let cache = self.caches.entry(page).or_default();
        plan_tiles(
            &mut self.producer,
            cache,
            &self.retained_acks,
            hidden,
            PlanView { scene, camera, viewport: input.view.viewport, prefix },
        )
    }
}

pub(crate) fn tile_prefix(page: u64) -> u64 {
    (page & 0xFFFF_FFFF) << 32
}

struct PlanView<'a> {
    scene: &'a Scene,
    camera: &'a Camera,
    viewport: [f64; 2],
    prefix: u64,
}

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

fn sent_whole_tiles<P: TileProducer>(producer: &P, scene: &Scene, cache: &TileCache, camera: &Camera,
    [width, height]: [f64; 2], selection: &[(usize, usize)]) -> Option<Vec<PlannedTile<P::Content>>> {
    let mut picked = BTreeMap::new();
    for &(tile, index) in selection {
        picked.entry((&scene.tiles().get(tile)?.order, tile)).or_insert_with(Vec::new).push(index);
    }
    if picked.is_empty() {
        return None;
    }
    picked.into_iter().map(|((_, id), mut indices)| {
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
            content_generation: sent.content_generation,
            cloned_from: None,
            base: TileRevision::default(),
            added: None,
            added_after: None,
        })
    }).collect()
}

fn plan_tiles<P: TileProducer>(producer: &mut P, cache: &mut TileCache, retained_acks: &HashMap<u64, u64>,
    hidden: &Hidden, view: PlanView<'_>) -> Vec<PlannedTile<P::Content>> {
    let PlanView { scene, camera, viewport: [width, height], prefix } = view;
    let mut output = Vec::new();
    let mut rebuilt = Vec::new();
    cache.tiles.resize_with(scene.tiles().len(), CachedTile::default);
    let TileCache { tiles: entries, deferred, deferred_at, followed } = cache;
    let followed = std::mem::replace(followed, true);
    let mut added = BTreeMap::new();
    for id in scene.drawing_ids() {
        let tile = &scene.tiles()[id];
        let tile_id = prefix | (id as u64 & 0xFFFF_FFFF);
        if let Some(new) = entries[id].follow(tile, followed) {
            if scene.highest_ink_key() == Some(&tile.order) && !(tile.relocated && new.from == 0) {
                added.insert(id, new);
            }
        }
        let consumer_holds = entries[id].cached
            && entries[id].content_generation != 0
            && retained_acks.get(&tile_id) == Some(&entries[id].content_generation);
        if entries[id].lifted_retained && !consumer_holds {
            entries[id].invalidate();
        }
        if entries[id].revision != tile.revision {
            entries[id].revision = tile.revision;
            if !(consumer_holds && entries[id].geometry_revision == tile.geometry_revision) {
                entries[id].geometry_revision = tile.geometry_revision;
                entries[id].release();
            }
        }
        let hidden = hidden.of(id);
        let is_hidden = |i: usize| hidden.get(i).copied().unwrap_or(false);
        let (scale, center, exact) = placement(tile, camera);
        if exact {
            entries[id].release();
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
                output.push(PlannedTile {
                    id: tile_id,
                    transform: Transform::IDENTITY,
                    bounds: screen,
                    content: None,
                    content_generation: 0,
                    cloned_from: None,
                    base: TileRevision::default(),
                    added: None,
                    added_after: None,
                });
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
                content_generation: 0,
                cloned_from: None,
                base: TileRevision::default(),
                added: None,
                added_after: None,
            });
            continue;
        }
        if !large_enough(tile.bounds, scale) {
            entries[id].release();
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
            entries[id].release();
            continue;
        }
        let Some(transform) = Transform::new(scale, offset) else {
            entries[id].release();
            continue;
        };
        let ink: [f64; 4] = centered(tile.bounds);
        let screen_ink: [f64; 4] = std::array::from_fn(|i| ink[i] * scale + offset[i % 2]);
        let bounds = screen_ink.map(|v| v as f32);
        let fully_inside = screen_ink[0] >= 0.0
            && screen_ink[1] >= 0.0
            && screen_ink[2] <= width
            && screen_ink[3] <= height;
        if entries[id].cached
            && entries[id].all_strokes
            && hidden.is_empty()
            && fully_inside
            && entries[id].min_stroke_extent * scale >= 1.0
            && !producer.rebuilds_for_scale(entries[id].scale, scale)
        {
            entries[id].lifted_retained = false;
            output.push(PlannedTile {
                id: tile_id,
                transform,
                bounds,
                content: None,
                content_generation: entries[id].content_generation,
                cloned_from: None,
                base: TileRevision::default(),
                added: None,
                added_after: None,
            });
            continue;
        }
        let drawable = |i: usize| !is_hidden(i) && large_enough(tile.strokes[i].bounds, scale);
        let needed: Vec<_> = tile.strokes.iter().enumerate().filter_map(|(i, stroke)| {
            (drawable(i) && shown(stroke.bounds)).then_some(i)
        }).collect();
        if needed.is_empty() {
            let all_hidden = !tile.strokes.is_empty() && (0..tile.strokes.len()).all(is_hidden);
            if consumer_holds && entries[id].all_strokes && all_hidden {
                entries[id].lifted_retained = true;
            } else {
                entries[id].release();
            }
            continue;
        }
        entries[id].lifted_retained = false;
        let changed = !(entries[id].cached && within_budget(entries[id].visible.len(), needed.len())
            && holds(&entries[id].visible, &needed) && entries[id].visible.iter().all(|&i| drawable(i))
            && !producer.rebuilds_for_scale(entries[id].scale, scale));
        if changed && tile.revision <= *deferred_at && deferred.contains(&(id as u64)) {
            entries[id].release();
            output.push(PlannedTile {
                id: tile_id,
                transform,
                bounds,
                content: None,
                content_generation: 0,
                cloned_from: None,
                base: TileRevision::default(),
                added: None,
                added_after: None,
            });
            continue;
        }
        if changed && hidden.is_empty() {
            if let Some((src_idx, src_geom_rev)) = tile.clone_source {
                if src_idx != id && src_idx < scene.tiles().len() {
                    let src_tile = &scene.tiles()[src_idx];
                    let src_tile_id = prefix | (src_idx as u64 & 0xFFFF_FFFF);
                    let src_ok = src_tile.geometry_revision == src_geom_rev
                        && src_tile.strokes.len() == tile.strokes.len()
                        && entries[src_idx].cached
                        && entries[src_idx].all_strokes
                        && entries[src_idx].content_generation != 0
                        && retained_acks.get(&src_tile_id) == Some(&entries[src_idx].content_generation)
                        && entries[src_idx].min_stroke_extent * scale >= 1.0
                        && !producer.rebuilds_for_scale(entries[src_idx].scale, scale);
                    if src_ok {
                        let min_ext = entries[src_idx].min_stroke_extent;
                        let src_scale = entries[src_idx].scale;
                        let gen = NEXT_CONTENT_GENERATION.fetch_add(1, Ordering::Relaxed);
                        entries[id].all_strokes = true;
                        entries[id].min_stroke_extent = min_ext;
                        entries[id].visible = (0..tile.strokes.len()).collect();
                        entries[id].scale = src_scale;
                        entries[id].content_generation = gen;
                        entries[id].cached = true;
                        entries[id].lifted_retained = false;
                        output.push(PlannedTile {
                            id: tile_id,
                            transform,
                            bounds,
                            content: None,
                            content_generation: gen,
                            cloned_from: Some(src_tile_id),
                            base: TileRevision::default(),
                            added: None,
                            added_after: None,
                        });
                        continue;
                    }
                }
            }
        }
        if changed {
            let roomy: Vec<_> = tile.strokes.iter().enumerate().filter_map(|(i, stroke)| {
                (drawable(i) && within(stroke.bounds, REUSE_MARGIN)).then_some(i)
            }).collect();
            let visible = if within_budget(roomy.len(), needed.len()) { roomy } else { needed };
            let all_strokes = hidden.is_empty() && visible.len() == tile.strokes.len();
            entries[id].all_strokes = all_strokes;
            entries[id].min_stroke_extent = if all_strokes {
                tile.strokes
                    .iter()
                    .map(|s| {
                        (f64::from(s.bounds[2]) - f64::from(s.bounds[0]))
                            .max(f64::from(s.bounds[3]) - f64::from(s.bounds[1]))
                    })
                    .fold(f64::INFINITY, f64::min)
            } else {
                0.0
            };
            let ink = entries[id].seen.as_ref().and_then(|seen| seen.fingerprint);
            let reused_gen = entries[id].last_built.iter().position(|prev| {
                let same_subset = prev.all_strokes == all_strokes
                    && (all_strokes || prev.visible == visible);
                prev.ink == ink
                    && prev.center == center
                    && same_subset
                    && !producer.rebuilds_for_scale(prev.scale, scale)
            }).map(|at| {
                let built = entries[id].last_built.remove(at);
                let generation = built.generation;
                entries[id].last_built.push(built);
                generation
            });
            let generation = reused_gen
                .unwrap_or_else(|| NEXT_CONTENT_GENERATION.fetch_add(1, Ordering::Relaxed));
            if reused_gen.is_none() {
                if entries[id].last_built.len() >= MAX_BUILT_IDENTITIES {
                    entries[id].last_built.remove(0);
                }
                entries[id].last_built.push(BuiltIdentity {
                    ink,
                    all_strokes,
                    visible: if all_strokes { Vec::new() } else { visible.clone() },
                    center,
                    scale,
                    generation,
                });
            }
            entries[id].visible = visible;
            entries[id].scale = scale;
            entries[id].content_generation = generation;
            entries[id].cached = true;
            rebuilt.push((output.len(), id, center));
        }
        output.push(PlannedTile {
            id: tile_id,
            transform,
            bounds,
            content: None,
            content_generation: entries[id].content_generation,
            cloned_from: None,
            base: TileRevision::default(),
            added: None,
            added_after: None,
        });
    }
    let jobs: Vec<_> = rebuilt.iter().map(|&(at, id, center)| {
        let tile = &scene.tiles()[id];
        TileJob {
            id: output[at].id,
            revision: tile.revision,
            tile,
            placement: Placement::Centered { center },
            scale: entries[id].scale,
            strokes: &entries[id].visible,
        }
    }).collect();
    let contents = producer.produce_all(&jobs);
    for ((at, ..), content) in rebuilt.into_iter().zip(contents) {
        output[at].content = Some(content);
    }
    for planned in &mut output {
        let id = (planned.id & 0xFFFF_FFFF) as usize;
        let tile = &scene.tiles()[id];
        let (scale, center, exact) = placement(tile, camera);
        if exact {
            continue;
        }
        if let Some(Added { from, base }) = added.remove(&id)
            .filter(|added| hidden.of(id).is_empty() && tile.strokes.len() - added.from <= MAX_ADDED_STROKES) {
            entries[id].base = base;
            planned.added_after = Some(from);
            let strokes: Vec<_> = (from..tile.strokes.len()).filter(|&i| large_enough(tile.strokes[i].bounds, scale)).collect();
            planned.added = (!strokes.is_empty()).then(|| producer.produce(&TileJob {
                id: planned.id, revision: tile.revision, tile, placement: Placement::Centered { center }, scale, strokes: &strokes,
            }));
        }
        planned.base = entries[id].base;
    }
    output
}

#[cfg(test)]
mod tests;
