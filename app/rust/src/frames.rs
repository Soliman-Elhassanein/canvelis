use std::collections::{HashMap, HashSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use canvas_editor::{SceneEvent, Session};
use canvas_mesh::{add_run, MeshProducer, MeshTile};
use canvas_model::coords::{cell_scale, Camera, CanvasPos};
use canvas_model::document::DocumentSnapshot;
use canvas_model::embed::EmbedPlace;
use canvas_model::interaction::{InteractionSnapshot, LiveStroke, Rest};
use canvas_model::order::OrderKey;
use canvas_model::paper::{infinite_pattern, page_camera_for, page_rects, PaperPattern, SpaceKind, PX_PER_MM};
use canvas_model::scene::{embeds_touch, large_enough, tile_touches_embed, Scene};
use canvas_model::shape::GrowingMesh;
use canvas_model::view::ViewState;
use canvas_render::{Floating, FrameInput, RenderPlan, ScenePlan, Scheduler};

use crate::api::{ChangedInk, EmbedFrame, FloatingEmbedOut, FrameOut, InkMark, PageFrameOut, PaperSpecOut, RestedInk, ScreenPoint, SelectionOut, Stretch};
use crate::scene::{StyleRun, Transform, VisibleTile};
use crate::stroke::Mesh;

#[cfg_attr(test, derive(Clone))]
pub(crate) struct FrameRead {
    pub(crate) assistant_revision: Option<u64>,
    minimized_recorders: Arc<HashSet<u32>>,
    pub(crate) replay: Option<u64>,
    events: Vec<SceneEvent>,
    presentation_history_epoch: u64,
    document: Arc<DocumentSnapshot>,
    view: ViewState,
    interaction: InteractionSnapshot,
}

impl FrameRead {
    pub(crate) fn of(session: &mut Session) -> Self {
        #[cfg(test)]
        assert_published(session);
        Self {
            assistant_revision: None,
            minimized_recorders: Arc::clone(&session.view.minimized_recorders),
            replay: None,
            events: session.take_scene_events(),
            presentation_history_epoch: crate::api::presentation_history_epoch(),
            document: session.live_snapshot(),
            view: session.view(),
            interaction: session.interaction(),
        }
    }

    pub(crate) fn for_frame(session: &mut Session, width: f64, height: f64) -> Self {
        session.set_viewport(width, height);
        session.track_active_page();
        Self::of(session)
    }

    fn input(&self) -> FrameInput<'_> {
        FrameInput { document: &self.document, view: &self.view, interaction: &self.interaction }
    }
}

#[cfg(test)]
fn assert_published(session: &Session) {
    use canvas_model::document::Space;
    if session.has_uncommitted_edit() {
        return;
    }
    let published = session.snapshot();
    let same = |a: &Scene, b: &Scene| {
        a.tiles().len() == b.tiles().len() && a.tiles().iter().zip(b.tiles()).all(|(a, b)| Arc::ptr_eq(a, b))
            && a.embeds == b.embeds
    };
    let current = match &session.document.space {
        Space::Infinite { scene, paper } => same(scene, &published.scene) && *paper == published.default_paper,
        Space::Pages { pages, .. } => pages.len() == published.pages.len()
            && pages.iter().zip(&published.pages).all(|(a, b)| a.id == b.id && a.paper == b.paper && same(&a.scene, &b.scene)),
    };
    assert!(current && session.document.floating_embeds == published.floating_embeds,
        "the document changed without `Session::publish`");
}

struct PatchEntry {
    place: EmbedPlace,
    order: OrderKey,
    older_tiles: u64,
    older_patched: u64,
    needs_patch: bool,
}

#[derive(Default)]
struct PatchCache {
    pages: HashMap<u64, HashMap<u32, PatchEntry>>,
    #[cfg(test)]
    searches: u64,
    #[cfg(test)]
    tile_checks: u64,
}

fn hash_place(place: &EmbedPlace, hasher: &mut DefaultHasher) {
    match place {
        EmbedPlace::Pinned { origin, size, window } => {
            0_u8.hash(hasher);
            (origin.level, &origin.cell, origin.offset.map(f32::to_bits)).hash(hasher);
            size.map(f64::to_bits).hash(hasher);
            window.to_bits().hash(hasher);
        }
        EmbedPlace::Floating { rect, window, state } => {
            1_u8.hash(hasher);
            rect.map(f64::to_bits).hash(hasher);
            window.to_bits().hash(hasher);
            std::mem::discriminant(state).hash(hasher);
        }
    }
}

impl PatchCache {
    fn clear(&mut self) {
        self.pages.clear();
    }

    fn forget(&mut self, page_id: u64) {
        self.pages.remove(&page_id);
    }

    fn resolve(&mut self, page_id: u64, scene: &Scene) -> HashSet<u32> {
        let Some(max_embed) = scene.embeds.last().map(|e| &e.order) else {
            self.pages.remove(&page_id);
            return HashSet::new();
        };
        let Some(min_ink) = scene.lowest_ink_key() else {
            self.pages.remove(&page_id);
            return HashSet::new();
        };
        if max_embed <= min_ink {
            self.pages.remove(&page_id);
            return HashSet::new();
        }

        let tiles = scene.tiles();
        let entries = self.pages.entry(page_id).or_default();
        let mut patched = HashSet::new();
        let mut patched_places: Vec<&EmbedPlace> = Vec::new();
        let mut patched_hasher = DefaultHasher::new();
        let mut patched_count = 0_usize;
        let mut older_tiles_hasher = DefaultHasher::new();
        let mut older_count = 0_usize;
        let mut tile_cursor = 0_usize;
        let mut live_ids = HashSet::with_capacity(scene.embeds.len());

        for embed in &scene.embeds {
            live_ids.insert(embed.id);
            while tile_cursor < tiles.len() {
                #[cfg(test)]
                {
                    self.tile_checks += 1;
                }
                let id = scene.drawing_id(tile_cursor);
                let tile = &tiles[id];
                if tile.order >= embed.order {
                    break;
                }
                if tile.non_empty_strokes != 0 {
                    (id, tile.revision.number()).hash(&mut older_tiles_hasher);
                    older_count += 1;
                }
                tile_cursor += 1;
            }
            let needs_patch = if older_count == 0 && patched_count == 0 {
                entries.remove(&embed.id);
                false
            } else {
                let older_tiles = older_tiles_hasher.finish();
                let older_patched = patched_hasher.finish();
                let hit = entries.get(&embed.id).filter(|cached| {
                    cached.place == embed.place
                        && cached.order == embed.order
                        && cached.older_tiles == older_tiles
                        && cached.older_patched == older_patched
                });
                match hit {
                    Some(cached) => cached.needs_patch,
                    None => {
                        #[cfg(test)]
                        {
                            self.searches += 1;
                        }
                        let found = patched_places.iter().any(|other| embeds_touch(&embed.place, other))
                            || (older_count != 0 && scene.drawing_tiles().take(tile_cursor).any(|tile| {
                                #[cfg(test)]
                                {
                                    self.tile_checks += 1;
                                }
                                tile_touches_embed(tile, &embed.place)
                            }));
                        entries.insert(embed.id, PatchEntry {
                            place: embed.place.clone(),
                            order: embed.order.clone(),
                            older_tiles,
                            older_patched,
                            needs_patch: found,
                        });
                        found
                    }
                }
            };
            if needs_patch {
                patched.insert(embed.id);
                patched_places.push(&embed.place);
                embed.id.hash(&mut patched_hasher);
                hash_place(&embed.place, &mut patched_hasher);
                embed.order.hash(&mut patched_hasher);
                patched_count += 1;
            }
        }
        entries.retain(|id, _| live_ids.contains(id));
        patched
    }
}

type EmbedMarks<'a> = (u64, &'a [u32], Option<([f64; 2], f64, [f64; 2])>, &'a HashSet<u32>);

struct MapKey {
    map: std::sync::Weak<canvas_model::mind_map::MindMap>,
    revision: u64,
    seen: bool,
}

#[derive(Default)]
struct MapKeys {
    entries: HashMap<u32, MapKey>,
}

impl MapKeys {
    fn key(&mut self, id: u32, content: &canvas_model::embed::EmbedContent) -> Option<u64> {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let canvas_model::embed::EmbedContent::MindMap(map) = content else { return None; };
        let current = Arc::downgrade(map);
        if let Some(key) = self.entries.get_mut(&id).filter(|key| key.map.ptr_eq(&current)) {
            key.seen = true;
            return Some(key.revision);
        }
        let revision = NEXT.fetch_add(1, Ordering::Relaxed);
        self.entries.insert(id, MapKey { map: current, revision, seen: true });
        Some(revision)
    }
}

fn pinned_frames(
    scene: &Scene,
    assets: &[canvas_model::asset::ImageAsset],
    (camera, viewport): (&Camera, [f64; 2]),
    pid: u64,
    marks: EmbedMarks,
    tiles: &[VisibleTile],
    (patched, keys): (&HashSet<u32>, &mut MapKeys),
) -> Vec<EmbedFrame> {
    let (marked, ids, drag, minimized) = marks;
    let mut tile_pos = 0_usize;
    scene.visible_embeds(camera, viewport).into_iter().filter(|(embed, _)| !minimized.contains(&embed.id)).map(|(embed, mut rect)| {
        let selected = marked == pid && ids.contains(&embed.id);
        if let (true, Some((p, k, d))) = (selected, drag) {
            rect = [p[0] + k * (rect[0] - p[0]) + d[0], p[1] + k * (rect[1] - p[1]) + d[1], rect[2] * k, rect[3] * k];
        }
        while tile_pos < tiles.len() && scene.tiles()[(tiles[tile_pos].id & 0xFFFF_FFFF) as usize].order < embed.order {
            tile_pos += 1;
        }
        let ink_from = patched.contains(&embed.id).then_some(tile_pos as u32);
        let bar_ink_from = (tile_pos != 0).then_some(tile_pos as u32);
        let see_through = match embed.content.kind() {
            canvas_model::embed::EmbedKind::Text | canvas_model::embed::EmbedKind::MindMap => true,
            canvas_model::embed::EmbedKind::Image if !embed.damaged => embed
                .content
                .asset_id()
                .and_then(|id| assets.iter().find(|asset| asset.id == id))
                .is_some_and(|asset| asset.see_through),
            _ => false,
        };
        EmbedFrame {
            map_revision: keys.key(embed.id, &embed.content),
            sound: match embed.content {
                canvas_model::embed::EmbedContent::Sound { key, samples } => Some((key, samples)),
                _ => None,
            },
            id: embed.id, name: embed.name.clone(), asset_id: embed.content.asset_id().unwrap_or(0), text_stamp: embed.content.text().map_or_else(|| embed.content.page().map_or(0, |page| page.stamp), |text| text.stamp), kind: embed.content.kind(), damaged: embed.damaged, selected,
            page_width: match embed.place { EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. } => window },
            rect: rect.map(|v| v.clamp(-1e30, 1e30)).to_vec(),
            full_length: matches!(&embed.content, canvas_model::embed::EmbedContent::Pdf(pdf) if pdf.window_size.is_some()),
            ink_from,
            bar_ink_from,
            see_through,
        }
    }).collect()
}

fn floating_frames(document: &DocumentSnapshot) -> Vec<FloatingEmbedOut> {
    document.floating_embeds.iter().filter_map(|e| {
        let EmbedPlace::Floating { rect, window, state } = e.place else { return None; };
        let text_stamp = match &e.content {
            canvas_model::embed::EmbedContent::Text(text) => text.stamp,
            canvas_model::embed::EmbedContent::Page(page) => page.stamp,
            _ => 0,
        };
        Some(FloatingEmbedOut { id: e.id, asset_id: e.content.asset_id().unwrap_or(0), kind: e.content.kind(), name: e.name.clone(), text_stamp, page_width: window, rect: rect.to_vec(), state, damaged: e.damaged })
    }).collect()
}

pub(crate) fn on_screen(bounds: [f32; 4], offset: [f64; 2], scale: f64, width: f64, height: f64) -> bool {
    bounds[2] as f64 * scale + offset[0] >= 0.0
        && bounds[3] as f64 * scale + offset[1] >= 0.0
        && bounds[0] as f64 * scale + offset[0] <= width
        && bounds[1] as f64 * scale + offset[1] <= height
}

fn tip_and_last(live: &LiveStroke, cam: &Camera, width: f64, height: f64, frame_interval_us: u64)
    -> Option<(ScreenPoint, ScreenPoint)> {
    let stroke = &live.stroke;
    let last = *stroke.points().last()?;
    let tip = live.prediction.then(|| stroke.prediction(frame_interval_us)).flatten().unwrap_or(last);
    let scale = cell_scale(stroke.anchor.level, cam.view_level, cam.zoom);
    let offset = cam.canvas_to_screen(&stroke.anchor, width, height);
    let screen = |p: canvas_model::stroke::Point| ScreenPoint {
        x: p.x as f64 * scale + offset[0],
        y: p.y as f64 * scale + offset[1],
    };
    Some((screen(tip), screen(last)))
}

fn live_style(mesh: &Mesh, live: &LiveStroke) -> Option<StyleRun> {
    let mut runs = Vec::with_capacity(1);
    add_run(&mut runs, mesh, live.stroke.style, false, Mesh::default().mark());
    runs.pop().map(StyleRun::from)
}

type ActiveStrokeParts = (
    Mesh,
    Option<StyleRun>,
    Option<StyleRun>,
    Option<Transform>,
    Option<(ScreenPoint, ScreenPoint)>,
);

#[cfg(not(feature = "lock-hooks"))]
type Producer = MeshProducer;
#[cfg(feature = "lock-hooks")]
type Producer = crate::lock_hooks::Paused<MeshProducer>;

#[derive(Default)]
pub(crate) struct Frames {
    maps: MapKeys,
    pub(crate) replay: crate::replay::Replay,
    #[cfg(test)]
    planned_tiles: usize,
    scheduler: Scheduler<Producer>,
    planned: std::sync::Weak<DocumentSnapshot>,
    lift: Option<(u64, Option<[f64; 2]>)>,
    layout: Vec<ScenePlan<MeshTile>>,
    list: Option<u64>,
    sheets: Vec<(u64, Vec<VisibleTile>)>,
    patches: PatchCache,
    dashes: Option<canvas_model::dash::LiveDashes>,
    outlines_only: bool,
    growing: GrowingMesh,
    presentation_scene_epoch: u64,
    shown_view: Option<(Camera, [f64; 2])>,
    view_revision: u32,
    history_epoch: u64,
    mark: Option<(u64, CanvasPos)>,
    page_places: Vec<(u64, [f64; 4])>,
}

impl Frames {
    #[cfg(test)]
    pub(crate) fn patch_searches(&self) -> u64 {
        self.patches.searches
    }
    #[cfg(test)]
    pub(crate) fn patch_tile_checks(&self) -> u64 {
        self.patches.tile_checks
    }
    pub(crate) fn for_painter() -> Self {
        let producer = MeshProducer::outlines_only();
        #[cfg(feature = "lock-hooks")]
        let producer = crate::lock_hooks::Paused::new(producer);
        Self { scheduler: Scheduler::new(producer), outlines_only: true, ..Self::default() }
    }

    pub(crate) fn clear_replay(&mut self) {
        self.replay = Default::default();
        self.scheduler.hide_replay(Default::default());
        self.planned = Default::default();
    }

    pub(crate) fn cached_mesh_bytes(&self) -> (usize, usize) {
        #[cfg(not(feature = "lock-hooks"))]
        {
            self.scheduler.producer().cached_mesh_bytes()
        }
        #[cfg(feature = "lock-hooks")]
        {
            self.scheduler.producer().inner().cached_mesh_bytes()
        }
    }

    fn catch_up(&mut self, events: &[SceneEvent]) {
        for event in events {
            self.planned = Default::default();
            match *event {
                SceneEvent::Replaced => {
                    self.presentation_scene_epoch = self.presentation_scene_epoch.wrapping_add(1);
                    self.scheduler.clear();
                    self.list = None;
                    self.sheets.clear();
                    self.patches.clear();
                    self.mark = None;
                }
                SceneEvent::PageRemoved(id) => {
                    self.presentation_scene_epoch = self.presentation_scene_epoch.wrapping_add(1);
                    self.scheduler.forget(id);
                    self.patches.forget(id);
                }
                SceneEvent::PaperChanged(id) => self.scheduler.invalidate_page(id),
            }
        }
    }

    pub(crate) fn invalidate_tiles(&mut self, read: &FrameRead) {
        self.catch_up(&read.events);
        self.planned = Default::default();
        self.scheduler.invalidate(&read.input());
    }

    pub(crate) fn acknowledge_retained_tiles(&mut self, read: &FrameRead, acks: &[(u64, u64)]) {
        self.catch_up(&read.events);
        self.planned = Default::default();
        self.scheduler.acknowledge_retained_tiles(acks);
    }

    pub(crate) fn defer_meshes(&mut self, read: &FrameRead, tiles: Vec<u64>) {
        self.catch_up(&read.events);
        self.planned = Default::default();
        self.scheduler.defer(&read.input(), tiles);
    }

    pub(crate) fn visible_tiles(&mut self, read: &FrameRead) -> Vec<VisibleTile> {
        self.catch_up(&read.events);
        self.planned = Default::default();
        self.scheduler.tiles(&read.input()).into_iter().map(VisibleTile::from).collect()
    }

    fn live_ink(&mut self, live: &LiveStroke, frame_interval_us: u64) -> (Mesh, Option<StyleRun>, Option<StyleRun>) {
        let stroke = &live.stroke;
        if let Some(color) = stroke.style.fill_color() {
            let mut mesh = Mesh::default();
            mesh.append_fill(stroke.points(), [0.; 2], self.outlines_only);
            let fill = live_style(&mesh, live).map(|run| StyleRun { color, ..run });
            let mark = mesh.mark();
            mesh.append_ink(stroke.points(), [0.; 2], stroke.style.dash, self.outlines_only);
            let mut runs = Vec::new();
            add_run(&mut runs, &mesh, stroke.style, false, mark);
            return (mesh, runs.pop().map(StyleRun::from), fill);
        }
        let needs_bounds = live.stroke.style.kind == canvas_model::stroke::BrushKind::Highlight;
        let prediction = live.prediction.then_some(frame_interval_us);
        if self.outlines_only && !needs_bounds && live.stroke.style.dash.is_some() {
            let outlines = self.dashes.get_or_insert_default().draw(&live.stroke, prediction);
            return (outlines.clone(), live_style(outlines, live), None);
        }
        let mesh = live.stroke.live_mesh(&mut self.growing, prediction);
        let mut style = live_style(mesh, live);
        if let Some(run) = style.as_mut().filter(|run| self.outlines_only && run.outline_count > 0) {
            run.index_count = 0;
            return (Mesh {
                outline_counts: mesh.outline_counts.clone(),
                outline_points: mesh.outline_points.clone(),
                ..Mesh::default()
            }, style, None);
        }
        (mesh.clone(), style, None)
    }

    fn active_stroke_frame(
        &mut self,
        live: Option<&LiveStroke>,
        cam: &Camera,
        width: f64,
        height: f64,
        frame_interval_us: u64,
    ) -> ActiveStrokeParts {
        let active_transform = live.and_then(|live| {
            let stroke = &live.stroke;
            let scale = cell_scale(stroke.anchor.level, cam.view_level, cam.zoom);
            if !large_enough(stroke.bounds, scale) {
                return None;
            }
            let offset = cam.canvas_to_screen(&stroke.anchor, width, height);
            if !on_screen(stroke.bounds, offset, scale, width, height) {
                return None;
            }
            canvas_render::Transform::new(scale, offset).map(Transform::from)
        });
        let (active_mesh, active_style, active_fill) = live.filter(|_| active_transform.is_some())
            .map(|live| self.live_ink(live, frame_interval_us)).unwrap_or_default();
        let positions = live.and_then(|live| tip_and_last(live, cam, width, height, frame_interval_us));
        (active_mesh, active_style, active_fill, active_transform, positions)
    }

    fn view_revision(&mut self, view: &ViewState) -> u32 {
        let shown = (view.camera.clone(), view.viewport);
        if self.shown_view.as_ref() != Some(&shown) {
            self.shown_view = Some(shown);
            self.view_revision = self.view_revision.wrapping_add(1);
        }
        self.view_revision
    }

    fn mark(&mut self, camera: &Camera, [width, height]: [f64; 2]) -> InkMark {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        const FAR: f64 = 1e9;
        let place = |id: u64, at: &CanvasPos| {
            let [x, y] = camera.canvas_to_screen(at, width, height);
            InkMark { id, scale: cell_scale(at.level, camera.view_level, camera.zoom), x, y }
        };
        if let Some(mark) = self.mark.as_ref().map(|(id, at)| place(*id, at)) {
            if mark.x.abs() < FAR && mark.y.abs() < FAR && mark.scale > 1.0 / FAR && mark.scale < FAR {
                return mark;
            }
        }
        let (id, at) = self.mark.insert((NEXT.fetch_add(1, Ordering::Relaxed), camera.pos.at_level(camera.view_level)));
        place(*id, at)
    }

    pub(crate) fn frame(&mut self, read: FrameRead, frame_interval_us: u64, held: Option<u64>) -> FrameOut {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        self.catch_up(&read.events);
        if std::mem::replace(&mut self.history_epoch, read.presentation_history_epoch) != read.presentation_history_epoch {
            self.planned = Default::default();
            self.scheduler.history_stepped();
        }
        if let Some(hidden) = self.replay.update(read.replay, &read.document, &read.interaction) {
            self.scheduler.hide_replay(hidden);
            self.planned = Default::default();
        }
        let lift = read.interaction.drag.as_ref().map(|drag| (drag.id, drag.stretch));
        let reuse = self.planned.as_ptr() == Arc::as_ptr(&read.document) && self.lift == lift
            && self.shown_view.as_ref().is_some_and(|(camera, size)| camera == &read.view.camera && *size == read.view.viewport);
        self.lift = lift;
        let mut plan = if reuse {
            RenderPlan { scenes: std::mem::take(&mut self.layout), changed: None }
        } else {
            self.scheduler.plan(&read.input())
        };
        #[cfg(test)]
        { self.planned_tiles += plan.scenes.iter().map(|s| s.tiles.len()).sum::<usize>(); }
        let mut frame = self.compose(&read, frame_interval_us, &mut plan, reuse);
        self.maps.entries.retain(|_, key| std::mem::take(&mut key.seen));
        frame.replay = self.replay.visible(&plan.scenes, read.view.viewport);
        if let Some(shown) = &mut frame.replay {
            self.replay.order_cards(shown, 0, &read.document.scene, &frame.pinned_embeds);
            for (page, layout) in frame.pages.iter().zip(&plan.scenes) {
                self.replay.order_cards(shown, page.page_id, &read.document.pages[layout.index].scene, &page.pinned_embeds);
            }
        }
        self.layout = plan.scenes;
        let partial = held.is_some() && held == self.list;
        self.list = Some(NEXT.fetch_add(1, Ordering::Relaxed));
        frame.tile_list = self.list;
        if reuse {
            frame.tiles_changed_only = partial;
            if !partial {
                frame.tiles.clone_from(&self.sheets[0].1);
                for (page, (_, tiles)) in frame.pages.iter_mut().zip(&self.sheets[1..]) {
                    page.tiles.clone_from(tiles);
                }
            }
        } else {
            self.planned = Arc::downgrade(&read.document);
            self.send_tiles(&mut frame, partial);
        }
        frame
    }

    fn send_tiles(&mut self, frame: &mut FrameOut, partial: bool) {
        let sheets = std::iter::once((0, &frame.tiles))
            .chain(frame.pages.iter().map(|page| (page.page_id, &page.tiles)));
        frame.tiles_changed_only = partial && self.sheets.len() == frame.pages.len() + 1
            && sheets.zip(&self.sheets).all(|((page, tiles), (old_page, old))| {
                page == *old_page && tiles.len() == old.len()
                    && tiles.iter().zip(old).all(|(a, b)| a.id == b.id && a.transform == b.transform)
            });
        self.sheets = std::iter::once((0, &mut frame.tiles))
            .chain(frame.pages.iter_mut().map(|page| (page.page_id, &mut page.tiles)))
            .enumerate().map(|(i, (page, tiles))| {
                if tiles.iter().any(|tile| tile.content_generation.is_none() || tile.cloned_from.is_some()) {
                    self.planned = Default::default();
                }
                let clean = tiles.iter().map(|tile| VisibleTile {
                    id: tile.id, transform: tile.transform, bounds: tile.bounds.clone(),
                    content_generation: tile.content_generation, cloned_from: tile.cloned_from, base: tile.base,
                    changed_mesh: None, changed_styles: None, added_mesh: None, added_styles: None, added_after: None,
                }).collect();
                if frame.tiles_changed_only {
                    let mut old = self.sheets[i].1.iter();
                    tiles.retain(|tile| {
                        let before = old.next().unwrap();
                        tile.content_generation.is_none() || tile.changed_mesh.is_some() || tile.added_mesh.is_some() || tile.added_after.is_some()
                            || tile.content_generation != before.content_generation || tile.cloned_from != before.cloned_from
                            || tile.base != before.base || tile.bounds != before.bounds
                    });
                }
                (page, clean)
            }).collect();
    }

    fn compose(&mut self, read: &FrameRead, frame_interval_us: u64, plan: &mut RenderPlan<MeshTile>, reuse: bool) -> FrameOut {
        let presentation_epoch = Some(self.presentation_scene_epoch.wrapping_add(read.presentation_history_epoch));
        let view_revision = Some(self.view_revision(&read.view));
        let rested = read.interaction.rested.map(|Rest { at: [x, y], linear: [xx, xy, yx, yy] }| RestedInk { x, y, xx, xy, yx, yy });
        let changed = plan.changed.map(|area| {
            let [left, top, right, bottom] = area.bounds;
            ChangedInk { left, top, right, bottom, only_added: area.only_added }
        });
        let FrameRead { document, view, interaction, .. } = &read;
        let assistant_pin = canvas_editor::project_assistant_pin(document, view).map(|pin| crate::api::AssistantPinOut {
            rect: pin.rect.map(Into::into),
            logical_width: pin.logical_width,
        });
        let [width, height] = view.viewport;
        let drag = interaction.drag.as_ref().map(|drag| (drag.pivot, drag.scale, drag.moved));
        let marks: EmbedMarks = (interaction.selection_page, &interaction.selected_embeds, drag, &read.minimized_recorders);
        let live = interaction.live.as_ref();
        if live.is_none_or(|active| active.stroke.style.dash.is_none()) {
            self.dashes = None;
        }
        if live.is_none() {
            self.growing = GrowingMesh::default();
        }

        if document.space_kind == SpaceKind::Infinite {
            let tiles: Vec<VisibleTile> = plan.scenes.iter_mut().flat_map(|scene| scene.tiles.drain(..)).map(VisibleTile::from).collect();
            let patched = self.patches.resolve(0, &document.scene);
            let pinned_embeds = pinned_frames(&document.scene, &document.assets, (&view.camera, view.viewport), 0, marks,
                if reuse { &self.sheets[0].1 } else { &tiles }, (&patched, &mut self.maps));
            let paper = &document.default_paper;
            let infinite_pattern = (paper.pattern != PaperPattern::Blank)
                .then(|| infinite_pattern(&view.camera, [width, height], paper.effective_spacing_mm()).into());
            let (active_mesh, active_style, active_fill, active_transform, positions) =
                self.active_stroke_frame(live, &view.camera, width, height, frame_interval_us);
            let selection = self.selection_out(read);
            return FrameOut {
                assistant_revision: read.assistant_revision,
                assistant_pin,
                replay: None,
                tile_list: None,
                tiles_changed_only: false,
                changed,
                mark: Some(self.mark(&view.camera, view.viewport)),
                presentation_epoch,
                view_revision,
                rested,
                pinned_embeds,
                floating_embeds: floating_frames(document),
                tiles,
                active_mesh,
                active_style,
                active_fill,
                active_transform,
                active_tip: positions.map(|p| p.0),
                active_last: positions.map(|p| p.1),
                selection,
                space_kind: SpaceKind::Infinite,
                infinite_paper: Some(PaperSpecOut::from(paper.clone())),
                infinite_pattern,
                pages: Vec::new(),
                active_page_index: 0,
                page_count: 0,
                last_page_bottom_y: None,
            };
        }

        let cam = &view.camera;
        let pages = &document.pages;
        let rects = page_rects(pages.iter().map(|page| (page.width_mm, page.height_mm)));
        let page_places: Vec<_> = pages.iter().map(|page| page.id).zip(rects.iter().copied()).collect();
        if !page_places.starts_with(&self.page_places)
            || pages[self.page_places.len()..].iter().any(|page| page.scene.has_ink())
        {
            self.mark = None;
        }
        self.page_places = page_places;
        let origin_zero = CanvasPos::default();
        let active_pos = live.and_then(|live| {
            let rect = pages.iter().zip(&rects).find(|(page, _)| page.id == live.page)?.1;
            tip_and_last(live, &page_camera_for(cam, *rect), width, height, frame_interval_us)
        });
        let last_page_bottom_y = rects.last().and_then(|rect| {
            let top = cam.canvas_to_screen(&origin_zero.shifted([rect[0], rect[1]]), width, height)[1];
            let bottom = top + (rect[3] - rect[1]) * cell_scale(0, cam.view_level, cam.zoom);
            bottom.is_finite().then(|| bottom.clamp(-1e9, 1e9) as f32)
        });

        let mut page_entries = Vec::with_capacity(plan.scenes.len());
        for (i, scene_plan) in plan.scenes.iter_mut().enumerate() {
            let page = &pages[scene_plan.index];
            let page_cam = &scene_plan.camera;
            let [tl0, tl1, br0, br1] = scene_plan.screen;
            let w_px = page.width_mm * PX_PER_MM;
            let h_px = page.height_mm * PX_PER_MM;
            let tiles: Vec<VisibleTile> = scene_plan.tiles.drain(..).map(VisibleTile::from).collect();
            let patched = self.patches.resolve(page.id, &page.scene);
            let pinned_embeds = pinned_frames(&page.scene, &document.assets, (page_cam, [width, height]), page.id, marks,
                if reuse { &self.sheets[i + 1].1 } else { &tiles }, (&patched, &mut self.maps));
            let screen_bound = |v: f64, fallback: f64| {
                if v.is_finite() { v.clamp(-1e6, width.max(height) + 1e6) as f32 } else { fallback as f32 }
            };
            let clamp_rect = if [tl0, tl1, br0, br1].iter().all(|v| v.is_finite() && v.abs() < 1e18) {
                vec![tl0 as f32, tl1 as f32, br0 as f32, br1 as f32]
            } else {
                vec![
                    screen_bound(tl0, -1e6),
                    screen_bound(tl1, -1e6),
                    screen_bound(br0, width + 1e6),
                    screen_bound(br1, height + 1e6),
                ]
            };
            let mut has_overflow = page.scene.has_overflow_beyond_rect(w_px, h_px);

            let (p_mesh, p_style, p_fill, p_transform) = match live.filter(|live| live.page == page.id) {
                Some(live) => {
                    let stroke = &live.stroke;
                    let s_scale = cell_scale(stroke.anchor.level, page_cam.view_level, page_cam.zoom);
                    let s_offset = page_cam.canvas_to_screen(&stroke.anchor, width, height);
                    let a_origin = stroke.anchor.relative_to(&origin_zero, 0, 1.0);
                    let a_scale0 = cell_scale(stroke.anchor.level, 0, 1.0);
                    if !a_scale0.is_finite()
                        || a_origin[0] + f64::from(stroke.bounds[0]) * a_scale0 < 0.0
                        || a_origin[1] + f64::from(stroke.bounds[1]) * a_scale0 < 0.0
                        || a_origin[0] + f64::from(stroke.bounds[2]) * a_scale0 > w_px
                        || a_origin[1] + f64::from(stroke.bounds[3]) * a_scale0 > h_px
                    {
                        has_overflow = true;
                    }
                    let tf = if large_enough(stroke.bounds, s_scale)
                        && on_screen(stroke.bounds, s_offset, s_scale, width, height)
                    {
                        canvas_render::Transform::new(s_scale, s_offset)
                    } else {
                        None
                    };
                    let (mesh, style, fill) = tf.map(|_| self.live_ink(live, frame_interval_us)).unwrap_or_default();
                    (mesh, style, fill, tf.map(Transform::from))
                }
                None => (Mesh::default(), None, None, None),
            };

            has_overflow |= pinned_embeds.iter().any(|e| {
                let (x, y, w, h) = (e.rect[0], e.rect[1], e.rect[2], e.rect[3]);
                x < f64::from(clamp_rect[0]) || y < f64::from(clamp_rect[1])
                    || x + w > f64::from(clamp_rect[2]) || y + h > f64::from(clamp_rect[3])
            });
            page_entries.push(PageFrameOut {
                pinned_embeds,
                page_id: page.id,
                page_number: (scene_plan.index + 1) as u32,
                rect_screen: clamp_rect,
                paper: page.paper.clone().into(),
                tiles,
                active_mesh: p_mesh,
                active_style: p_style,
                active_fill: p_fill,
                active_transform: p_transform,
                selection: None,
                has_overflow,
            });
        }

        let selection = self.selection_out(read);
        FrameOut {
            assistant_revision: read.assistant_revision,
            assistant_pin,
            replay: None,
            tile_list: None,
            tiles_changed_only: false,
            changed,
            mark: Some(self.mark(cam, view.viewport)),
            presentation_epoch,
            view_revision,
            rested,
            pinned_embeds: vec![],
            floating_embeds: floating_frames(document),
            tiles: Vec::new(),
            active_mesh: Mesh::default(),
            active_style: None,
            active_fill: None,
            active_transform: None,
            active_tip: active_pos.map(|p| p.0),
            active_last: active_pos.map(|p| p.1),
            selection,
            space_kind: SpaceKind::Pages,
            infinite_paper: None,
            infinite_pattern: None,
            pages: page_entries,
            active_page_index: view.active_page as u32,
            page_count: pages.len() as u32,
            last_page_bottom_y,
        }
    }

    fn selection_out(&mut self, read: &FrameRead) -> Option<SelectionOut> {
        let interaction = &read.interaction;
        let outline: Vec<f32> = interaction.lasso.iter().flat_map(|p| [p[0] as f32, p[1] as f32]).collect();
        let bounds: Vec<f32> = interaction.selection_box.map(|b| b.map(|v| v as f32).to_vec()).unwrap_or_default();
        if outline.is_empty() && bounds.is_empty() {
            return None;
        }
        let (pivot, scale, angle, moved) = match &interaction.drag {
            Some(drag) => (
                vec![drag.pivot[0] as f32, drag.pivot[1] as f32],
                drag.scale as f32,
                drag.angle as f32,
                vec![drag.moved[0] as f32, drag.moved[1] as f32],
            ),
            None => (Vec::new(), 1.0, 0.0, Vec::new()),
        };
        let (mesh, styles, lifted) = match self.scheduler.take_floating() {
            Some(Floating::Content(MeshTile { mesh, runs })) => {
                (Some(mesh), Some(runs.into_iter().map(StyleRun::from).collect()), None)
            }
            Some(Floating::Lifted(tiles)) => (None, None, Some(tiles.into_iter().map(VisibleTile::from).collect())),
            None => (None, None, None),
        };
        let stretch = interaction.drag.as_ref().and_then(|drag| {
            drag.stretch.map(|[x, y]| Stretch { drag: drag.id as u32, x, y })
        });
        let has_embed = !interaction.selected_embeds.is_empty();
        let has_ink = !interaction.selection.is_empty();
        let paper_color = read.document.pages.iter().find(|page| page.id == interaction.selection_page).map(|page| page.paper.paper_color);
        Some(SelectionOut { outline, bounds, mesh, styles, lifted, pivot, scale, angle, moved, has_embed, has_ink, stretch, paper_color })
    }
}

fn keep_outlines_only(mesh: &mut Mesh, styles: &[StyleRun]) {
    if !styles.is_empty() && styles.iter().all(|run| run.outline_count > 0) {
        mesh.vertices = Vec::new();
        mesh.indices = Vec::new();
    }
}

impl FrameOut {
    pub(crate) fn keep_outlines_only(&mut self) {
        let tiles = self.tiles.iter_mut().chain(self.pages.iter_mut().flat_map(|page| &mut page.tiles));
        for tile in tiles {
            let parts = [(&mut tile.changed_mesh, &tile.changed_styles), (&mut tile.added_mesh, &tile.added_styles)];
            for (mesh, styles) in parts {
                if let (Some(mesh), Some(styles)) = (mesh, styles) {
                    keep_outlines_only(mesh, styles);
                }
            }
        }
        if let Some(SelectionOut { mesh: Some(mesh), styles: Some(styles), .. }) = &mut self.selection {
            keep_outlines_only(mesh, styles);
        }
    }
}

#[cfg(test)]
#[derive(Default)]
pub(crate) struct Canvas {
    pub(crate) session: Session,
    pub(crate) frames: Frames,
}

#[cfg(test)]
impl std::ops::Deref for Canvas {
    type Target = Session;

    fn deref(&self) -> &Session {
        &self.session
    }
}

#[cfg(test)]
impl std::ops::DerefMut for Canvas {
    fn deref_mut(&mut self) -> &mut Session {
        &mut self.session
    }
}

#[cfg(test)]
impl Canvas {
    pub(crate) fn frame(&mut self, width: f64, height: f64, frame_interval_us: u64) -> FrameOut {
        let read = FrameRead::for_frame(&mut self.session, width, height);
        self.frames.frame(read, frame_interval_us, None)
    }

    pub(crate) fn defer_meshes(&mut self, tiles: Vec<u64>) {
        let read = FrameRead::of(&mut self.session);
        self.frames.defer_meshes(&read, tiles);
    }

    pub(crate) fn invalidate_tiles(&mut self) {
        let read = FrameRead::of(&mut self.session);
        self.frames.invalidate_tiles(&read);
    }

    pub(crate) fn acknowledge_retained_tiles(&mut self, acks: &[(u64, u64)]) {
        let read = FrameRead::of(&mut self.session);
        self.frames.acknowledge_retained_tiles(&read, acks);
    }

    pub(crate) fn tile_caches(&mut self) -> &std::collections::HashMap<u64, canvas_render::TileCache> {
        let read = FrameRead::of(&mut self.session);
        self.frames.catch_up(&read.events);
        self.frames.scheduler.sync(&read.input());
        self.frames.scheduler.caches()
    }

    pub(crate) fn save_document(&self, canvas_id: &[u8]) -> Result<Vec<u8>, String> {
        canvas_format::serialize(&self.session.snapshot_to_save(), &self.session.view.camera, canvas_id)
    }

    pub(crate) fn open_document(&mut self, bytes: &[u8]) -> Result<Vec<u8>, String> {
        let canvas_format::ParsedDocument { canvas_id, camera, tiles, bookmarks, meta } = canvas_format::parse(bytes)?;
        self.session.load(camera, canvas_format::snapshot_of(tiles, bookmarks, meta));
        Ok(canvas_id)
    }

    pub(crate) fn set_paper(&mut self, spec: crate::api::PaperSpecOut, all_pages: bool) -> Option<String> {
        self.session.set_paper(spec.into(), all_pages)
    }

    pub(crate) fn set_cover(&mut self, cover: crate::api::CoverSpecOut) -> Option<String> {
        self.session.set_cover(cover.into())
    }

    pub(crate) fn new_configured_canvas(&mut self, config: crate::api::NewCanvasConfig) {
        self.session.new_configured_canvas(config.into());
    }

    pub(crate) fn canvas_space_info(&self) -> crate::api::CanvasSpaceInfo {
        self.session.canvas_space_info().into()
    }

    pub(crate) fn list_pages(&self) -> Vec<crate::api::PageSummaryOut> {
        self.session.list_pages().into_iter().map(Into::into).collect()
    }

    pub(crate) fn export_snapshot(&self, viewport_w: f64, viewport_h: f64) -> crate::export::ExportSnapshotHandle {
        crate::api::export_snapshot_of(&self.session, viewport_w, viewport_h)
    }
}

#[cfg(test)]
mod tests {
    use canvas_editor::embeds::images::{AddAt, IntakeItem};
    use canvas_editor::embeds::LayerStep;
    use canvas_editor::pages::{CanvasConfig, CoverRequest};
    use canvas_editor::Tool;
    use canvas_model::asset::{sha256, ImageMime};
    use canvas_model::paper::{PaperSpec, SpaceKind};

    use super::*;

    const W: f64 = 1000.0;
    const H: f64 = 800.0;

    fn endless() -> Canvas {
        let mut canvas = Canvas::default();
        canvas.set_viewport(W, H);
        canvas
    }

    fn pages() -> Canvas {
        let mut canvas = endless();
        canvas.session.new_configured_canvas(CanvasConfig {
            space_kind: SpaceKind::Pages,
            page_width_mm: 210.0,
            page_height_mm: 297.0,
            infinite_zoom: false,
            default_paper: PaperSpec::default(),
            assets: vec![],
            cover: CoverRequest { has_cover: false, built_in_design: None, show_title: false, image_asset_id: None, pdf_page_index: None },
        });
        canvas.add_page(true);
        canvas.jump_to_page(0, 1);
        canvas
    }

    fn add_image(canvas: &mut Canvas, x: f64, y: f64) -> u32 {
        let bytes = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");
        let item = IntakeItem { bytes: bytes.as_slice().into(), mime: ImageMime::Png, width_px: 64, height_px: 48, name: "pic.png".into(), sha256: sha256(bytes) };
        let ticket = canvas.begin_add_images(AddAt::Point(x, y));
        canvas.add_images(&ticket, &[item]).added[0]
    }

    fn draw_line(canvas: &mut Canvas, id: u64, x0: f64, y0: f64, x1: f64, y1: f64) {
        canvas.set_tool(Tool::Draw);
        let t = id * 1000;
        canvas.pointer_down(id, x0, y0, None, t);
        canvas.pointer_move(id, x1, y1, None, t + 100);
        canvas.pointer_up(id, t + 200);
    }

    fn next(canvas: &mut Canvas, held: Option<u64>) -> FrameOut {
        let read = FrameRead::for_frame(&mut canvas.session, W, H);
        canvas.frames.frame(read, 8_333, held)
    }

    #[test]
    fn active_geometry_capacity() {
        use canvas_model::stroke::PenKind;
        use std::time::Instant;

        if std::env::var("CANVELIS_ACTIVE_GEOMETRY").as_deref() != Ok("1") { return; }
        if cfg!(debug_assertions) { panic!("use --release"); }
        for (tool, kind) in [(Tool::Draw, PenKind::Pressure), (Tool::Draw, PenKind::Dashed),
            (Tool::Highlight, PenKind::Pressure)] {
            for mut canvas in [endless(), pages()] {
                let paged = canvas.space_kind() == SpaceKind::Pages;
                if paged { canvas.jump_to_page(1, 1); }
                canvas.set_tool(tool);
                canvas.tools.pen_kind = kind;
                canvas.pointer_down(1, 500.0, 400.0, Some(0.5), 0);
                let mut renderers = [Frames::default(), Frames::for_painter()];
                let mut raw = Mesh::default();
                let mut i = 1_u64;
                for target in [1000, 10000, 100000] {
                    let mut times = [Vec::new(), Vec::new(), Vec::new()];
                    let mut bytes = [0; 3];
                    while i < target {
                        let t = i as f64 * 0.025;
                        canvas.pointer_move(1, 500.0 + 120.0 * t.sin(), 400.0 + 100.0 * (t * 1.5).sin(),
                            Some(0.5 + 0.3 * t.cos() as f32), i * 4000);
                        i += 1;
                        if target - i > 30 { continue; }
                        let read = FrameRead::for_frame(&mut canvas.session, W, H);
                        let live = read.interaction.live.as_ref().unwrap();
                        let mut pair = [Mesh::default(), Mesh::default(), Mesh::default()];
                        for offset in 0..3 {
                            let j = (i as usize + offset) % 3;
                            let start = Instant::now();
                            let (mesh, style, fill) = if j == 2 {
                                let highlight = live.stroke.style.kind == canvas_model::stroke::BrushKind::Highlight;
                                live.stroke.mesh_ink(&mut raw, live.prediction.then_some(8333), !highlight);
                                let style = live_style(&raw, live);
                                raw.vertices.clear();
                                raw.indices.clear();
                                (raw.clone(), style, None)
                            } else {
                                renderers[j].live_ink(live, 8333)
                            };
                            times[j].push(start.elapsed().as_nanos());
                            assert!(style.is_some() && fill.is_none());
                            bytes[j] = 4 * (mesh.vertices.len() + mesh.indices.len() +
                                mesh.outline_counts.len() + mesh.outline_points.len());
                            pair[j] = mesh;
                        }
                        assert!(!pair[1].outline_points.is_empty());
                        for mesh in &pair[1..] {
                            assert_eq!(pair[0].outline_points, mesh.outline_points);
                            assert_eq!(pair[0].outline_counts, mesh.outline_counts);
                        }
                    }
                    for (j, samples) in times.iter_mut().enumerate() {
                        let first = samples.remove(0);
                        samples.sort_unstable();
                        println!("active paged={paged} tool={tool:?} kind={kind:?} inputs={} path={} bytes={} first_ns={first} n=30 p50_ns={} p95_ns={}",
                            i, ["full", "painter", "outline_rebuild"][j], bytes[j], samples[14], samples[28]);
                    }
                }
            }
        }
    }

    #[test]
    fn painter_active_outlines_match_full_frames_through_prediction_and_turns() {
        use canvas_model::stroke::PenKind;

        fn active(frame: &FrameOut) -> (&Mesh, &StyleRun, Transform) {
            if frame.pages.is_empty() {
                return (&frame.active_mesh, frame.active_style.as_ref().unwrap(), frame.active_transform.unwrap());
            }
            assert_eq!(frame.active_mesh, Mesh::default());
            let mut live = frame.pages.iter().filter(|page| page.active_transform.is_some());
            let page = live.next().unwrap();
            assert!(live.next().is_none());
            (&page.active_mesh, page.active_style.as_ref().unwrap(), page.active_transform.unwrap())
        }

        for (tool, kind) in [(Tool::Draw, PenKind::Pressure), (Tool::Draw, PenKind::Fountain),
            (Tool::Draw, PenKind::Dashed), (Tool::Highlight, PenKind::Pressure)] {
            for mut canvas in [endless(), pages()] {
                let mut painter = Frames::for_painter();
                if canvas.space_kind() == SpaceKind::Pages {
                    canvas.jump_to_page(1, 1);
                }
                canvas.zoom_at(500.0, 400.0, 1.25);
                canvas.set_tool(tool);
                canvas.set_pen_style(0xFF38_BDF8, 8.0);
                canvas.tools.pen_kind = kind;
                canvas.pointer_down(1, 450.0, 400.0, Some(0.25), 0);
                for i in 0..=32_u64 {
                    if i > 0 {
                        let x = 450.0 + i.min(16) as f64 * 5.0;
                        let y = 400.0 + i.saturating_sub(16) as f64 * 4.0;
                        canvas.pointer_move(1, x, y, Some(0.25 + i as f32 / 48.0), i * 4_000);
                    }
                    if !matches!(i, 0 | 16 | 17 | 32) { continue; }
                    for prediction in [true, false] {
                        canvas.set_prediction(prediction);
                        let read = FrameRead::for_frame(&mut canvas.session, W, H);
                        let full = canvas.frames.frame(read.clone(), 8_333, None);
                        let mut shown = painter.frame(read, 8_333, None);
                        shown.keep_outlines_only();
                        assert_eq!(shown.pages.len(), full.pages.len());
                        for (page, reference) in shown.pages.iter().zip(&full.pages) {
                            assert_eq!(page.page_id, reference.page_id);
                            assert_eq!(page.active_transform, reference.active_transform);
                            assert_eq!(page.has_overflow, reference.has_overflow);
                        }
                        let xy = |p: ScreenPoint| [p.x, p.y];
                        assert_eq!(shown.active_tip.map(xy), full.active_tip.map(xy));
                        assert_eq!(shown.active_last.map(xy), full.active_last.map(xy));
                        if i == 32 {
                            assert_eq!(shown.active_tip.map(xy) != shown.active_last.map(xy), prediction);
                        }
                        let (expected, run, transform) = active(&full);
                        let (mesh, style, at) = active(&shown);
                        assert!(!expected.indices.is_empty() && !expected.outline_counts.is_empty());
                        assert!(mesh.vertices.is_empty() && mesh.indices.is_empty());
                        assert_eq!(mesh.outline_points, expected.outline_points);
                        assert_eq!(mesh.outline_counts, expected.outline_counts);
                        assert_eq!(*style, StyleRun { index_count: 0, ..run.clone() });
                        assert_eq!(at, transform);
                    }
                }
                canvas.cancel_stroke();
                let cleared = painter.frame(FrameRead::for_frame(&mut canvas.session, W, H), 8_333, None);
                assert!(painter.dashes.is_none());
                assert_eq!(cleared.active_mesh, Mesh::default());
                assert!(cleared.pages.iter().all(|page| page.active_mesh == Mesh::default()));
            }
        }
    }

    #[test]
    fn replay_hides_only_linked_ink_and_keeps_tiles_across_ticks() {
        let mut canvas = endless();
        draw_line(&mut canvas, 1, 100., 100., 200., 100.);
        let clock = Arc::new(canvas_editor::Recording::new(17));
        canvas.recording = Some(clock.clone());
        for i in 0..65 {
            clock.update(i * 100);
            draw_line(&mut canvas, i + 2, 100., 100., 200., 100.);
        }
        clock.stop(6500);
        let initial = next(&mut canvas, None);
        let mut read = FrameRead::for_frame(&mut canvas.session, W, H);
        read.replay = Some(17);
        let shown = canvas.frames.frame(read.clone(), 8333, None);
        assert_eq!(shown.replay.as_ref().unwrap().len(), 2);
        let paths = canvas.frames.replay.paths(0, None);
        assert_eq!(paths.len(), 63);
        assert_eq!(paths[1].start, 100);
        assert!(paths[0].points.len() > 2);
        let contours = |f: &FrameOut| f.tiles[0].changed_mesh.as_ref().unwrap().outline_counts.len();
        assert!(contours(&shown) < contours(&initial));
        let tick = canvas.frames.frame(read.clone(), 8333, shown.tile_list);
        assert!(tick.tiles_changed_only && tick.tiles.is_empty());
        read.interaction.hidden = vec![(0, 1)].into();
        read.interaction.selection_box = Some([100., 100., 200., 105.]);
        read.interaction.selection = read.interaction.hidden.clone();
        read.interaction.drag = Some(canvas_model::interaction::DragState {
            id: 1, pivot: [100., 200.], scale: 1., angle: 0., moved: [15., 5.], stretch: None,
        });
        let drag = canvas.frames.frame(read, 8333, None);
        assert!(drag.selection.unwrap().mesh.is_some());
        assert_eq!(canvas.frames.replay.paths(0, None)[0].start, 100);
        let restored = next(&mut canvas, None);
        assert!(restored.replay.is_none());
        assert_eq!(contours(&initial), contours(&restored));
        let mut read = FrameRead::for_frame(&mut canvas.session, W, H);
        read.replay = Some(17);
        canvas.frames.frame(read, 8333, None);
        canvas.frames.clear_replay();
        assert!(canvas.frames.replay.paths(0, None).is_empty());
        assert_eq!(contours(&initial), contours(&next(&mut canvas, None)));
    }

    fn next_like_a_fresh_painter(canvas: &mut Canvas, replay: Option<u64>, at: &str) -> bool {
        let mut read = FrameRead::for_frame(&mut canvas.session, W, H);
        read.replay = replay;
        let fresh = Frames::default().frame(read.clone(), 16_667, None);
        let kept = canvas.frames.frame(read, 16_667, None);
        let live = |frame: &FrameOut| std::iter::once((frame.active_mesh.clone(), frame.active_style.clone(), frame.active_transform))
            .chain(frame.pages.iter().map(|page| (page.active_mesh.clone(), page.active_style.clone(), page.active_transform)))
            .collect::<Vec<_>>();
        assert!(live(&kept) == live(&fresh), "live ink differs from a fresh painter: {at}");
        live(&kept).iter().any(|(mesh, ..)| !mesh.indices.is_empty())
    }

    fn scribble(canvas: &mut Canvas, id: u64, at: &str) {
        for i in 0..240_u64 {
            let t = i as f64;
            let turn = if i % 13 < 6 { 40.0 } else { -40.0 };
            let place = [480.0 + 90.0 * (t * 0.05).cos() + turn, 380.0 + 90.0 * (t * 0.07).sin()];
            let pressure = Some((0.55 + 0.45 * (t * 0.2).sin()) as f32);
            if i == 0 {
                canvas.pointer_down(id, place[0], place[1], pressure, 0);
            } else {
                canvas.pointer_move(id, place[0], place[1], pressure, i * 8_333);
            }
            if i == 120 { canvas.pan(15.0, -10.0); }
            assert!(next_like_a_fresh_painter(canvas, None, &format!("{at}, sample {i}")), "{at}: sample {i} shows no ink");
        }
    }

    #[test]
    fn live_ink_matches_a_fresh_painter_through_lift_cancel_undo_replay_and_replacement() {
        for (space, mut canvas) in [("endless", endless()), ("pages", pages())] {
            for prediction in [false, true] {
                canvas.set_tool(Tool::Draw);
                canvas.set_prediction(prediction);
                let at = |step: &str| format!("{space}, prediction {prediction}, {step}");
                scribble(&mut canvas, 1, &at("first"));
                canvas.pointer_up(1, 3_000_000);
                assert!(!next_like_a_fresh_painter(&mut canvas, None, &at("lifted")));
                scribble(&mut canvas, 2, &at("same path again"));
                canvas.cancel_stroke();
                assert!(!next_like_a_fresh_painter(&mut canvas, None, &at("cancelled")));
                canvas.undo();
                assert!(!next_like_a_fresh_painter(&mut canvas, None, &at("undone")));
                scribble(&mut canvas, 3, &at("after undo"));
                next_like_a_fresh_painter(&mut canvas, Some(17), &at("replaying"));
                canvas.pointer_up(3, 3_000_000);
                canvas.pointer_down(4, 400.0, 300.0, None, 0);
                for i in 1..60_u64 {
                    canvas.pointer_move(4, 400.0 + 4.0 * i as f64, 300.0 + (i % 2) as f64, None, i * 8_333);
                }
                assert!(next_like_a_fresh_painter(&mut canvas, None, &at("rough line")));
                assert!(canvas.straighten_stroke(), "{}", at("the line did not straighten"));
                assert!(next_like_a_fresh_painter(&mut canvas, None, &at("straightened")));
                canvas.pointer_up(4, 3_000_000);
                assert!(!next_like_a_fresh_painter(&mut canvas, None, &at("straight line lifted")));
            }
        }
    }

    #[test]
    fn writing_skips_planning_and_lift_sends_only_the_edited_tile() {
        let mut canvas = endless();
        for id in 1..=128 {
            canvas.infinite_scene_mut().start_fresh_tile();
            draw_line(&mut canvas, id, 300.0, 300.0, 310.0, 310.0);
        }
        let first = next(&mut canvas, None);
        assert_eq!(first.tiles.len(), 128);
        canvas.pointer_down(129, 300.0, 300.0, None, 129000);
        canvas.pointer_move(129, 310.0, 310.0, None, 129100);
        let writing = next(&mut canvas, first.tile_list);
        assert!(writing.tiles_changed_only && writing.tiles.is_empty());
        assert_eq!(canvas.frames.planned_tiles, 128);
        canvas.pointer_up(129, 129200);
        let lifted = next(&mut canvas, writing.tile_list);
        assert!(lifted.tiles_changed_only);
        assert_eq!(lifted.tiles.len(), 1);
        assert_eq!(lifted.tiles[0].id, first.tiles.last().unwrap().id);
        assert!(lifted.tiles[0].changed_mesh.is_some());
    }

    #[test]
    fn held_tiles_match_full_plans_through_edits_and_lost_frames() {
        for mut canvas in [endless(), pages()] {
            let mut reference = Frames::default();
            let mut generations = HashMap::new();
            let mut held = None;
            let mut lists: Vec<Vec<VisibleTile>> = Vec::new();
            let mut seed = 174_u64;
            let mut stepped = false;
            let mut lifted = false;
            let mut lost = false;
            for id in 1..=300 {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                let x = 400.0 + ((seed >> 32) % 140) as f64;
                let t = id * 1000;
                match (seed >> 24) % 12 {
                    0 => canvas.pan(5.0, -3.0),
                    1 => canvas.zoom_at(x, 400.0, if seed & 1 == 0 { 1.1 } else { 0.9 }),
                    2 => canvas.undo(),
                    3 => {
                        canvas.set_tool(Tool::EraseStroke);
                        canvas.pointer_down(id, x, 390.0, None, t);
                        canvas.pointer_move(id, x, 430.0, None, t + 100);
                        canvas.pointer_up(id, t + 200);
                    }
                    4 => {
                        canvas.set_tool(Tool::Select);
                        canvas.set_select_mode(canvas_editor::SelectMode::Rectangle);
                        canvas.clear_selection();
                        canvas.pointer_down(id, 320.0, 300.0, None, t);
                        canvas.pointer_move(id, 650.0, 500.0, None, t + 100);
                        canvas.pointer_up(id, t + 200);
                        if let Some(([l, top, r, b], _)) = canvas.selection_box() {
                            canvas.pointer_down(id, (l + r) / 2.0, (top + b) / 2.0, None, t + 300);
                            canvas.pointer_move(id, x, 420.0, None, t + 400);
                        }
                    }
                    5 if canvas.space_kind() == SpaceKind::Pages => { canvas.jump_to_page((seed & 1) as u32, 1); }
                    10 => {
                        draw_line(&mut canvas, id, 450.0, 400.0, 510.0, 400.0);
                        draw_line(&mut canvas, id + 500, 480.0, 380.0, 480.0, 420.0);
                        canvas.set_tool(Tool::Select);
                        canvas.clear_selection();
                        canvas.pointer_down(id, 480.0, 400.0, None, t + 300);
                        canvas.pointer_up(id, t + 400);
                        stepped |= canvas.reorder_selection(LayerStep::Down);
                    }
                    6..=9 => draw_line(&mut canvas, id, x, 400.0, x + 20.0, 410.0),
                    _ => {}
                }
                let read = FrameRead::for_frame(&mut canvas.session, W, H);
                lifted |= read.interaction.drag.is_some();
                reference.planned = Default::default();
                let full = reference.frame(read.clone(), 8_333, None);
                let sent = canvas.frames.frame(read, 8_333, held);
                canvas.pointer_up(id, t + 500);
                if lost { assert!(!sent.tiles_changed_only); }
                lost = seed.is_multiple_of(7);
                if lost { continue; }
                held = sent.tile_list;
                let sheets = |frame: FrameOut| std::iter::once(frame.tiles)
                    .chain(frame.pages.into_iter().map(|page| page.tiles)).collect::<Vec<_>>();
                if sent.tiles_changed_only {
                    let updates = sheets(sent);
                    assert_eq!(lists.len(), updates.len());
                    for (tiles, changes) in lists.iter_mut().zip(updates) {
                        for tile in tiles.iter_mut() {
                            tile.changed_mesh = None;
                            tile.changed_styles = None;
                            tile.added_mesh = None;
                            tile.added_styles = None;
                            tile.added_after = None;
                        }
                        for tile in changes {
                            let at = tiles.iter().position(|old| old.id == tile.id).unwrap();
                            tiles[at] = tile;
                        }
                    }
                } else {
                    lists = sheets(sent);
                }
                let mut expected = sheets(full);
                for (sheet, actual) in expected.iter_mut().zip(&lists) {
                    for (tile, got) in sheet.iter_mut().zip(actual) {
                        if let Some(generation) = tile.content_generation {
                            tile.content_generation = *generations.entry(generation).or_insert(got.content_generation);
                        }
                    }
                }
                assert_eq!(lists, expected, "step {id}");
            }
            assert!(stepped);
            assert!(lifted);
        }
    }

    fn ink_from(embeds: &[EmbedFrame], id: u32) -> Option<u32> {
        embeds.iter().find(|e| e.id == id).unwrap().ink_from
    }

    #[test]
    fn replay_keeps_opaque_card_between_earlier_and_later_ink() {
        let mut canvas = endless();
        let clock = Arc::new(canvas_editor::Recording::new(17));
        canvas.recording = Some(clock.clone());
        draw_line(&mut canvas, 1, 530., 450., 570., 450.);
        clock.stop(100);
        draw_line(&mut canvas, 2, 550., 430., 550., 470.);
        let card = add_image(&mut canvas, 550., 450.);
        draw_line(&mut canvas, 3, 530., 450., 570., 450.);
        let mut read = FrameRead::for_frame(&mut canvas.session, W, H);
        read.replay = Some(17);
        let frame = canvas.frames.frame(read, 8333, None);
        assert_eq!(frame.pinned_embeds[0].id, card);
        let groups = frame.replay.unwrap();
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0].cards_below, Some(0));
        assert_eq!(groups[1].cards_below, None);
        assert_eq!(canvas.frames.replay.paths(groups[0].index, None)[1].count, 0);
    }

    #[test]
    fn replay_keeps_later_ink_over_filled_text_even_away_from_the_recorded_stroke() {
        let mut canvas = endless();
        let clock = Arc::new(canvas_editor::Recording::new(17));
        canvas.recording = Some(clock.clone());
        draw_line(&mut canvas, 1, 530., 450., 570., 450.);
        clock.stop(100);
        draw_line(&mut canvas, 2, 550., 430., 550., 470.);
        assert!(canvas.start_text(520., 420.));
        let text = canvas_model::embed::TextEmbed::new("Title".into(), 0xff000000, 16., 0.)
            .with_background(Some(0xffffffff));
        let id = canvas.add_text(text, 120., 80.).unwrap();
        draw_line(&mut canvas, 3, 600., 480., 620., 480.);
        let mut read = FrameRead::for_frame(&mut canvas.session, W, H);
        read.replay = Some(17);
        let frame = canvas.frames.frame(read, 8333, None);
        assert_eq!(ink_from(&frame.pinned_embeds, id), Some(0));
        let groups = frame.replay.unwrap();
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0].cards_below, Some(0));
        assert_eq!(groups[1].cards_below, None);
        assert_eq!(canvas.frames.replay.paths(groups[1].index, None)[0].count, 0);
    }

    #[test]
    fn raised_embed_over_old_ink_sets_ink_from_and_nothing_under_stays_empty() {
        let mut canvas = endless();
        draw_line(&mut canvas, 1, 480.0, 400.0, 520.0, 400.0);
        let over = add_image(&mut canvas, 500.0, 400.0);
        let alone = add_image(&mut canvas, 500.0, 400.0);

        let before = canvas.frame(W, H, 8_333);
        assert_eq!(ink_from(&before.pinned_embeds, over), Some(1));
        assert_eq!(ink_from(&before.pinned_embeds, alone), Some(1));

        assert!(canvas.reorder_embed(over, LayerStep::Top));
        assert!(canvas.reorder_embed(alone, LayerStep::Top));
        assert!(canvas.resize_pinned_embed(alone, [150.0, 150.0, 64.0, 48.0], None, true));
        let raised = canvas.frame(W, H, 8_333);
        assert_eq!(raised.tiles.len(), 1);
        assert_eq!(ink_from(&raised.pinned_embeds, over), Some(1));
        assert_eq!(ink_from(&raised.pinned_embeds, alone), None);

        draw_line(&mut canvas, 2, 480.0, 400.0, 520.0, 400.0);
        let after = canvas.frame(W, H, 8_333);
        assert_eq!(after.tiles.len(), 2);
        assert_eq!(ink_from(&after.pinned_embeds, over), Some(1));
        assert_eq!(ink_from(&after.pinned_embeds, alone), None);
    }

    #[test]
    fn card_touching_older_raised_card_also_gets_ink_from() {
        let mut canvas = endless();
        draw_line(&mut canvas, 1, 375.0, 400.0, 385.0, 400.0);
        let a = add_image(&mut canvas, 400.0, 400.0);
        assert!(!canvas.reorder_embed(a, LayerStep::Top));
        let b = add_image(&mut canvas, 445.0, 400.0);

        let frame = canvas.frame(W, H, 8_333);
        assert_eq!(ink_from(&frame.pinned_embeds, a), Some(1));
        assert_eq!(ink_from(&frame.pinned_embeds, b), Some(1));

        draw_line(&mut canvas, 2, 500.0, 400.0, 520.0, 400.0);
        let frame = canvas.frame(W, H, 8_333);
        assert_eq!(frame.tiles.len(), 2);
        assert_eq!(ink_from(&frame.pinned_embeds, a), Some(1));
        assert_eq!(ink_from(&frame.pinned_embeds, b), Some(1));

        assert!(canvas.reorder_embed(a, LayerStep::Bottom));
        assert!(canvas.reorder_embed(b, LayerStep::Bottom));
        canvas.set_tool(Tool::EraseStroke);
        canvas.pointer_down(3, 380.0, 390.0, None, 3000);
        canvas.pointer_move(3, 380.0, 410.0, None, 3100);
        canvas.pointer_up(3, 3200);
        let cleared = canvas.frame(W, H, 8_333);
        assert_eq!(ink_from(&cleared.pinned_embeds, a), None);
        assert_eq!(ink_from(&cleared.pinned_embeds, b), None);
    }

    #[test]
    fn ink_from_works_on_pages_canvas() {
        let mut canvas = pages();
        draw_line(&mut canvas, 1, 480.0, 400.0, 520.0, 400.0);
        let a = add_image(&mut canvas, 500.0, 400.0);
        assert!(!canvas.reorder_embed(a, LayerStep::Top));
        draw_line(&mut canvas, 2, 480.0, 400.0, 520.0, 400.0);
        let b = add_image(&mut canvas, 500.0, 400.0);
        assert!(!canvas.reorder_embed(b, LayerStep::Top));
        assert!(canvas.resize_pinned_embed(b, [500.0, 200.0, 64.0, 48.0], None, true));

        let frame = canvas.frame(W, H, 8_333);
        let page = &frame.pages[0];
        assert_eq!(page.tiles.len(), 2);
        assert_eq!(ink_from(&page.pinned_embeds, a), Some(1));
        assert_eq!(ink_from(&page.pinned_embeds, b), None);
    }

    #[test]
    fn writing_ten_strokes_elsewhere_runs_patch_search_zero_more_times() {
        let mut canvas = endless();
        draw_line(&mut canvas, 1, 180.0, 400.0, 220.0, 400.0);
        let over = add_image(&mut canvas, 200.0, 400.0);
        let clear = add_image(&mut canvas, 200.0, 400.0);
        assert!(canvas.reorder_embed(over, LayerStep::Top));
        assert!(canvas.reorder_embed(clear, LayerStep::Top));
        assert!(canvas.resize_pinned_embed(clear, [800.0, 200.0, 64.0, 48.0], None, true));

        let first = canvas.frame(W, H, 8_333);
        assert_eq!(ink_from(&first.pinned_embeds, over), Some(1));
        assert_eq!(ink_from(&first.pinned_embeds, clear), None);
        let before = canvas.frames.patch_searches();
        assert!(before > 0);

        for i in 0..10_u64 {
            let x = 600.0 + i as f64 * 20.0;
            draw_line(&mut canvas, 10 + i, x, 600.0, x + 10.0, 620.0);
            let frame = canvas.frame(W, H, 8_333);
            assert_eq!(ink_from(&frame.pinned_embeds, over), Some(1));
            assert_eq!(ink_from(&frame.pinned_embeds, clear), None);
        }
        assert_eq!(canvas.frames.patch_searches(), before);
    }

    #[test]
    fn patch_cache_walks_tiles_linearly_and_skips_when_unraised() {
        let mut unraised = endless();
        for i in 0..50_usize {
            let x = 100.0 + (i % 10) as f64 * 80.0;
            let y = 100.0 + (i / 10) as f64 * 120.0;
            add_image(&mut unraised, x, y);
        }
        for i in 0..200_u64 {
            let x = 80.0 + (i % 10) as f64 * 80.0;
            let y = 100.0 + (i % 5) as f64 * 120.0;
            unraised.session.infinite_scene_mut().start_fresh_tile();
            draw_line(&mut unraised, i + 1, x - 20.0, y, x + 20.0, y);
        }
        assert_eq!(unraised.snapshot().scene.embeds.len(), 50);
        assert_eq!(unraised.snapshot().scene.tiles().len(), 200);
        let first = unraised.frame(W, H, 8_333);
        assert!(first.pinned_embeds.iter().all(|e| e.ink_from.is_none()));
        unraised.pan(25.0, -15.0);
        let before = unraised.frames.patch_tile_checks();
        let second = unraised.frame(W, H, 8_333);
        assert!(second.pinned_embeds.iter().all(|e| e.ink_from.is_none()));
        assert_eq!(unraised.frames.patch_tile_checks() - before, 0);

        let mut raised = endless();
        let mut embeds = Vec::with_capacity(50);
        for i in 0..50_usize {
            let x = 100.0 + (i % 10) as f64 * 80.0;
            let y = 100.0 + (i / 10) as f64 * 120.0;
            embeds.push(add_image(&mut raised, x, y));
        }
        for i in 0..100_u64 {
            let x = 80.0 + (i % 10) as f64 * 80.0;
            let y = 100.0 + (i / 10 % 5) as f64 * 120.0;
            raised.session.infinite_scene_mut().start_fresh_tile();
            draw_line(&mut raised, i + 1, x - 20.0, y, x + 20.0, y);
        }
        for &id in &embeds[0..10] {
            assert!(raised.reorder_embed(id, LayerStep::Top));
        }
        for i in 100..150_u64 {
            let x = 80.0 + (i % 10) as f64 * 80.0;
            let y = 100.0 + (i / 10 % 5) as f64 * 120.0;
            raised.session.infinite_scene_mut().start_fresh_tile();
            draw_line(&mut raised, i + 1, x - 20.0, y, x + 20.0, y);
        }
        for &id in &embeds[10..20] {
            assert!(raised.reorder_embed(id, LayerStep::Top));
        }
        for i in 150..200_u64 {
            let x = 80.0 + (i % 10) as f64 * 80.0;
            let y = 100.0 + (i / 10 % 5) as f64 * 120.0;
            raised.session.infinite_scene_mut().start_fresh_tile();
            draw_line(&mut raised, i + 1, x - 20.0, y, x + 20.0, y);
        }
        assert_eq!(raised.snapshot().scene.embeds.len(), 50);
        assert_eq!(raised.snapshot().scene.tiles().len(), 200);
        let first = raised.frame(W, H, 8_333);
        assert!(first.pinned_embeds.iter().any(|e| e.ink_from.is_some()));
        raised.pan(25.0, -15.0);
        let checks_before = raised.frames.patch_tile_checks();
        let searches_before = raised.frames.patch_searches();
        let second = raised.frame(W, H, 8_333);
        assert_eq!(raised.frames.patch_searches() - searches_before, 0);
        assert!(raised.frames.patch_tile_checks() - checks_before <= 50 + 200);
        assert!(second.pinned_embeds.iter().any(|e| e.ink_from.is_some()));
    }

    #[test]
    fn embed_frame_marks_text_and_alpha_png_as_see_through_only() {
        let mut canvas = endless();
        let add_bytes = |canvas: &mut Canvas, bytes: &[u8], mime: ImageMime, name: &str, x: f64| -> u32 {
            let item = IntakeItem { bytes: bytes.into(), mime, width_px: 64, height_px: 48, name: name.into(), sha256: sha256(bytes) };
            let ticket = canvas.begin_add_images(AddAt::Point(x, 200.0));
            canvas.add_images(&ticket, &[item]).added[0]
        };
        let opaque = add_bytes(&mut canvas, include_bytes!("../../test/fixtures/embeds/clean/opaque.png"), ImageMime::Png, "opaque.png", 100.0);
        let alpha = add_bytes(&mut canvas, include_bytes!("../../test/fixtures/embeds/clean/transparent.png"), ImageMime::Png, "alpha.png", 250.0);
        let jpeg = add_bytes(&mut canvas, include_bytes!("../../test/fixtures/embeds/clean/baseline.jpg"), ImageMime::Jpeg, "photo.jpg", 400.0);
        let damaged = add_bytes(&mut canvas, include_bytes!("../../test/fixtures/embeds/clean/transparent.png"), ImageMime::Png, "broken.png", 550.0);
        canvas.session.infinite_scene_mut().embeds.iter_mut().find(|e| e.id == damaged).unwrap().damaged = true;
        canvas.session.publish();
        assert!(canvas.start_text(700.0, 200.0));
        let text = canvas.add_text(canvas_model::embed::TextEmbed::new("Hi".into(), 0xFF00_0000, 16.0, 0.0), 80.0, 40.0).unwrap();

        let frame = canvas.frame(W, H, 8_333);
        let see = |id: u32| frame.pinned_embeds.iter().find(|e| e.id == id).unwrap().see_through;
        assert!(!see(opaque));
        assert!(see(alpha));
        assert!(!see(jpeg));
        assert!(!see(damaged));
        assert!(see(text));
    }

    #[test]
    fn layer_steps_match_a_list_through_writing_erasing_history_and_reopen() {
        for mut canvas in [endless(), pages()] {
            canvas.frame(W, H, 0);
            let mut seed = 76_u64;
            let mut list = Vec::<u32>::new();
            let mut undo = Vec::new();
            let mut redo = Vec::new();
            for id in 1..=250_u64 {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                let mut before = list.clone();
                let op = (seed >> 32) % 13;
                let t = id * 1000;
                match op {
                    0 => {
                        let bytes = canvas.save_document(&[7; 16]).unwrap();
                        canvas.open_document(&bytes).unwrap();
                        canvas.frame(W, H, 0);
                        undo.clear();
                        redo.clear();
                    }
                    1 => if let Some(old) = undo.pop() {
                        redo.push(list);
                        list = old;
                        canvas.undo();
                    },
                    2 => if let Some(new) = redo.pop() {
                        undo.push(list);
                        list = new;
                        canvas.redo();
                    },
                    3 if !list.is_empty() => {
                        canvas.set_tool(Tool::EraseStroke);
                        canvas.pointer_down(id, 500.0, 380.0, None, t);
                        canvas.pointer_move(id, 500.0, 420.0, None, t + 100);
                        canvas.pointer_up(id, t + 200);
                        list.clear();
                    }
                    4..=7 if list.len() > 1 => {
                        canvas.clear_selection();
                        canvas.set_tool(Tool::Select);
                        canvas.pointer_down(id, 500.0, 400.0, None, t);
                        canvas.pointer_up(id, t + 100);
                        let step = if op.is_multiple_of(2) { LayerStep::Down } else { LayerStep::Bottom };
                        assert!(canvas.reorder_selection(step), "{id}");
                        let last = list.pop().unwrap();
                        list.insert(if step == LayerStep::Down { list.len() - 1 } else { 0 }, last);
                        if op >= 6 {
                            undo.push(before);
                            before = list.clone();
                            assert!(canvas.reorder_selection(if op == 6 { LayerStep::Top } else { LayerStep::Up }));
                            let index = list.iter().position(|&c| c == last).unwrap();
                            list.swap(index, index + 1);
                        }
                    }
                    _ => {
                        canvas.set_pen_style(id as u32, 3.0);
                        draw_line(&mut canvas, id, 450.0, 400.0, 550.0, 400.0);
                        list.push(id as u32);
                    }
                }
                if op >= 3 && list != before {
                    undo.push(before);
                    redo.clear();
                }
                let snapshot = canvas.snapshot();
                let scene = snapshot.pages.first().map_or(&snapshot.scene, |p| &p.scene);
                let actual: Vec<_> = scene.drawing_tiles().flat_map(|t| t.strokes.iter().map(|s| s.style.color & 255)).collect();
                assert_eq!(actual, list, "operation {op} at {id}");
            }
        }
    }
}
