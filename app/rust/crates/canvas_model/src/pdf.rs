use std::sync::Arc;

pub const MAX_PDF_LINK_BYTES: usize = 4096;
pub const MAX_PDF_RANGES: usize = 1000;
pub const MAX_PDF_MARKS: usize = 1_000_000;
pub const MAX_PDF_NOTE_BYTES: usize = 64 << 10;

#[derive(Clone, Debug, PartialEq)]
pub struct PdfEmbed {
    pub window_size: Option<[f64; 2]>,
    pub link: PdfLink,
    pub pages: Vec<PageRange>,
    pub view: PdfView,
    pub marks: Arc<Vec<PdfMark>>,
    pub marks_stay: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PdfLink {
    Copy { file_name: String },
    Original { path: String },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PageRange {
    pub first: u32,
    pub count: u32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PdfView {
    pub page: u32,
    pub down: f32,
    pub across: f32,
    pub zoom: f32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PdfMark {
    pub page: u32,
    pub color: u32,
    pub shape: PdfShape,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PdfTextMark { Highlight, Underline, StrikeOut }

#[derive(Clone, Debug, PartialEq)]
pub enum PdfShape {
    Text { kind: PdfTextMark, lines: Arc<[[f32; 4]]>, words: Arc<str> },
    Ink { highlighter: bool, width: f32, points: Arc<[[f32; 2]]> },
    Note { at: [f32; 2], text: Arc<str> },
}

impl PdfMark {
    pub fn is_valid(&self) -> bool {
        let finite = |values: &[f32]| values.iter().all(|v| v.is_finite());
        match &self.shape {
            PdfShape::Text { lines, words, .. } => {
                !lines.is_empty() && lines.iter().all(|line| finite(line)) && words.len() <= MAX_PDF_NOTE_BYTES
            }
            PdfShape::Ink { width, points, .. } => {
                width.is_finite() && *width > 0.0 && !points.is_empty() && points.iter().all(|point| finite(point))
            }
            PdfShape::Note { at, text } => finite(at) && !text.is_empty() && text.len() <= MAX_PDF_NOTE_BYTES,
        }
    }
}

impl PdfEmbed {
    pub fn window_at(&self, width: f64) -> Option<[f64; 2]> {
        let [w, h] = self.window_size?;
        Some([width, h * (width / w)])
    }

    pub fn shows(&self, page: u32) -> bool {
        self.pages.iter().any(|range| page >= range.first && page - range.first < range.count)
    }

    pub fn is_valid(&self) -> bool {
        let PdfView { page, down, across, zoom } = self.view;
        self.window_size.is_none_or(crate::embed::valid_size)
            && self.link.is_valid()
            && self.pages.len() <= MAX_PDF_RANGES
            && self.pages.iter().all(|range| range.count > 0 && range.first.checked_add(range.count).is_some())
            && self.pages.windows(2).all(|pair| pair[0].first + pair[0].count <= pair[1].first)
            && self.shows(page)
            && (0.0..=1.0).contains(&down)
            && (0.0..=1.0).contains(&across)
            && zoom.is_finite() && zoom > 0.0
            && self.marks.len() <= MAX_PDF_MARKS
            && self.marks.iter().all(|mark| self.shows(mark.page) && mark.is_valid())
    }
}

impl PdfLink {
    pub fn text(&self) -> &str {
        match self {
            Self::Copy { file_name } => file_name,
            Self::Original { path } => path,
        }
    }

    fn is_valid(&self) -> bool {
        let text = self.text();
        let usable = !text.is_empty() && text.len() <= MAX_PDF_LINK_BYTES && !text.contains('\0');
        usable && match self {
            Self::Copy { file_name } => !file_name.contains(['/', '\\', ':']) && file_name != "." && file_name != "..",
            Self::Original { .. } => true,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chapter() -> PdfEmbed {
        PdfEmbed {
            window_size: None,
            link: PdfLink::Copy { file_name: "Physics 1a2b.pdf".into() },
            pages: vec![PageRange { first: 4, count: 3 }, PageRange { first: 9, count: 1 }],
            view: PdfView { page: 4, down: 0.0, across: 0.0, zoom: 1.0 },
            marks: Arc::default(), marks_stay: false,
        }
    }

    #[test]
    fn only_the_chosen_pages_are_shown() {
        let pdf = chapter();
        let shown: Vec<u32> = (0..12).filter(|page| pdf.shows(*page)).collect();
        assert_eq!(shown, [4, 5, 6, 9]);
    }

    #[test]
    fn page_ranges_must_be_in_order_apart_and_within_reach() {
        let with = |pages: &[(u32, u32)]| PdfEmbed {
            pages: pages.iter().map(|&(first, count)| PageRange { first, count }).collect(),
            ..chapter()
        };
        assert!(with(&[(4, 1), (5, 1)]).is_valid());
        for pages in [&[][..], &[(4, 0)], &[(4, 3), (6, 1)], &[(9, 1), (4, 1)], &[(5, 1)], &[(4, u32::MAX)]] {
            assert!(!with(pages).is_valid(), "{pages:?}");
        }
    }

    #[test]
    fn a_copy_never_points_outside_its_folder() {
        for name in ["", ".", "..", "../book.pdf", "a/b.pdf", "a\\b.pdf", "C:book.pdf", "a\0.pdf"] {
            let pdf = PdfEmbed { link: PdfLink::Copy { file_name: name.into() }, ..chapter() };
            assert!(!pdf.is_valid(), "{name:?}");
        }
        let original = PdfEmbed { link: PdfLink::Original { path: "/home/me/a:b.pdf".into() }, ..chapter() };
        assert!(original.is_valid());
    }

    #[test]
    fn the_saved_view_must_be_on_a_chosen_page() {
        for (page, down, across, zoom) in [
            (7, 0.0, 0.0, 1.0), (4, 1.5, 0.0, 1.0), (4, f32::NAN, 0.0, 1.0), (4, 0.0, -0.1, 1.0),
            (4, 0.0, 0.0, 0.0), (4, 0.0, 0.0, f32::INFINITY),
        ] {
            assert!(!PdfEmbed { view: PdfView { page, down, across, zoom }, ..chapter() }.is_valid());
        }
    }
}
