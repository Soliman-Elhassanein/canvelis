use std::sync::Arc;

use num_bigint::BigInt;

use crate::coords::{Camera, CanvasPos, LEVEL_SCALE};
use crate::stroke::{BrushKind, Point, StrokeStyle};

/// One saved tile: its exact origin and its committed strokes, in overlap order.
/// The origin offset is always zero.
#[derive(Debug)]
pub(crate) struct DocumentTile {
    pub(crate) origin: CanvasPos,
    pub(crate) strokes: Vec<DocumentStroke>,
}

/// One saved stroke; its offset is relative to the tile origin. Pieces an erase left of one
/// drawn stroke share its `group`.
#[derive(Clone, Debug)]
pub(crate) struct DocumentStroke {
    pub(crate) style: StrokeStyle,
    pub(crate) group: u32,
    pub(crate) offset: [f32; 2],
    pub(crate) points: Arc<[Point]>,
}

const MAGIC: [u8; 4] = *b"CNVL";
/// Version 2 adds each stroke's brush, color and group; version 3 appends saved bookmarks.
/// Version 1 strokes open as the default pen, each in its own group.
pub(crate) const FORMAT_VERSION: u16 = 3;
pub(crate) const MAX_BOOKMARKS: usize = 256;
pub(crate) const MAX_BOOKMARK_NAME_BYTES: usize = 256;

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct DocumentBookmark {
    pub(crate) name: String,
    pub(crate) pos: CanvasPos,
    pub(crate) view_level: i64,
    pub(crate) zoom: f64,
}

#[derive(Debug)]
pub(crate) struct ParsedDocument {
    pub(crate) canvas_id: Vec<u8>,
    pub(crate) camera: Camera,
    pub(crate) tiles: Vec<DocumentTile>,
    pub(crate) bookmarks: Vec<DocumentBookmark>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum DocumentClass {
    Readable,
    Corrupt,
    NewerVersion,
}

pub(crate) fn classify(bytes: &[u8]) -> DocumentClass {
    if bytes.len() < 6 || bytes[..4] != MAGIC {
        return DocumentClass::Corrupt;
    }
    let version = u16::from_le_bytes([bytes[4], bytes[5]]);
    if version > FORMAT_VERSION {
        return DocumentClass::NewerVersion;
    }
    match parse(bytes) {
        Ok(_) => DocumentClass::Readable,
        Err(_) => DocumentClass::Corrupt,
    }
}

/// Returns a copy of readable bytes with the 16-byte canvas identity replaced.
pub(crate) fn replace_canvas_id(bytes: &[u8], new_id: &[u8]) -> Option<Vec<u8>> {
    if new_id.len() != ID_BYTES || classify(bytes) != DocumentClass::Readable {
        return None;
    }
    let mut out = bytes.to_vec();
    out[6..6 + ID_BYTES].copy_from_slice(new_id);
    Some(out)
}
const ID_BYTES: usize = 16;
const MAX_CELL_BYTES: usize = 1 << 20;
const MAX_LEVEL: i64 = 4096;
const POINT_BYTES: usize = 12;

struct Writer {
    bytes: Vec<u8>,
}

impl Writer {
    fn u8(&mut self, value: u8) {
        self.bytes.push(value);
    }

    fn u16(&mut self, value: u16) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn u32(&mut self, value: u32) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn i64(&mut self, value: i64) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn f32(&mut self, value: f32) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn f64(&mut self, value: f64) {
        self.bytes.extend_from_slice(&value.to_le_bytes());
    }

    fn bigint(&mut self, value: &BigInt) {
        let bytes = value.to_signed_bytes_le();
        self.u32(bytes.len() as u32);
        self.bytes.extend_from_slice(&bytes);
    }

    fn pos(&mut self, pos: &CanvasPos) {
        self.i64(pos.level);
        for cell in &pos.cell {
            self.bigint(cell);
        }
        self.f32(pos.offset[0]);
        self.f32(pos.offset[1]);
    }
}

struct Reader<'a> {
    bytes: &'a [u8],
}

impl Reader<'_> {
    fn take(&mut self, count: usize) -> Result<&[u8], String> {
        let rest = self.bytes.get(..count).ok_or_else(|| "the file ends early".to_string())?;
        self.bytes = &self.bytes[count..];
        Ok(rest)
    }

    fn u8(&mut self) -> Result<u8, String> {
        Ok(self.take(1)?[0])
    }

    fn style(&mut self) -> Result<StrokeStyle, String> {
        let kind = match self.u8()? {
            0 => BrushKind::Pen,
            1 => BrushKind::Highlight,
            other => return Err(format!("brush {other} is unknown")),
        };
        Ok(StrokeStyle { kind, color: self.u32()? })
    }

    fn u16(&mut self) -> Result<u16, String> {
        Ok(u16::from_le_bytes(self.take(2)?.try_into().unwrap()))
    }

    fn u32(&mut self) -> Result<u32, String> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }

    fn i64(&mut self) -> Result<i64, String> {
        Ok(i64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }

    fn f32(&mut self) -> Result<f32, String> {
        Ok(f32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }

    fn f64(&mut self) -> Result<f64, String> {
        Ok(f64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }

    fn bigint(&mut self) -> Result<BigInt, String> {
        let count = self.u32()? as usize;
        if count > MAX_CELL_BYTES {
            return Err(format!("a cell is {count} bytes long"));
        }
        Ok(BigInt::from_signed_bytes_le(self.take(count)?))
    }

    fn level(&mut self) -> Result<i64, String> {
        let level = self.i64()?;
        if !(-MAX_LEVEL..=MAX_LEVEL).contains(&level) {
            return Err(format!("level {level} is out of range"));
        }
        Ok(level)
    }

    fn pos(&mut self) -> Result<CanvasPos, String> {
        let level = self.level()?;
        let cell = [self.bigint()?, self.bigint()?];
        let offset = [self.f32()?, self.f32()?];
        if !offset[0].is_finite() || !offset[1].is_finite() {
            return Err("a position offset is not a number".to_string());
        }
        Ok(CanvasPos { level, cell, offset })
    }

    fn points(&mut self) -> Result<Arc<[Point]>, String> {
        let count = self.u32()? as usize;
        if count == 0 {
            return Err("a stroke has no points".to_string());
        }
        let raw = self.take(count.checked_mul(POINT_BYTES).ok_or("a stroke is too large")?)?;
        let mut points = Vec::with_capacity(count);
        for sample in raw.as_chunks::<POINT_BYTES>().0 {
            let number = |range: std::ops::Range<usize>| f32::from_le_bytes(sample[range].try_into().unwrap());
            let point = Point { x: number(0..4), y: number(4..8), width: number(8..12) };
            if !point.x.is_finite() || !point.y.is_finite() {
                return Err("a stroke point is not a number".to_string());
            }
            if !(0.0..=f32::MAX).contains(&point.width) {
                return Err("a stroke width is out of range".to_string());
            }
            points.push(point);
        }
        Ok(points.into())
    }
}

/// Encodes the committed tiles, the camera, the canvas id and saved bookmarks into current-format bytes.
pub(crate) fn serialize(
    tiles: &[DocumentTile],
    camera: &Camera,
    canvas_id: &[u8],
    bookmarks: &[DocumentBookmark],
) -> Result<Vec<u8>, String> {
    if canvas_id.len() != ID_BYTES {
        return Err(format!("the canvas id is {} bytes, not {ID_BYTES}", canvas_id.len()));
    }
    if bookmarks.len() > MAX_BOOKMARKS {
        return Err(format!("too many bookmarks ({})", bookmarks.len()));
    }
    let mut writer = Writer { bytes: Vec::new() };
    writer.bytes.extend_from_slice(&MAGIC);
    writer.u16(FORMAT_VERSION);
    writer.bytes.extend_from_slice(canvas_id);
    writer.pos(&camera.pos);
    writer.i64(camera.view_level);
    writer.f64(camera.zoom);
    writer.u32(tiles.len() as u32);
    for tile in tiles {
        writer.pos(&tile.origin);
        writer.u32(tile.strokes.len() as u32);
        for DocumentStroke { style, group, offset, points } in &tile.strokes {
            if !offset[0].is_finite() || !offset[1].is_finite() {
                return Err("a stroke offset is not a number".to_string());
            }
            writer.u8(match style.kind { BrushKind::Pen => 0, BrushKind::Highlight => 1 });
            writer.u32(style.color);
            writer.u32(*group);
            writer.f32(offset[0]);
            writer.f32(offset[1]);
            writer.u32(points.len() as u32);
            for point in points.iter() {
                writer.f32(point.x);
                writer.f32(point.y);
                writer.f32(point.width);
            }
        }
    }
    writer.u32(bookmarks.len() as u32);
    for bookmark in bookmarks {
        let name_bytes = bookmark.name.as_bytes();
        if bookmark.name.trim().is_empty() || name_bytes.len() > MAX_BOOKMARK_NAME_BYTES {
            return Err("bookmark name is invalid".to_string());
        }
        writer.u32(name_bytes.len() as u32);
        writer.bytes.extend_from_slice(name_bytes);
        writer.pos(&bookmark.pos);
        writer.i64(bookmark.view_level);
        writer.f64(bookmark.zoom);
    }
    Ok(writer.bytes)
}

/// Decodes format version 1, 2, or 3 bytes into the canvas id, camera, tiles, and bookmarks.
/// Rejects unknown versions and anything malformed without changing any state.
pub(crate) fn parse(bytes: &[u8]) -> Result<ParsedDocument, String> {
    let mut reader = Reader { bytes };
    if reader.take(4)? != MAGIC {
        return Err("this file is not a Canvelis canvas".to_string());
    }
    let version = reader.u16()?;
    if version > FORMAT_VERSION {
        return Err(format!("this canvas uses format {version}, newer than this app's {FORMAT_VERSION}"));
    }
    if version == 0 {
        return Err(format!("this canvas uses unknown format {version}"));
    }
    let canvas_id = reader.take(ID_BYTES)?.to_vec();
    let pos = reader.pos()?;
    let view_level = reader.level()?;
    let zoom = reader.f64()?;
    if !zoom.is_finite() || !(1.0..LEVEL_SCALE).contains(&zoom) {
        return Err("the saved zoom is not usable".to_string());
    }
    let camera = Camera { pos, view_level, zoom };
    let tile_count = reader.u32()?;
    let mut tiles = Vec::new();
    let mut next_group = 0_u32;
    for _ in 0..tile_count {
        let origin = reader.pos()?;
        let stroke_count = reader.u32()?;
        let mut strokes = Vec::new();
        for _ in 0..stroke_count {
            let (style, group) = if version >= 2 {
                (reader.style()?, reader.u32()?)
            } else {
                next_group += 1;
                (StrokeStyle::DEFAULT_PEN, next_group - 1)
            };
            let offset = [reader.f32()?, reader.f32()?];
            if !offset[0].is_finite() || !offset[1].is_finite() {
                return Err("a stroke offset is not a number".to_string());
            }
            strokes.push(DocumentStroke { style, group, offset, points: reader.points()? });
        }
        tiles.push(DocumentTile { origin, strokes });
    }
    let mut bookmarks = Vec::new();
    if version >= 3 {
        let bookmark_count = reader.u32()? as usize;
        if bookmark_count > MAX_BOOKMARKS {
            return Err(format!("too many bookmarks ({bookmark_count})"));
        }
        bookmarks.reserve(bookmark_count);
        for _ in 0..bookmark_count {
            let name_len = reader.u32()? as usize;
            if name_len == 0 || name_len > MAX_BOOKMARK_NAME_BYTES {
                return Err("bookmark name length is invalid".to_string());
            }
            let raw_name = reader.take(name_len)?;
            let name = std::str::from_utf8(raw_name)
                .map_err(|_| "bookmark name is not valid text".to_string())?
                .to_string();
            if name.trim().is_empty() {
                return Err("bookmark name is empty".to_string());
            }
            let pos = reader.pos()?;
            let view_level = reader.level()?;
            let zoom = reader.f64()?;
            if !zoom.is_finite() || !(1.0..LEVEL_SCALE).contains(&zoom) {
                return Err("a saved bookmark zoom is not usable".to_string());
            }
            bookmarks.push(DocumentBookmark { name, pos, view_level, zoom });
        }
    }
    if !reader.bytes.is_empty() {
        return Err(format!("{} unexpected bytes at the end", reader.bytes.len()));
    }
    Ok(ParsedDocument { canvas_id, camera, tiles, bookmarks })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> (Vec<DocumentTile>, Camera) {
        let origin = CanvasPos::default().shifted([100.5, -300.25]);
        let points: Arc<[Point]> = vec![
            Point { x: 0.0, y: 0.0, width: 2.0 },
            Point { x: 10.5, y: -3.25, width: 2.0 },
        ].into();
        let highlight = StrokeStyle { kind: BrushKind::Highlight, color: 0xFF38_BDF8 };
        let tiles = vec![DocumentTile { origin, strokes: vec![
            DocumentStroke { style: StrokeStyle::DEFAULT_PEN, group: 7, offset: [0.25, -0.5], points: points.clone() },
            DocumentStroke { style: highlight, group: 9, offset: [1.0, 2.0], points },
        ] }];
        (tiles, Camera::default())
    }

    #[test]
    fn round_trips_the_id_tiles_and_camera_exactly() {
        let (tiles, camera) = sample();
        let id = [9_u8; 16];
        let bytes = serialize(&tiles, &camera, &id, &[]).unwrap();
        let ParsedDocument {
            canvas_id: parsed_id,
            camera: parsed_camera,
            tiles: parsed_tiles,
            bookmarks: parsed_bookmarks,
        } = parse(&bytes).unwrap();
        assert_eq!(parsed_id, id);
        assert_eq!(parsed_camera, camera);
        assert!(parsed_bookmarks.is_empty());
        assert_eq!(parsed_tiles.len(), tiles.len());
        assert_eq!(parsed_tiles[0].origin, tiles[0].origin);
        assert_eq!(parsed_tiles[0].strokes.len(), 2);
        for (parsed, saved) in parsed_tiles[0].strokes.iter().zip(&tiles[0].strokes) {
            assert_eq!(parsed.style, saved.style);
            assert_eq!(parsed.group, saved.group);
            assert_eq!(parsed.offset, saved.offset);
            assert_eq!(&*parsed.points, &*saved.points);
        }
    }

    /// The same document written in format 1, which had no brush or color per stroke.
    fn version_one(tiles: &[DocumentTile], camera: &Camera, id: &[u8]) -> Vec<u8> {
        let mut writer = Writer { bytes: Vec::new() };
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(1);
        writer.bytes.extend_from_slice(id);
        writer.pos(&camera.pos);
        writer.i64(camera.view_level);
        writer.f64(camera.zoom);
        writer.u32(tiles.len() as u32);
        for tile in tiles {
            writer.pos(&tile.origin);
            writer.u32(tile.strokes.len() as u32);
            for stroke in &tile.strokes {
                writer.f32(stroke.offset[0]);
                writer.f32(stroke.offset[1]);
                writer.u32(stroke.points.len() as u32);
                for point in stroke.points.iter() {
                    writer.f32(point.x);
                    writer.f32(point.y);
                    writer.f32(point.width);
                }
            }
        }
        writer.bytes
    }

    /// The same document written in format 2, which had no bookmark list.
    fn version_two(tiles: &[DocumentTile], camera: &Camera, id: &[u8]) -> Vec<u8> {
        let mut writer = Writer { bytes: Vec::new() };
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(2);
        writer.bytes.extend_from_slice(id);
        writer.pos(&camera.pos);
        writer.i64(camera.view_level);
        writer.f64(camera.zoom);
        writer.u32(tiles.len() as u32);
        for tile in tiles {
            writer.pos(&tile.origin);
            writer.u32(tile.strokes.len() as u32);
            for DocumentStroke { style, group, offset, points } in &tile.strokes {
                writer.u8(match style.kind { BrushKind::Pen => 0, BrushKind::Highlight => 1 });
                writer.u32(style.color);
                writer.u32(*group);
                writer.f32(offset[0]);
                writer.f32(offset[1]);
                writer.u32(points.len() as u32);
                for point in points.iter() {
                    writer.f32(point.x);
                    writer.f32(point.y);
                    writer.f32(point.width);
                }
            }
        }
        writer.bytes
    }

    #[test]
    fn version_one_strokes_open_as_the_default_pen_at_their_widths() {
        let (tiles, camera) = sample();
        let bytes = version_one(&tiles, &camera, &[3_u8; 16]);
        assert_eq!(classify(&bytes), DocumentClass::Readable);
        let ParsedDocument {
            canvas_id: id,
            camera: parsed_camera,
            tiles: parsed,
            bookmarks: parsed_bookmarks,
        } = parse(&bytes).unwrap();
        assert_eq!(id, [3_u8; 16]);
        assert_eq!(parsed_camera, camera);
        assert!(parsed_bookmarks.is_empty());
        assert_eq!(parsed[0].strokes.iter().map(|s| s.group).collect::<Vec<_>>(), [0, 1]);
        for (parsed, saved) in parsed[0].strokes.iter().zip(&tiles[0].strokes) {
            assert_eq!(parsed.style, StrokeStyle::DEFAULT_PEN);
            assert_eq!(parsed.offset, saved.offset);
            assert_eq!(&*parsed.points, &*saved.points);
        }
        let resaved = serialize(&parsed, &parsed_camera, &id, &parsed_bookmarks).unwrap();
        assert_eq!(u16::from_le_bytes([resaved[4], resaved[5]]), FORMAT_VERSION);
    }

    #[test]
    fn unknown_brushes_and_newer_versions_are_refused() {
        let (tiles, camera) = sample();
        let bytes = serialize(&tiles, &camera, &[1_u8; 16], &[]).unwrap();
        let brush = bytes.len() - 4 - 2 * (1 + 4 + 4 + 8 + 4 + 2 * 12);
        assert_eq!(bytes[brush], 0, "the first stroke starts with the pen brush");
        let mut unknown = bytes.clone();
        unknown[brush] = 2;
        assert_eq!(parse(&unknown).unwrap_err(), "brush 2 is unknown");
        assert_eq!(classify(&unknown), DocumentClass::Corrupt);
        let mut newer = bytes.clone();
        newer[4] = (FORMAT_VERSION + 1) as u8;
        assert_eq!(classify(&newer), DocumentClass::NewerVersion);
        assert!(parse(&newer).unwrap_err().contains("newer"));
    }

    #[test]
    fn every_truncation_is_rejected_without_panicking() {
        let (tiles, camera) = sample();
        let bytes = serialize(&tiles, &camera, &[1_u8; 16], &[]).unwrap();
        for end in 0..bytes.len() {
            assert!(!parse(&bytes[..end]).unwrap_err().is_empty(), "prefix {end}");
        }
        let mut trailing = bytes.clone();
        trailing.push(0);
        assert!(parse(&trailing).is_err());
    }

    #[test]
    fn rejects_broken_headers_and_values() {
        let (tiles, camera) = sample();
        let id = [1_u8; 16];
        let bytes = serialize(&tiles, &camera, &id, &[]).unwrap();
        let mut broken = bytes.clone();
        broken[0] = b'X';
        assert_eq!(parse(&broken).unwrap_err(), "this file is not a Canvelis canvas");
        for version in [0_u8, (FORMAT_VERSION + 1) as u8] {
            let mut broken = bytes.clone();
            broken[4] = version;
            broken[5] = 0;
            assert!(parse(&broken).is_err(), "version {version}");
        }
        assert_eq!(parse(&broken[..2]).unwrap_err(), "the file ends early");

        let mut writer = Writer { bytes: Vec::new() };
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(FORMAT_VERSION);
        writer.bytes.extend_from_slice(&id);
        writer.pos(&CanvasPos::default());
        writer.i64(0);
        writer.f64(0.0);
        let zero_zoom = writer.bytes.clone();
        writer.bytes.clear();
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(FORMAT_VERSION);
        writer.bytes.extend_from_slice(&id);
        writer.pos(&CanvasPos::default());
        writer.i64(0);
        writer.f64(f64::NAN);
        let nan_zoom = writer.bytes.clone();

        let mut camera_bytes = writer.bytes.clone();
        camera_bytes.clear();
        writer.bytes.clear();
        writer.bytes.extend_from_slice(&MAGIC);
        writer.u16(FORMAT_VERSION);
        writer.bytes.extend_from_slice(&id);
        writer.pos(&CanvasPos::default());
        writer.i64(0);
        writer.f64(1.0);
        writer.u32(1);
        writer.pos(&CanvasPos::default());
        writer.u32(1);
        writer.u8(0);
        writer.u32(StrokeStyle::DEFAULT_PEN.color);
        writer.u32(0);
        writer.f32(0.0);
        writer.f32(0.0);
        writer.u32(0);
        let empty_stroke = writer.bytes.clone();
        let mut nan_point = empty_stroke.clone();
        nan_point.pop();
        nan_point.extend_from_slice(&1_u32.to_le_bytes());
        nan_point.extend_from_slice(&f32::NAN.to_le_bytes());
        nan_point.extend_from_slice(&0.0_f32.to_le_bytes());
        nan_point.extend_from_slice(&0.0_f32.to_le_bytes());
        let mut negative_width = empty_stroke.clone();
        negative_width.pop();
        negative_width.extend_from_slice(&1_u32.to_le_bytes());
        negative_width.extend_from_slice(&0.0_f32.to_le_bytes());
        negative_width.extend_from_slice(&0.0_f32.to_le_bytes());
        negative_width.extend_from_slice(&(-1.0_f32).to_le_bytes());
        let mut huge_count = empty_stroke.clone();
        huge_count.pop();
        huge_count.extend_from_slice(&u32::MAX.to_le_bytes());
        let mut huge_cell = empty_stroke.clone();
        huge_cell.splice(22..26, (MAX_CELL_BYTES as u32 + 1).to_le_bytes());

        for (name, bytes) in [
            ("zero zoom", &zero_zoom[..]), ("nan zoom", &nan_zoom[..]),
            ("empty stroke", &empty_stroke[..]), ("nan point", &nan_point[..]),
            ("negative width", &negative_width[..]), ("huge point count", &huge_count[..]),
            ("huge cell", &huge_cell[..]),
        ] {
            assert!(!parse(bytes).unwrap_err().is_empty(), "{name}");
        }

        let mut deep = empty_stroke.clone();
        deep.splice(22..30, 4097_i64.to_le_bytes());
        assert!(!parse(&deep).unwrap_err().is_empty(), "level out of range");
        assert_eq!(
            serialize(&tiles, &camera, &[0_u8; 15], &[]).unwrap_err(),
            "the canvas id is 15 bytes, not 16");
    }

    #[test]
    fn rejects_i64_min_levels_and_out_of_range_zoom_without_panicking() {
        let mut cam_pos_min = Writer { bytes: Vec::new() };
        cam_pos_min.bytes.extend_from_slice(&MAGIC);
        cam_pos_min.u16(FORMAT_VERSION);
        cam_pos_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
        cam_pos_min.i64(i64::MIN);
        cam_pos_min.bigint(&0.into());
        cam_pos_min.bigint(&0.into());
        cam_pos_min.f32(0.0);
        cam_pos_min.f32(0.0);
        cam_pos_min.i64(0);
        cam_pos_min.f64(1.0);
        cam_pos_min.u32(0);
        cam_pos_min.u32(0);
        assert!(parse(&cam_pos_min.bytes).is_err());

        let mut view_level_min = Writer { bytes: Vec::new() };
        view_level_min.bytes.extend_from_slice(&MAGIC);
        view_level_min.u16(FORMAT_VERSION);
        view_level_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
        view_level_min.pos(&CanvasPos::default());
        view_level_min.i64(i64::MIN);
        view_level_min.f64(1.0);
        view_level_min.u32(0);
        view_level_min.u32(0);
        assert!(parse(&view_level_min.bytes).is_err());

        let mut tile_level_min = Writer { bytes: Vec::new() };
        tile_level_min.bytes.extend_from_slice(&MAGIC);
        tile_level_min.u16(FORMAT_VERSION);
        tile_level_min.bytes.extend_from_slice(&[1_u8; ID_BYTES]);
        tile_level_min.pos(&CanvasPos::default());
        tile_level_min.i64(0);
        tile_level_min.f64(1.0);
        tile_level_min.u32(1);
        tile_level_min.i64(i64::MIN);
        tile_level_min.bigint(&0.into());
        tile_level_min.bigint(&0.into());
        tile_level_min.f32(0.0);
        tile_level_min.f32(0.0);
        tile_level_min.u32(0);
        tile_level_min.u32(0);
        assert!(parse(&tile_level_min.bytes).is_err());

        let (tiles, _) = sample();
        for bad_zoom in [
            0.0,
            -1.0,
            0.5,
            f64::MIN_POSITIVE,
            1e-300,
            crate::coords::LEVEL_SCALE,
            1e300,
            f64::MAX,
            f64::INFINITY,
            f64::NAN,
        ] {
            let bad_cam = Camera { zoom: bad_zoom, ..Camera::default() };
            let bytes = serialize(&tiles, &bad_cam, &[1_u8; ID_BYTES], &[]).unwrap();
            assert!(parse(&bytes).is_err(), "zoom {bad_zoom} should be rejected");
        }

        for good_zoom in [1.0, crate::coords::LEVEL_SCALE - 1.0] {
            let good_cam = Camera { zoom: good_zoom, ..Camera::default() };
            let bytes = serialize(&tiles, &good_cam, &[1_u8; ID_BYTES], &[]).unwrap();
            assert!(parse(&bytes).is_ok(), "zoom {good_zoom} should be accepted");
        }
    }

    #[test]
    fn replace_canvas_id_updates_readable_v1_v2_v3_and_preserves_bookmarks() {
        let (tiles, camera) = sample();
        let old_id = [1_u8; ID_BYTES];
        let new_id = [42_u8; ID_BYTES];
        let bookmarks = vec![
            DocumentBookmark {
                name: "Formulas".to_string(),
                pos: CanvasPos::default().shifted([24.5, -18.25]),
                view_level: 1,
                zoom: 4.5,
            },
            DocumentBookmark {
                name: "Summary".to_string(),
                pos: CanvasPos::default(),
                view_level: 0,
                zoom: 1.0,
            },
        ];

        let v3_bytes = serialize(&tiles, &camera, &old_id, &bookmarks).unwrap();
        let reid_v3 = replace_canvas_id(&v3_bytes, &new_id).unwrap();
        assert_ne!(reid_v3, v3_bytes);
        let parsed_v3 = parse(&reid_v3).unwrap();
        assert_eq!(parsed_v3.canvas_id, new_id);
        assert_eq!(parsed_v3.tiles.len(), 1);
        assert_eq!(parsed_v3.bookmarks, bookmarks);
        assert_eq!(parse(&v3_bytes).unwrap().canvas_id, old_id);

        let v2_bytes = version_two(&tiles, &camera, &old_id);
        let reid_v2 = replace_canvas_id(&v2_bytes, &new_id).unwrap();
        let parsed_v2 = parse(&reid_v2).unwrap();
        assert_eq!(parsed_v2.canvas_id, new_id);
        assert_eq!(parsed_v2.tiles.len(), 1);
        assert!(parsed_v2.bookmarks.is_empty());

        let v1_bytes = version_one(&tiles, &camera, &old_id);
        let reid_v1 = replace_canvas_id(&v1_bytes, &new_id).unwrap();
        assert_eq!(parse(&reid_v1).unwrap().canvas_id, new_id);

        assert!(replace_canvas_id(b"corrupt", &new_id).is_none());
        let mut newer = v3_bytes.clone();
        newer[4..6].copy_from_slice(&(FORMAT_VERSION + 1).to_le_bytes());
        assert!(replace_canvas_id(&newer, &new_id).is_none());
        assert!(replace_canvas_id(&v3_bytes, &[7_u8; 15]).is_none());
    }

    #[test]
    fn v3_bookmarks_truncation_and_malformed_bounds_are_rejected() {
        let (tiles, camera) = sample();
        let bookmark = DocumentBookmark {
            name: "Intro".to_string(),
            pos: CanvasPos::default().shifted([5.0, -7.5]),
            view_level: 0,
            zoom: 2.5,
        };
        let valid = serialize(&tiles, &camera, &[5_u8; ID_BYTES], std::slice::from_ref(&bookmark)).unwrap();
        for end in 0..valid.len() {
            assert!(parse(&valid[..end]).is_err(), "truncated at {end}");
        }
        let mut bad_count = serialize(&tiles, &camera, &[5_u8; ID_BYTES], &[]).unwrap();
        let count_at = bad_count.len() - 4;
        bad_count.splice(count_at.., (MAX_BOOKMARKS as u32 + 1).to_le_bytes());
        assert!(parse(&bad_count).is_err());

        let too_long_name = "a".repeat(MAX_BOOKMARK_NAME_BYTES + 1);
        assert!(serialize(
            &tiles,
            &camera,
            &[5_u8; ID_BYTES],
            &[DocumentBookmark { name: too_long_name, ..bookmark.clone() }],
        ).is_err());

        let mut writer = Writer {
            bytes: version_two(&tiles, &camera, &[5_u8; ID_BYTES]),
        };
        writer.bytes[4..6].copy_from_slice(&FORMAT_VERSION.to_le_bytes());
        writer.u32(1);
        writer.u32(2);
        writer.bytes.extend_from_slice(&[0xFF, 0xFE]);
        writer.pos(&bookmark.pos);
        writer.i64(0);
        writer.f64(1.0);
        assert!(parse(&writer.bytes).is_err());

        let mut bad_zoom = Writer {
            bytes: version_two(&tiles, &camera, &[5_u8; ID_BYTES]),
        };
        bad_zoom.bytes[4..6].copy_from_slice(&FORMAT_VERSION.to_le_bytes());
        bad_zoom.u32(1);
        bad_zoom.u32(1);
        bad_zoom.bytes.push(b'A');
        bad_zoom.pos(&bookmark.pos);
        bad_zoom.i64(0);
        bad_zoom.f64(0.5);
        assert!(parse(&bad_zoom.bytes).is_err());
    }
}
