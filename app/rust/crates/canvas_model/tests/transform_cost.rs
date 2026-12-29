use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

use canvas_model::coords::{Camera, CanvasPos};
use canvas_model::scene::{AffineMap, Change, Scene, StrokeEdit};
use canvas_model::stroke::{Point, StrokeStyle};

struct Counting;

#[global_allocator]
static ALLOCATOR: Counting = Counting;

thread_local! {
    static ALLOCATED: Cell<usize> = const { Cell::new(0) };
}

fn count(bytes: usize) {
    let _ = ALLOCATED.try_with(|total| total.set(total.get() + bytes));
}

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        count(layout.size());
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        count(size);
        unsafe { System.realloc(ptr, layout, size) }
    }
}

const STROKES: usize = 512;
const VIEWPORT: [f64; 2] = [800.0, 600.0];
const PIVOT: [f64; 2] = [400.0, 300.0];

fn fixture(tiles: usize) -> Scene {
    let mut scene = Scene::default();
    for i in 0..STROKES * tiles {
        let points = [0.0, 3.0].map(|x| Point { x, y: x / 2.0, width: 1.0 });
        let anchor = CanvasPos::default().shifted([(i % 32) as f64, (i / 32) as f64]);
        scene.insert(&anchor, StrokeStyle::DEFAULT_PEN, i as u32 + 1, 1.0, points.into());
    }
    assert_eq!(scene.tiles().len(), tiles);
    scene
}

fn measured(edit: impl FnOnce(&mut Scene) -> Vec<Change>) -> (usize, usize) {
    let mut scene = fixture(1);
    let before = ALLOCATED.get();
    let changes = edit(&mut scene);
    let bytes = ALLOCATED.get() - before;
    for change in &changes {
        let Change::Splice { removed, inserted, .. } = change else { panic!("strokes must be spliced") };
        assert_eq!(removed.capacity(), removed.len());
        assert_eq!(inserted.capacity(), inserted.len());
    }
    (bytes, changes.len())
}

#[test]
fn recoloring_one_of_512_selected_strokes_only_allocates_history_for_one() {
    let all: Vec<_> = (0..STROKES).map(|i| (0, i)).collect();
    let [single, selected] = [&all[255..256], &all[..]].map(|selection| {
        measured(|scene| {
            let changes = scene.edit(&Camera::default(), VIEWPORT, selection, PIVOT, |stroke, _, _| {
                if stroke.group != 256 {
                    return StrokeEdit::Keep;
                }
                StrokeEdit::Replace(stroke.restyled(StrokeStyle { color: 0xFF11_2233, ..stroke.style }))
            });
            assert_eq!(scene.tiles()[0].strokes[255].style.color, 0xFF11_2233);
            changes
        })
    });
    assert_eq!((single.1, selected.1), (1, 1));
    assert!(selected.0 <= single.0 + std::mem::size_of_val(all.as_slice()), "selected {} single {}", selected.0, single.0);
}

#[test]
fn recoloring_two_neighbours_only_allocates_history_for_the_pair() {
    let all: Vec<_> = (0..STROKES).map(|i| (0, i)).collect();
    let [pair, selected] = [&all[510..], &all[..]].map(|selection| {
        measured(|scene| {
            let changes = scene.edit(&Camera::default(), VIEWPORT, selection, PIVOT, |stroke, _, _| {
                if stroke.group < 511 {
                    return StrokeEdit::Keep;
                }
                StrokeEdit::Replace(stroke.restyled(StrokeStyle { color: 0xFF11_2233, ..stroke.style }))
            });
            for stroke in &scene.tiles()[0].strokes[510..] {
                assert_eq!(stroke.style.color, 0xFF11_2233);
            }
            changes
        })
    });
    assert_eq!((pair.1, selected.1), (1, 1));
    assert!(selected.0 <= pair.0 + std::mem::size_of_val(all.as_slice()), "selected {} pair {}", selected.0, pair.0);
}

#[test]
fn fragmented_rotation_keeps_descending_order_and_groups_a_late_neighbour() {
    let mut selection: Vec<_> = (0..STROKES).step_by(2).map(|i| (0, i)).collect();
    selection.extend([(0, 6), (0, STROKES)]);
    let map = AffineMap { linear: [0.8, -0.6, 0.6, 0.8], ..AffineMap::identity() };
    for last in [510, 511] {
        selection.push((0, last));
        let mut scene = fixture(1);
        let snapshot = scene.clone();
        let offsets = |scene: &Scene| scene.tiles()[0].strokes.iter().map(|s| s.offset).collect::<Vec<_>>();
        let before = offsets(&scene);
        let changes = scene.transform_affine(&Camera::default(), VIEWPORT, &selection, PIVOT, map);
        assert_eq!(changes.len(), STROKES / 2);
        for (change, expected) in changes.iter().zip((0..STROKES).step_by(2).rev()) {
            let Change::Splice { index, removed, inserted, .. } = change else { panic!() };
            assert_eq!(*index, expected);
            assert_eq!(removed.len(), if expected == 510 && last == 511 { 2 } else { 1 });
            assert_eq!(inserted.len(), removed.len());
        }
        let after = offsets(&scene);
        assert_ne!(before, after);
        assert_eq!(offsets(&snapshot), before);
        scene.apply_all(&changes, false);
        assert_eq!(offsets(&scene), before);
        scene.apply_all(&changes, true);
        assert_eq!(offsets(&scene), after);
    }
}

#[test]
fn fragmented_delete_preserves_survivors_and_replay_order() {
    let order = std::env::var("CANVELIS_HISTORY_ORDER").ok();
    let (tiles, rounds) = if order.is_some() { (16, 21) } else { (2, 1) };
    let selection: Vec<_> = (0..tiles).flat_map(|t| (0..STROKES).step_by(2).map(move |i| (t, i))).collect();
    let groups = |scene: &Scene| scene.tiles().iter().flat_map(|tile| tile.strokes.iter().map(|s| s.group)).collect::<Vec<_>>();
    let mut samples = Vec::new();
    for _ in 0..rounds {
        let mut scene = fixture(tiles);
        let mut history = Vec::new();
        for action in order.as_deref().unwrap_or("delete").split('-') {
            let before = ALLOCATED.get();
            let start = std::time::Instant::now();
            let changes = if action == "delete" {
                scene.edit(&Camera::default(), VIEWPORT, &selection, PIVOT, |_, _, _| StrokeEdit::Delete)
            } else {
                let map = match action {
                    "move" => AffineMap { translate: [8.0, 5.0], ..AffineMap::identity() },
                    "rotate" => AffineMap { linear: [0.8, -0.6, 0.6, 0.8], ..AffineMap::identity() },
                    "resize" => AffineMap { linear: [1.1, 0.0, 0.0, 1.1], width_scale: 1.1, ..AffineMap::identity() },
                    _ => panic!("unknown action {action}"),
                };
                scene.transform_affine(&Camera::default(), VIEWPORT, &selection, PIVOT, map)
            };
            let sample = (action, start.elapsed().as_nanos(), ALLOCATED.get() - before);
            samples.push(sample);
            assert_eq!(changes.len(), selection.len());
            history.push(changes);
        }
        let deleted = history.last().unwrap();
        for (change, &(tile, index)) in deleted.iter().zip(selection.iter().rev()) {
            assert_eq!(change.tile_index(), (tile, index));
        }
        let all = 1..=(tiles * STROKES) as u32;
        let survivors: Vec<_> = all.clone().filter(|g| g % 2 == 0).collect();
        assert_eq!(groups(&scene), survivors);
        scene.apply_all(deleted, false);
        assert!(groups(&scene).into_iter().eq(all));
        scene.apply_all(deleted, true);
        assert_eq!(groups(&scene), survivors);
    }
    if order.is_some() {
        println!("samples_ns_bytes={samples:?}");
    }
}

#[test]
fn grouping_neighbours_keeps_allocations_bounded() {
    let neighbours: Vec<_> = (0..STROKES / 2).map(|i| (0, i)).collect();
    let separated: Vec<_> = (0..STROKES / 2).map(|i| (0, i * 2)).collect();
    let maps = [
        AffineMap { translate: [8.0, 5.0], ..AffineMap::identity() },
        AffineMap { linear: [0.8, -0.6, 0.6, 0.8], ..AffineMap::identity() },
        AffineMap { linear: [2.0, 0.0, 0.0, 2.0], width_scale: 2.0, ..AffineMap::identity() },
    ];
    for map in maps {
        let [grouped, single] = [&neighbours, &separated].map(|selection| {
            measured(|scene| scene.transform_affine(&Camera::default(), VIEWPORT, selection, PIVOT, map))
        });
        assert_eq!((grouped.1, single.1), (1, STROKES / 2));
        assert!(grouped.0 <= single.0, "{map:?}: grouped {} separated {}", grouped.0, single.0);
    }
    for delete in [false, true] {
        let [grouped, single] = [&neighbours, &separated].map(|selection| {
            measured(|scene| scene.edit(&Camera::default(), VIEWPORT, selection, PIVOT, |stroke, _, _| {
                if delete { StrokeEdit::Delete } else { StrokeEdit::Replace(stroke.clone()) }
            }))
        });
        assert_eq!((grouped.1, single.1), (1, STROKES / 2));
        assert!(grouped.0 <= single.0, "delete={delete}: grouped {} separated {}", grouped.0, single.0);
    }
    let all: Vec<_> = (0..STROKES).map(|i| (0, i)).collect();
    let [mixed, single] = [&all, &separated].map(|selection| {
        measured(|scene| scene.edit(&Camera::default(), VIEWPORT, selection, PIVOT, |stroke, _, _| {
            if stroke.group % 2 == 1 { StrokeEdit::Replace(stroke.clone()) } else { StrokeEdit::Keep }
        }))
    });
    assert_eq!((mixed.1, single.1), (STROKES / 2, STROKES / 2));
    assert!(mixed.0 <= single.0 * 3, "mixed {} separated {}", mixed.0, single.0);
}

#[test]
fn sparse_delete_at_tile_edges() {
    let edge = std::env::var("CANVELIS_SPARSE_DELETE").ok();
    let pairs: &[[usize; 2]] = match edge.as_deref() {
        None => &[[0, 2], [509, 511]],
        Some("start") => &[[0, 2]],
        Some("end") => &[[509, 511]],
        _ => panic!("expected start or end"),
    };
    let rounds = if edge.is_some() { 101 } else { 1 };
    let camera = Camera::default();
    for &pair in pairs {
        let selection = pair.map(|index| (0, index));
        let all: Vec<_> = (1..=STROKES as u32).collect();
        let survivors: Vec<_> = (0..STROKES).filter(|i| !pair.contains(i)).map(|i| i as u32 + 1).collect();
        let groups = |scene: &Scene| scene.tiles()[0].strokes.iter().map(|s| s.group).collect::<Vec<_>>();
        let mut samples = Vec::with_capacity(rounds);
        for _ in 0..rounds {
            let mut scene = fixture(1);
            let before = ALLOCATED.get();
            let start = std::time::Instant::now();
            let changes = scene.edit(&camera, VIEWPORT, &selection, PIVOT, |_, _, _| StrokeEdit::Delete);
            let elapsed = start.elapsed().as_nanos();
            samples.push((elapsed, ALLOCATED.get() - before));
            assert_eq!(changes.len(), 2);
            for (change, index) in changes.iter().zip(pair.into_iter().rev()) {
                assert_eq!(change.tile_index(), (0, index));
                let Change::Splice { removed, inserted, .. } = change else { panic!() };
                assert_eq!(removed.len(), 1);
                assert_eq!(removed[0].group, index as u32 + 1);
                assert!(inserted.is_empty());
            }
            assert_eq!(groups(&scene), survivors);
            scene.apply_all(&changes, false);
            assert_eq!(groups(&scene), all);
            scene.apply_all(&changes, true);
            assert_eq!(groups(&scene), survivors);
        }
        if edge.is_some() {
            let mut warm = samples[1..].to_vec();
            warm.sort_unstable();
            let p95 = warm[(warm.len() * 95).div_ceil(100) - 1].0;
            println!("indices={pair:?} warm_p95_ns={p95} first_n=1 samples_ns_bytes={samples:?}");
        }
    }
}
