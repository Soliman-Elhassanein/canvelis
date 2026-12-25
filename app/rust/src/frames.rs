use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use canvas_editor::{SceneEvent, Session};
use canvas_mesh::{add_run, MeshProducer, MeshTile};
use canvas_model::coords::{cell_scale, Camera, CanvasPos};
use canvas_model::document::DocumentSnapshot;
use canvas_model::embed::EmbedPlace;
use canvas_model::interaction::{InteractionSnapshot, LiveStroke, Rest};
use canvas_model::paper::{infinite_pattern, page_camera_for, page_rects, PaperPattern, SpaceKind, PX_PER_MM};
use canvas_model::scene::{large_enough, Scene};
use canvas_model::view::ViewState;
use canvas_render::{Floating, FrameInput, Scheduler};

use crate::api::{ChangedInk, EmbedFrame, FloatingEmbedOut, FrameOut, InkMark, PageFrameOut, PaperSpecOut, RestedInk, ScreenPoint, SelectionOut, Stretch};
use crate::scene::{StyleRun, Transform, VisibleTile};
use crate::stroke::Mesh;

pub(crate) struct FrameRead {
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

type EmbedMarks<'a> = (u64, &'a [u32], Option<([f64; 2], f64, [f64; 2])>);

fn pinned_frames(scene: &Scene, camera: &Camera, viewport: [f64; 2], pid: u64, marks: EmbedMarks) -> Vec<EmbedFrame> {
    let (marked, ids, drag) = marks;
    scene.visible_embeds(camera, viewport).into_iter().map(|(embed, mut rect)| {
        let selected = marked == pid && ids.contains(&embed.id);
        if let (true, Some((p, k, d))) = (selected, drag) {
            rect = [p[0] + k * (rect[0] - p[0]) + d[0], p[1] + k * (rect[1] - p[1]) + d[1], rect[2] * k, rect[3] * k];
        }
        EmbedFrame {
            id: embed.id, name: embed.name.clone(), asset_id: embed.content.asset_id().unwrap_or(0), text_stamp: embed.content.text().map_or(0, |text| text.stamp), kind: embed.content.kind(), damaged: embed.damaged, selected,
            page_width: match embed.place { EmbedPlace::Pinned { window, .. } | EmbedPlace::Floating { window, .. } => window },
            rect: rect.map(|v| v.clamp(-1e30, 1e30) as f32).to_vec(),
        }
    }).collect()
}

fn floating_frames(document: &DocumentSnapshot) -> Vec<FloatingEmbedOut> {
    document.floating_embeds.iter().filter_map(|e| {
        let EmbedPlace::Floating { rect, window, state } = e.place else { return None; };
        Some(FloatingEmbedOut { id: e.id, asset_id: e.content.asset_id().unwrap_or(0), kind: e.content.kind(), name: e.name.clone(), page_width: window, rect: rect.to_vec(), state, damaged: e.damaged })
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
    Option<Transform>,
    Option<(ScreenPoint, ScreenPoint)>,
);

#[cfg(not(feature = "lock-hooks"))]
type Producer = MeshProducer;
#[cfg(feature = "lock-hooks")]
type Producer = crate::lock_hooks::Paused<MeshProducer>;

#[derive(Default)]
pub(crate) struct Frames {
    scheduler: Scheduler<Producer>,
    pub(crate) active_mesh: Mesh,
    presentation_scene_epoch: u64,
    shown_view: Option<(Camera, [f64; 2])>,
    view_revision: u32,
    history_epoch: u64,
    mark: Option<(u64, CanvasPos)>,
    page_places: Vec<(u64, [f64; 4])>,
}

impl Frames {
    pub(crate) fn for_painter() -> Self {
        let producer = MeshProducer::outlines_only();
        #[cfg(feature = "lock-hooks")]
        let producer = crate::lock_hooks::Paused::new(producer);
        Self { scheduler: Scheduler::new(producer), ..Self::default() }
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
            match *event {
                SceneEvent::Replaced => {
                    self.presentation_scene_epoch = self.presentation_scene_epoch.wrapping_add(1);
                    self.scheduler.clear();
                    self.mark = None;
                }
                SceneEvent::PageRemoved(id) => {
                    self.presentation_scene_epoch = self.presentation_scene_epoch.wrapping_add(1);
                    self.scheduler.forget(id);
                }
                SceneEvent::PaperChanged(id) => self.scheduler.invalidate_page(id),
            }
        }
    }

    pub(crate) fn invalidate_tiles(&mut self, read: &FrameRead) {
        self.catch_up(&read.events);
        self.scheduler.invalidate(&read.input());
    }

    pub(crate) fn acknowledge_retained_tiles(&mut self, read: &FrameRead, acks: &[(u64, u64)]) {
        self.catch_up(&read.events);
        self.scheduler.acknowledge_retained_tiles(acks);
    }

    pub(crate) fn defer_meshes(&mut self, read: &FrameRead, tiles: Vec<u64>) {
        self.catch_up(&read.events);
        self.scheduler.defer(&read.input(), tiles);
    }

    pub(crate) fn visible_tiles(&mut self, read: &FrameRead) -> Vec<VisibleTile> {
        self.catch_up(&read.events);
        self.scheduler.tiles(&read.input()).into_iter().map(VisibleTile::from).collect()
    }

    fn active_stroke_frame(
        &mut self,
        live: Option<&LiveStroke>,
        cam: &Camera,
        width: f64,
        height: f64,
        frame_interval_us: u64,
    ) -> ActiveStrokeParts {
        self.active_mesh.clear();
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
            let transform = canvas_render::Transform::new(scale, offset)?;
            stroke.mesh(&mut self.active_mesh, live.prediction.then_some(frame_interval_us));
            Some(transform.into())
        });
        let active_mesh = self.active_mesh.clone();
        let active_style = live.filter(|_| active_transform.is_some()).and_then(|live| live_style(&active_mesh, live));
        let positions = live.and_then(|live| tip_and_last(live, cam, width, height, frame_interval_us));
        (active_mesh, active_style, active_transform, positions)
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

    pub(crate) fn frame(&mut self, read: FrameRead, frame_interval_us: u64) -> FrameOut {
        self.catch_up(&read.events);
        if std::mem::replace(&mut self.history_epoch, read.presentation_history_epoch) != read.presentation_history_epoch {
            self.scheduler.history_stepped();
        }
        let presentation_epoch = Some(self.presentation_scene_epoch.wrapping_add(read.presentation_history_epoch));
        let view_revision = Some(self.view_revision(&read.view));
        let rested = read.interaction.rested.map(|Rest { at: [x, y], linear: [xx, xy, yx, yy] }| RestedInk { x, y, xx, xy, yx, yy });
        let plan = self.scheduler.plan(&read.input());
        let changed = plan.changed.map(|area| {
            let [left, top, right, bottom] = area.bounds;
            ChangedInk { left, top, right, bottom, only_added: area.only_added }
        });
        let FrameRead { document, view, interaction, .. } = &read;
        let [width, height] = view.viewport;
        let drag = interaction.drag.as_ref().map(|drag| (drag.pivot, drag.scale, drag.moved));
        let marks: EmbedMarks = (interaction.selection_page, &interaction.selected_embeds, drag);
        let live = interaction.live.as_ref();

        if document.space_kind == SpaceKind::Infinite {
            let tiles = plan.scenes.into_iter().flat_map(|scene| scene.tiles).map(VisibleTile::from).collect();
            let pinned_embeds = pinned_frames(&document.scene, &view.camera, view.viewport, 0, marks);
            let paper = &document.default_paper;
            let infinite_pattern = (paper.pattern != PaperPattern::Blank)
                .then(|| infinite_pattern(&view.camera, [width, height], paper.effective_spacing_mm()).into());
            let (active_mesh, active_style, active_transform, positions) =
                self.active_stroke_frame(live, &view.camera, width, height, frame_interval_us);
            let selection = self.selection_out(interaction);
            return FrameOut {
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
        for scene_plan in plan.scenes {
            let page = &pages[scene_plan.index];
            let page_cam = &scene_plan.camera;
            let [tl0, tl1, br0, br1] = scene_plan.screen;
            let w_px = page.width_mm * PX_PER_MM;
            let h_px = page.height_mm * PX_PER_MM;
            let pinned_embeds = pinned_frames(&page.scene, page_cam, [width, height], page.id, marks);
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
            let tiles = scene_plan.tiles.into_iter().map(VisibleTile::from).collect();
            let mut has_overflow = page.scene.has_overflow_beyond_rect(w_px, h_px);

            let (p_mesh, p_style, p_transform) = match live.filter(|live| live.page == page.id) {
                Some(live) => {
                    let stroke = &live.stroke;
                    self.active_mesh.clear();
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
                        canvas_render::Transform::new(s_scale, s_offset).inspect(|_| {
                            stroke.mesh(&mut self.active_mesh, live.prediction.then_some(frame_interval_us));
                        })
                    } else {
                        None
                    };
                    let mesh = self.active_mesh.clone();
                    let style = tf.and_then(|_| live_style(&mesh, live));
                    (mesh, style, tf.map(Transform::from))
                }
                None => (Mesh::default(), None, None),
            };

            has_overflow |= pinned_embeds.iter().any(|e| {
                let (x, y, w, h) = (e.rect[0], e.rect[1], e.rect[2], e.rect[3]);
                x < clamp_rect[0] || y < clamp_rect[1]
                    || x + w > clamp_rect[2] || y + h > clamp_rect[3]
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
                active_transform: p_transform,
                selection: None,
                has_overflow,
            });
        }

        let selection = self.selection_out(interaction);
        FrameOut {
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

    fn selection_out(&mut self, interaction: &InteractionSnapshot) -> Option<SelectionOut> {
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
        Some(SelectionOut { outline, bounds, mesh, styles, lifted, pivot, scale, angle, moved, has_embed, has_ink, stretch })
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

#[derive(Default)]
pub(crate) struct Canvas {
    pub(crate) session: Session,
    pub(crate) frames: Frames,
}

impl std::ops::Deref for Canvas {
    type Target = Session;

    fn deref(&self) -> &Session {
        &self.session
    }
}

impl std::ops::DerefMut for Canvas {
    fn deref_mut(&mut self) -> &mut Session {
        &mut self.session
    }
}

impl Canvas {
    pub(crate) fn frame(&mut self, width: f64, height: f64, frame_interval_us: u64) -> FrameOut {
        let read = FrameRead::for_frame(&mut self.session, width, height);
        self.frames.frame(read, frame_interval_us)
    }
}

#[cfg(test)]
impl Canvas {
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
