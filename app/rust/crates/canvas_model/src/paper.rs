use std::collections::HashSet;

use num_bigint::{BigInt, Sign};
use num_traits::ToPrimitive;

use crate::coords::Camera;

pub const PX_PER_MM: f64 = 96.0 / 25.4;
pub const PAGE_GAP_PX: f64 = 36.0;
pub const MIN_PAGE_MM: f64 = 50.0;
pub const MAX_PAGE_MM: f64 = 2000.0;
pub const MAX_PAGES: usize = 2000;
pub const MAX_BUILT_IN_COVER_DESIGN: u8 = 6;
pub const DEFAULT_PAPER_COLOR: u32 = 0xFFFF_FFFF;
pub const DEFAULT_LINE_COLOR: u32 = 0xFFC5_CEE0;
pub const MIN_CUSTOM_SPACING_MM: f32 = 3.0;
pub const MAX_CUSTOM_SPACING_MM: f32 = 25.0;
pub const MIN_CUSTOM_MARGIN_MM: f32 = 10.0;
pub const MAX_CUSTOM_MARGIN_MM: f32 = 60.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SpaceKind {
    Infinite,
    Pages,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PaperPattern {
    Blank,
    Lined,
    Grid,
    Dotted,
    Cornell,
    Music,
    CustomPattern,
    CustomImage,
    CalligraphyGuide,
    Checklist,
    DailyPlanner,
    DotGrid,
    EngineeringPaper,
    GuitarTablature,
    HandwritingPractice,
    HexagonGrid,
    IsometricDots,
    IsometricGrid,
    PleadingPaper,
    PolarGrid,
    RuledWithMargin,
    SemiLogPaper,
    Seyes,
    Storyboard,
    TwoPointPerspective,
    WeeklyPlanner,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PaperSpec {
    pub pattern: PaperPattern,
    pub paper_color: u32,
    pub base_pattern: PaperPattern,
    pub spacing_mm: f32,
    pub margin_enabled: bool,
    pub margin_mm: f32,
    pub line_color: u32,
    pub image_asset_id: Option<u32>,
    pub image_cover_fit: bool,
}

impl Default for PaperSpec {
    fn default() -> Self {
        Self {
            pattern: PaperPattern::Blank,
            paper_color: DEFAULT_PAPER_COLOR,
            base_pattern: PaperPattern::Lined,
            spacing_mm: 8.0,
            margin_enabled: false,
            margin_mm: 25.0,
            line_color: DEFAULT_LINE_COLOR,
            image_asset_id: None,
            image_cover_fit: true,
        }
    }
}

impl PaperSpec {
    pub fn effective_spacing_mm(&self) -> f32 {
        match self.pattern {
            PaperPattern::CustomPattern => self.spacing_mm,
            _ => 8.0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CoverKind {
    None,
    BuiltIn { design_id: u8, show_title: bool },
    Image { asset_id: u32 },
    PdfPage { page_index: u32 },
}

pub fn page_rects(sizes_mm: impl Iterator<Item = (f64, f64)>) -> Vec<[f64; 4]> {
    let mut rects = Vec::new();
    let mut y = 0.0;
    for (width_mm, height_mm) in sizes_mm {
        let w = width_mm * PX_PER_MM;
        let h = height_mm * PX_PER_MM;
        rects.push([-w / 2.0, y, w / 2.0, y + h]);
        y += h + PAGE_GAP_PX;
    }
    rects
}

pub fn page_camera_for(camera: &Camera, rect: [f64; 4]) -> Camera {
    Camera {
        pos: camera.pos.shifted_from_level([-rect[0], -rect[1]], 0),
        view_level: camera.view_level,
        zoom: camera.zoom,
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct InfinitePatternFrame {
    pub coarse_spacing_px: f32,
    pub fine_spacing_px: f32,
    pub fine_alpha: f32,
    pub phase_x_px: f32,
    pub phase_y_px: f32,
}

pub fn infinite_pattern(camera: &Camera, viewport: [f64; 2], spacing_mm: f32) -> InfinitePatternFrame {
    let clamped_mm = if spacing_mm.is_finite() {
        spacing_mm.clamp(MIN_CUSTOM_SPACING_MM, MAX_CUSTOM_SPACING_MM)
    } else {
        8.0
    };
    let mm_centi = (f64::from(clamped_mm) * 100.0).round() as u64;
    let reference_mm = 8.0;
    let zoom = if camera.zoom.is_finite() && camera.zoom >= 1.0 { camera.zoom } else { 1.0 };

    let mut reference_px = reference_mm * PX_PER_MM * zoom;
    let mut k_rel: i32 = 0;
    while reference_px >= 72.0 {
        reference_px *= 0.25;
        k_rel -= 1;
    }
    while reference_px < 18.0 {
        reference_px *= 4.0;
        k_rel += 1;
    }
    let s_fine = reference_px * mm_centi as f64 / (reference_mm * 100.0);
    let s_coarse = s_fine * 4.0;
    let t = ((reference_px - 18.0) / (reference_mm * PX_PER_MM - 18.0)).clamp(0.0, 1.0);
    let fine_alpha = (t * t * (3.0 - 2.0 * t)) as f32;

    let shift = 2 * (k_rel + 1);
    let (num, den) = if shift >= 0 {
        (BigInt::from(mm_centi * 96) << (shift as usize), BigInt::from(2540_u64))
    } else {
        (BigInt::from(mm_centi * 96), BigInt::from(2540_u64) << ((-shift) as usize))
    };
    let den_f64 = den.to_f64().unwrap_or(1.0);
    let top_left = camera
        .screen_to_canvas(0.0, 0.0, viewport[0], viewport[1])
        .at_level(camera.view_level);

    let phase: [f32; 2] = std::array::from_fn(|axis| {
        let scaled = &top_left.cell[axis] * &den;
        let mut rem_num = scaled % &num;
        if rem_num.sign() == Sign::Minus {
            rem_num += &num;
        }
        let rem_cells = rem_num.to_f64().unwrap_or(0.0) / den_f64 + f64::from(top_left.offset[axis]);
        let rem_px = (rem_cells * zoom).rem_euclid(s_coarse);
        (s_coarse - rem_px).rem_euclid(s_coarse) as f32
    });

    InfinitePatternFrame {
        coarse_spacing_px: s_coarse as f32,
        fine_spacing_px: s_fine as f32,
        fine_alpha,
        phase_x_px: phase[0],
        phase_y_px: phase[1],
    }
}

pub fn validate_page_dims(width_mm: f64, height_mm: f64) -> Result<(), String> {
    if !width_mm.is_finite()
        || !height_mm.is_finite()
        || !(MIN_PAGE_MM..=MAX_PAGE_MM).contains(&width_mm)
        || !(MIN_PAGE_MM..=MAX_PAGE_MM).contains(&height_mm)
    {
        return Err(format!("Page size must stay between {MIN_PAGE_MM} and {MAX_PAGE_MM} mm"));
    }
    Ok(())
}

pub fn validate_paper(
    spec: &PaperSpec,
    space_kind: SpaceKind,
    asset_ids: &HashSet<u32>,
) -> Result<(), String> {
    if !spec.spacing_mm.is_finite()
        || !(MIN_CUSTOM_SPACING_MM..=MAX_CUSTOM_SPACING_MM).contains(&spec.spacing_mm)
    {
        return Err(format!(
            "Paper spacing must be between {MIN_CUSTOM_SPACING_MM} and {MAX_CUSTOM_SPACING_MM} mm"
        ));
    }
    if !spec.margin_mm.is_finite()
        || !(MIN_CUSTOM_MARGIN_MM..=MAX_CUSTOM_MARGIN_MM).contains(&spec.margin_mm)
    {
        return Err(format!(
            "Margin line must be between {MIN_CUSTOM_MARGIN_MM} and {MAX_CUSTOM_MARGIN_MM} mm"
        ));
    }
    if space_kind == SpaceKind::Infinite && !matches!(
        spec.pattern,
        PaperPattern::Blank | PaperPattern::Lined | PaperPattern::Grid | PaperPattern::Dotted
            | PaperPattern::Cornell | PaperPattern::Music | PaperPattern::CustomPattern | PaperPattern::CustomImage
    ) {
        return Err("Page templates require a Pages canvas".to_string());
    }
    if spec.pattern == PaperPattern::CustomPattern
        && !matches!(spec.base_pattern, PaperPattern::Lined | PaperPattern::Grid | PaperPattern::Dotted)
    {
        return Err("Custom pattern base must be lines, grid, or dots".to_string());
    }
    if spec.pattern == PaperPattern::CustomImage {
        if space_kind != SpaceKind::Pages {
            return Err("Custom image paper is available on Pages canvases only".to_string());
        }
        let Some(id) = spec.image_asset_id else {
            return Err("Select an image for Custom image paper".to_string());
        };
        if !asset_ids.contains(&id) {
            return Err("Referenced paper image is missing".to_string());
        }
    } else if spec.image_asset_id.is_some() {
        return Err("Unexpected image asset on non-image paper".to_string());
    }
    Ok(())
}

pub fn validate_cover(cover: CoverKind, asset_ids: &HashSet<u32>) -> Result<(), String> {
    match cover {
        CoverKind::None | CoverKind::PdfPage { .. } => Ok(()),
        CoverKind::BuiltIn { design_id, .. } => {
            if design_id > MAX_BUILT_IN_COVER_DESIGN {
                Err("Cover design is out of range".to_string())
            } else {
                Ok(())
            }
        }
        CoverKind::Image { asset_id } => {
            if asset_ids.contains(&asset_id) {
                Ok(())
            } else {
                Err("Referenced cover image is missing".to_string())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn infinite_spacing_scales_both_grids_at_each_zoom() {
        for factor in [1e-100, 0.1, 1.0, 2.3, 65535.9, 65536.0, 1e100] {
            let mut camera = Camera::default();
            camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
            let reference = infinite_pattern(&camera, [1000.0, 800.0], 8.0);
            for mm in [3.0, 4.0, 5.0, 12.0, 16.0, 25.0] {
                let frame = infinite_pattern(&camera, [1000.0, 800.0], mm);
                assert!((frame.fine_spacing_px / reference.fine_spacing_px - mm / 8.0).abs() < 1e-5);
                assert!((frame.coarse_spacing_px / reference.coarse_spacing_px - mm / 8.0).abs() < 1e-5);
                assert_eq!(frame.fine_alpha, reference.fine_alpha);
            }
        }
    }

    #[test]
    fn adaptive_infinite_pattern_spans_all_depths_continuously() {
        for factor in [1e-100, 0.1, 1.0, 2.3, 65535.9, 65536.0, 1e100] {
            let mut camera = Camera::default();
            camera.zoom_at(500.0, 400.0, factor, 1000.0, 800.0);
            let frame = infinite_pattern(&camera, [1000.0, 800.0], 8.0);
            assert!((72.0..288.0).contains(&frame.coarse_spacing_px), "{factor}: {frame:?}");
            assert!((18.0..72.0).contains(&frame.fine_spacing_px), "{factor}: {frame:?}");
            assert!((0.0..=1.0).contains(&frame.fine_alpha));
            assert!((0.0..frame.coarse_spacing_px).contains(&frame.phase_x_px));
            assert!((0.0..frame.coarse_spacing_px).contains(&frame.phase_y_px));
        }

        let mut before_cross = Camera::default();
        before_cross.zoom_at(500.0, 400.0, 65535.99, 1000.0, 800.0);
        let a = infinite_pattern(&before_cross, [1000.0, 800.0], 8.0);
        before_cross.zoom_at(500.0, 400.0, 65536.01 / 65535.99, 1000.0, 800.0);
        let b = infinite_pattern(&before_cross, [1000.0, 800.0], 8.0);
        assert!((a.coarse_spacing_px - b.coarse_spacing_px).abs() < 0.25, "{a:?} vs {b:?}");
        assert!((a.phase_x_px - b.phase_x_px).abs() < 0.25, "{a:?} vs {b:?}");
    }
}
