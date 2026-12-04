use crate::coords::cell_scale;
use crate::document::{self, DocumentClass};

const REF_WIDTH: f64 = 1000.0;
const REF_HEIGHT: f64 = 1292.0;

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewStroke {
    /// Flat normalized `(x, y)` pairs in `[0, 1]` space relative to the saved view box.
    pub points: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PreviewOut {
    pub ok: bool,
    pub newer_version: bool,
    pub strokes: Vec<PreviewStroke>,
    pub message: Option<String>,
}

/// Extracts strokes visible at the document's saved view without touching the global Core.
pub fn preview_strokes(bytes: &[u8], max_points: u32) -> PreviewOut {
    match document::classify(bytes) {
        DocumentClass::NewerVersion => {
            return PreviewOut {
                ok: false,
                newer_version: true,
                strokes: Vec::new(),
                message: Some("made by a newer version".into()),
            };
        }
        DocumentClass::Corrupt => {
            return PreviewOut {
                ok: false,
                newer_version: false,
                strokes: Vec::new(),
                message: Some("corrupt canvas".into()),
            };
        }
        DocumentClass::Readable => {}
    }

    let Ok((_, camera, tiles)) = document::parse(bytes) else {
        return PreviewOut {
            ok: false,
            newer_version: false,
            strokes: Vec::new(),
            message: Some("corrupt canvas".into()),
        };
    };

    let budget = max_points as usize;
    if budget == 0 {
        return PreviewOut { ok: true, newer_version: false, strokes: Vec::new(), message: None };
    }
    let mut candidates: Vec<Vec<[f32; 2]>> = Vec::new();
    for tile in &tiles {
        let scale = cell_scale(tile.origin.level, camera.view_level, camera.zoom);
        if !scale.is_finite() || scale <= 0.0 {
            continue;
        }
        let origin = camera.canvas_to_screen(&tile.origin, REF_WIDTH, REF_HEIGHT);
        if !origin[0].is_finite() || !origin[1].is_finite() {
            continue;
        }
        for (offset, pts) in &tile.strokes {
            if pts.is_empty() {
                continue;
            }
            let mut min_x = f32::INFINITY;
            let mut min_y = f32::INFINITY;
            let mut max_x = f32::NEG_INFINITY;
            let mut max_y = f32::NEG_INFINITY;
            let mut mapped = Vec::with_capacity(pts.len());
            for p in pts.iter() {
                let nx = (((f64::from(p.x) + f64::from(offset[0])) * scale + origin[0]) / REF_WIDTH) as f32;
                let ny = (((f64::from(p.y) + f64::from(offset[1])) * scale + origin[1]) / REF_HEIGHT) as f32;
                if !nx.is_finite() || !ny.is_finite() {
                    continue;
                }
                min_x = min_x.min(nx);
                min_y = min_y.min(ny);
                max_x = max_x.max(nx);
                max_y = max_y.max(ny);
                mapped.push([nx, ny]);
            }
            if mapped.is_empty() {
                continue;
            }
            let visible = max_x >= -0.05 && min_x <= 1.05 && max_y >= -0.05 && min_y <= 1.05;
            if visible {
                candidates.push(mapped);
            }
        }
    }

    let total: usize = candidates.iter().map(Vec::len).sum();
    let mut strokes = Vec::new();
    let mut used = 0usize;
    if total <= budget {
        for pts in candidates {
            let mut flat = Vec::with_capacity(pts.len() * 2);
            for [x, y] in pts {
                flat.push(x);
                flat.push(y);
            }
            strokes.push(PreviewStroke { points: flat });
        }
    } else {
        for pts in candidates {
            let remaining_budget = budget.saturating_sub(used);
            if remaining_budget == 0 {
                break;
            }
            let share = ((pts.len() * budget) / total.max(1)).max(if pts.len() == 1 { 1 } else { 2 });
            let keep = share.min(remaining_budget).min(pts.len());
            if keep == 0 {
                continue;
            }
            let mut flat = Vec::with_capacity(keep * 2);
            if keep == 1 || pts.len() == 1 {
                flat.push(pts[0][0]);
                flat.push(pts[0][1]);
            } else {
                for i in 0..keep {
                    let idx = i * (pts.len() - 1) / (keep - 1);
                    flat.push(pts[idx][0]);
                    flat.push(pts[idx][1]);
                }
            }
            used += flat.len() / 2;
            strokes.push(PreviewStroke { points: flat });
        }
    }

    PreviewOut { ok: true, newer_version: false, strokes, message: None }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::Core;

    #[test]
    fn preview_is_deterministic_handles_errors_and_leaves_core_untouched() {
        let mut doc_core = Core::default();
        doc_core.frame(1000.0, 1292.0, 16_667);
        for i in 0..4_u64 {
            doc_core.pointer_down(i, 200.0 + i as f64 * 80.0, 300.0, None, 0);
            for step in 1..=20 {
                doc_core.pointer_move(
                    i,
                    200.0 + i as f64 * 80.0 + step as f64 * 8.0,
                    300.0 + step as f64 * 12.0,
                    None,
                    step * 1000,
                );
            }
            doc_core.pointer_up(i, 25_000);
        }
        let bytes = doc_core.save_document(&[7u8; 16]).unwrap();

        let mut active_core = Core::default();
        active_core.frame(1000.0, 800.0, 16_667);
        active_core.pointer_down(1, 50.0, 50.0, None, 0);
        active_core.pointer_move(1, 150.0, 50.0, None, 1000);
        active_core.pointer_up(1, 2000);
        let before_bytes = active_core.save_document(&[9u8; 16]).unwrap();

        let a = preview_strokes(&bytes, 30);
        let b = preview_strokes(&bytes, 30);
        assert!(a.ok && !a.newer_version);
        assert_eq!(a, b);
        assert!(!a.strokes.is_empty());
        let total_pts: usize = a.strokes.iter().map(|s| s.points.len() / 2).sum();
        assert!(total_pts <= 30);

        assert_eq!(active_core.save_document(&[9u8; 16]).unwrap(), before_bytes);

        let corrupt = preview_strokes(b"not-a-canvas", 100);
        assert!(!corrupt.ok && !corrupt.newer_version);

        let mut newer = bytes.clone();
        newer[4] = 2;
        newer[5] = 0;
        let newer_out = preview_strokes(&newer, 100);
        assert!(!newer_out.ok && newer_out.newer_version);
    }
}
