use std::collections::HashMap;
use std::ops::Range;
use std::time::Instant;

use vello_cpu::color::{AlphaColor, Srgb};
use vello_cpu::kurbo::{Affine, BezPath, Point, Rect, Shape, Vec2};
use vello_cpu::peniko::{BlendMode, Compose, Extend, ImageQuality, ImageSampler, Mix};
use vello_cpu::{Pixmap, RenderContext};
use vello_gpu::{Image, ImageSource, RenderSize, RenderTargetConfig, Renderer, Scene, TextureBindings, TextureId,
    TextureRegion};
use wgpu::*;

const SEED: u64 = 173;
const VIEW: (u16, u16) = (2560, 1440);
const TILE: u16 = 512;
const SMALL: (u16, u16) = (1100, 650);
const NOISE_COUNTS: [usize; 7] = [5_000, 10_000, 20_000, 30_000, 40_000, 60_000, 80_000];
const STROKES_PER_BLOCK: usize = 512;
const STROKES_PER_COLOR: usize = 40;
const STROKES_PER_HIGHLIGHTER: usize = 60;
const STROKES_PER_PAGE: usize = 4000;
const PAGE: (f64, f64) = (960., 1860.);
const LINE_WIDTH: f64 = 900.;
const LINE_HEIGHT: f64 = 36.;
const FORMAT: TextureFormat = TextureFormat::Rgba8Unorm;
const COLORS: [[u8; 3]; 4] = [[0x1b, 0x1b, 0x1f], [0x1e, 0x64, 0xe8], [0xd9, 0x30, 0x25], [0x18, 0x80, 0x38]];
const HIGHLIGHT: [u8; 3] = [0xfb, 0xe7, 0x9d];

struct Random(u64);

impl Random {
    fn next(&mut self) -> f64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        ((z ^ (z >> 31)) >> 11) as f64 / (1u64 << 53) as f64
    }

    fn within(&mut self, low: f64, high: f64) -> f64 {
        low + self.next() * (high - low)
    }
}

struct Stroke {
    path: BezPath,
    bounds: Rect,
    color: AlphaColor<Srgb>,
    highlighter: bool,
}

fn outlined(points: &[Point], width: f64, [r, g, b]: [u8; 3], highlighter: bool) -> Stroke {
    let edge = |side: f64| {
        (0..points.len()).map(move |i| {
            let along = points[(i + 1).min(points.len() - 1)] - points[i.saturating_sub(1)];
            let across = Vec2::new(-along.y, along.x) / along.hypot().max(1e-6);
            points[i] + across * (side * width / 2.)
        })
    };
    let mut outline: Vec<Point> = edge(1.).chain(edge(-1.).rev()).collect();
    let turns = |i: usize| outline[i].to_vec2().cross(outline[(i + 1) % outline.len()].to_vec2());
    if (0..outline.len()).map(turns).sum::<f64>() < 0. {
        outline.reverse();
    }
    let mut path = BezPath::new();
    path.move_to(outline[0]);
    for &point in &outline[1..] {
        path.line_to(point);
    }
    path.close_path();
    Stroke { bounds: path.bounding_box(), path, color: AlphaColor::from_rgba8(r, g, b, 255), highlighter }
}

fn scribble(random: &mut Random, start: Point, reach: f64, segments: usize, width: f64, color: [u8; 3]) -> Stroke {
    let (turns, phase) = (random.within(0.6, 2.2), random.within(0., 6.3));
    let (wide, tall) = (random.within(0.1, 0.35) * reach, random.within(0.25, 0.55) * reach);
    let points: Vec<Point> = (0..=segments)
        .map(|i| {
            let t = i as f64 / segments as f64;
            let angle = phase + t * turns * std::f64::consts::TAU;
            start + Vec2::new(t * reach * 0.7 + wide * angle.sin(), tall * angle.cos())
        })
        .collect();
    outlined(&points, width, color, false)
}

struct Fill {
    path: BezPath,
    bounds: Rect,
    strokes: Range<usize>,
}

struct Ink {
    strokes: Vec<Stroke>,
    fills: Vec<Fill>,
    world: Rect,
}

impl Ink {
    fn push(&mut self, stroke: Stroke) {
        let at = self.strokes.len();
        let joins = !at.is_multiple_of(STROKES_PER_BLOCK) && !stroke.highlighter
            && self.strokes.last().is_some_and(|last| !last.highlighter && last.color == stroke.color);
        match self.fills.last_mut() {
            Some(fill) if joins => {
                fill.path.extend(stroke.path.iter());
                fill.bounds = fill.bounds.union(stroke.bounds);
                fill.strokes.end = at + 1;
            }
            _ => self.fills.push(Fill { path: stroke.path.clone(), bounds: stroke.bounds, strokes: at..at + 1 }),
        }
        self.strokes.push(stroke);
    }

    fn written(count: usize) -> Self {
        let mut random = Random(SEED);
        let pages = count.div_ceil(STROKES_PER_PAGE);
        let shape = f64::from(VIEW.0) / f64::from(VIEW.1);
        let columns = ((pages as f64 * PAGE.1 / PAGE.0 * shape).sqrt().round() as usize).clamp(1, pages);
        let rows = pages.div_ceil(columns);
        let world = Rect::new(0., 0., columns as f64 * PAGE.0, rows as f64 * PAGE.1);
        let mut ink = Self { strokes: Vec::with_capacity(count), fills: Vec::new(), world };
        let mut pen = Point::ZERO;
        for n in 0..count {
            let page = n / STROKES_PER_PAGE;
            let corner = Point::new((page % columns) as f64 * PAGE.0 + 30., (page / columns) as f64 * PAGE.1 + 40.);
            if n % STROKES_PER_PAGE == 0 {
                pen = corner;
            }
            if n % STROKES_PER_HIGHLIGHTER == STROKES_PER_HIGHLIGHTER - 1 {
                let from = (pen.x - random.within(80., 220.)).max(corner.x);
                let band = [Point::new(from, pen.y), Point::new(pen.x.max(from + 20.), pen.y)];
                ink.push(outlined(&band, 18., HIGHLIGHT, true));
                continue;
            }
            let color = COLORS[(n / STROKES_PER_COLOR) % COLORS.len()];
            let (reach, width) = (random.within(10., 22.), random.within(1.6, 2.8));
            ink.push(scribble(&mut random, pen, reach, 24, width, color));
            pen.x += reach * 0.75 + if random.next() < 0.2 { 9. } else { 0. };
            if pen.x > corner.x + LINE_WIDTH - 30. {
                pen = Point::new(corner.x, pen.y + LINE_HEIGHT);
            }
        }
        ink
    }

    fn scattered(count: usize, segments: usize, size: (u16, u16)) -> Self {
        let mut random = Random(SEED);
        let world = Rect::new(0., 0., f64::from(size.0), f64::from(size.1));
        let mut ink = Self { strokes: Vec::with_capacity(count), fills: Vec::new(), world };
        for n in 0..count {
            let mut points = vec![Point::new(random.within(0., world.x1), random.within(0., world.y1))];
            let step = 240. / segments as f64;
            let mut heading = random.within(0., std::f64::consts::TAU);
            for _ in 0..segments {
                heading += random.within(-0.6, 0.6);
                points.push(points[points.len() - 1] + Vec2::from_angle(heading) * step);
            }
            ink.push(outlined(&points, 1.5, COLORS[n % COLORS.len()], false));
        }
        ink
    }

    fn pieces(&self, area: Rect) -> Vec<Piece> {
        self.fills.iter()
            .filter(|fill| fill.bounds.overlaps(area))
            .filter_map(|fill| {
                let mut path = BezPath::new();
                let mut bounds: Option<Rect> = None;
                for stroke in self.strokes[fill.strokes.clone()].iter().filter(|s| s.bounds.overlaps(area)) {
                    path.extend(stroke.path.iter());
                    bounds = Some(bounds.map_or(stroke.bounds, |b| b.union(stroke.bounds)));
                }
                let first = &self.strokes[fill.strokes.start];
                Some(Piece { path, bounds: bounds?, color: first.color, highlighter: first.highlighter })
            })
            .collect()
    }
}

struct Piece {
    path: BezPath,
    bounds: Rect,
    color: AlphaColor<Srgb>,
    highlighter: bool,
}

#[derive(Clone, Copy)]
struct Part<'a> {
    path: &'a BezPath,
    bounds: Rect,
    color: AlphaColor<Srgb>,
    highlighter: bool,
}

trait Painter {
    fn fill(&mut self, path: &BezPath, color: AlphaColor<Srgb>, at: Affine);
    fn clip(&mut self, path: &BezPath, around: &Rect, color: AlphaColor<Srgb>, at: Affine);
    fn darken(&mut self);
    fn pop(&mut self);
}

macro_rules! painter {
    ($context:ty) => {
        impl Painter for $context {
            fn fill(&mut self, path: &BezPath, color: AlphaColor<Srgb>, at: Affine) {
                self.set_transform(at);
                self.set_paint(color);
                self.fill_path(path);
            }

            fn clip(&mut self, path: &BezPath, around: &Rect, color: AlphaColor<Srgb>, at: Affine) {
                self.set_transform(at);
                self.set_paint(color);
                self.push_clip_layer(path);
                self.fill_rect(around);
            }

            fn darken(&mut self) {
                self.push_blend_layer(BlendMode::new(Mix::Darken, Compose::SrcOver));
            }

            fn pop(&mut self) {
                self.pop_layer();
            }
        }
    };
}

painter!(Scene);
painter!(RenderContext);

fn paint(painter: &mut impl Painter, parts: &[Part], at: Affine) {
    for (n, part) in parts.iter().enumerate() {
        if part.highlighter {
            continue;
        }
        let mut above = parts[n + 1..].iter().filter(|p| p.highlighter && p.bounds.overlaps(part.bounds)).peekable();
        if above.peek().is_none() {
            painter.fill(part.path, part.color, at);
            continue;
        }
        let past_edge = 2. / at.determinant().sqrt();
        painter.clip(part.path, &part.bounds.inflate(past_edge, past_edge), part.color, at);
        for tint in above {
            painter.darken();
            painter.fill(tint.path, tint.color, at);
            painter.pop();
        }
        painter.pop();
    }
}

fn whole<'a>(ink: &'a Ink, area: Rect) -> Vec<Part<'a>> {
    ink.fills.iter()
        .filter(|fill| fill.bounds.overlaps(area))
        .map(|fill| {
            let first = &ink.strokes[fill.strokes.start];
            Part { path: &fill.path, bounds: fill.bounds, color: first.color, highlighter: first.highlighter }
        })
        .collect()
}

fn parts(pieces: &[Piece]) -> Vec<Part<'_>> {
    pieces.iter()
        .map(|p| Part { path: &p.path, bounds: p.bounds, color: p.color, highlighter: p.highlighter })
        .collect()
}

#[derive(Clone, Copy)]
struct View {
    scale: f64,
    dx: f64,
    dy: f64,
}

impl View {
    fn around(center: Point, scale: f64) -> Self {
        let half = Vec2::new(f64::from(VIEW.0), f64::from(VIEW.1)) / 2.;
        Self { scale, dx: (half.x - center.x * scale).round(), dy: (half.y - center.y * scale).round() }
    }

    fn at(self) -> Affine {
        Affine::new([self.scale, 0., 0., self.scale, self.dx, self.dy])
    }

    fn area(self) -> Rect {
        self.at().inverse().transform_rect_bbox(Rect::new(0., 0., f64::from(VIEW.0), f64::from(VIEW.1)))
    }

    fn zoomed(self, by: f64) -> Self {
        Self::around(self.area().center(), self.scale * by)
    }
}

struct Surface {
    renderer: Renderer,
    resources: vello_gpu::Resources,
    scene: Scene,
    depth: TextureView,
}

impl Surface {
    fn new(device: &Device, queue: &Queue, (width, height): (u16, u16)) -> Self {
        let config = RenderTargetConfig { format: FORMAT, width, height };
        let (renderer, resources) = Renderer::new(device, queue, &config);
        let depth = renderer.create_depth_texture_view(&RenderSize { width, height });
        Self { renderer, resources, scene: Scene::new(width, height), depth }
    }

    fn draw(&mut self, gpu: &Gpu, onto: &Texture, bindings: &TextureBindings) -> Result<(), vello_gpu::RenderError> {
        let mut encoder = gpu.device.create_command_encoder(&Default::default());
        let view = onto.create_view(&Default::default());
        let target = vello_gpu::RenderTarget { view: &view, depth_view: Some(&self.depth) };
        self.renderer.render(&self.scene, &mut self.resources, &mut encoder, target, bindings, Default::default())?;
        gpu.queue.submit([encoder.finish()]);
        self.scene.reset();
        Ok(())
    }
}

struct Gpu {
    name: String,
    device: Device,
    queue: Queue,
}

impl Gpu {
    fn open() -> Self {
        let instance = Instance::new(InstanceDescriptor::new_without_display_handle());
        let adapter = pollster::block_on(instance.request_adapter(&RequestAdapterOptions {
            power_preference: PowerPreference::from_env().unwrap_or(PowerPreference::HighPerformance),
            ..Default::default()
        }))
        .expect("a GPU");
        let info = adapter.get_info();
        let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).expect("a device");
        Self { name: format!("{} ({:?})", info.name, info.backend), device, queue }
    }

    fn texture(&self, (width, height): (u16, u16)) -> Texture {
        self.device.create_texture(&TextureDescriptor {
            label: None,
            size: Extent3d { width: width.into(), height: height.into(), depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: TextureDimension::D2,
            format: FORMAT,
            usage: TextureUsages::RENDER_ATTACHMENT | TextureUsages::TEXTURE_BINDING | TextureUsages::COPY_SRC
                | TextureUsages::COPY_DST,
            view_formats: &[],
        })
    }

    fn wait(&self) {
        self.device.poll(PollType::wait_indefinitely()).expect("the GPU finishes");
    }

    fn allocated(&self) -> u64 {
        self.device.generate_allocator_report().map_or(0, |report| report.total_allocated_bytes)
    }

    fn read(&self, texture: &Texture) -> Vec<u8> {
        let (row, height) = (texture.width() * 4, texture.height());
        let stride = row.next_multiple_of(COPY_BYTES_PER_ROW_ALIGNMENT);
        let buffer = self.device.create_buffer(&BufferDescriptor {
            label: None,
            size: u64::from(stride) * u64::from(height),
            usage: BufferUsages::COPY_DST | BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut encoder = self.device.create_command_encoder(&Default::default());
        encoder.copy_texture_to_buffer(
            texture.as_image_copy(),
            TexelCopyBufferInfo {
                buffer: &buffer,
                layout: TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(stride), rows_per_image: None },
            },
            texture.size(),
        );
        self.queue.submit([encoder.finish()]);
        buffer.slice(..).map_async(MapMode::Read, |mapped| mapped.expect("mapped"));
        self.wait();
        let mapped = buffer.slice(..).get_mapped_range().expect("mapped");
        mapped.chunks_exact(stride as usize).flat_map(|line| &line[..row as usize]).copied().collect()
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Way {
    Whole,
    CpuTiles,
    GpuTiles,
    Kept,
}

const WAYS: [(Way, &str); 4] = [
    (Way::Whole, "A whole view, GPU"),
    (Way::CpuTiles, "B tiles, CPU, 1 thread"),
    (Way::GpuTiles, "C tiles, GPU"),
    (Way::Kept, "D kept pictures, GPU"),
];

type Key = (u64, i64, i64);

struct Drawer {
    way: Way,
    gpu: Gpu,
    window: Surface,
    shown: Texture,
    tile: Surface,
    cpu: RenderContext,
    pixmap: Pixmap,
    pictures: HashMap<Key, Option<Texture>>,
    most_kept: u64,
    most_allocated: u64,
}

impl Drawer {
    fn new(way: Way) -> Self {
        let gpu = Gpu::open();
        let gutter = Self::gutter(way);
        let side = TILE + 2 * gutter;
        Self {
            way,
            window: Surface::new(&gpu.device, &gpu.queue, VIEW),
            shown: gpu.texture(VIEW),
            tile: Surface::new(&gpu.device, &gpu.queue, (side, side)),
            cpu: RenderContext::new(side, side),
            pixmap: Pixmap::new(side, side),
            pictures: HashMap::new(),
            most_kept: 0,
            most_allocated: 0,
            gpu,
        }
    }

    fn gutter(way: Way) -> u16 {
        u16::from(way == Way::Kept)
    }

    fn picture_scale(&self, view: View) -> f64 {
        if self.way == Way::Kept { view.scale.log2().ceil().exp2() } else { view.scale }
    }

    fn cell(scale: f64, column: i64, row: i64) -> Rect {
        let side = f64::from(TILE) / scale;
        Rect::new(column as f64, row as f64, (column + 1) as f64, (row + 1) as f64).scale_from_origin(side)
    }

    fn forget(&mut self, changed: Rect) {
        self.pictures.retain(|&(scale, column, row), _| {
            let scale = f64::from_bits(scale);
            !Self::cell(scale, column, row).inflate(2. / scale, 2. / scale).overlaps(changed)
        });
    }

    fn picture(&mut self, ink: &Ink, scale: f64, column: i64, row: i64) -> Option<Texture> {
        let gutter = f64::from(Self::gutter(self.way));
        let area = Self::cell(scale, column, row).inflate((gutter + 1.) / scale, (gutter + 1.) / scale);
        let pieces = ink.pieces(area);
        if pieces.iter().all(|piece| piece.highlighter) {
            return None;
        }
        let corner = Vec2::new(column as f64, row as f64) * f64::from(TILE) - Vec2::new(gutter, gutter);
        let at = Affine::new([scale, 0., 0., scale, -corner.x, -corner.y]);
        let side = self.pixmap.width();
        let texture = self.gpu.texture((side, side));
        if self.way == Way::CpuTiles {
            self.cpu.reset();
            paint(&mut self.cpu, &parts(&pieces), at);
            self.cpu.flush();
            self.cpu.render(&mut self.pixmap, &mut vello_cpu::Resources::new());
            let layout = TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(u32::from(side) * 4),
                rows_per_image: None,
            };
            let pixels = self.pixmap.data_as_u8_slice();
            self.gpu.queue.write_texture(texture.as_image_copy(), pixels, layout, texture.size());
        } else {
            paint(&mut self.tile.scene, &parts(&pieces), at);
            self.tile.draw(&self.gpu, &texture, &TextureBindings::new()).expect("a tile draws");
        }
        Some(texture)
    }

    fn draw(&mut self, ink: &Ink, view: View) {
        if self.way == Way::Whole {
            paint(&mut self.window.scene, &whole(ink, view.area()), view.at());
            self.window.draw(&self.gpu, &self.shown, &TextureBindings::new()).expect("the view draws");
        } else {
            self.draw_pictures(ink, view);
        }
        self.gpu.wait();
    }

    fn draw_pictures(&mut self, ink: &Ink, view: View) {
        let scale = self.picture_scale(view);
        let side = f64::from(TILE) / scale;
        let area = view.area();
        let mut wanted = HashMap::new();
        for row in (area.y0 / side).floor() as i64..(area.y1 / side).ceil() as i64 {
            for column in (area.x0 / side).floor() as i64..(area.x1 / side).ceil() as i64 {
                let key = (scale.to_bits(), column, row);
                let kept = self.pictures.remove(&key);
                wanted.insert(key, kept.unwrap_or_else(|| self.picture(ink, scale, column, row)));
            }
        }
        self.pictures = wanted;
        let gutter = f64::from(Self::gutter(self.way));
        let quality = if self.way == Way::Kept { ImageQuality::Medium } else { ImageQuality::Low };
        let sampler = ImageSampler { x_extend: Extend::Pad, y_extend: Extend::Pad, quality, alpha: 1. };
        let mut bindings = TextureBindings::new();
        let scene = &mut self.window.scene;
        scene.reset_transform();
        for (id, (&(_, column, row), texture)) in (0..).zip(&self.pictures) {
            let Some(texture) = texture else { continue };
            let cell = view.at().transform_rect_bbox(Self::cell(scale, column, row));
            let shrink = view.scale / scale;
            bindings.insert(TextureId(id), texture.create_view(&Default::default()));
            scene.set_paint_transform(Affine::new(
                [shrink, 0., 0., shrink, cell.x0 - gutter * shrink, cell.y0 - gutter * shrink]));
            scene.set_paint(Image {
                image: ImageSource::external_texture(TextureId(id), TextureRegion::Full, true),
                sampler,
            });
            scene.fill_rect(&Rect::new(cell.x0.round(), cell.y0.round(), cell.x1.round(), cell.y1.round()));
        }
        scene.reset_paint_transform();
        self.window.draw(&self.gpu, &self.shown, &bindings).expect("the pictures draw");
    }

    fn timed(&mut self, ink: &Ink, view: View) -> f64 {
        let started = Instant::now();
        self.draw(ink, view);
        let took = started.elapsed().as_secs_f64() * 1e3;
        let bytes = |t: &Texture| u64::from(t.width()) * u64::from(t.height()) * 4;
        let kept = self.pictures.values().flatten().map(bytes).sum::<u64>() + bytes(&self.shown);
        self.most_kept = self.most_kept.max(kept);
        self.most_allocated = self.most_allocated.max(self.gpu.allocated());
        took
    }
}

fn on_cpu(ink: &Ink, at: Affine, area: Rect, (width, height): (u16, u16)) -> Vec<u8> {
    let mut context = RenderContext::new(width, height);
    paint(&mut context, &whole(ink, area), at);
    context.flush();
    let mut pixmap = Pixmap::new(width, height);
    context.render(&mut pixmap, &mut vello_cpu::Resources::new());
    pixmap.data_as_u8_slice().to_vec()
}

fn share_off(left: &[u8], right: &[u8], more_than: u8) -> f64 {
    let (left, right) = (left.as_chunks::<4>().0, right.as_chunks::<4>().0);
    let off = left.iter().zip(right).filter(|(a, b)| a.iter().zip(*b).any(|(x, y)| x.abs_diff(*y) > more_than));
    off.count() as f64 / left.len() as f64 * 100.
}

fn middle_and_95th(mut times: Vec<f64>) -> String {
    times.sort_by(f64::total_cmp);
    let at = |share: f64| times[((times.len() as f64 * share).ceil() as usize).max(1) - 1];
    format!("{:.1} / {:.1}", at(0.5), at(0.95))
}

struct Script {
    start: View,
    added: Vec<Stroke>,
}

const FIRST: usize = 10;
const ADDED: usize = 20;
const PANS: usize = 40;
const ZOOMS_IN: usize = 18;
const ZOOMS_OUT: usize = 10;
const ZOOM: f64 = 1.07;

fn script(ink: &Ink, close: bool) -> Script {
    let world = ink.world;
    let fit = (f64::from(VIEW.0) / world.width()).min(f64::from(VIEW.1) / world.height());
    let start = if close {
        View::around(Point::new(world.width() / 2., world.height().min(PAGE.1) / 2.), 1.5)
    } else {
        View::around(world.center(), fit)
    };
    let mut random = Random(SEED + 1);
    let area = start.area();
    let added = (0..ADDED)
        .map(|_| {
            let from = Point::new(random.within(area.x0 + 60., area.x1 - 60.), random.within(area.y0 + 60., area.y1 - 60.));
            scribble(&mut random, from, 18., 24, 2.2, COLORS[0])
        })
        .collect();
    Script { start, added }
}

fn play(count: usize, close: bool, mut each: impl FnMut(&Ink, View, Move, bool)) {
    let mut ink = Ink::written(count);
    let Script { start, added } = script(&ink, close);
    for n in 1..=FIRST {
        each(&ink, start, Move::First, n == FIRST);
    }
    let last = added.len() - 1;
    for (n, stroke) in added.into_iter().enumerate() {
        let changed = stroke.bounds;
        ink.push(stroke);
        each(&ink, start, Move::Stroke(changed), n == last);
    }
    let mut view = start;
    for n in 1..=PANS {
        view.dx -= 64.;
        view.dy -= 16.;
        each(&ink, view, Move::Pan, n == PANS);
    }
    view = start;
    for n in 1..=ZOOMS_IN + ZOOMS_OUT {
        view = view.zoomed(if n <= ZOOMS_IN { ZOOM } else { 1. / ZOOM });
        each(&ink, view, Move::Zoom, n == ZOOMS_IN + ZOOMS_OUT);
    }
}

#[derive(Clone, Copy)]
enum Move {
    First,
    Stroke(Rect),
    Pan,
    Zoom,
}

fn cpu_views(count: usize, close: bool) -> Vec<Vec<u8>> {
    let mut views = Vec::new();
    play(count, close, |ink, view, _, last| {
        if last {
            views.push(on_cpu(ink, view.at(), view.area(), VIEW));
        }
    });
    views
}

fn compare_ways() {
    println!("{}, {}x{} view, times in ms, middle / 95th percentile\n", Gpu::open().name, VIEW.0, VIEW.1);
    println!("| Strokes | View | Way | First picture | One new stroke | Pan | Zoom | Pictures MB | All GPU memory MB \
        | Pixels off by >32 | by >4 |");
    println!("|---|---|---|---|---|---|---|---|---|---|---|");
    let cases = [(5_000, false), (5_000, true), (30_000, false), (30_000, true), (80_000, false), (80_000, true)];
    let references = std::thread::scope(|threads| {
        cases.map(|(count, close)| threads.spawn(move || cpu_views(count, close))).map(|views| views.join().expect("views"))
    });
    for ((count, close), right) in cases.into_iter().zip(references) {
        for (way, name) in WAYS {
            let mut drawer = Drawer::new(way);
            let mut times: [Vec<f64>; 4] = Default::default();
            let mut off = [0f64; 2];
            let mut checked = 0;
            let mut scale = 0.;
            play(count, close, |ink, view, step, last| {
                if scale == 0. {
                    scale = view.scale;
                    drawer.draw(ink, view);
                }
                let slot = match step {
                    Move::First => {
                        drawer.pictures.clear();
                        0
                    }
                    Move::Stroke(changed) => {
                        drawer.forget(changed);
                        1
                    }
                    Move::Pan => 2,
                    Move::Zoom => 3,
                };
                times[slot].push(drawer.timed(ink, view));
                if last {
                    let drawn = drawer.gpu.read(&drawer.shown);
                    off[0] = off[0].max(share_off(&drawn, &right[checked], 32));
                    off[1] = off[1].max(share_off(&drawn, &right[checked], 4));
                    checked += 1;
                }
            });
            let [first, stroke, pan, zoom] = times.map(middle_and_95th);
            let what = if close { "close" } else { "all" };
            println!("| {count} | {what}, {scale:.2}x | {name} | {first} | {stroke} | {pan} | {zoom} | {} | {} | \
                {:.3}% | {:.3}% |", drawer.most_kept >> 20, drawer.most_allocated >> 20, off[0], off[1]);
        }
    }
}

fn noise_row(segments: usize) -> String {
    let gpu = Gpu::open();
    let shown = gpu.texture(SMALL);
    let mut window = Surface::new(&gpu.device, &gpu.queue, SMALL);
    let mut off = |count: usize| {
        let ink = Ink::scattered(count, segments, SMALL);
        paint(&mut window.scene, &whole(&ink, ink.world), Affine::IDENTITY);
        window.draw(&gpu, &shown, &TextureBindings::new()).map(|()| {
            share_off(&gpu.read(&shown), &on_cpu(&ink, Affine::IDENTITY, ink.world, SMALL), 32)
        })
    };
    let wrong = |share: &Result<f64, _>| share.as_ref().map_or(true, |off| *off > 1.);
    let shares = NOISE_COUNTS.map(&mut off);
    let edges = match shares.iter().position(wrong) {
        None => format!("{} | none", NOISE_COUNTS[NOISE_COUNTS.len() - 1]),
        Some(at) => {
            let (mut right, mut first) = (if at == 0 { 0 } else { NOISE_COUNTS[at - 1] }, NOISE_COUNTS[at]);
            while first - right > 200 {
                let middle = (first + right) / 2;
                if wrong(&off(middle)) { first = middle } else { right = middle }
            }
            format!("{right} | {first}")
        }
    };
    let cells = shares.map(|share| share.map_or_else(|error| error.to_string(), |off| format!("{off:.3}%")));
    format!("| {segments} | {} | {edges} |", cells.join(" | "))
}

fn look_for_noise() {
    println!("{}, one {}x{} picture, share of pixels more than 32 off the CPU's\n", Gpu::open().name, SMALL.0, SMALL.1);
    println!("| Segments | {} | Last right | First wrong |", NOISE_COUNTS.map(|n| n.to_string()).join(" | "));
    println!("|---|{}---|---|", "---|".repeat(NOISE_COUNTS.len()));
    std::thread::scope(|threads| {
        for row in [6, 24, 96].map(|segments| threads.spawn(move || noise_row(segments))) {
            println!("{}", row.join().expect("a row"));
        }
    });
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("noise") {
        look_for_noise();
    } else {
        compare_ways();
    }
}
