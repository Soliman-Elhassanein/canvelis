use std::collections::{HashMap, HashSet};

use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::document::DocumentRevision;
use canvas_model::paper::{page_camera_for, page_rects, SpaceKind};
use canvas_model::scene::{Scene, TileData, TileRevision};

use crate::scheduler::{tile_prefix, Hidden};
use crate::{FrameInput, TileId};

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ChangedArea {
    pub bounds: [f64; 4],
    pub only_added: bool,
}

const EVERYTHING: [f64; 4] = [f64::NEG_INFINITY, f64::NEG_INFINITY, f64::INFINITY, f64::INFINITY];

struct Ink {
    identity: Option<u64>,
    bounds: [f32; 4],
}

struct DrawnTile {
    revision: TileRevision,
    origin: CanvasPos,
    order: canvas_model::order::OrderKey,
    bounds: [f32; 4],
    partly_hidden: bool,
    ink: Vec<Ink>,
}

#[derive(Default)]
pub(crate) struct Drawn {
    document: Option<DocumentRevision>,
    drag: Option<u64>,
    page_places: Vec<(u64, [f64; 4])>,
    tiles: HashMap<u64, Vec<DrawnTile>>,
}

fn join<T: PartialOrd + Copy>(a: [T; 4], b: [T; 4]) -> [T; 4] {
    std::array::from_fn(|i| if (b[i] < a[i]) == (i < 2) { b[i] } else { a[i] })
}

fn differing(old: &[Ink], new: &[Ink]) -> [Option<[f32; 4]>; 2] {
    let same = |(old, new): &(&Ink, &Ink)| old.identity == new.identity;
    let leading = old.iter().zip(new).take_while(same).count();
    let (old, new) = (&old[leading..], &new[leading..]);
    let trailing = old.iter().rev().zip(new.iter().rev()).take_while(same).count();
    let (old, new) = (&old[..old.len() - trailing], &new[..new.len() - trailing]);
    let identities = |ink: &[Ink]| ink.iter().map(|ink| ink.identity).collect::<HashSet<_>>();
    let (before, after) = (identities(old), identities(new));
    let kept = |ink: &[Ink], other: &HashSet<_>| -> Vec<_> {
        ink.iter().map(|ink| ink.identity).filter(|identity| other.contains(identity)).collect()
    };
    let in_order = kept(old, &after) == kept(new, &before);
    [(old, &after), (new, &before)].map(|(ink, other)| {
        ink.iter()
            .filter(|ink| ink.bounds[0] <= ink.bounds[2] && !(in_order && other.contains(&ink.identity)))
            .map(|ink| ink.bounds)
            .reduce(join)
    })
}

fn on_screen(origin: &CanvasPos, bounds: [f32; 4], camera: &Camera, [width, height]: [f64; 2]) -> [f64; 4] {
    let normal = origin.offset.iter().chain(&camera.pos.offset).all(|v| (0.0..=1.0).contains(v));
    if !normal || !bounds.iter().all(|v| v.is_finite()) {
        return EVERYTHING;
    }
    let place = |x: f32, y: f32| {
        camera.canvas_to_screen(&origin.shifted_from_level([x, y].map(f64::from), origin.level), width, height)
    };
    let [left, top] = place(bounds[0].next_down(), bounds[1].next_down());
    let [right, bottom] = place(bounds[2].next_up(), bounds[3].next_up());
    let area = [left, top, right, bottom];
    if area.iter().all(|v| v.is_finite()) { area } else { EVERYTHING }
}

impl DrawnTile {
    fn new(tile: &TileData, hidden: &[bool]) -> Self {
        let mut alone = TileData {
            origin: tile.origin.clone(),
            order: tile.order.clone(),
            strokes: Vec::with_capacity(1),
            non_empty_strokes: 0,
            bounds: tile.bounds,
            zoom_range: None,
            revision: tile.revision,
            geometry_revision: tile.geometry_revision,
            relocated: false, clone_source: None,
        };
        let shown = tile.strokes.iter().enumerate().filter(|&(i, _)| !hidden.get(i).copied().unwrap_or(false));
        let ink = shown.map(|(_, stroke)| {
            alone.strokes.clear();
            alone.strokes.push(stroke.clone());
            Ink { identity: alone.fingerprint(1), bounds: stroke.bounds }
        }).collect();
        Self { revision: tile.revision, origin: alone.origin, order: alone.order, bounds: tile.bounds, partly_hidden: !hidden.is_empty(), ink }
    }
}

impl Drawn {
    pub(crate) fn invalidate(&mut self) {
        self.document = None;
    }

    pub(crate) fn follow(&mut self, input: &FrameInput, hidden: &Hidden, is_added: impl Fn(&Scene, TileId) -> bool)
        -> Option<ChangedArea> {
        let FrameInput { document, view, interaction } = input;
        let drag = interaction.drag.as_ref().map(|drag| drag.id);
        if self.document == Some(document.revision) && self.drag == drag {
            return None;
        }
        self.drag = drag;
        let known = self.document.replace(document.revision).is_some();
        let endless = document.space_kind == SpaceKind::Infinite;
        let pages = if endless { &[][..] } else { &document.pages[..] };
        let rects = page_rects(pages.iter().map(|page| (page.width_mm, page.height_mm)));
        let page_places: Vec<_> = pages.iter().map(|page| page.id).zip(rects).collect();
        let mut scenes: Vec<(u64, &Scene, Camera)> = pages.iter().zip(&page_places)
            .map(|(page, (id, rect))| (*id, &page.scene, page_camera_for(&view.camera, *rect)))
            .collect();
        if endless {
            scenes.push((0, &document.scene, view.camera.clone()));
        }
        self.tiles.retain(|id, _| scenes.iter().any(|(page, ..)| page == id));
        let everything = !known || page_places != self.page_places;
        self.page_places = page_places;

        let mut area: Option<[f64; 4]> = None;
        let mut only_added = !everything;
        for (page, scene, camera) in scenes {
            let drawn = self.tiles.entry(page).or_default();
            for (id, tile) in scene.tiles().iter().enumerate() {
                let hidden = if interaction.selection_page == page { hidden.of(id) } else { &[] };
                let old = drawn.get(id);
                if old.is_some_and(|old| old.revision == tile.revision && !old.partly_hidden && hidden.is_empty()) {
                    continue;
                }
                let new = DrawnTile::new(tile, hidden);
                let [before, after] = match old {
                    Some(old) if old.order != new.order => [old, &new].map(|tile| (tile.bounds[0] <= tile.bounds[2]).then_some(tile.bounds)),
                    _ => differing(old.map_or(&[], |old| &old.ink), &new.ink),
                };
                only_added &= before.is_none() && (after.is_none() || is_added(scene, tile_prefix(page) | id as u64));
                let sides = [(old, before), (Some(&new), after)];
                for (tile, bounds) in sides.into_iter().filter_map(|(tile, bounds)| tile.zip(bounds)) {
                    let place = on_screen(&tile.origin, bounds, &camera, view.viewport);
                    area = Some(area.map_or(place, |area| join(area, place)));
                }
                if id < drawn.len() {
                    drawn[id] = new;
                } else {
                    drawn.push(new);
                }
            }
        }
        let bounds = if everything { Some(EVERYTHING) } else { area };
        bounds.map(|bounds| ChangedArea { bounds, only_added })
    }
}
