use std::collections::HashMap;
use std::f64::consts::SQRT_2;
use std::sync::{Arc, Mutex, OnceLock};

use vello_cpu::color::{AlphaColor, Srgb};
use vello_cpu::kurbo::{Affine, BezPath, Cap, Circle, Join, Rect, Shape, Stroke, stroke};
use vello_cpu::peniko::{BlendMode, Compose, Extend, ImageAlphaType, ImageQuality, ImageSampler, Mix};
use vello_cpu::{Image, ImageSource, PixelMetadata, Pixmap, RenderContext, Resources};

use crate::Raster;

pub const MAX_SIDE: u16 = 8192;
pub(crate) const MAX_PIXELS: u32 = 1 << 24;
const MAX_OPS: usize = 1 << 20;
const MAX_FLOATS: usize = 1 << 24;
const MAX_DEPTH: usize = 64;
const MAX_COORD: f64 = 1e7;
const MAX_IMAGES: usize = 4096;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Blend {
    Darken,
    Multiply,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Op {
    Stroke { argb: u32, paths: u32, width: f64 },
    Fill { argb: u32, contours: u32, transform: [f64; 6] },
    Image { image: u64, source: [f64; 4], transform: [f64; 6] },
    Clip { rect: [f64; 4], radius: f64 },
    Shadow { argb: u32, card: [f64; 4], radius: f64, offset: [f64; 2], spread: f64, blur: f64 },
    Opacity { alpha: f32 },
    Blend { mode: Blend },
    Pop,
}

pub struct Composition<'a> {
    pub width: u16,
    pub height: u16,
    pub ops: &'a [Op],
    pub points: &'a [f32],
    pub counts: &'a [u32],
}

struct Stored {
    pixmap: Arc<Pixmap>,
    serial: u64,
}

#[derive(Default)]
struct Registry {
    images: HashMap<u64, Stored>,
    next: u64,
    #[cfg(all(feature = "reuse-uploads", not(target_arch = "wasm32")))]
    uploads: [crate::gpu::Uploads; 2],
}

fn registry() -> &'static Mutex<Registry> {
    static IMAGES: OnceLock<Mutex<Registry>> = OnceLock::new();
    IMAGES.get_or_init(Default::default)
}

#[cfg(all(feature = "reuse-uploads", not(target_arch = "wasm32")))]
pub(crate) fn take_uploads() -> [crate::gpu::Uploads; 2] {
    std::mem::take(&mut registry().lock().unwrap_or_else(std::sync::PoisonError::into_inner).uploads)
}

#[cfg(all(feature = "reuse-uploads", not(target_arch = "wasm32")))]
pub(crate) fn keep_uploads(mut uploads: [crate::gpu::Uploads; 2]) {
    let mut registry = registry().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    for view in &mut uploads {
        view.retain(|id, (serial, _)| registry.images.get(id).is_some_and(|stored| stored.serial == *serial));
    }
    registry.uploads = uploads;
}

#[cfg(all(test, feature = "reuse-uploads", not(target_arch = "wasm32")))]
pub(crate) fn upload_count() -> usize {
    registry().lock().unwrap().uploads.iter().map(HashMap::len).sum()
}

pub fn put_image(id: u64, width: u16, height: u16, premultiplied: Vec<u8>) -> bool {
    if width == 0 || height == 0 || premultiplied.len() != usize::from(width) * usize::from(height) * 4 {
        return false;
    }
    let Ok(mut registry) = registry().lock() else { return false };
    if !registry.images.contains_key(&id) && registry.images.len() >= MAX_IMAGES {
        return false;
    }
    let opaque = premultiplied.as_chunks::<4>().0.iter().all(|p| p[3] == 255);
    let pixmap = Pixmap::from_parts(premultiplied, width, height,
        PixelMetadata::new(ImageAlphaType::AlphaPremultiplied, !opaque));
    registry.next += 1;
    let serial = registry.next;
    registry.images.insert(id, Stored { pixmap: Arc::new(pixmap), serial });
    #[cfg(all(feature = "reuse-uploads", not(target_arch = "wasm32")))]
    let retired = registry.uploads.each_mut().map(|view| view.remove(&id));
    drop(registry);
    #[cfg(all(feature = "reuse-uploads", not(target_arch = "wasm32")))]
    drop(retired);
    #[cfg(feature = "upload-probes")]
    eprintln!("registration id={id} serial={serial} bytes={}", u64::from(width) * u64::from(height) * 4);
    true
}

pub fn drop_image(id: u64) {
    if let Ok(mut registry) = registry().lock() {
        registry.images.remove(&id);
        #[cfg(all(feature = "reuse-uploads", not(target_arch = "wasm32")))]
        {
            let retired = registry.uploads.each_mut().map(|view| view.remove(&id));
            drop(registry);
            drop(retired);
        }
    }
}

pub fn image_count() -> usize {
    registry().lock().map(|r| r.images.len()).unwrap_or(0)
}

#[derive(Clone)]
pub(crate) struct Used {
    pub id: u64,
    pub serial: u64,
    pub pixmap: Arc<Pixmap>,
}

pub(crate) enum Step {
    Fill(AlphaColor<Srgb>, BezPath, Affine),
    Image(usize, Rect, Affine),
    Clip(BezPath),
    Shadow(AlphaColor<Srgb>, BezPath, Rect, [f32; 2]),
    Opacity(f32),
    Blend(BlendMode),
    Pop,
}

pub(crate) struct Prepared {
    pub width: u16,
    pub height: u16,
    pub steps: Vec<Step>,
    pub images: Vec<Used>,
}

fn affine(t: &[f64; 6]) -> Option<Affine> {
    t.iter().all(|v| v.is_finite() && v.abs() < MAX_COORD).then(|| Affine::new(*t))
}

fn rect(r: &[f64; 4]) -> Option<Rect> {
    let [l, t, right, b] = *r;
    (r.iter().all(|v| v.is_finite() && v.abs() < MAX_COORD) && l <= right && t <= b)
        .then(|| Rect::new(l, t, right, b))
}

fn clip_line(mut a: [f64; 2], mut b: [f64; 2], bounds: [f64; 4]) -> Option<[[f64; 2]; 2]> {
    for axis in 0..2 {
        let other = 1 - axis;
        for edge in [axis, axis + 2] {
            let limit = bounds[edge];
            let outside = |v| if edge < 2 { v < limit } else { v > limit };
            match (outside(a[axis]), outside(b[axis])) {
                (true, true) => return None,
                (false, false) => continue,
                (left, _) => {
                    let t = (limit - a[axis]) / (b[axis] - a[axis]);
                    let value = (b[other] - a[other]).mul_add(t, a[other]);
                    let end = if left { &mut a } else { &mut b };
                    end[axis] = limit;
                    end[other] = value;
                }
            }
        }
    }
    Some([a, b])
}

fn stroke_path(path: &mut BezPath, points: &[[f32; 2]], style: &Stroke, bounds: [f64; 4]) {
    let first = points[0].map(f64::from);
    if points.iter().all(|p| p == &points[0]) {
        if clip_line(first, first, bounds).is_some() {
            path.extend(Circle::new((first[0], first[1]), style.width / 2.).path_elements(0.1));
        }
        return;
    }
    let mut line = BezPath::new();
    let mut last = None;
    for pair in points.windows(2) {
        let Some([a, b]) = clip_line(pair[0].map(f64::from), pair[1].map(f64::from), bounds) else { continue };
        if a == b { continue; }
        if last != Some(a) { line.move_to((a[0], a[1])); }
        line.line_to((b[0], b[1]));
        last = Some(b);
    }
    path.extend(stroke(line, style, &Default::default(), 0.1));
}

fn prepare(c: &Composition) -> Option<Prepared> {
    if c.width == 0 || c.height == 0 || c.width > MAX_SIDE || c.height > MAX_SIDE
        || u32::from(c.width) * u32::from(c.height) > MAX_PIXELS
        || c.ops.len() > MAX_OPS || c.points.len() > MAX_FLOATS
        || c.counts.iter().map(|&n| u64::from(n)).sum::<u64>() * 2 != c.points.len() as u64
        || c.points.iter().any(|p| !p.is_finite())
    {
        return None;
    }
    let registry = registry().lock().ok()?;
    let mut images: Vec<Used> = Vec::new();
    let mut slots: HashMap<u64, usize> = HashMap::new();
    let mut steps = Vec::with_capacity(c.ops.len());
    let mut counts = c.counts.iter();
    let mut xy = c.points.as_chunks::<2>().0.iter();
    let mut depth = 0usize;
    for op in c.ops {
        steps.push(match op {
            Op::Fill { argb, contours, transform } => {
                if *contours == 0 {
                    return None;
                }
                let mut path = BezPath::new();
                for _ in 0..*contours {
                    let n = *counts.next()? as usize;
                    if n < 3 { return None; }
                    for (i, p) in xy.by_ref().take(n).enumerate() {
                        let pt = (f64::from(p[0]), f64::from(p[1]));
                        if i == 0 { path.move_to(pt) } else { path.line_to(pt) }
                    }
                    path.close_path();
                }
                let [a, r, g, b] = argb.to_be_bytes();
                Step::Fill(AlphaColor::from_rgba8(r, g, b, a), path, affine(transform)?)
            }
            Op::Stroke { argb, paths, width } => {
                if *paths == 0 || !width.is_finite() || *width <= 0. || *width > f64::from(MAX_SIDE) {
                    return None;
                }
                let style = Stroke::new(*width).with_caps(Cap::Round).with_join(Join::Round);
                let mut path = BezPath::new();
                let pad = width / 2. + 1.;
                let bounds = [-pad, -pad, f64::from(c.width) + pad, f64::from(c.height) + pad];
                for _ in 0..*paths {
                    let n = *counts.next()? as usize;
                    if n == 0 { return None; }
                    stroke_path(&mut path, xy.as_slice().get(..n)?, &style, bounds);
                    xy.nth(n - 1)?;
                }
                let [a, r, g, b] = argb.to_be_bytes();
                Step::Fill(AlphaColor::from_rgba8(r, g, b, a), path, Affine::IDENTITY)
            }
            Op::Image { image, source, transform } => {
                let stored = registry.images.get(image)?;
                let source = rect(source)?;
                let (w, h) = (f64::from(stored.pixmap.width()), f64::from(stored.pixmap.height()));
                if source.is_zero_area() || source.x0 < 0. || source.y0 < 0. || source.x1 > w || source.y1 > h {
                    return None;
                }
                let slot = *slots.entry(*image).or_insert_with(|| {
                    images.push(Used { id: *image, serial: stored.serial, pixmap: stored.pixmap.clone() });
                    images.len() - 1
                });
                Step::Image(slot, source, affine(transform)?)
            }
            Op::Clip { rect: r, radius } => {
                depth += 1;
                if !(0. ..MAX_COORD).contains(radius) {
                    return None;
                }
                Step::Clip(if *radius == 0. { rect(r)?.to_path(0.1) } else { rect(r)?.to_rounded_rect(*radius).to_path(0.1) })
            }
            Op::Shadow { argb, card, radius, offset, spread, blur } => {
                if [radius, spread, blur].iter().any(|v| !(0. ..MAX_COORD).contains(*v)) {
                    return None;
                }
                let card = rect(card)?;
                let cast = card.inflate(*spread, *spread) + affine(&[1., 0., 0., 1., offset[0], offset[1]])?.translation();
                let hole = card.to_rounded_rect(*radius).to_path(0.1).reverse_subpaths();
                let [a, r, g, b] = argb.to_be_bytes();
                let color = AlphaColor::from_rgba8(r, g, b, a);
                let radius = radius + spread;
                if *blur == 0. {
                    let mut around = cast.to_rounded_rect(radius).to_path(0.1);
                    around.extend(hole);
                    Step::Fill(color, around, Affine::IDENTITY)
                } else {
                    let mut around = cast.inflate(3. * blur, 3. * blur).union(card).to_path(0.1);
                    around.extend(hole);
                    Step::Shadow(color, around, cast, [radius as f32, (blur * SQRT_2) as f32])
                }
            }
            Op::Opacity { alpha } => {
                depth += 1;
                if !(0. ..=1.).contains(alpha) {
                    return None;
                }
                Step::Opacity(*alpha)
            }
            Op::Blend { mode } => {
                depth += 1;
                let mix = match mode {
                    Blend::Darken => Mix::Darken,
                    Blend::Multiply => Mix::Multiply,
                };
                Step::Blend(BlendMode::new(mix, Compose::SrcOver))
            }
            Op::Pop => {
                depth = depth.checked_sub(1)?;
                Step::Pop
            }
        });
        if depth > MAX_DEPTH {
            return None;
        }
    }
    if depth != 0 || counts.next().is_some() {
        return None;
    }
    Some(Prepared { width: c.width, height: c.height, steps, images })
}

pub(crate) trait Painter {
    fn fill(&mut self, color: AlphaColor<Srgb>, path: &BezPath, transform: Affine);
    fn image(&mut self, slot: usize, image: &Used, source: Rect, transform: Affine);
    fn clip(&mut self, path: &BezPath);
    fn shadow(&mut self, color: AlphaColor<Srgb>, around: &BezPath, cast: &Rect, shape: [f32; 2]);
    fn opacity(&mut self, alpha: f32);
    fn blend(&mut self, mode: BlendMode);
    fn pop(&mut self);
}

pub(crate) fn sampler() -> ImageSampler {
    ImageSampler { x_extend: Extend::Pad, y_extend: Extend::Pad, quality: ImageQuality::Medium, alpha: 1. }
}

pub(crate) fn paint(prepared: &Prepared, painter: &mut impl Painter) {
    for step in &prepared.steps {
        match step {
            Step::Fill(color, path, transform) => painter.fill(*color, path, *transform),
            Step::Image(slot, source, transform) => painter.image(*slot, &prepared.images[*slot], *source, *transform),
            Step::Clip(path) => painter.clip(path),
            Step::Shadow(color, around, cast, shape) => painter.shadow(*color, around, cast, *shape),
            Step::Opacity(alpha) => painter.opacity(*alpha),
            Step::Blend(mode) => painter.blend(*mode),
            Step::Pop => painter.pop(),
        }
    }
}

impl Painter for RenderContext {
    fn fill(&mut self, color: AlphaColor<Srgb>, path: &BezPath, transform: Affine) {
        self.set_transform(transform);
        self.set_paint(color);
        self.fill_path(path);
    }

    fn image(&mut self, _: usize, image: &Used, source: Rect, transform: Affine) {
        self.set_transform(transform);
        self.set_paint(Image { image: ImageSource::Pixmap(image.pixmap.clone()), sampler: sampler() });
        self.fill_rect(&source);
    }

    fn clip(&mut self, path: &BezPath) {
        self.set_transform(Affine::IDENTITY);
        self.push_clip_layer(path);
    }

    fn shadow(&mut self, color: AlphaColor<Srgb>, around: &BezPath, cast: &Rect, [radius, blur]: [f32; 2]) {
        self.set_transform(Affine::IDENTITY);
        self.set_paint(color);
        self.fill_blurred_rounded_rect_in(around, cast, radius, blur, false);
    }

    fn opacity(&mut self, alpha: f32) {
        self.push_opacity_layer(alpha);
    }

    fn blend(&mut self, mode: BlendMode) {
        self.push_blend_layer(mode);
    }

    fn pop(&mut self) {
        self.pop_layer();
    }
}

pub fn trim() {
    #[cfg(not(target_arch = "wasm32"))]
    crate::gpu::trim();
}

pub fn compose(composition: &Composition, prefer_gpu: bool) -> Option<Raster> {
    let prepared = prepare(composition)?;
    let (width, height) = (prepared.width, prepared.height);
    #[cfg(not(target_arch = "wasm32"))]
    let prepared = if prefer_gpu {
        match crate::gpu::compose(prepared) {
            Ok(pixels) => return Some(Raster { pixels, width, height, left: 0., top: 0., gpu: true }),
            Err(prepared) => prepared,
        }
    } else {
        prepared
    };
    #[cfg(target_arch = "wasm32")]
    let _ = prefer_gpu;
    let mut context = RenderContext::new(width, height);
    paint(&prepared, &mut context);
    context.flush();
    let mut pixmap = Pixmap::new(width, height);
    context.render(&mut pixmap, &mut Resources::new());
    Some(Raster { pixels: pixmap.data_as_u8_slice().to_vec(), width, height, left: 0., top: 0., gpu: false })
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: [f64; 6] = [1., 0., 0., 1., 0., 0.];

    fn rect_points(l: f32, t: f32, r: f32, b: f32) -> [f32; 8] {
        [l, t, r, t, r, b, l, b]
    }

    fn at(raster: &Raster, x: usize, y: usize) -> [u8; 4] {
        let i = (y * usize::from(raster.width) + x) * 4;
        raster.pixels[i..i + 4].try_into().unwrap()
    }

    fn both(c: &Composition, check: impl Fn(&Raster)) {
        let _gpu = crate::gpu::testing::shared();
        for gpu in [false, true] {
            let raster = compose(c, gpu).unwrap();
            if !gpu || std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() {
                assert_eq!(raster.gpu, gpu);
            }
            check(&raster);
        }
    }

    fn close(a: [u8; 4], b: [u8; 4], tolerance: u8) -> bool {
        a.iter().zip(b).all(|(x, y)| x.abs_diff(y) <= tolerance)
    }

    #[test]
    fn fills_clip_and_group_opacity_compose_in_order() {
        let points = [rect_points(0., 0., 16., 16.), rect_points(2., 2., 14., 14.), rect_points(4., 4., 12., 12.)].concat();
        let ops = [
            Op::Fill { argb: 0xffeef0f3, contours: 1, transform: ID },
            Op::Clip { rect: [0., 0., 8., 16.], radius: 0. },
            Op::Opacity { alpha: 0.5 },
            Op::Fill { argb: 0xff000000, contours: 1, transform: ID },
            Op::Fill { argb: 0xff000000, contours: 1, transform: ID },
            Op::Pop,
            Op::Pop,
        ];
        let c = Composition { width: 16, height: 16, ops: &ops, points: &points, counts: &[4, 4, 4] };
        both(&c, |r| {
            assert_eq!(at(r, 1, 8), [0xee, 0xf0, 0xf3, 255], "paper outside the group");
            let group = at(r, 6, 8);
            assert!(close(group, [0x77, 0x78, 0x7a, 255], 1), "two overlapping fills in one group at half: {group:?}");
            assert_eq!(at(r, 3, 3), at(r, 6, 8), "the group is one layer, so overlaps do not darken");
            assert_eq!(at(r, 10, 8), [0xee, 0xf0, 0xf3, 255], "the clip cuts the group");
        });
    }

    #[test]
    fn a_card_shadow_falls_off_around_the_card_and_never_inside_it() {
        let ops = [Op::Shadow { argb: 0x80000000, card: [30., 30., 70., 70.], radius: 6., offset: [0., 4.], spread: 0., blur: 6. }];
        both(&Composition { width: 100, height: 100, ops: &ops, points: &[], counts: &[] }, |r| {
            assert_eq!(at(r, 50, 50), [0; 4], "the card may be see-through");
            let below = [72, 78, 84].map(|y| at(r, 50, y)[3]);
            assert!(below[0] > 50 && below[0] > below[1] && below[1] > below[2], "{below:?}");
            assert!(at(r, 50, 72)[3] > at(r, 50, 27)[3], "the light comes from above");
            assert_eq!(at(r, 50, 99), [0; 4]);
        });
        let soft = [Op::Shadow { argb: 0xff000000, card: [40., 40., 160., 160.], radius: 10., offset: [0., 0.], spread: 0., blur: 10. }];
        both(&Composition { width: 200, height: 200, ops: &soft, points: &[], counts: &[] }, |r| {
            for (y, gaussian) in [(164, 83), (170, 37), (180, 5)] {
                assert!(at(r, 100, y)[3].abs_diff(gaussian) < 4, "{} at {y}, a Gaussian has {gaussian}", at(r, 100, y)[3]);
            }
        });
        let edge = [Op::Shadow { argb: 0xffffffff, card: [30., 30., 70., 70.], radius: 6., offset: [0., 0.], spread: 1., blur: 0. }];
        both(&Composition { width: 100, height: 100, ops: &edge, points: &[], counts: &[] }, |r| {
            assert_eq!([28, 29, 30].map(|x| at(r, x, 50)[3]), [0, 255, 0], "a line of one pixel just outside the card");
        });
        let bad = [Op::Shadow { argb: 0x80000000, card: [30., 30., 70., 70.], radius: 6., offset: [f64::NAN, 4.], spread: 0., blur: 6. }];
        assert!(compose(&Composition { width: 100, height: 100, ops: &bad, points: &[], counts: &[] }, false).is_none());
    }

    #[test]
    fn a_rounded_clip_cuts_only_the_corners() {
        let points = rect_points(0., 0., 16., 16.);
        let ops = [
            Op::Clip { rect: [0., 0., 16., 16.], radius: 6. },
            Op::Fill { argb: 0xff000000, contours: 1, transform: ID },
            Op::Pop,
        ];
        let c = Composition { width: 16, height: 16, ops: &ops, points: &points, counts: &[4] };
        both(&c, |r| {
            for (x, y) in [(0, 0), (15, 0), (0, 15), (15, 15)] {
                assert_eq!(at(r, x, y), [0; 4]);
            }
            for (x, y) in [(8, 0), (0, 8), (15, 8), (8, 15), (8, 8)] {
                assert_eq!(at(r, x, y), [0, 0, 0, 255]);
            }
        });
        let bad = [Op::Clip { rect: [0., 0., 16., 16.], radius: f64::NAN }, Op::Pop];
        assert!(compose(&Composition { width: 16, height: 16, ops: &bad, points: &[], counts: &[] }, false).is_none());
    }

    #[test]
    fn images_scale_into_place_under_later_ink() {
        let image = 0x5eed_0001;
        let pixels: Vec<u8> = [[255, 0, 0, 255], [0, 0, 255, 255], [0, 255, 0, 255], [0, 0, 0, 255]].concat();
        assert!(put_image(image, 2, 2, pixels));
        let points = rect_points(6., 6., 10., 10.);
        let ops = [
            Op::Image { image, source: [0., 0., 2., 2.], transform: [4., 0., 0., 4., 0., 0.] },
            Op::Fill { argb: 0xff2e7d32, contours: 1, transform: ID },
        ];
        let c = Composition { width: 8, height: 8, ops: &ops, points: &points, counts: &[4] };
        both(&c, |r| {
            assert_eq!(at(r, 1, 1), [255, 0, 0, 255]);
            assert_eq!(at(r, 6, 1), [0, 0, 255, 255]);
            assert_eq!(at(r, 1, 6), [0, 255, 0, 255]);
            assert_eq!(at(r, 7, 7), [0x2e, 0x7d, 0x32, 255], "ink drawn after the image is above it");
        });
        drop_image(image);
        assert!(compose(&c, false).is_none(), "a dropped image refuses the scene");
    }

    #[test]
    fn highlighter_layers_darken_and_multiply() {
        let points = [rect_points(0., 0., 4., 4.), rect_points(0., 0., 4., 4.)].concat();
        for (mode, expect) in [(Blend::Darken, [0x80, 0x80, 0x40, 255]), (Blend::Multiply, [0x80, 0x60, 0x18, 255])] {
            let ops = [
                Op::Fill { argb: 0xff80c040, contours: 1, transform: ID },
                Op::Blend { mode },
                Op::Fill { argb: 0xffff8060, contours: 1, transform: ID },
                Op::Pop,
            ];
            let c = Composition { width: 4, height: 4, ops: &ops, points: &points, counts: &[4, 4] };
            both(&c, |r| assert!(close(at(r, 2, 2), expect, 1), "{mode:?}: {:?}", at(r, 2, 2)));
        }
    }

    #[test]
    fn refuses_broken_scenes() {
        let points = rect_points(0., 0., 4., 4.);
        let fill = Op::Fill { argb: u32::MAX, contours: 1, transform: ID };
        let bad: [(&[Op], &[u32], u16); 7] = [
            (&[fill, Op::Pop], &[4], 4),
            (&[Op::Opacity { alpha: 0.5 }, fill], &[4], 4),
            (&[Op::Opacity { alpha: 1.5 }, fill, Op::Pop], &[4], 4),
            (&[Op::Fill { argb: 0, contours: 2, transform: ID }], &[4], 4),
            (&[fill], &[2, 2], 4),
            (&[Op::Fill { argb: 0, contours: 1, transform: [f64::NAN, 0., 0., 1., 0., 0.] }], &[4], 4),
            (&[fill], &[4], 0),
        ];
        for (ops, counts, side) in bad {
            let c = Composition { width: side, height: 4, ops, points: &points, counts };
            assert!(compose(&c, false).is_none(), "{ops:?} {counts:?}");
        }
        let missing = [Op::Image { image: 0xdead_0000, source: [0., 0., 1., 1.], transform: ID }];
        assert!(compose(&Composition { width: 4, height: 4, ops: &missing, points: &[], counts: &[] }, false).is_none());
        assert!(!put_image(1, 2, 2, vec![0; 3]));
        let image = 0x5eed_0002;
        assert!(put_image(image, 1, 1, vec![9, 9, 9, 255]));
        let outside = [Op::Image { image, source: [0., 0., 2., 1.], transform: ID }];
        assert!(compose(&Composition { width: 4, height: 4, ops: &outside, points: &[], counts: &[] }, false).is_none());
        drop_image(image);
    }

    #[cfg(all(feature = "reuse-uploads", not(target_arch = "wasm32")))]
    #[test]
    fn a_prepared_frame_cannot_repopulate_a_retired_upload() {
        let _alone = crate::gpu::testing::exclusive();
        trim();
        let image = 0x5eed_0112;
        let ops = [Op::Image { image, source: [0., 0., 1., 1.], transform: [4., 0., 0., 4., 0., 0.] }];
        let c = Composition { width: 4, height: 4, ops: &ops, points: &[], counts: &[] };
        assert!(put_image(image, 1, 1, vec![255, 0, 0, 255]));
        let late = prepare(&c).unwrap();
        assert!(put_image(image, 1, 1, vec![0, 0, 255, 255]));
        let Ok(pixels) = crate::gpu::compose(late) else {
            assert!(std::env::var_os("CANVELIS_REQUIRE_GPU").is_none());
            drop_image(image);
            return;
        };
        assert_eq!(&pixels[40..44], &[255, 0, 0, 255]);
        assert_eq!(upload_count(), 0);
        let fresh = compose(&c, true).unwrap();
        assert!(fresh.gpu);
        assert_eq!(at(&fresh, 2, 2), [0, 0, 255, 255]);
        assert_eq!(upload_count(), 1);
        drop_image(image);
        assert_eq!(upload_count(), 0);
    }

    #[test]
    fn an_image_replaced_under_its_id_draws_its_new_pixels_on_both_renderers() {
        let image = 0x5eed_0003;
        let ops = [Op::Image { image, source: [0., 0., 1., 1.], transform: [4., 0., 0., 4., 0., 0.] }];
        let c = Composition { width: 4, height: 4, ops: &ops, points: &[], counts: &[] };
        for color in [[255u8, 0, 0, 255], [0, 0, 255, 255], [0, 128, 0, 128]] {
            assert!(put_image(image, 1, 1, color.to_vec()));
            both(&c, |r| assert_eq!(at(r, 2, 2), color));
        }
        drop_image(image);
    }

    #[test]
    fn views_of_changing_sizes_match_on_both_renderers() {
        let image = 0x5eed_0004;
        let pixels: Vec<u8> = (0..64 * 64).flat_map(|i| [(i % 64 * 4) as u8, (i / 64 * 4) as u8, 128, 255]).collect();
        assert!(put_image(image, 64, 64, pixels));
        let mut big_points = vec![];
        let mut big_counts = vec![];
        let mut big_ops = vec![Op::Fill { argb: 0xffffffff, contours: 1, transform: ID }];
        big_points.extend(rect_points(0., 0., 1600., 1400.));
        big_counts.push(4);
        for i in 0..80 {
            let y = 10. + i as f32 * 17.3;
            big_points.extend(rect_points(0., y, 1600., y + 1.5));
            big_counts.push(4);
            big_ops.push(Op::Fill { argb: 0xff3d7bd9, contours: 1, transform: ID });
        }
        big_ops.push(Op::Image { image, source: [0., 0., 64., 64.], transform: [5., 0., 0., 5., 400.5, 300.25] });
        big_points.extend(rect_points(300., 500., 1300., 520.));
        big_counts.push(4);
        big_ops.push(Op::Fill { argb: 0xff1565c0, contours: 1, transform: ID });
        let small = |side: f64| [Op::Image { image, source: [0., 0., 64., 64.], transform: [side / 64., 0., 0., side / 64., 0., 0.] }];
        let (s192, s384, s256) = (small(192.), small(384.), small(256.));
        let views = [
            Composition { width: 1600, height: 1400, ops: &big_ops, points: &big_points, counts: &big_counts },
            Composition { width: 192, height: 192, ops: &s192, points: &[], counts: &[] },
            Composition { width: 384, height: 384, ops: &s384, points: &[], counts: &[] },
            Composition { width: 1600, height: 1400, ops: &big_ops, points: &big_points, counts: &big_counts },
            Composition { width: 256, height: 192, ops: &s256, points: &[], counts: &[] },
            Composition { width: 750, height: 1400, ops: &big_ops[..40], points: &big_points[..40 * 8], counts: &big_counts[..40] },
        ];
        let cpu: Vec<_> = views.iter().map(|c| compose(c, false).unwrap()).collect();
        let _gpu = crate::gpu::testing::shared();
        let stroke = Rect::new(3., 3., 60., 9.).to_path(0.1);
        for round in 0..12 {
            for (c, want) in views.iter().zip(&cpu) {
                let _ = crate::gpu::draw(vec![(stroke.clone(), AlphaColor::from_rgba8(21, 101, 192, 255))], 64, 64);
                let got = compose(c, true).unwrap();
                let far = got.pixels.as_chunks::<4>().0.iter().zip(want.pixels.as_chunks::<4>().0)
                    .filter(|(a, b)| a.iter().zip(*b).any(|(x, y)| x.abs_diff(*y) > 16)).count();
                assert_eq!(far, 0, "round {round}, {}x{} on the GPU {}: pixels far from the CPU's", c.width, c.height, got.gpu);
            }
        }
        drop_image(image);
    }
}
