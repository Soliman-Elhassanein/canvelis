use std::collections::{BTreeMap, BTreeSet};

use harfrust::{shape, Buffer, Direction, Font, ShapeOptions, ShaperFont};
use skrifa::instance::{LocationRef, Size};
use skrifa::outline::{pen::SvgPen, DrawSettings};
use skrifa::raw::tables::glyf::Glyph;
use skrifa::raw::{FontRef, TableProvider};
use skrifa::{GlyphId, MetadataProvider, Tag};

const KEPT_TABLES: [&[u8; 4]; 9] = [b"cvt ", b"fpgm", b"glyf", b"head", b"hhea", b"hmtx", b"loca", b"maxp", b"prep"];

#[derive(Clone, Debug, PartialEq)]
pub struct TextWord {
    pub text: String,
    pub fonts: Vec<u32>,
    pub right_to_left: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct WordGlyph {
    pub font: u32,
    pub glyph: u32,
    pub letter: u32,
    pub x: f64,
    pub y: f64,
    pub advance: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ShapedWord {
    pub glyphs: Vec<WordGlyph>,
    pub width: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct FontPart {
    pub font: u32,
    pub blank: u32,
    pub file: Vec<u8>,
    pub ascent: f64,
    pub descent: f64,
    pub bounds: Vec<f64>,
    pub outlines: Vec<(u32, String)>,
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct ShapedText {
    pub words: Vec<ShapedWord>,
    pub fonts: Vec<FontPart>,
}

fn unseen(letter: char) -> bool {
    matches!(letter, '\0'..='\u{1F}' | '\u{AD}' | '\u{200B}'..='\u{200F}' | '\u{2028}'..='\u{202E}' | '\u{2060}'..='\u{206F}'
        | '\u{FE00}'..='\u{FE0F}' | '\u{FEFF}')
}

pub fn shape_words(files: Vec<Vec<u8>>, words: &[TextWord], outlines: bool) -> Option<ShapedText> {
    let fonts = files.iter().map(|file| Font::new(file.clone(), 0)).collect::<Option<Vec<_>>>()?;
    let shapers: Vec<ShaperFont> = fonts.iter().map(ShaperFont::new).collect();
    let mut used = BTreeMap::<u32, BTreeSet<u32>>::new();
    let words = words.iter().map(|word| shape_word(&fonts, &shapers, word, &mut used)).collect();
    let fonts = used.into_iter()
        .map(|(font, glyphs)| font_part(font, files.get(font as usize)?, glyphs, outlines))
        .collect::<Option<Vec<_>>>()?;
    Some(ShapedText { words, fonts })
}

fn shape_word(fonts: &[Font], shapers: &[ShaperFont], word: &TextWord, used: &mut BTreeMap<u32, BTreeSet<u32>>) -> ShapedWord {
    let mut shaped = ShapedWord { glyphs: vec![], width: 0.0 };
    let mut runs = Vec::<(u32, Buffer)>::new();
    let mut at = 0;
    for letter in word.text.chars() {
        let covering = word.fonts.iter().copied()
            .find(|&font| shapers.get(font as usize).is_some_and(|shaper| shaper.nominal_glyph(letter as u32).is_some()));
        let last = runs.last().map(|(font, _)| *font);
        let font = if unseen(letter) { last.or(covering).or(word.fonts.first().copied()) } else { covering };
        let Some(font) = font else { return shaped; };
        if last != Some(font) { runs.push((font, Buffer::new())); }
        if let Some((_, buffer)) = runs.last_mut() { buffer.push(letter as u32, at); }
        at += letter.len_utf16() as u32;
    }
    if word.right_to_left { runs.reverse(); }
    let mut glyphs = Vec::new();
    let mut width = 0.0;
    for (font, mut buffer) in runs {
        buffer.guess_segment_properties();
        buffer.set_direction(if word.right_to_left { Direction::RightToLeft } else { Direction::LeftToRight });
        let shaper = &shapers[font as usize];
        if shape(shaper, &mut buffer, ShapeOptions::new()).is_err() { return shaped; }
        let em = f64::from(fonts[font as usize].units_per_em().max(1));
        for (info, place) in buffer.glyph_infos().iter().zip(buffer.glyph_positions()) {
            let advance = f64::from(place.x_advance) / em;
            glyphs.push(WordGlyph {
                font,
                glyph: info.glyph_id,
                letter: info.cluster,
                x: width + f64::from(place.x_offset) / em,
                y: f64::from(place.y_offset) / em,
                advance,
            });
            width += advance;
        }
    }
    for glyph in &glyphs {
        used.entry(glyph.font).or_default().insert(glyph.glyph);
    }
    shaped.glyphs = glyphs;
    shaped.width = width;
    shaped
}

fn font_part(font: u32, file: &[u8], glyphs: BTreeSet<u32>, outlines: bool) -> Option<FontPart> {
    let face = FontRef::new(file).ok()?;
    let (head, hhea) = (face.head().ok()?, face.hhea().ok()?);
    let em = f64::from(head.units_per_em().max(1));
    let drawn = face.outline_glyphs();
    let outline = |glyph: u32| {
        let mut pen = SvgPen::new();
        drawn.get(GlyphId::new(glyph))?.draw(DrawSettings::unhinted(Size::new(1000.0), LocationRef::default()), &mut pen).ok()?;
        Some((glyph, pen.to_string()))
    };
    Some(FontPart {
        font,
        blank: face.charmap().map(' ')?.to_u32(),
        ascent: f64::from(hhea.ascender().to_i16()) / em,
        descent: f64::from(hhea.descender().to_i16()) / em,
        bounds: [head.x_min(), head.y_min(), head.x_max(), head.y_max()].map(|side| f64::from(side) / em).to_vec(),
        outlines: if outlines { glyphs.iter().filter_map(|&glyph| outline(glyph)).collect() } else { vec![] },
        file: if outlines { vec![] } else { only(&face, glyphs)? },
    })
}

fn only(face: &FontRef, mut glyphs: BTreeSet<u32>) -> Option<Vec<u8>> {
    let (glyf, loca) = (face.glyf().ok()?, face.loca(None).ok()?);
    let count = u32::from(face.maxp().ok()?.num_glyphs());
    glyphs.insert(0);
    let mut waiting: Vec<u32> = glyphs.iter().copied().collect();
    while let Some(glyph) = waiting.pop() {
        if let Ok(Some(Glyph::Composite(whole))) = loca.get_glyf(GlyphId::new(glyph), &glyf) {
            waiting.extend(whole.components().map(|part| part.glyph.to_u32()).filter(|&part| glyphs.insert(part)));
        }
    }
    let all = face.table_data(Tag::new(b"glyf"))?;
    let all = all.as_bytes();
    let (mut shapes, mut places) = (Vec::new(), Vec::new());
    for glyph in 0..count {
        places.extend((shapes.len() as u32).to_be_bytes());
        if !glyphs.contains(&glyph) { continue; }
        let (from, to) = (loca.get_raw(glyph as usize)?, loca.get_raw(glyph as usize + 1)?);
        shapes.extend(all.get(from as usize..to as usize)?);
        shapes.resize(shapes.len().next_multiple_of(4), 0);
    }
    places.extend((shapes.len() as u32).to_be_bytes());
    let mut tables = Vec::new();
    for tag in KEPT_TABLES {
        let mut data = match tag {
            b"glyf" => std::mem::take(&mut shapes),
            b"loca" => std::mem::take(&mut places),
            _ => match face.table_data(Tag::new(tag)) {
                Some(data) => data.as_bytes().to_vec(),
                None => continue,
            },
        };
        if tag == b"head" { data.get_mut(50..52)?.copy_from_slice(&1u16.to_be_bytes()); }
        tables.push((tag, data));
    }
    Some(font_file(&tables))
}

fn font_file(tables: &[(&[u8; 4], Vec<u8>)]) -> Vec<u8> {
    let count = tables.len() as u16;
    let power = count.ilog2();
    let range = 16 << power;
    let mut file = 0x0001_0000u32.to_be_bytes().to_vec();
    for value in [count, range, power as u16, count * 16 - range] { file.extend(value.to_be_bytes()); }
    let mut at = 12 + 16 * tables.len();
    for (tag, data) in tables {
        let sum = data.chunks(4).fold(0u32, |sum, part| {
            let mut whole = [0; 4];
            whole[..part.len()].copy_from_slice(part);
            sum.wrapping_add(u32::from_be_bytes(whole))
        });
        file.extend(*tag);
        for value in [sum, at as u32, data.len() as u32] { file.extend(value.to_be_bytes()); }
        at += data.len().next_multiple_of(4);
    }
    for (_, data) in tables {
        file.extend(data);
        file.resize(file.len().next_multiple_of(4), 0);
    }
    file
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fonts() -> Vec<Vec<u8>> {
        ["InstrumentSans-Regular", "IBMPlexSansArabic-Regular", "IBMPlexMono-Regular"]
            .map(|name| std::fs::read(format!("{}/../../../assets/fonts/{name}.ttf", env!("CARGO_MANIFEST_DIR"))).unwrap()).to_vec()
    }

    fn word(text: &str, right_to_left: bool) -> TextWord { TextWord { text: text.into(), fonts: vec![0, 1], right_to_left } }

    #[test]
    fn words_get_glyphs_from_the_first_font_that_has_them_and_arabic_joins_from_the_right() {
        let shaped = shape_words(fonts(), &[word("first", false), word("مرحبا", true), word("aب", false), word("漢字", false)], false).unwrap();
        let [latin, arabic, mixed, missing] = &shaped.words[..] else { panic!() };
        assert!(latin.glyphs.iter().all(|g| g.font == 0) && latin.glyphs.len() < 5, "fi is one glyph");
        assert!(arabic.glyphs.iter().all(|g| g.font == 1));
        assert!(arabic.glyphs.first().unwrap().letter > arabic.glyphs.last().unwrap().letter, "the last letter is leftmost");
        let alone = shape_words(fonts(), &[word("م", true)], false).unwrap();
        assert_ne!(arabic.glyphs.last().unwrap().glyph, alone.words[0].glyphs[0].glyph, "a joined letter has its own shape");
        assert_eq!(mixed.glyphs.iter().map(|g| g.font).collect::<BTreeSet<_>>(), BTreeSet::from([0, 1]));
        assert!(missing.glyphs.is_empty(), "letters no font has are told apart");
        for word in &shaped.words[..3] {
            assert!((word.glyphs.iter().map(|g| g.advance).sum::<f64>() - word.width).abs() < 1e-9);
        }
    }

    #[test]
    fn a_font_part_holds_the_used_shapes_at_their_own_numbers_and_little_else() {
        let files = fonts();
        let shaped = shape_words(files.clone(), &[word("é!", false)], false).unwrap();
        let [part] = &shaped.fonts[..] else { panic!() };
        assert!(part.file.len() * 4 < files[0].len(), "{} of {}", part.file.len(), files[0].len());
        let (whole, small) = (FontRef::new(&files[0]).unwrap(), FontRef::new(&part.file).unwrap());
        let shape = |face: &FontRef, glyph: u32| {
            let mut pen = SvgPen::new();
            face.outline_glyphs().get(GlyphId::new(glyph)).unwrap()
                .draw(DrawSettings::unhinted(Size::new(1000.0), LocationRef::default()), &mut pen).unwrap();
            pen.to_string()
        };
        for glyph in &shaped.words[0].glyphs {
            assert!(!shape(&small, glyph.glyph).is_empty());
            assert_eq!(shape(&small, glyph.glyph), shape(&whole, glyph.glyph));
        }
        let a = whole.charmap().map('Q').unwrap().to_u32();
        assert!(shape(&small, a).is_empty(), "unused shapes are left out");
    }

    #[test]
    fn a_damaged_font_or_an_unknown_font_number_is_no_crash() {
        assert_eq!(shape_words(vec![vec![1, 2, 3]], &[word("a", false)], false), None);
        let shaped = shape_words(fonts(), &[TextWord { fonts: vec![9], ..word("a", false) }], false).unwrap();
        assert!(shaped.words[0].glyphs.is_empty() && shaped.fonts.is_empty());
    }
}
