use std::sync::Arc;

use num_bigint::BigInt;

use crate::coords::{Camera, CanvasPos};
use crate::stroke::Point;

/// One saved tile: its exact origin and its committed strokes, in overlap order.
/// The stroke offset is relative to the tile origin; the origin offset is always zero.
#[derive(Debug)]
pub(crate) struct DocumentTile {
    pub(crate) origin: CanvasPos,
    pub(crate) strokes: Vec<([f32; 2], Arc<[Point]>)>,
}

const MAGIC: [u8; 4] = *b"CNVL";
pub(crate) const FORMAT_VERSION: u16 = 1;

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
const ID_BYTES: usize = 16;
const MAX_CELL_BYTES: usize = 1 << 20;
const MAX_LEVEL: i64 = 4096;
const POINT_BYTES: usize = 12;

struct Writer {
    bytes: Vec<u8>,
}

impl Writer {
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
        if level.abs() > MAX_LEVEL {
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

/// Encodes the committed tiles, the camera and the canvas id into format version 1 bytes.
pub(crate) fn serialize(tiles: &[DocumentTile], camera: &Camera, canvas_id: &[u8])
    -> Result<Vec<u8>, String> {
    if canvas_id.len() != ID_BYTES {
        return Err(format!("the canvas id is {} bytes, not {ID_BYTES}", canvas_id.len()));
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
        for (offset, points) in &tile.strokes {
            if !offset[0].is_finite() || !offset[1].is_finite() {
                return Err("a stroke offset is not a number".to_string());
            }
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
    Ok(writer.bytes)
}

/// Decodes format version 1 bytes into the canvas id, the camera and the committed tiles.
/// Rejects unknown versions and anything malformed without changing any state.
pub(crate) fn parse(bytes: &[u8]) -> Result<(Vec<u8>, Camera, Vec<DocumentTile>), String> {
    let mut reader = Reader { bytes };
    if reader.take(4)? != MAGIC {
        return Err("this file is not a Canvelis canvas".to_string());
    }
    let version = reader.u16()?;
    if version > FORMAT_VERSION {
        return Err(format!("this canvas uses format {version}, newer than this app's {FORMAT_VERSION}"));
    }
    if version != FORMAT_VERSION {
        return Err(format!("this canvas uses unknown format {version}"));
    }
    let canvas_id = reader.take(ID_BYTES)?.to_vec();
    let pos = reader.pos()?;
    let view_level = reader.level()?;
    let zoom = reader.f64()?;
    if !zoom.is_finite() || zoom <= 0.0 {
        return Err("the saved zoom is not usable".to_string());
    }
    let camera = Camera { pos, view_level, zoom };
    let tile_count = reader.u32()?;
    let mut tiles = Vec::new();
    for _ in 0..tile_count {
        let origin = reader.pos()?;
        let stroke_count = reader.u32()?;
        let mut strokes = Vec::new();
        for _ in 0..stroke_count {
            let offset = [reader.f32()?, reader.f32()?];
            if !offset[0].is_finite() || !offset[1].is_finite() {
                return Err("a stroke offset is not a number".to_string());
            }
            strokes.push((offset, reader.points()?));
        }
        tiles.push(DocumentTile { origin, strokes });
    }
    if !reader.bytes.is_empty() {
        return Err(format!("{} unexpected bytes at the end", reader.bytes.len()));
    }
    Ok((canvas_id, camera, tiles))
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
        let tiles = vec![DocumentTile { origin, strokes: vec![([0.25, -0.5], points)] }];
        (tiles, Camera::default())
    }

    #[test]
    fn round_trips_the_id_tiles_and_camera_exactly() {
        let (tiles, camera) = sample();
        let id = [9_u8; 16];
        let bytes = serialize(&tiles, &camera, &id).unwrap();
        let (parsed_id, parsed_camera, parsed_tiles) = parse(&bytes).unwrap();
        assert_eq!(parsed_id, id);
        assert_eq!(parsed_camera, camera);
        assert_eq!(parsed_tiles.len(), tiles.len());
        assert_eq!(parsed_tiles[0].origin, tiles[0].origin);
        assert_eq!(parsed_tiles[0].strokes.len(), 1);
        assert_eq!(parsed_tiles[0].strokes[0].0, tiles[0].strokes[0].0);
        assert_eq!(&*parsed_tiles[0].strokes[0].1, &*tiles[0].strokes[0].1);
    }

    #[test]
    fn every_truncation_is_rejected_without_panicking() {
        let (tiles, camera) = sample();
        let bytes = serialize(&tiles, &camera, &[1_u8; 16]).unwrap();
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
        let bytes = serialize(&tiles, &camera, &id).unwrap();
        let mut broken = bytes.clone();
        broken[0] = b'X';
        assert_eq!(parse(&broken).unwrap_err(), "this file is not a Canvelis canvas");
        for version in [0_u8, 2] {
            let mut broken = bytes.clone();
            broken[4] = 0;
            broken[5] = version;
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
            serialize(&tiles, &camera, &[0_u8; 15]).unwrap_err(),
            "the canvas id is 15 bytes, not 16");
    }
}
