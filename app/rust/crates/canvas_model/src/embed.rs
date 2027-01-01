use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::Arc;

use crate::coords::{cell_scale, Camera, CanvasPos};
use crate::exact::ExactView;
use crate::mind_map::MindMap;
use crate::order::OrderKey;
use crate::pdf::PdfEmbed;

pub const MAX_EMBEDS: usize = 200;
pub const MAX_VISUAL_BYTES: usize = 200_000;
pub const MAX_VISUAL_VERSIONS: usize = 5;
pub const MAX_TEXTS: usize = 10_000;
pub const MAX_TEXT_BYTES: usize = 200_000;
pub const MAX_TEXT_SIZE: f64 = 1000.0;
pub const MAX_PAGE_IMAGES: usize = MAX_EMBEDS;
const MAX_PDF_HEIGHT: f64 = 1e8;
const MAX_TEXT_HEIGHT: f64 = 1e8;
const MAX_TYPED_PAGE_HEIGHT: f64 = 1e8;
pub const MAX_EMBED_BYTES: usize = 100 * 1024 * 1024;
pub const MAX_NAME_BYTES: usize = 255;
pub const MAX_INPUT_BYTES: usize = 50 * 1024 * 1024;
pub const MAX_INPUT_PIXELS: u64 = 100_000_000;
pub const MAX_ICC_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_IMAGES_PER_ADD: usize = 20;
pub const MAX_ADDRESS_BYTES: usize = 4096;
pub const MAX_WINDOW_SIDE: f64 = 16384.0;
const LEAST_IMAGE_PAGE: f64 = 340.0;
const MOST_IMAGE_PAGE: f64 = 1024.0;

#[derive(Clone, Debug, PartialEq)]
pub struct Embed {
    pub id: u32,
    pub name: String,
    pub content: EmbedContent,
    pub place: EmbedPlace,
    pub order: OrderKey,
    pub damaged: bool,
}

impl Embed {
    pub fn sound_label(&self) -> Option<(String, u64)> {
        match self.content {
            EmbedContent::Sound { samples, .. } => Some((self.name.clone(), samples)),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum EmbedContent {
    Image { asset_id: u32 },
    Pdf(Arc<PdfEmbed>),
    Web { address: Arc<str>, picture: Option<u32> },
    Text(Arc<TextEmbed>),
    Visual { versions: Arc<[Arc<str>]>, shown: u8, picture: Option<u32> },
    Sound { key: u64, samples: u64 },
    Page(Arc<TypedPageEmbed>),
    MindMap(Arc<MindMap>),
}

#[derive(Clone, Debug, PartialEq)]
pub struct TypedPageEmbed {
    pub text: String,
    pub images: Vec<u32>,
    pub paper_mm: Option<[f64; 2]>,
    pub stamp: u32,
}

impl TypedPageEmbed {
    pub fn new(text: String, images: Vec<u32>, paper_mm: Option<[f64; 2]>) -> Self {
        let mut hasher = DefaultHasher::new();
        (&text, &images, paper_mm.map(|[w, h]| [w.to_bits(), h.to_bits()])).hash(&mut hasher);
        let stamp = hasher.finish() as u32;
        Self { text, images, paper_mm, stamp }
    }

    pub fn is_valid(&self) -> bool {
        self.text.len() <= MAX_TEXT_BYTES
            && self.images.len() <= MAX_PAGE_IMAGES
            && self.images.iter().enumerate().all(|(i, &id)| id != 0 && !self.images[..i].contains(&id))
            && self.paper_mm.is_none_or(|[w, h]| crate::paper::validate_page_dims(w, h).is_ok())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct TextEmbed {
    pub text: String,
    pub color: u32,
    pub size: f64,
    pub wrap: f64,
    pub background: Option<u32>,
    pub stamp: u32,
}

impl TextEmbed {
    pub fn new(text: String, color: u32, size: f64, wrap: f64) -> Self {
        Self { text, color: color | 0xFF00_0000, size, wrap, background: None, stamp: 0 }.with_background(None)
    }

    pub fn with_background(mut self, color: Option<u32>) -> Self {
        self.background = color.map(|value| value | 0xFF00_0000);
        let mut hasher = DefaultHasher::new();
        (&self.text, self.color, self.size.to_bits(), self.wrap.to_bits(), self.background).hash(&mut hasher);
        self.stamp = hasher.finish() as u32;
        self
    }

    pub fn is_valid(&self) -> bool {
        !self.text.trim().is_empty() && self.text.len() <= MAX_TEXT_BYTES && (1.0..=MAX_TEXT_SIZE).contains(&self.size)
            && (self.wrap == 0.0 || (1.0..=MAX_WINDOW_SIDE).contains(&self.wrap))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EmbedKind {
    Image,
    Pdf,
    Web,
    Text,
    Visual,
    Page,
    MindMap,
    Sound,
}

impl EmbedContent {
    pub fn kind(&self) -> EmbedKind {
        match self {
            Self::Image { .. } => EmbedKind::Image,
            Self::Pdf(_) => EmbedKind::Pdf,
            Self::Web { .. } => EmbedKind::Web,
            Self::Text(_) => EmbedKind::Text,
            Self::Visual { .. } => EmbedKind::Visual,
            Self::Page(_) => EmbedKind::Page,
            Self::MindMap(_) => EmbedKind::MindMap,
            Self::Sound { .. } => EmbedKind::Sound,
        }
    }

    pub fn has_window(&self) -> bool { !matches!(self, Self::Image { .. } | Self::Text(_) | Self::Sound { .. } | Self::MindMap(_)) }

    pub fn pdf_window(&self, width: f64) -> Option<[f64; 2]> {
        match self {
            Self::Pdf(pdf) => pdf.window_at(width),
            _ => None,
        }
    }

    pub fn fits(&self, place: &EmbedPlace) -> bool {
        let (size, window) = match *place {
            EmbedPlace::Pinned { size, window, .. } => (size, window),
            EmbedPlace::Floating { rect: [_, _, w, h], window, .. } => ([w, h], window),
        };
        valid_size(size) && match (self, place) {
            (Self::Pdf(pdf), EmbedPlace::Pinned { .. }) if pdf.window_size.is_some() =>
                pdf.window_at(size[0]).is_some_and(|saved| valid_pdf_length(window, saved, size[1])),
            (Self::MindMap(map), EmbedPlace::Pinned { .. }) => map.geometry().is_ok_and(|geometry| {
                let [_, _, width, height] = geometry.bounds;
                window == width && (size[1] / size[0] * width - height).abs() <= height * 1e-9
            }),
            (Self::Sound { .. } | Self::MindMap(_), EmbedPlace::Floating { .. }) => false,
            (Self::Image { .. }, _) => valid_size([window, 1.0]),
            (Self::Text(_), _) => (1.0..=MAX_WINDOW_SIDE).contains(&window) && window * size[1] / size[0] <= MAX_TEXT_HEIGHT,
            (Self::Page(_), EmbedPlace::Pinned { .. }) => (1.0..=MAX_WINDOW_SIDE).contains(&window) && window * size[1] / size[0] <= MAX_TYPED_PAGE_HEIGHT,
            (Self::Page(_), EmbedPlace::Floating { .. }) => window == size[0] || (1.0..=MAX_WINDOW_SIDE).contains(&window),
            (_, EmbedPlace::Pinned { .. }) => valid_window(window, size),
            (_, EmbedPlace::Floating { .. }) => window == size[0] || (1.0..=MAX_WINDOW_SIDE).contains(&window),
        }
    }

    pub fn text(&self) -> Option<&TextEmbed> {
        match self {
            Self::Text(text) => Some(text),
            _ => None,
        }
    }

    pub fn page(&self) -> Option<&TypedPageEmbed> {
        match self {
            Self::Page(page) => Some(page),
            _ => None,
        }
    }

    pub fn mind_map(&self) -> Option<&MindMap> {
        match self {
            Self::MindMap(map) => Some(map),
            _ => None,
        }
    }

    pub fn asset_id(&self) -> Option<u32> {
        match self {
            Self::Image { asset_id } => Some(*asset_id),
            Self::Sound { .. } | Self::Pdf(_) | Self::Text(_) | Self::Page(_) | Self::MindMap(_) => None,
            Self::Web { picture, .. } | Self::Visual { picture, .. } => *picture,
        }
    }

    pub fn asset_ids(&self) -> impl Iterator<Item = u32> + '_ {
        let ids: &[u32] = match self {
            Self::Image { asset_id } => std::slice::from_ref(asset_id),
            Self::Web { picture: Some(id), .. } | Self::Visual { picture: Some(id), .. } => std::slice::from_ref(id),
            Self::Page(page) => &page.images,
            Self::MindMap(_) => &[],
            Self::Sound { .. } | Self::Pdf(_) | Self::Text(_) | Self::Web { picture: None, .. } | Self::Visual { picture: None, .. } => &[],
        };
        ids.iter().copied().chain(self.mind_map().into_iter().flat_map(MindMap::asset_ids))
    }

    pub fn has_asset(&self, id: u32) -> bool {
        self.asset_ids().any(|asset| asset == id)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum EmbedPlace {
    Pinned { origin: CanvasPos, size: [f64; 2], window: f64 },
    Floating { rect: [f64; 4], window: f64, state: FloatingState },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FloatingState {
    Open,
    Minimized,
    Closed,
}

impl Embed {
    pub fn pinned_rect(&self, camera: &Camera, [width, height]: [f64; 2]) -> Option<[f64; 4]> {
        let EmbedPlace::Pinned { origin, size, .. } = &self.place else { return None; };
        let scale = cell_scale(origin.level, camera.view_level, camera.zoom);
        let [w, h] = size.map(|side| side * scale);
        let [x, y] = match self.content {
            EmbedContent::Text(_) => camera.canvas_to_screen(origin, width, height),
            _ => ExactView::new(camera, origin, width, height).screen_origin(),
        };
        [x, y, w, h].iter().all(|v| v.is_finite()).then_some([x, y, w, h])
    }
}

pub fn pinned_rects<'a>(
    embeds: &'a [Embed],
    camera: &Camera,
    size: [f64; 2],
) -> impl Iterator<Item = (&'a Embed, [f64; 4])> + use<'a> {
    let camera = camera.clone();
    embeds.iter().filter_map(move |embed| Some((embed, embed.pinned_rect(&camera, size)?)))
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct EmbedCount {
    pub texts: usize,
    pub others: usize,
}

impl EmbedCount {
    pub fn of<'a>(embeds: impl IntoIterator<Item = &'a Embed>) -> Self {
        let mut count = Self::default();
        for embed in embeds { count.add(embed.content.kind()); }
        count
    }

    pub fn add(&mut self, kind: EmbedKind) {
        *if kind == EmbedKind::Text { &mut self.texts } else { &mut self.others } += 1;
    }

    pub fn fits(self) -> bool { self.texts <= MAX_TEXTS && self.others <= MAX_EMBEDS }
}

pub fn embed_name(kind: &str, name: &str, number: u32) -> String {
    let name = name.trim();
    if name.is_empty() {
        return format!("{kind} {number}");
    }
    name[..name.floor_char_boundary(MAX_NAME_BYTES)].trim_end().to_owned()
}

pub fn valid_address(address: &str) -> bool {
    let Some(rest) = ["https://", "http://"].iter().find_map(|scheme| address.strip_prefix(scheme)) else {
        return false;
    };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    !host.is_empty() && !host.contains(['@', '\\']) && address.len() <= MAX_ADDRESS_BYTES
        && !address.contains(|c: char| c.is_whitespace() || c.is_control())
}

pub fn valid_pdf_length(width: f64, saved: [f64; 2], height: f64) -> bool {
    valid_size(saved) && valid_window(width, saved)
        && (1.0..=MAX_PDF_HEIGHT).contains(&(width * height / saved[0]))
}

pub fn valid_window(width: f64, size: [f64; 2]) -> bool {
    [width, width * size[1] / size[0]].iter().all(|side| (1.0..=MAX_WINDOW_SIDE).contains(side))
}

pub fn image_page_width(shown: f64) -> f64 { shown.clamp(LEAST_IMAGE_PAGE, MOST_IMAGE_PAGE) }

pub fn valid_size(size: [f64; 2]) -> bool {
    size.into_iter().all(|side| side.is_finite() && side > 0.0)
}

impl Embed {
    pub fn lasso_picks(&self, polygon: &[[f64; 2]], rect: [f64; 4]) -> bool {
        let Some(map) = self.content.mind_map() else { return lasso_picks(polygon, rect); };
        let Ok(geometry) = map.geometry() else { return false; };
        let mut total = 0.;
        let mut covered = 0.;
        for topic in geometry.projected(rect) {
            let area = topic[2] * topic[3];
            total += area;
            covered += area * covered_fraction(polygon, topic, 0.);
        }
        total > 0. && covered / total >= 0.5 - 8.0 * f64::EPSILON
    }
}

pub fn lasso_picks(polygon: &[[f64; 2]], rect: [f64; 4]) -> bool {
    let threshold = 0.5 - 8.0 * f64::EPSILON;
    covered_fraction(polygon, rect, threshold) >= threshold
}

fn covered_fraction(polygon: &[[f64; 2]], [x, y, w, h]: [f64; 4], threshold: f64) -> f64 {
    if polygon.len() < 3 || !valid_size([w, h]) { return 0.; }
    let bounds = polygon.iter().fold([f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY],
        |[l, t, r, b], &[x, y]| [l.min(x), t.min(y), r.max(x), b.max(y)]);
    let width = ((bounds[2] - x) / w).min(1.0) - ((bounds[0] - x) / w).max(0.0);
    let height = ((bounds[3] - y) / h).min(1.0) - ((bounds[1] - y) / h).max(0.0);
    if width <= 0.0 || height <= 0.0 || width * height < threshold { return 0.; }

    let mut clipped = polygon.to_vec();
    for (axis, limit, direction) in [(0, x, 1.0), (0, x + w, -1.0), (1, y, 1.0), (1, y + h, -1.0)] {
        let input = std::mem::take(&mut clipped);
        let Some(&last) = input.last() else { return 0.; };
        let mut a = last;
        for b in input {
            let inside_a = direction * (a[axis] - limit) >= 0.0;
            let inside_b = direction * (b[axis] - limit) >= 0.0;
            if inside_a != inside_b {
                let k = (limit - a[axis]) / (b[axis] - a[axis]);
                let mut point = a;
                point[axis] = limit;
                point[1 - axis] += k * (b[1 - axis] - a[1 - axis]);
                clipped.push(point);
            }
            if inside_b { clipped.push(b); }
            a = b;
        }
    }
    for p in &mut clipped {
        *p = [(p[0] - x) / w, (p[1] - y) / h];
    }
    even_odd_area(&clipped)
}

fn even_odd_area(polygon: &[[f64; 2]]) -> f64 {
    if polygon.len() < 3 { return 0.0; }
    let mut edges: Vec<_> = polygon.iter().copied().zip(polygon.iter().copied().cycle().skip(1))
        .filter(|(a, b)| a[1] != b[1])
        .map(|(a, b)| if a[1] < b[1] { (a, b) } else { (b, a) })
        .collect();
    edges.sort_unstable_by(|(a, _), (b, _)| a[1].total_cmp(&b[1]));
    let mut levels: Vec<_> = polygon.iter().map(|p| p[1]).collect();
    levels.sort_unstable_by(f64::total_cmp);
    levels.dedup();
    let mut area = 0.0;
    let mut next = 0;
    let mut active: Vec<([f64; 2], [f64; 2])> = Vec::new();
    for span in levels.windows(2) {
        let (top, bottom) = (span[0], span[1]);
        active.retain(|(_, b)| b[1] > top);
        while next < edges.len() && edges[next].0[1] <= top {
            active.push(edges[next]);
            next += 1;
        }
        let lines: Vec<_> = active.iter().map(|(a, b)| {
            let at = |y: f64| a[0] + (b[0] - a[0]) * ((y - a[1]) / (b[1] - a[1]));
            [at(top), at(bottom)]
        }).collect();
        let mut cuts = vec![0.0, 1.0];
        for (i, a) in lines.iter().enumerate() {
            for b in &lines[..i] {
                let first = a[0] - b[0];
                let last = a[1] - b[1];
                if first * last < 0.0 { cuts.push(first / (first - last)); }
            }
        }
        cuts.sort_unstable_by(f64::total_cmp);
        cuts.dedup();
        let mut crossings = Vec::with_capacity(lines.len());
        for cut in cuts.windows(2) {
            let mid = (cut[0] + cut[1]) / 2.0;
            crossings.clear();
            crossings.extend(lines.iter().map(|[a, b]| a + (b - a) * mid));
            crossings.sort_unstable_by(f64::total_cmp);
            let width: f64 = crossings.as_chunks::<2>().0.iter().map(|pair| pair[1] - pair[0]).sum();
            area += width * (cut[1] - cut[0]) * (bottom - top);
        }
        if area >= 0.5 { break; }
    }
    area
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn area_uses_even_odd_fill_for_crossed_and_concave_lassos() {
        let rect = [10.0, 10.0, 20.0, 20.0];
        let bow_tie = [[10.0, 10.0], [30.0, 30.0], [10.0, 30.0], [30.0, 10.0]];
        assert!(lasso_picks(&bow_tie, rect));
        let notch = [[5.0, 5.0], [35.0, 5.0], [35.0, 35.0], [26.0, 35.0],
            [26.0, 10.0], [14.0, 10.0], [14.0, 35.0], [5.0, 35.0]];
        assert!(!lasso_picks(&notch, rect));
    }

    #[test]
    fn names_trim_and_stop_at_utf8_boundaries() {
        assert_eq!(embed_name("Image", "  \t", 7), "Image 7");
        assert_eq!(embed_name("Image", "  photo.png  ", 1), "photo.png");
        let full = "a".repeat(255);
        assert_eq!(embed_name("Image", &full, 1), full);
        let prefix = "é".repeat(127);
        assert_eq!(embed_name("Image", &format!("{prefix}🌊"), 2), prefix);
        assert_eq!(embed_name("Image", &format!("{prefix} x"), 2), prefix);
    }

    #[test]
    fn only_plain_web_addresses_are_kept() {
        for good in ["https://chatgpt.com/", "http://localhost:8080/a?b=c@d#e", "https://مثال.example"] {
            assert!(valid_address(good), "{good}");
        }
        for bad in ["", "chatgpt.com", "https://", "https:///x", "file:///etc/passwd", "javascript:alert(1)", "data:text/html,x",
            "https://user:secret@example.com/", "https://a b.com", "https://a.com/\n"] {
            assert!(!valid_address(bad), "{bad}");
        }
        assert!(!valid_address(&format!("https://a.com/{}", "x".repeat(MAX_ADDRESS_BYTES))));
    }

    #[test]
    fn both_dimensions_must_be_positive_and_finite() {
        assert!(valid_size([f64::MIN_POSITIVE, f64::MAX]));
        for side in [0.0, -1.0, f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            assert!(!valid_size([1.0, side]));
            assert!(!valid_size([side, 1.0]));
        }
    }
}
