//! A seeded editing session over the bridge API. After every step the saved document bytes and the
//! selection are hashed; the hashes must equal the trace recorded before the core was split into
//! crates. Record again only with `SESSION_TRACE_WRITE=1` and only when a change is meant to alter
//! documents or selection.

use std::fmt::Write as _;
use std::path::PathBuf;

use canvas_editor::ROTATE_HANDLE_PX;
use canvelis_core::api::*;
use sha2::{Digest, Sha256};

const STEPS: usize = 300;
const PAGES_FROM: usize = 150;
const W: f64 = 1280.0;
const H: f64 = 800.0;
const CANVAS_ID: [u8; 16] = [7; 16];

const OPS: &[&str] = &[
    "draw", "draw", "draw", "highlight", "erase-part", "erase-stroke", "lasso", "lasso", "rectangle",
    "drag", "resize", "rotate", "nudge", "resize-step", "restyle", "clone", "cut", "copy-paste",
    "add-image", "float", "pin", "reorder", "undo", "undo", "redo", "add-page", "move-page",
];

/// A closed loop written out, so the script does no trigonometry whose last bits differ between
/// math libraries.
const OCTAGON: [[f64; 2]; 9] = [
    [1.0, 0.0], [0.75, 0.75], [0.0, 1.0], [-0.75, 0.75], [-1.0, 0.0], [-0.75, -0.75], [0.0, -1.0], [0.75, -0.75], [1.0, 0.0],
];

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: u64) -> u64 { self.next() % n }

    fn range(&mut self, lo: f64, hi: f64) -> f64 { lo + (hi - lo) * (self.next() >> 11) as f64 / (1u64 << 53) as f64 }

    fn point(&mut self) -> [f64; 2] { [self.range(80.0, W - 80.0), self.range(80.0, H - 80.0)] }
}

struct Session {
    rng: Rng,
    pointer: u64,
    time_us: u64,
    images: Vec<Vec<u8>>,
}

impl Session {
    fn gesture(&mut self, points: &[[f64; 2]]) {
        self.pointer += 1;
        let id = self.pointer;
        self.time_us += 100_000;
        pointer_down(id, points[0][0], points[0][1], Some(0.5), self.time_us);
        for p in &points[1..] {
            self.time_us += 8_000;
            pointer_move(id, p[0], p[1], Some(0.5), self.time_us);
            frame(W, H, 8_333);
        }
        self.time_us += 8_000;
        pointer_up(id, self.time_us);
    }

    fn line(&mut self) -> Vec<[f64; 2]> {
        let count = 3 + self.rng.below(6) as usize;
        let mut at = self.rng.point();
        (0..count)
            .map(|_| {
                let p = at;
                at = [(at[0] + self.rng.range(-90.0, 90.0)).clamp(10.0, W - 10.0), (at[1] + self.rng.range(-90.0, 90.0)).clamp(10.0, H - 10.0)];
                p
            })
            .collect()
    }

    fn selection_box(&self) -> Option<[f64; 4]> {
        let bounds = frame(W, H, 8_333).selection?.bounds;
        (bounds.len() == 4).then(|| std::array::from_fn(|i| f64::from(bounds[i])))
    }

    fn select(&mut self, mode: SelectMode) {
        set_tool(Tool::Select);
        set_select_mode(mode);
        let [cx, cy] = self.rng.point();
        let r = self.rng.range(250.0, 650.0);
        let points: Vec<[f64; 2]> = match mode {
            SelectMode::Lasso => OCTAGON.iter().map(|[x, y]| [cx + r * x, cy + 0.7 * r * y]).collect(),
            SelectMode::Rectangle => vec![[cx - r, cy - r / 2.0], [cx, cy], [cx + r, cy + r / 2.0]],
        };
        self.gesture(&points);
    }

    /// Drags a handle of the selection box: the center moves, a corner resizes, the knob above rotates.
    fn drag_handle(&mut self, handle: &str) {
        let Some([l, t, r, b]) = self.selection_box() else { return };
        set_tool(Tool::Select);
        let grip = match handle {
            "drag" => [(l + r) / 2.0, (t + b) / 2.0],
            "resize" => [r, b],
            _ => [(l + r) / 2.0, t - ROTATE_HANDLE_PX],
        };
        let d = [self.rng.range(-60.0, 60.0), self.rng.range(-60.0, 60.0)];
        let path: Vec<[f64; 2]> = (0..=4).map(|i| [grip[0] + d[0] * f64::from(i) / 4.0, grip[1] + d[1] * f64::from(i) / 4.0]).collect();
        self.gesture(&path);
    }

    fn add_image(&mut self) {
        let bytes = self.images[self.rng.below(self.images.len() as u64) as usize].clone();
        let at = self.rng.point();
        let ticket = begin_add_images(Some((at[0], at[1])));
        if let Ok(IntakeResult { item: Some(item), .. }) = intake_bytes(bytes, add_budget(&ticket), None) {
            add_images(&ticket, vec![item]);
        }
    }

    fn pick_embed(&mut self, floating: bool) -> Option<EmbedListItem> {
        let embeds: Vec<EmbedListItem> = list_embeds().into_iter().filter(|e| e.floating == floating).collect();
        (!embeds.is_empty()).then(|| embeds[self.rng.below(embeds.len() as u64) as usize].clone())
    }

    /// Runs one step: its name, the saved document's hash, the selection count and the selection's hash.
    fn step(&mut self, pages: bool) -> (&'static str, String, u32, String) {
        let op = loop {
            let op = OPS[self.rng.below(OPS.len() as u64) as usize];
            if pages || !op.ends_with("-page") {
                break op;
            }
        };
        match op {
            "draw" | "highlight" | "erase-part" | "erase-stroke" => {
                set_tool(match op {
                    "draw" => Tool::Draw,
                    "highlight" => Tool::Highlight,
                    "erase-part" => Tool::ErasePart,
                    _ => Tool::EraseStroke,
                });
                if op == "draw" {
                    set_pen_style(0xFF00_0000 | (self.rng.next() as u32 & 0xFF_FFFF), self.rng.range(1.0, 12.0) as f32);
                }
                let line = self.line();
                self.gesture(&line);
            }
            "lasso" => self.select(SelectMode::Lasso),
            "rectangle" => self.select(SelectMode::Rectangle),
            "drag" | "resize" | "rotate" => self.drag_handle(op),
            "nudge" => nudge_selection(self.rng.range(-20.0, 20.0).round(), self.rng.range(-20.0, 20.0).round()),
            "resize-step" => resize_selection_step(if self.rng.below(2) == 0 { 10.0 } else { -10.0 }),
            "restyle" => {
                let color = 0xFF00_0000 | (self.rng.next() as u32 & 0xFF_FFFF);
                restyle_selection(self.rng.below(2) == 0, Some(color), Some(self.rng.range(1.0, 16.0) as f32), self.rng.below(2) == 0);
            }
            "clone" => clone_selection(),
            "cut" => cut_selection(),
            "copy-paste" => {
                copy_selection();
                let at = self.rng.point();
                paste(at[0], at[1]);
            }
            "add-image" => self.add_image(),
            "float" => {
                if let Some(e) = self.pick_embed(false) {
                    float_embed(e.id);
                }
            }
            "pin" => {
                if let Some(e) = self.pick_embed(true) {
                    let [x, y] = self.rng.point();
                    pin_embed(e.id, vec![x, y, self.rng.range(40.0, 300.0), self.rng.range(40.0, 300.0)]);
                }
            }
            "reorder" => {
                let step = [LayerStep::Up, LayerStep::Down, LayerStep::Top, LayerStep::Bottom][self.rng.below(4) as usize];
                let floating = self.rng.below(2) == 0;
                if let Some(e) = self.pick_embed(floating) {
                    reorder_embed(e.id, step);
                }
            }
            "undo" => undo(),
            "redo" => redo(),
            "add-page" => {
                add_page(self.rng.below(2) == 0);
            }
            _ => {
                let count = list_pages().len() as u64;
                move_page(self.rng.below(count) as u32, self.rng.below(count) as u32);
            }
        }
        let doc = save_document(CANVAS_ID.to_vec()).expect("the session always saves");
        let frame = frame(W, H, 8_333);
        let mut selection = Sha256::new();
        if let Some(s) = &frame.selection {
            for v in &s.bounds {
                selection.update(v.to_bits().to_le_bytes());
            }
            selection.update([u8::from(s.has_embed), u8::from(s.has_ink)]);
        }
        (op, hex(&Sha256::digest(&doc)[..8]), selection_count(), hex(&selection.finalize()[..8]))
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().fold(String::new(), |mut out, b| {
        let _ = write!(out, "{b:02x}");
        out
    })
}

fn configure(kind: SpaceKind) {
    new_configured_canvas(NewCanvasConfig {
        space_kind: kind,
        page_width_mm: 210.0,
        page_height_mm: 297.0,
        infinite_zoom: kind == SpaceKind::Infinite,
        default_paper: PaperSpecOut::default(),
        cover: CoverSpecOut::none(),
        assets: vec![],
    });
}

/// The trace text and the steps that changed the document or the selection.
fn trace() -> (String, Vec<&'static str>) {
    let fixtures = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../test/fixtures/embeds/clean");
    let images = ["opaque.png", "transparent.png", "baseline.jpg", "1x1.png"]
        .map(|name| std::fs::read(fixtures.join(name)).unwrap())
        .to_vec();
    let mut session = Session { rng: Rng(0x0C4A_5E55), pointer: 0, time_us: 0, images };
    configure(SpaceKind::Infinite);
    frame(W, H, 8_333);
    let mut out = String::new();
    let mut changed = Vec::new();
    let mut last = String::new();
    for step in 0..STEPS {
        if step == PAGES_FROM {
            configure(SpaceKind::Pages);
            add_page(true);
            frame(W, H, 8_333);
        }
        let (op, doc, count, selection) = session.step(step >= PAGES_FROM);
        let state = format!("doc {doc} sel {count} {selection}");
        if state != last {
            changed.push(op);
        }
        writeln!(out, "{step:03} {op:<12} {state}").unwrap();
        last = state;
    }
    (out, changed)
}

#[test]
fn a_seeded_session_keeps_its_recorded_documents_and_selections() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/session_trace.txt");
    let (now, changed) = trace();
    let idle: Vec<&str> = OPS.iter().copied().filter(|op| !changed.contains(op)).collect();
    assert!(idle.is_empty(), "these steps never changed the document or selection, so the trace no longer covers them: {idle:?}");
    if std::env::var_os("SESSION_TRACE_WRITE").is_some() {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, &now).unwrap();
        return;
    }
    let recorded = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("{}: {e}; record it on an unchanged tree with SESSION_TRACE_WRITE=1", path.display()));
    for (was, is) in recorded.lines().zip(now.lines()) {
        assert_eq!(is, was, "the session diverged from the recorded trace at this step (now, then)");
    }
    assert_eq!(now.lines().count(), recorded.lines().count(), "the trace length changed");
}
