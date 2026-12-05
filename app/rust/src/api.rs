use std::collections::HashMap;
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use crate::canvas_file::{self, CanvasHandle, CreateError, OpenError, RenameError, SaveOutcome};
use crate::coords::{cell_scale, Camera};
use crate::document::{self, DocumentClass, DocumentTile};
use crate::exact::{covered, drawn};
use crate::preview::{self, PreviewOut};
use crate::readout;
use crate::scene::{add_run, large_enough, on_screen, Change, EraseMode, Scene, StyleRun, Transform, VisibleTile};
use crate::stroke::{BrushKind, Mesh, Stroke, StrokeStyle, DEFAULT_HIGHLIGHTER_COLOR,
    HIGHLIGHTER_WIDTH_PX, MAX_SMOOTHING, PEN_WIDTH_PX};

/// Eraser radius in logical pixels at the current view.
pub const ERASER_RADIUS_PX: f64 = 8.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tool {
    Draw,
    Highlight,
    ErasePart,
    EraseStroke,
}

#[derive(Clone, Debug)]
pub struct FrameOut {
    pub tiles: Vec<VisibleTile>,
    pub active_mesh: Mesh,
    /// How to paint `active_mesh`, covering all of it; present whenever it is drawn.
    pub active_style: Option<StyleRun>,
    pub active_transform: Option<Transform>,
    pub active_tip: Option<ScreenPoint>,
    pub active_last: Option<ScreenPoint>,
}

#[derive(Clone, Copy, Debug)]
pub struct ScreenPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Clone, Debug)]
pub struct CheckResult {
    pub name: String,
    pub depth: String,
    pub error_px: f64,
}

#[flutter_rust_bridge::frb(ignore)]
pub struct Core {
    pub camera: Camera,
    scene: Scene,
    active: Option<(u64, Stroke)>,
    erasing: Option<Erasing>,
    tool: Tool,
    /// The pen and the highlighter: color, then width in screen pixels when a stroke starts.
    pen: (u32, f32),
    highlighter: (u32, f32),
    smoothing: usize,
    undo: Vec<Vec<Change>>,
    redo: Vec<Vec<Change>>,
    prediction: bool,
    active_mesh: Mesh,
    viewport: [f64; 2],
}

struct Erasing {
    id: u64,
    last: [f64; 2],
    mode: EraseMode,
    changes: Vec<Change>,
}

impl Default for Core {
    fn default() -> Self {
        Self {
            camera: Camera::default(), scene: Scene::default(), active: None, erasing: None,
            tool: Tool::Draw, pen: (StrokeStyle::DEFAULT_PEN.color, PEN_WIDTH_PX),
            highlighter: (DEFAULT_HIGHLIGHTER_COLOR, HIGHLIGHTER_WIDTH_PX), smoothing: 0, undo: Vec::new(), redo: Vec::new(),
            prediction: false, active_mesh: Mesh::default(), viewport: [0.0; 2],
        }
    }
}

fn brush(color: u32, width_px: f32, max_px: f32) -> Option<(u32, f32)> {
    width_px.is_finite().then(|| (color | 0xFF00_0000, width_px.clamp(1.0, max_px)))
}

impl Core {
    pub fn load_scene(&mut self, seed: u64, strokes: u32) {
        self.camera = Camera::default();
        self.active = None;
        self.erasing = None;
        self.undo.clear();
        self.redo.clear();
        self.active_mesh.clear();
        self.scene.load_scene(seed, strokes);
    }

    pub fn invalidate_tiles(&mut self) { self.scene.invalidate_tiles(); }

    pub fn defer_meshes(&mut self, tiles: Vec<u64>) { self.scene.deferred = tiles.into_iter().collect(); }

    pub fn visible_tiles(&mut self) -> Vec<VisibleTile> {
        let mut tiles = Vec::new();
        self.scene.frame(&self.camera, self.viewport[0], self.viewport[1], &mut tiles);
        tiles
    }

    pub fn pointer_down(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() || self.active.is_some() || self.erasing.is_some() { return; }
        let (kind, (color, width_px)) = match self.tool {
            Tool::Draw => (BrushKind::Pen, self.pen),
            Tool::Highlight => (BrushKind::Highlight, self.highlighter),
            Tool::ErasePart => return self.start_erase(id, x, y, EraseMode::Part),
            Tool::EraseStroke => return self.start_erase(id, x, y, EraseMode::Stroke),
        };
        let anchor = self.camera.screen_to_canvas(x, y, self.viewport[0], self.viewport[1])
            .at_level(self.camera.view_level);
        let mut stroke = Stroke::new(anchor, (f64::from(width_px) / self.camera.zoom) as f32, self.camera.zoom)
            .styled(StrokeStyle { kind, color })
            .smoothed(self.smoothing);
        stroke.push(0.0, 0.0, pressure, t_us);
        self.active = Some((id, stroke));
    }

    pub fn pointer_move(&mut self, id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
        if !x.is_finite() || !y.is_finite() { return; }
        if self.erasing.as_ref().is_some_and(|erasing| erasing.id == id) {
            self.erase_to(x, y);
            return;
        }
        if let Some((active_id, stroke)) = &mut self.active {
            if *active_id != id { return; }
            let screen_anchor = self.camera.canvas_to_screen(&stroke.anchor, self.viewport[0], self.viewport[1]);
            let scale = cell_scale(stroke.anchor.level, self.camera.view_level, self.camera.zoom);
            stroke.push(((x - screen_anchor[0]) / scale) as f32, ((y - screen_anchor[1]) / scale) as f32, pressure, t_us);
        }
    }

    pub fn pointer_up(&mut self, id: u64, _t_us: u64) {
        if self.active.as_ref().is_some_and(|(active_id, _)| *active_id == id)
            || self.erasing.as_ref().is_some_and(|erasing| erasing.id == id) { self.finish_stroke(); }
    }

    fn start_erase(&mut self, id: u64, x: f64, y: f64, mode: EraseMode) {
        self.erasing = Some(Erasing { id, last: [x, y], mode, changes: Vec::new() });
        self.erase_to(x, y);
    }

    fn erase_to(&mut self, x: f64, y: f64) {
        let Some(erasing) = &mut self.erasing else { return; };
        self.scene.erase(&self.camera, self.viewport, [erasing.last, [x, y]], ERASER_RADIUS_PX,
            erasing.mode, &mut erasing.changes);
        erasing.last = [x, y];
    }

    /// Ends the current draw or erase gesture and records it as one edit.
    pub fn finish_stroke(&mut self) {
        let changes = match (self.active.take(), self.erasing.take()) {
            (Some((_, stroke)), _) => self.scene.add(stroke).into_iter().collect(),
            (None, Some(erasing)) => erasing.changes,
            (None, None) => Vec::new(),
        };
        if !changes.is_empty() {
            self.undo.push(changes);
            self.redo.clear();
        }
        self.active_mesh.clear();
    }

    /// Drops the current gesture: live ink disappears and erased ink comes back.
    pub fn cancel_stroke(&mut self) {
        self.active = None;
        if let Some(erasing) = self.erasing.take() {
            for change in erasing.changes.iter().rev() { self.scene.apply(change, false); }
        }
        self.active_mesh.clear();
    }

    pub fn set_tool(&mut self, tool: Tool) { self.tool = tool; }

    /// Pen color (made opaque) and width in pixels, from the next stroke.
    pub fn set_pen_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 64.0) { self.pen = style; }
    }

    /// Highlighter color (made opaque) and width in pixels, from the next stroke.
    pub fn set_highlighter_style(&mut self, color: u32, width_px: f32) {
        if let Some(style) = brush(color, width_px, 96.0) { self.highlighter = style; }
    }

    /// Smoothing strength from 0 (off) to 1; it applies from the next stroke.
    pub fn set_smoothing(&mut self, strength: f64) {
        if strength.is_finite() {
            self.smoothing = (strength.clamp(0.0, 1.0) * MAX_SMOOTHING as f64).round() as usize;
        }
    }

    fn idle(&self) -> bool { self.active.is_none() && self.erasing.is_none() }
    pub fn can_undo(&self) -> bool { self.idle() && !self.undo.is_empty() }
    pub fn can_redo(&self) -> bool { self.idle() && !self.redo.is_empty() }

    /// Reverts the last edit. Ignored while a gesture is in progress.
    pub fn undo(&mut self) {
        if !self.idle() { return; }
        if let Some(changes) = self.undo.pop() {
            for change in changes.iter().rev() { self.scene.apply(change, false); }
            self.redo.push(changes);
        }
    }

    /// Reapplies the last undone edit. Ignored while a gesture is in progress.
    pub fn redo(&mut self) {
        if !self.idle() { return; }
        if let Some(changes) = self.redo.pop() {
            for change in &changes { self.scene.apply(change, true); }
            self.undo.push(changes);
        }
    }

    pub fn pan(&mut self, dx: f64, dy: f64) { self.camera.pan(dx, dy); }

    pub fn zoom_at(&mut self, x: f64, y: f64, factor: f64) {
        self.camera.zoom_at(x, y, factor, self.viewport[0], self.viewport[1]);
    }

    pub fn home(&mut self) {
        self.camera = Camera::default();
    }

    pub fn new_canvas(&mut self) {
        self.load_scene(0, 0);
    }

    pub fn magnification_log10(&self) -> f64 {
        readout::magnification_log10(&self.camera)
    }

    pub fn zoom_readout(&self) -> String {
        readout::zoom_readout(&self.camera)
    }

    pub fn set_prediction(&mut self, on: bool) { self.prediction = on; }

    /// The committed tiles as of the last completed edit, for saving without copying any
    /// points. Live eraser changes are reverted, so a save during a held or cancelled
    /// erase gesture restores the pre-gesture committed ink.
    pub(crate) fn scene_document(&self) -> Vec<DocumentTile> {
        match &self.erasing {
            Some(erasing) => self.scene.document_reverting(&erasing.changes),
            None => self.scene.document(),
        }
    }

    /// Encodes the committed ink, overlap order, view and canvas id into file bytes.
    pub fn save_document(&self, canvas_id: &[u8]) -> Result<Vec<u8>, String> {
        document::serialize(&self.scene_document(), &self.camera, canvas_id)
    }

    /// Decodes file bytes and replaces the canvas with them: ink, overlap order, view and
    /// the returned canvas id. History starts blank; a rejected file changes nothing.
    pub fn open_document(&mut self, bytes: &[u8]) -> Result<Vec<u8>, String> {
        let (canvas_id, camera, tiles) = document::parse(bytes)?;
        self.open_decoded(camera, tiles);
        Ok(canvas_id)
    }

    pub(crate) fn open_decoded(&mut self, camera: Camera, tiles: Vec<DocumentTile>) {
        self.camera = camera;
        self.scene.load_document(tiles);
        self.active = None;
        self.erasing = None;
        self.undo.clear();
        self.redo.clear();
        self.active_mesh.clear();
    }


    pub fn frame(&mut self, width: f64, height: f64, frame_interval_us: u64) -> FrameOut {
        if width.is_finite() && height.is_finite() && width >= 0.0 && height >= 0.0 {
            self.viewport = [width, height];
        }
        let [width, height] = self.viewport;
        let mut tiles = Vec::new();
        self.scene.frame(&self.camera, width, height, &mut tiles);
        self.active_mesh.clear();
        let active_transform = self.active.as_ref().and_then(|(_, stroke)| {
            let scale = cell_scale(stroke.anchor.level, self.camera.view_level, self.camera.zoom);
            if !large_enough(stroke.bounds, scale) { return None; }
            let offset = self.camera.canvas_to_screen(&stroke.anchor, width, height);
            if !on_screen(stroke.bounds, offset, scale, width, height) { return None; }
            let transform = Transform::new(scale, offset)?;
            stroke.mesh(&mut self.active_mesh, self.prediction.then_some(frame_interval_us));
            Some(transform)
        });
        let active_mesh = self.active_mesh.clone();
        let active_style = self.active.as_ref().filter(|_| active_transform.is_some()).and_then(|(_, stroke)| {
            let mut runs = Vec::with_capacity(1);
            add_run(&mut runs, &active_mesh, stroke.style, false, 0, 0);
            runs.pop()
        });
        let positions = self.active.as_ref().and_then(|(_, stroke)| {
            let last = *stroke.points().last()?;
            let tip = self.prediction.then(|| stroke.prediction(frame_interval_us)).flatten().unwrap_or(last);
            let scale = cell_scale(stroke.anchor.level, self.camera.view_level, self.camera.zoom);
            let offset = self.camera.canvas_to_screen(&stroke.anchor, width, height);
            let screen = |p: crate::stroke::Point| ScreenPoint { x: p.x as f64 * scale + offset[0], y: p.y as f64 * scale + offset[1] };
            Some((screen(tip), screen(last)))
        });
        FrameOut { tiles, active_mesh, active_style, active_transform,
            active_tip: positions.map(|p| p.0), active_last: positions.map(|p| p.1) }
    }
}

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

fn core() -> &'static Mutex<Core> {
    static CORE: OnceLock<Mutex<Core>> = OnceLock::new();
    CORE.get_or_init(|| Mutex::new(Core::default()))
}

#[flutter_rust_bridge::frb(sync)]
pub fn load_scene(seed: u64, strokes: u32) { core().lock().unwrap().load_scene(seed, strokes); }
#[flutter_rust_bridge::frb(sync)]
pub fn invalidate_tiles() { core().lock().unwrap().invalidate_tiles(); }
/// Committed meshes for these tiles are not built until they leave the set.
#[flutter_rust_bridge::frb(sync)]
pub fn defer_meshes(tiles: Vec<u64>) { core().lock().unwrap().defer_meshes(tiles); }
/// The visible tiles at the last frame's camera and viewport, with any meshes not yet sent.
#[flutter_rust_bridge::frb(sync)]
pub fn visible_tiles() -> Vec<VisibleTile> { core().lock().unwrap().visible_tiles() }
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_down(id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
    core().lock().unwrap().pointer_down(id, x, y, pressure, t_us);
}
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_move(id: u64, x: f64, y: f64, pressure: Option<f32>, t_us: u64) {
    core().lock().unwrap().pointer_move(id, x, y, pressure, t_us);
}
#[flutter_rust_bridge::frb(sync)]
pub fn pointer_up(id: u64, t_us: u64) { core().lock().unwrap().pointer_up(id, t_us); }
#[flutter_rust_bridge::frb(sync)]
pub fn finish_stroke() { core().lock().unwrap().finish_stroke(); }
#[flutter_rust_bridge::frb(sync)]
pub fn cancel_stroke() { core().lock().unwrap().cancel_stroke(); }
#[flutter_rust_bridge::frb(sync)]
pub fn pan(dx: f64, dy: f64) { core().lock().unwrap().pan(dx, dy); }
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_at(x: f64, y: f64, factor: f64) { core().lock().unwrap().zoom_at(x, y, factor); }
#[flutter_rust_bridge::frb(sync)]
pub fn home() { core().lock().unwrap().home(); }
#[flutter_rust_bridge::frb(sync)]
pub fn new_canvas() { core().lock().unwrap().new_canvas(); }
#[flutter_rust_bridge::frb(sync)]
pub fn zoom_readout() -> String { core().lock().unwrap().zoom_readout() }
#[flutter_rust_bridge::frb(sync)]
pub fn set_prediction(on: bool) { core().lock().unwrap().set_prediction(on); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_tool(tool: Tool) { core().lock().unwrap().set_tool(tool); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_pen_style(color: u32, width_px: f32) { core().lock().unwrap().set_pen_style(color, width_px); }
#[flutter_rust_bridge::frb(sync)]
pub fn set_highlighter_style(color: u32, width_px: f32) {
    core().lock().unwrap().set_highlighter_style(color, width_px);
}
#[flutter_rust_bridge::frb(sync)]
pub fn set_smoothing(strength: f64) { core().lock().unwrap().set_smoothing(strength); }
#[flutter_rust_bridge::frb(sync)]
pub fn undo() { core().lock().unwrap().undo(); }
#[flutter_rust_bridge::frb(sync)]
pub fn redo() { core().lock().unwrap().redo(); }
#[flutter_rust_bridge::frb(sync)]
pub fn can_undo() -> bool { core().lock().unwrap().can_undo() }
#[flutter_rust_bridge::frb(sync)]
pub fn can_redo() -> bool { core().lock().unwrap().can_redo() }
#[flutter_rust_bridge::frb(sync)]
pub fn frame(width: f64, height: f64, frame_interval_us: u64) -> FrameOut {
    core().lock().unwrap().frame(width, height, frame_interval_us)
}

/// Encodes the committed ink, overlap order, view and canvas id into file bytes.
/// The core is locked only for the shared snapshot, so drawing can continue while it runs.
pub fn save_document(canvas_id: Vec<u8>) -> Result<Vec<u8>, String> {
    let (tiles, camera) = {
        let core = core().lock().unwrap();
        (core.scene_document(), core.camera.clone())
    };
    document::serialize(&tiles, &camera, &canvas_id)
}

/// Decodes saved file bytes and makes them the current canvas, returning the canvas id.
/// A rejected file is reported and leaves the current canvas untouched.
pub fn open_document(bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    let (canvas_id, camera, tiles) = document::parse(&bytes)?;
    core().lock().unwrap().open_decoded(camera, tiles);
    Ok(canvas_id)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpenStatus {
    Ok,
    NotFound,
    Denied,
    Other,
}

#[derive(Clone, Debug)]
pub struct OpenFileOut {
    pub status: OpenStatus,
    pub bytes: Vec<u8>,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CreateStatus {
    Ok,
    Exists,
    Unsupported,
    Failed,
}

#[derive(Clone, Debug)]
pub struct CreateFileOut {
    pub status: CreateStatus,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SaveStatus {
    Saved,
    Gone,
    Replaced,
    Modified,
    ReadOnly,
    Conflict,
    Unsupported,
    Failed,
}

#[derive(Clone, Debug)]
pub struct SaveFileOut {
    pub status: SaveStatus,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RenameStatus {
    Ok,
    Taken,
    Invalid,
    Unsupported,
    Failed,
}

#[derive(Clone, Debug)]
pub struct RenameFileOut {
    pub status: RenameStatus,
    pub handle: Option<CanvasHandle>,
    pub message: Option<String>,
}

pub fn canvas_file_open(path: String) -> OpenFileOut {
    match canvas_file::open(Path::new(&path)) {
        Ok(opened) => OpenFileOut {
            status: OpenStatus::Ok,
            bytes: opened.bytes,
            handle: Some(opened.handle),
            message: None,
        },
        Err(OpenError::NotFound) => OpenFileOut {
            status: OpenStatus::NotFound,
            bytes: Vec::new(),
            handle: None,
            message: None,
        },
        Err(OpenError::Denied) => OpenFileOut {
            status: OpenStatus::Denied,
            bytes: Vec::new(),
            handle: None,
            message: Some("permission denied".into()),
        },
        Err(OpenError::Other(msg)) => OpenFileOut {
            status: OpenStatus::Other,
            bytes: Vec::new(),
            handle: None,
            message: Some(msg),
        },
    }
}

pub fn canvas_file_create(path: String, bytes: Vec<u8>, journal_dir: String) -> CreateFileOut {
    match canvas_file::create(Path::new(&path), &bytes, Path::new(&journal_dir)) {
        Ok(handle) => CreateFileOut {
            status: CreateStatus::Ok,
            handle: Some(handle),
            message: None,
        },
        Err(CreateError::Exists) => CreateFileOut {
            status: CreateStatus::Exists,
            handle: None,
            message: None,
        },
        Err(CreateError::Unsupported) => CreateFileOut {
            status: CreateStatus::Unsupported,
            handle: None,
            message: None,
        },
        Err(CreateError::Failed(msg)) => CreateFileOut {
            status: CreateStatus::Failed,
            handle: None,
            message: Some(msg),
        },
    }
}

pub fn canvas_file_save(handle: CanvasHandle, bytes: Vec<u8>, journal_dir: String) -> SaveFileOut {
    match canvas_file::save(&handle, &bytes, Path::new(&journal_dir)) {
        SaveOutcome::Saved(updated) => SaveFileOut {
            status: SaveStatus::Saved,
            handle: Some(updated),
            message: None,
        },
        SaveOutcome::Gone => SaveFileOut { status: SaveStatus::Gone, handle: None, message: None },
        SaveOutcome::Replaced => SaveFileOut { status: SaveStatus::Replaced, handle: None, message: None },
        SaveOutcome::Modified => SaveFileOut { status: SaveStatus::Modified, handle: None, message: None },
        SaveOutcome::ReadOnly => SaveFileOut { status: SaveStatus::ReadOnly, handle: None, message: None },
        SaveOutcome::Conflict => SaveFileOut { status: SaveStatus::Conflict, handle: None, message: None },
        SaveOutcome::Unsupported => SaveFileOut { status: SaveStatus::Unsupported, handle: None, message: None },
        SaveOutcome::Failed(msg) => SaveFileOut {
            status: SaveStatus::Failed,
            handle: None,
            message: Some(msg),
        },
    }
}

fn rename_out(res: Result<CanvasHandle, RenameError>) -> RenameFileOut {
    match res {
        Ok(updated) => RenameFileOut {
            status: RenameStatus::Ok,
            handle: Some(updated),
            message: None,
        },
        Err(RenameError::Taken) => RenameFileOut { status: RenameStatus::Taken, handle: None, message: None },
        Err(RenameError::Invalid) => RenameFileOut { status: RenameStatus::Invalid, handle: None, message: None },
        Err(RenameError::Unsupported) => RenameFileOut { status: RenameStatus::Unsupported, handle: None, message: None },
        Err(RenameError::Failed(msg)) => RenameFileOut {
            status: RenameStatus::Failed,
            handle: None,
            message: Some(msg),
        },
    }
}

pub fn canvas_file_rename(handle: CanvasHandle, new_name: String) -> RenameFileOut {
    rename_out(canvas_file::rename(&handle, &new_name))
}

pub fn canvas_file_recover(journal_dir: String) -> Vec<String> {
    canvas_file::recover(Path::new(&journal_dir))
}

pub fn canvas_file_rename_path(path: String, new_name: String) -> RenameFileOut {
    rename_out(canvas_file::rename_path(Path::new(&path), &new_name))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileClass {
    Readable,
    Corrupt,
    NewerVersion,
}

pub fn inspect_canvas_bytes(bytes: Vec<u8>) -> FileClass {
    match document::classify(&bytes) {
        DocumentClass::Readable => FileClass::Readable,
        DocumentClass::Corrupt => FileClass::Corrupt,
        DocumentClass::NewerVersion => FileClass::NewerVersion,
    }
}

pub fn preview_strokes(bytes: Vec<u8>, max_points: u32) -> PreviewOut {
    preview::preview_strokes(&bytes, max_points)
}


#[flutter_rust_bridge::frb(sync)]
pub fn deep_zoom_checks() -> Vec<CheckResult> {
    fn distance(actual: [f64; 2], expected: [f64; 2]) -> f64 {
        let error = (actual[0] - expected[0]).hypot(actual[1] - expected[1]);
        if error.is_finite() { error } else { f64::INFINITY }
    }

    fn draw(core: &mut Core, id: u64, points: [[f64; 2]; 2]) {
        core.pointer_down(id, points[0][0], points[0][1], None, 0);
        core.pointer_move(id, points[1][0], points[1][1], None, 10_000);
        core.pointer_up(id, 20_000);
    }

    fn stroke_error(triangles: &[[[f64; 2]; 3]], expected: [[f64; 2]; 2]) -> f64 {
        let length = distance(expected[1], expected[0]);
        let dir = [(expected[1][0] - expected[0][0]) / length, (expected[1][1] - expected[0][1]) / length];
        let normal = [-dir[1], dir[0]];
        let extent = |from: [f64; 2], axis: [f64; 2]| {
            let hits: Vec<f64> = (-500..=500).map(|i| i as f64 * 0.01)
                .filter(|t| covered(triangles, [from[0] + axis[0] * t, from[1] + axis[1] * t])).collect();
            (hits.first().copied(), hits.last().copied())
        };
        let mut error: f64 = 0.0;
        for (i, point) in expected.into_iter().enumerate() {
            let (Some(low), Some(high)) = extent(point, normal) else { return f64::INFINITY; };
            let half = (high - low) / 2.0;
            let outward = if i == 0 { [-dir[0], -dir[1]] } else { dir };
            let (_, Some(cap)) = extent(point, outward) else { return f64::INFINITY; };
            error = error.max(((low + high) / 2.0).hypot(cap - half));
        }
        error
    }

    let mut results = Vec::with_capacity(9);
    for (depth, factor) in [("1", 1.0), ("1e50", 1e50), ("1e100", 1e100)] {
        let mut check = Core::default();
        check.frame(1000.0, 800.0, 16_667);
        check.pan(-231.25, 77.5);
        check.zoom_at(500.0, 400.0, factor);
        let points = [[271.25, 583.75], [291.25, 573.75]];
        draw(&mut check, 1, points);
        let mut cache = HashMap::new();
        let frame = check.frame(1000.0, 800.0, 16_667);
        results.push(CheckResult {
            name: "draw".into(), depth: depth.into(),
            error_px: stroke_error(&drawn(&frame.tiles, &mut cache), points),
        });
        check.pan(73.5, -91.25);
        let frame = check.frame(1000.0, 800.0, 16_667);
        results.push(CheckResult {
            name: "pan".into(), depth: depth.into(),
            error_px: stroke_error(&drawn(&frame.tiles, &mut cache), points.map(|p| [p[0] + 73.5, p[1] - 91.25])),
        });

        let boundary_factor = 65000.0 / check.camera.zoom;
        check.zoom_at(500.0, 400.0, boundary_factor);
        check.scene = Scene::default();
        let center = [620.0, 310.0];
        let anchor = check.camera.screen_to_canvas(center[0], center[1], 1000.0, 800.0);
        let coarse = [[580.0, 340.0], [600.0, 340.0]];
        draw(&mut check, 2, coarse);
        let mut cache = HashMap::new();
        let frame = check.frame(1000.0, 800.0, 16_667);
        let mut error = stroke_error(&drawn(&frame.tiles, &mut cache), coarse);
        check.zoom_at(center[0], center[1], 1.02);
        error = error.max(distance(check.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
        let fine = [[650.0, 350.0], [670.0, 350.0]];
        draw(&mut check, 3, fine);
        let frame = check.frame(1000.0, 800.0, 16_667);
        let triangles = drawn(&frame.tiles, &mut cache);
        error = error.max(stroke_error(&triangles,
            coarse.map(|p| [center[0] + (p[0] - center[0]) * 1.02, center[1] + (p[1] - center[1]) * 1.02])));
        error = error.max(stroke_error(&triangles, fine));
        check.zoom_at(center[0], center[1], 1.0 / 1.02);
        error = error.max(distance(check.camera.canvas_to_screen(&anchor, 1000.0, 800.0), center));
        let frame = check.frame(1000.0, 800.0, 16_667);
        let triangles = drawn(&frame.tiles, &mut cache);
        error = error.max(stroke_error(&triangles, coarse));
        error = error.max(stroke_error(&triangles,
            fine.map(|p| [center[0] + (p[0] - center[0]) / 1.02, center[1] + (p[1] - center[1]) / 1.02])));
        results.push(CheckResult { name: "level_cross".into(), depth: depth.into(), error_px: error });
    }
    results
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inverse_navigation_preserves_crossing_strokes_at_all_checkpoints() {
        let mut core = Core::default();
        let [width, height] = [1000.0, 800.0];
        let [x, y] = [573.25, 331.75];
        let endpoints = [[430.0, 380.0], [570.0, 420.0],
            [460.0, 450.0], [540.0, 350.0]];
        core.frame(width, height, 16_667);
        for (index, pair) in endpoints.as_chunks::<2>().0.iter().enumerate() {
            let id = index as u64;
            core.pointer_down(id, pair[0][0], pair[0][1], None, 0);
            core.pointer_move(id, pair[1][0], pair[1][1], None, 10_000);
            core.pointer_up(id, 20_000);
        }
        let mut cache = HashMap::new();
        let reference = drawn(&core.frame(width, height, 16_667).tiles, &mut cache);
        assert!(!reference.is_empty());
        let mut max_error: f64 = 0.0;
        for (step, count) in [(0.1_f64, 1), (1e-5, 10), (1e5, 10), (1e5, 20)] {
            for _ in 0..10 {
                let anchor = core.camera.screen_to_canvas(x, y, width, height);
                for _ in 0..count { core.zoom_at(x, y, step); }
                let at_depth = core.camera.canvas_to_screen(&anchor, width, height);
                assert!((at_depth[0] - x).hypot(at_depth[1] - y) <= 0.5);
                core.pan(64.25, -32.5);
                core.frame(width, height, 16_667);
                core.pan(-64.25, 32.5);
                for _ in 0..count { core.zoom_at(x, y, 1.0 / step); }
                let returned = drawn(&core.frame(width, height, 16_667).tiles, &mut cache);
                assert_eq!(reference.len(), returned.len());
                for (before, after) in reference.iter().flatten().zip(returned.iter().flatten()) {
                    let error = (before[0] - after[0]).hypot(before[1] - after[1]);
                    assert!(error.is_finite());
                    max_error = max_error.max(error);
                }
            }
        }
        eprintln!("maximum return error: {max_error} px");
        assert!(max_error <= 0.5);
        for step in [1e-5_f64, 1e5] {
            let mut camera = Camera::default();
            for _ in 0..21 { camera.zoom_at(x, y, step, width, height); }
            assert!((camera.view_level as f64 * 16.0 + camera.zoom.log2()
                - 21.0 * step.log2()).abs() <= 1e-9);
        }
    }

    #[test]
    fn cancel_drops_live_ink_without_committing_it() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.pointer_down(1, 500.0, 400.0, None, 0);
        core.pointer_move(1, 510.0, 400.0, None, 10);
        assert!(core.frame(1000.0, 800.0, 16_667).active_last.is_some());
        core.cancel_stroke();
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.tiles.is_empty());
        assert!(frame.active_mesh.indices.is_empty());
        assert!(frame.active_tip.is_none());
        assert!(frame.active_last.is_none());
    }

    #[test]
    fn invalidating_tiles_resends_every_visible_mesh_once() {
        let mut core = Core::default();
        core.load_scene(42, 10_000);
        let initial = core.frame(1000.0, 800.0, 16_667);
        assert!(initial.tiles.len() > 1);
        assert!(initial.tiles.iter().all(|tile| tile.changed_mesh.is_some()));
        assert!(core.frame(1000.0, 800.0, 16_667).tiles.iter()
            .all(|tile| tile.changed_mesh.is_none()));
        core.invalidate_tiles();
        let refreshed = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(refreshed.tiles.len(), initial.tiles.len());
        for (actual, expected) in refreshed.tiles.iter().zip(&initial.tiles) {
            assert_eq!(actual.id, expected.id);
            assert_eq!(actual.transform, expected.transform);
            assert_eq!(actual.changed_mesh, expected.changed_mesh);
        }
        assert!(core.frame(1000.0, 800.0, 16_667).tiles.iter()
            .all(|tile| tile.changed_mesh.is_none()));
    }

    #[test]
    fn loading_a_scene_restores_its_visible_tiles_after_zoom_and_pan() {
        let mut core = Core::default();
        core.load_scene(42, 100);
        let initial = core.frame(1000.0, 800.0, 16_667);
        assert!(!initial.tiles.is_empty());
        core.pan(10_000.0, -10_000.0);
        core.zoom_at(500.0, 400.0, 1e100);
        assert!(core.frame(1000.0, 800.0, 16_667).tiles.is_empty());
        core.load_scene(42, 100);
        let reloaded = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(reloaded.tiles.len(), initial.tiles.len());
        for (actual, expected) in reloaded.tiles.iter().zip(&initial.tiles) {
            assert_eq!(actual.id, expected.id);
            assert_eq!(actual.transform, expected.transform);
            assert_eq!(actual.changed_mesh, expected.changed_mesh);
        }
    }

    #[test]
    fn deep_zoom_checks_report_all_nine_errors_within_half_a_pixel() {
        let results = deep_zoom_checks();
        assert_eq!(results.len(), 9);
        for depth in ["1", "1e50", "1e100"] {
            for name in ["draw", "pan", "level_cross"] {
                let checks: Vec<_> = results.iter().filter(|r| r.depth == depth && r.name == name).collect();
                assert_eq!(checks.len(), 1, "{name} at {depth}");
                let error = checks[0].error_px;
                assert!(error.is_finite() && (0.0..=0.5).contains(&error), "{name} at {depth}: {error} px");
            }
        }
    }

    #[test]
    fn deep_zoom_checks_leave_the_live_core_untouched() {
        let live = core().lock().unwrap();
        let camera = live.camera.clone();
        let viewport = live.viewport;
        let prediction = live.prediction;
        let active = live.active.as_ref().map(|(id, stroke)| (*id, stroke.anchor.clone(), stroke.points().to_vec()));
        let vertices = live.active_mesh.vertices.clone();
        let indices = live.active_mesh.indices.clone();
        assert_eq!(deep_zoom_checks().len(), 9);
        assert_eq!(live.camera.pos, camera.pos);
        assert_eq!(live.camera.view_level, camera.view_level);
        assert_eq!(live.camera.zoom, camera.zoom);
        assert_eq!(live.viewport, viewport);
        assert_eq!(live.prediction, prediction);
        assert_eq!(live.active.as_ref().map(|(id, stroke)| (*id, stroke.anchor.clone(), stroke.points().to_vec())), active);
        assert_eq!(live.active_mesh.vertices, vertices);
        assert_eq!(live.active_mesh.indices, indices);
    }

    #[test]
    fn increasing_deep_stroke_counts_produce_no_drawing_work_at_one_x() {
        for factor in [1e50, 1e100] {
            for count in [1, 100, 10_000] {
                let mut scene = Scene::default();
                let mut camera = Camera::default();
                camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
                for i in 0..count {
                    let anchor = camera.screen_to_canvas(100.0 + (i % 500) as f64, 300.0, 1000.0, 800.0)
                        .at_level(camera.view_level);
                    let mut stroke = Stroke::new(anchor, (f64::from(PEN_WIDTH_PX) / camera.zoom) as f32, camera.zoom);
                    stroke.push(0.0, 0.0, None, 0);
                    stroke.push((20.0 / camera.zoom) as f32, 0.0, None, 10_000);
                    scene.add(stroke);
                }
                let mut tiles = Vec::new();
                scene.frame(&camera, 1000.0, 800.0, &mut tiles);
                assert!(!tiles.is_empty(), "{count} strokes at {factor}x must first be drawable");
                camera.zoom_at(500.0, 400.0, 1.0 / factor, 1000.0, 800.0);
                for _ in 0..2 {
                    scene.frame(&camera, 1000.0, 800.0, &mut tiles);
                    assert!(tiles.is_empty(), "{count} hidden strokes from {factor}x returned drawing work at 1x");
                }
            }
        }
    }

    #[test]
    fn synchronous_api_keeps_samples_and_finishes_on_background() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.pointer_down(1, 500.0, 400.0, None, 0);
        core.pointer_down(2, 900.0, 700.0, None, 1);
        core.pointer_move(2, 900.0, 700.0, None, 2);
        for i in 1..1000 { core.pointer_move(1, 500.0 + i as f64 / 10.0, 400.0, Some(0.5), i * 100); }
        core.set_prediction(true);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert_eq!(frame.active_mesh.indices.len(), 1000 * 6 + 54);
        assert_eq!(core.active.as_ref().unwrap().1.points().len(), 1000);
        core.pointer_up(2, 100_000);
        assert!(core.active.is_some());
        core.finish_stroke();
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.active_mesh.indices.is_empty());
        assert!(frame.active_transform.is_none());
        assert_eq!(frame.tiles[0].changed_mesh.as_ref().unwrap().indices.len(), 999 * 6 + 54);
        assert!(core.frame(1000.0, 800.0, 16_667).tiles[0].changed_mesh.is_none());
    }

    #[test]
    fn api_drawing_and_pan_land_at_all_depths() {
        for zoom in [1.0, 1e50, 1e100] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.zoom_at(500.0, 400.0, zoom);
            core.pointer_down(7, 620.0, 310.0, None, 0);
            core.pointer_move(7, 640.0, 330.0, None, 10_000);
            core.pointer_up(7, 20_000);
            core.pan(10.0, -20.0);
            let frame = core.frame(1000.0, 800.0, 16_667);
            let tile = &frame.tiles[0];
            let mesh = tile.changed_mesh.as_ref().unwrap();
            let midpoint = [(mesh.vertices[0] + mesh.vertices[2]) / 2.0, (mesh.vertices[1] + mesh.vertices[3]) / 2.0];
            let x = midpoint[0] * tile.transform.scale + tile.transform.translate_x;
            let y = midpoint[1] * tile.transform.scale + tile.transform.translate_y;
            assert!((x - 630.0).abs() <= 0.5, "{zoom}: {x}");
            assert!((y - 290.0).abs() <= 0.5, "{zoom}: {y}");
        }
    }

    #[test]
    fn free_functions_expose_the_same_synchronous_contract() {
        load_scene(42, 0);
        frame(1000.0, 800.0, 16_667);
        set_prediction(false);
        pointer_down(1, 500.0, 400.0, None, 0);
        pointer_move(1, 520.0, 400.0, None, 10_000);
        pointer_up(1, 20_000);
        pan(1.0, 2.0);
        zoom_at(500.0, 400.0, 2.0);
        assert_eq!(frame(1000.0, 800.0, 16_667).tiles.len(), 1);
        finish_stroke();
    }

    #[test]
    fn active_stroke_is_culled_after_zooming_out() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.zoom_at(500.0, 400.0, 1e100);
        core.pointer_down(1, 500.0, 400.0, None, 0);
        core.pointer_move(1, 520.0, 400.0, None, 10);
        core.zoom_at(500.0, 400.0, 1e-100);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.active_mesh.vertices.is_empty());
        assert!(frame.active_transform.is_none());
    }

    #[test]
    fn prediction_uses_the_shell_frame_interval() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 8_333);
        core.pointer_down(1, 400.0, 400.0, None, 0);
        for i in 1..=30u64 { core.pointer_move(1, 400.0 + 4.0 * i as f64, 400.0, None, i * 4_000); }
        core.set_prediction(true);
        for interval in [0, 4_167, 8_333, 16_667, 33_333] {
            let frame = core.frame(1000.0, 800.0, interval);
            let expected = 520.0 + interval as f64 / 1_000.0;
            let tip = frame.active_tip.unwrap().x;
            assert!((tip - expected).abs() < 0.1, "{interval}: {tip} != {expected}");
            let max_x = frame.active_mesh.vertices.as_chunks::<2>().0.iter()
                .map(|point| point[0]).fold(f32::NEG_INFINITY, f32::max);
            assert!((f64::from(max_x) - (tip - 400.0) - 1.5).abs() < 0.1);
            assert_eq!(core.active.as_ref().unwrap().1.points().len(), 31);
        }
        core.set_prediction(false);
        assert_eq!(core.frame(1000.0, 800.0, 8_333).active_tip.unwrap().x, 520.0);
    }

    fn draw(core: &mut Core, id: u64, points: &[[f64; 2]], pressure: Option<f32>) {
        core.pointer_down(id, points[0][0], points[0][1], pressure, 0);
        for (i, p) in points.iter().enumerate().skip(1) {
            core.pointer_move(id, p[0], p[1], pressure, i as u64 * 4_000);
        }
        core.pointer_up(id, points.len() as u64 * 4_000);
    }

    fn committed(core: &Core) -> Vec<(usize, [f32; 2], Vec<crate::stroke::Point>, StrokeStyle)> {
        core.scene.snapshot()
    }

    fn noisy_line(seed: u64) -> Vec<[f64; 2]> {
        let mut state = seed;
        (0..=100).map(|i| {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            let noise = ((state >> 33) as f64 / (1u64 << 31) as f64 - 0.5) * 3.0;
            [300.0 + i as f64 * 4.0, 400.0 + noise]
        }).collect()
    }

    #[test]
    fn higher_pressure_plateaus_draw_wider_and_no_pressure_is_constant() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.pointer_down(1, 100.0, 400.0, Some(0.2), 0);
        for (i, pressure) in [0.2_f32, 0.4, 0.6, 0.8, 1.0].into_iter().enumerate() {
            for step in 0..10 {
                let x = 100.0 + (i * 10 + step) as f64 * 5.0;
                core.pointer_move(1, x, 400.0, Some(pressure), (i * 10 + step) as u64 * 4_000);
            }
        }
        core.pointer_up(1, 1_000_000);
        let widths: Vec<f32> = committed(&core)[0].2.iter().map(|p| p.width).collect();
        let plateaus: Vec<f32> = (0..5).map(|i| widths[i * 10 + 5]).collect();
        assert!(plateaus.windows(2).all(|pair| pair[1] > pair[0]), "{plateaus:?}");
        draw(&mut core, 2, &noisy_line(1), None);
        assert!(committed(&core)[1].2.iter().all(|p| p.width == PEN_WIDTH_PX));
    }

    #[test]
    fn endpoints_stay_within_half_a_pixel_with_and_without_smoothing() {
        for strength in [0.0, 0.5, 1.0] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.set_smoothing(strength);
            let input = noisy_line(7);
            draw(&mut core, 1, &input, None);
            let points = &committed(&core)[0].2;
            let start = core.camera.canvas_to_screen(&core.camera.screen_to_canvas(input[0][0], input[0][1], 1000.0, 800.0), 1000.0, 800.0);
            for (point, expected) in [(points[0], input[0]), (*points.last().unwrap(), *input.last().unwrap())] {
                let x = start[0] + f64::from(point.x);
                let y = start[1] + f64::from(point.y);
                assert!((x - expected[0]).hypot(y - expected[1]) <= 0.5, "{strength}: {x},{y} vs {expected:?}");
            }
        }
    }

    #[test]
    fn smoothing_straightens_a_noisy_line_and_prediction_never_changes_committed_ink() {
        let deviation = |strength: f64| {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.set_smoothing(strength);
            draw(&mut core, 1, &noisy_line(3), None);
            let points = &committed(&core)[0].2;
            let mean = points.iter().map(|p| f64::from(p.y)).sum::<f64>() / points.len() as f64;
            (points.iter().map(|p| (f64::from(p.y) - mean).powi(2)).sum::<f64>() / points.len() as f64).sqrt()
        };
        let [off, half, full] = [0.0, 0.5, 1.0].map(deviation);
        assert!(half < off * 0.7 && full < half, "off {off}, half {half}, full {full}");

        for strength in [0.0, 0.5] {
            let ink = |prediction: bool| {
                let mut core = Core::default();
                core.frame(1000.0, 800.0, 16_667);
                core.set_smoothing(strength);
                core.set_prediction(prediction);
                let input = noisy_line(9);
                core.pointer_down(1, input[0][0], input[0][1], Some(0.5), 0);
                for (i, p) in input.iter().enumerate().skip(1) {
                    core.pointer_move(1, p[0], p[1], Some(0.5), i as u64 * 4_000);
                    core.frame(1000.0, 800.0, 16_667);
                }
                core.pointer_up(1, 1_000_000);
                committed(&core)
            };
            assert_eq!(ink(true), ink(false));
        }
    }

    #[test]
    fn the_final_live_frame_matches_the_committed_smoothed_stroke() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.5);
        let input = noisy_line(5);
        core.pointer_down(1, input[0][0], input[0][1], None, 0);
        for (i, p) in input.iter().enumerate().skip(1) { core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000); }
        let live = core.active.as_ref().unwrap().1.points().to_vec();
        core.pointer_up(1, 1_000_000);
        assert_eq!(committed(&core)[0].2, live);
    }

    fn crossing(core: &mut Core) {
        core.frame(1000.0, 800.0, 16_667);
        draw(core, 1, &[[300.0, 400.0], [500.0, 400.0], [700.0, 400.0]], None);
        draw(core, 2, &[[500.0, 300.0], [500.0, 500.0]], None);
        draw(core, 3, &[[300.0, 600.0], [700.0, 600.0]], None);
    }

    #[test]
    fn partial_erase_splits_in_place_and_keeps_the_rest_untouched() {
        let mut core = Core::default();
        crossing(&mut core);
        let before = committed(&core);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 4, &[[400.0, 380.0], [400.0, 420.0]], None);
        let after = committed(&core);
        assert_eq!(after.len(), 4);
        assert_eq!(after[0].2[0], before[0].2[0]);
        assert_eq!(after[1].2.last(), before[0].2.last());
        assert_eq!(after[1].2[1..], before[0].2[1..]);
        assert_eq!(after[2..], before[1..], "later strokes keep geometry and order");
        let gap = after[1].2[0].x - after[0].2.last().unwrap().x;
        assert!((gap - (2.0 * ERASER_RADIUS_PX as f32 + PEN_WIDTH_PX)).abs() < 1e-3, "{gap}");
        assert!(core.can_undo());
        core.undo();
        assert_eq!(committed(&core), before);
        core.redo();
        assert_eq!(committed(&core), after);
    }

    #[test]
    fn whole_stroke_erase_removes_only_hit_strokes() {
        let mut core = Core::default();
        crossing(&mut core);
        let before = committed(&core);
        core.set_tool(Tool::EraseStroke);
        draw(&mut core, 4, &[[500.0, 350.0], [500.0, 360.0]], None);
        assert_eq!(committed(&core), vec![before[0].clone(), before[2].clone()]);
        core.undo();
        assert_eq!(committed(&core), before);
    }

    #[test]
    fn empty_erases_cancels_and_navigation_leave_history_alone() {
        let mut core = Core::default();
        crossing(&mut core);
        core.undo();
        let before = committed(&core);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 4, &[[100.0, 100.0], [150.0, 120.0]], None);
        core.pan(30.0, -20.0);
        core.zoom_at(500.0, 400.0, 1e50);
        core.zoom_at(500.0, 400.0, 1e-50);
        core.pan(-30.0, 20.0);
        core.pointer_down(5, 300.0, 380.0, None, 0);
        core.pointer_move(5, 700.0, 420.0, None, 10);
        assert!(committed(&core) != before, "erasing shows while the gesture runs");
        assert!(!core.can_undo() && !core.can_redo(), "history waits for the gesture to end");
        core.undo();
        core.cancel_stroke();
        assert_eq!(committed(&core), before);
        assert_eq!((core.undo.len(), core.redo.len()), (2, 1));
        core.set_tool(Tool::Draw);
        core.pointer_down(6, 10.0, 10.0, None, 0);
        core.cancel_stroke();
        assert_eq!((core.undo.len(), core.redo.len()), (2, 1));
        core.redo();
        assert_eq!(committed(&core).len(), 3);
        core.undo();
        draw(&mut core, 7, &[[100.0, 700.0], [200.0, 700.0]], None);
        assert!(core.redo.is_empty(), "a new edit clears redo");
        assert!(!core.can_redo());
    }

    #[test]
    fn thirty_mixed_edits_undo_and_redo_to_every_state() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.25);
        let mut state = 42_u64;
        let mut random = || {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (state >> 33) as f64 / (1u64 << 31) as f64
        };
        let mut states = vec![committed(&core)];
        for edit in 0..30 {
            let tool = if edit < 6 || random() < 0.6 { Tool::Draw }
                else if random() < 0.5 { Tool::ErasePart } else { Tool::EraseStroke };
            core.set_tool(tool);
            loop {
                let start = [200.0 + random() * 600.0, 200.0 + random() * 400.0];
                let path: Vec<[f64; 2]> = (0..12).map(|i| [start[0] + i as f64 * 12.0, start[1] + (i as f64 * 0.7).sin() * 30.0]).collect();
                let pressure = (tool == Tool::Draw).then(|| 0.3 + random() as f32 * 0.7);
                let edits = core.undo.len();
                draw(&mut core, edit, &path, pressure);
                if core.undo.len() > edits { break; }
            }
            states.push(committed(&core));
            if edit % 7 == 3 { core.pan(15.0, -9.0); core.zoom_at(400.0, 300.0, 1.5); core.zoom_at(400.0, 300.0, 1.0 / 1.5); core.pan(-15.0, 9.0); }
        }
        assert_eq!(core.undo.len(), 30);
        for expected in states.iter().rev().skip(1) {
            core.undo();
            assert_eq!(&committed(&core), expected);
        }
        assert!(!core.can_undo());
        for expected in states.iter().skip(1) {
            core.redo();
            assert_eq!(&committed(&core), expected);
        }
        assert!(!core.can_redo());
    }

    #[test]
    fn erasing_lands_on_the_drawn_ink_at_every_depth() {
        for zoom in [1.0, 1e50, 1e100] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.zoom_at(500.0, 400.0, zoom);
            draw(&mut core, 1, &[[400.0, 400.0], [600.0, 400.0]], None);
            core.pan(13.0, 7.0);
            core.set_tool(Tool::ErasePart);
            draw(&mut core, 2, &[[400.0, 450.0], [450.0, 450.0]], None);
            assert_eq!(committed(&core).len(), 1, "{zoom}: a miss below the line");
            draw(&mut core, 3, &[[513.0, 380.0], [513.0, 420.0]], None);
            let pieces = committed(&core);
            assert_eq!(pieces.len(), 2, "{zoom}");
            let frame = core.frame(1000.0, 800.0, 16_667);
            let mut cache = HashMap::new();
            let triangles = drawn(&frame.tiles, &mut cache);
            assert!(!covered(&triangles, [513.0, 407.0]), "{zoom}: ink left under the eraser");
            assert!(covered(&triangles, [500.0, 407.0]) && covered(&triangles, [526.0, 407.0]), "{zoom}: ink missing beside the eraser");
            core.undo();
            let frame = core.frame(1000.0, 800.0, 16_667);
            assert!(covered(&drawn(&frame.tiles, &mut cache), [513.0, 407.0]), "{zoom}: undo restores the ink");
        }
    }

    #[test]
    fn ink_too_small_to_see_is_not_erased() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        draw(&mut core, 1, &[[500.0, 400.0], [510.0, 400.0]], None);
        core.zoom_at(500.0, 400.0, 1e-3);
        core.set_tool(Tool::EraseStroke);
        draw(&mut core, 2, &[[499.0, 400.0], [501.0, 400.0]], None);
        assert_eq!(committed(&core).len(), 1);
        assert!(core.undo.len() == 1);
    }

    #[test]
    fn loading_a_scene_starts_a_blank_history() {
        let mut core = Core::default();
        crossing(&mut core);
        core.undo();
        core.load_scene(0, 0);
        let frame = core.frame(1000.0, 800.0, 16_667);
        assert!(frame.tiles.is_empty() && !core.can_undo() && !core.can_redo());
    }

    #[test]
    fn a_saved_canvas_reopens_with_the_same_ink_order_and_view() {
        let id = [7_u8; 16];
        let mut core = Core::default();
        crossing(&mut core);
        core.set_tool(Tool::ErasePart);
        draw(&mut core, 4, &[[400.0, 380.0], [400.0, 420.0]], None);
        core.undo();
        core.redo();
        core.pan(-123.5, 77.25);
        core.zoom_at(500.0, 400.0, 1.5);
        let before = committed(&core);
        let camera = core.camera.clone();
        let bytes = core.save_document(&id).unwrap();
        let mut resumed = Core::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(resumed.camera, camera);
        assert_eq!(committed(&resumed), before);
        assert!(!resumed.can_undo() && !resumed.can_redo());
        core.set_tool(Tool::Draw);
        draw(&mut core, 9, &[[300.0, 650.0], [310.0, 650.0]], None);
        draw(&mut resumed, 9, &[[300.0, 650.0], [310.0, 650.0]], None);
        assert_eq!(committed(&resumed), committed(&core), "the next stroke lands as without a restart");
    }

    #[test]
    fn deep_zoom_and_distant_ink_round_trip_exactly() {
        let id = [1_u8; 16];
        for factor in [1e50, 1e100] {
            let mut core = Core::default();
            core.frame(1000.0, 800.0, 16_667);
            core.zoom_at(500.0, 400.0, factor);
            draw(&mut core, 1, &[[620.0, 310.0], [640.0, 330.0]], None);
            core.pan(20.0, -30.0);
            draw(&mut core, 2, &[[20_000.0, -40_000.0], [20_020.0, -40_020.0]], None);
            let before = committed(&core);
            let bytes = core.save_document(&id).unwrap();
            let mut resumed = Core::default();
            assert_eq!(resumed.open_document(&bytes).unwrap(), id);
            assert_eq!(committed(&resumed), before, "{factor}");
            let mut cache = HashMap::new();
            let original = drawn(&core.frame(1000.0, 800.0, 16_667).tiles, &mut cache);
            let reopened = drawn(&resumed.frame(1000.0, 800.0, 16_667).tiles, &mut cache);
            assert_eq!(reopened, original, "{factor}");
        }
    }

    #[test]
    fn pen_and_highlighter_styles_reach_live_and_saved_ink() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_pen_style(0x00D9_3025, 8.0);
        core.set_highlighter_style(0xFF38_BDF8, 500.0);
        core.set_tool(Tool::Highlight);
        core.pointer_down(1, 100.0, 100.0, Some(0.2), 0);
        core.pointer_move(1, 300.0, 100.0, Some(0.2), 10_000);
        let live = core.frame(1000.0, 800.0, 16_667).active_style.unwrap();
        assert_eq!((live.color, live.is_highlighter), (0xFF38_BDF8, true));
        assert!((live.bounds[3] - live.bounds[1] - 96.0).abs() < 0.01, "{:?}", live.bounds);
        core.pointer_up(1, 20_000);
        assert!(core.frame(1000.0, 800.0, 16_667).active_style.is_none());
        core.set_tool(Tool::Draw);
        draw(&mut core, 2, &[[100.0, 300.0], [300.0, 300.0]], Some(0.5));
        let ink = committed(&core);
        assert_eq!(ink.iter().map(|s| s.3).collect::<Vec<_>>(), [
            StrokeStyle { kind: BrushKind::Highlight, color: 0xFF38_BDF8 },
            StrokeStyle { kind: BrushKind::Pen, color: 0xFFD9_3025 },
        ]);
        assert!(ink[0].2.iter().all(|p| p.width == 96.0), "highlighter ignores pressure");
        assert!(ink[1].2.iter().all(|p| p.width == 4.0), "pen follows pressure");

        let mut reopened = Core::default();
        reopened.set_pen_style(0xFF1E_64E8, 3.0);
        reopened.open_document(&core.save_document(&[4_u8; 16]).unwrap()).unwrap();
        assert_eq!(committed(&reopened), ink);
        assert_eq!(reopened.pen, (0xFF1E_64E8, 3.0), "opening a canvas keeps the chosen pen");
        reopened.undo();
        assert_eq!(committed(&reopened), ink, "a reopened canvas has no history");

        core.undo();
        assert_eq!(committed(&core), ink[..1]);
        core.redo();
        assert_eq!(committed(&core), ink);
        core.set_pen_style(0xFF00_0000, f32::NAN);
        assert_eq!(core.pen, (0xFFD9_3025, 8.0));
        core.set_pen_style(0xFF00_0000, 0.1);
        assert_eq!(core.pen, (0xFF00_0000, 1.0));
    }

    #[test]
    fn a_full_tile_round_trips_and_keeps_filling_the_next_tile() {
        let id = [2_u8; 16];
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        for index in 0..513 {
            let x = 100.0 + index as f64 * 0.1;
            draw(&mut core, index + 1, &[[x, 300.0], [x + 1.0, 300.0]], None);
        }
        let before = committed(&core);
        assert_eq!(before.iter().filter(|(tile, ..)| *tile == 0).count(), 512);
        assert_eq!(before.last().unwrap().0, 1);
        let bytes = core.save_document(&id).unwrap();
        let mut resumed = Core::default();
        resumed.open_document(&bytes).unwrap();
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(committed(&resumed), before);
        draw(&mut core, 600, &[[110.0, 320.0], [111.0, 320.0]], None);
        draw(&mut resumed, 600, &[[110.0, 320.0], [111.0, 320.0]], None);
        assert_eq!(committed(&resumed).last().unwrap().0, 1);
        assert_eq!(committed(&resumed), committed(&core));
    }

    #[test]
    fn a_hundred_thousand_stroke_canvas_round_trips() {
        let id = [3_u8; 16];
        let mut core = Core::default();
        core.load_scene(42, 100_000);
        core.pan(17.5, -21.25);
        let camera = core.camera.clone();
        let bytes = core.save_document(&id).unwrap();
        assert!(bytes.len() > 1_000_000, "{}", bytes.len());
        let mut resumed = Core::default();
        assert_eq!(resumed.open_document(&bytes).unwrap(), id);
        assert_eq!(resumed.camera, camera);
        assert_eq!(committed(&resumed), committed(&core));
    }

    #[test]
    fn a_save_during_a_held_or_cancelled_erase_restores_the_pre_gesture_ink() {
        let id = [4_u8; 16];
        for cancelled in [false, true] {
            let mut core = Core::default();
            crossing(&mut core);
            let before = committed(&core);
            core.set_tool(Tool::ErasePart);
            core.pointer_down(4, 400.0, 380.0, None, 0);
            for i in 0..20 {
                core.pointer_move(4, 400.0 + i as f64 * 16.0, 420.0, None, i * 100);
            }
            let erasing = core.erasing.as_ref().unwrap();
            assert!(!erasing.changes.is_empty(), "the live gesture has erased ink");
            let bytes = core.save_document(&id).unwrap();
            if cancelled {
                core.cancel_stroke();
                assert_eq!(committed(&core), before, "the cancel restores the ink");
            }
            let mut resumed = Core::default();
            assert_eq!(resumed.open_document(&bytes).unwrap(), id);
            resumed.frame(1000.0, 800.0, 16_667);
            assert_eq!(committed(&resumed), before,
                "the file saved mid-gesture reopens with the pre-gesture ink");
        }
    }

    #[test]
    fn a_save_after_a_completed_erase_persists_the_erased_ink() {
        let id = [8_u8; 16];
        let mut core = Core::default();
        crossing(&mut core);
        core.set_tool(Tool::EraseStroke);
        core.pointer_down(4, 500.0, 350.0, None, 0);
        core.pointer_move(4, 500.0, 360.0, None, 10_000);
        core.pointer_up(4, 20_000);
        assert!(!core.erasing.is_some() && core.can_undo());
        let erased = committed(&core);
        let bytes = core.save_document(&id).unwrap();
        core.cancel_stroke();
        let mut resumed = Core::default();
        resumed.open_document(&bytes).unwrap();
        resumed.frame(1000.0, 800.0, 16_667);
        assert_eq!(committed(&resumed), erased, "the completed erase is in the reopened canvas");
        assert!(!resumed.can_undo() && !resumed.can_redo(), "history starts blank after a reopen");
    }

    #[test]
    fn an_unreadable_file_is_rejected_and_leaves_the_canvas_untouched() {
        let mut core = Core::default();
        crossing(&mut core);
        let before = committed(&core);
        let camera = core.camera.clone();
        for bytes in [&b""[..], b"CNVL", b"XXXX00000000000000000000000"] {
            assert!(core.open_document(bytes).is_err(), "{bytes:?}");
        }
        assert_eq!(committed(&core), before);
        assert_eq!(core.camera, camera);
        assert!(core.can_undo());
    }

    #[test]
    fn home_returns_from_ten_views_without_touching_history() {
        let mut core = Core::default();
        let [w, h] = [1000.0, 800.0];
        core.frame(w, h, 16_667);
        core.pointer_down(1, 450.0, 400.0, None, 0);
        core.pointer_move(1, 550.0, 400.0, None, 1000);
        core.pointer_up(1, 2000);
        core.pointer_down(2, 500.0, 350.0, None, 3000);
        core.pointer_move(2, 500.0, 450.0, None, 4000);
        core.pointer_up(2, 5000);
        core.undo();
        assert!(core.can_undo() && core.can_redo());
        let before_ink = committed(&core);
        let origin = crate::coords::CanvasPos::default();

        let views: [(f64, f64, f64); 10] = [
            (0.0, 0.0, 1.0),
            (1e9, -5e8, 1.0),
            (-1e9, 1e9, 1e-10),
            (250.0, -400.0, 1e10),
            (-1e6 * w, 1e6 * h, 1e100),
            (1e6 * w, -1e6 * h, 1e-10),
            (123.5, 456.25, 999.96),
            (-88.0, 77.0, 1.0 / 1200.0),
            (0.0, 1e8, 1e50),
            (5e8, -5e8, 1e100),
        ];
        for (idx, (dx, dy, zoom)) in views.into_iter().enumerate() {
            core.pan(dx, dy);
            core.zoom_at(w / 2.0, h / 2.0, zoom);
            core.home();
            assert_eq!(core.camera, Camera::default(), "view {idx}");
            assert_eq!(core.zoom_readout(), "1×");
            let center = core.camera.canvas_to_screen(&origin, w, h);
            assert!((center[0] - w / 2.0).hypot(center[1] - h / 2.0) == 0.0, "view {idx}");
            assert!(core.can_undo() && core.can_redo());
            assert_eq!(committed(&core), before_ink);
        }

        core.new_canvas();
        assert!(committed(&core).is_empty());
        assert!(!core.can_undo() && !core.can_redo());
    }

    #[test]
    fn single_byte_corrupted_documents_never_panic_on_open_or_draw() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        draw(&mut core, 1, &[[100.0, 100.0], [200.0, 200.0]], None);
        let bytes = core.save_document(&[7_u8; 16]).unwrap();

        for idx in 0..bytes.len() {
            for value in [0x00_u8, 0x01, 0x02, 0x7F, 0x80, 0xFF] {
                let mut mutated = bytes.clone();
                mutated[idx] = value;
                let mut reader_core = Core::default();
                if reader_core.open_document(&mutated).is_ok() {
                    reader_core.frame(1000.0, 800.0, 16_667);
                    reader_core.pointer_down(1, 200.0, 200.0, None, 0);
                    reader_core.pointer_move(1, 260.0, 220.0, None, 1000);
                    reader_core.pointer_up(1, 2000);
                }
            }
        }
    }

    #[test]
    fn duplicate_endpoint_before_pointer_up_does_not_shift_smoothed_stroke() {
        let mut core = Core::default();
        core.frame(1000.0, 800.0, 16_667);
        core.set_smoothing(0.5);
        let input = noisy_line(5);
        core.pointer_down(1, input[0][0], input[0][1], None, 0);
        for (i, p) in input.iter().enumerate().skip(1) {
            core.pointer_move(1, p[0], p[1], None, i as u64 * 4_000);
        }
        let live_points = core.active.as_ref().unwrap().1.points().to_vec();
        let live_indices = core.frame(1000.0, 800.0, 16_667).active_mesh.indices.len();

        let last = *input.last().unwrap();
        core.pointer_move(1, last[0], last[1], None, input.len() as u64 * 4_000);
        core.pointer_up(1, input.len() as u64 * 4_000);

        let committed_indices: usize = core.frame(1000.0, 800.0, 16_667).tiles.iter()
            .filter_map(|tile| tile.changed_mesh.as_ref())
            .map(|mesh| mesh.indices.len())
            .sum();
        assert_eq!(committed(&core)[0].2, live_points);
        assert_eq!(committed_indices, live_indices);
    }
}
