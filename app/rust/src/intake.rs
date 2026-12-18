use crate::api::{AddBudget, DecodeImage, IntakeItem, IntakeResult, SkipReason, SkipReason::*};
use crate::document::{ImageMime, MAX_IMAGE_DIM_PX};
use crate::embed::{MAX_ICC_BYTES, MAX_INPUT_BYTES, MAX_INPUT_PIXELS};
use sha2::{Digest, Sha256};
use std::io::Read;

const SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";
type Intake = Result<IntakeResult, SkipReason>;

fn be(data: &[u8]) -> u32 {
    u32::from_be_bytes(data[..4].try_into().unwrap())
}

fn dimensions(w: u32, h: u32) -> Result<(), SkipReason> {
    match u64::from(w) * u64::from(h) {
        0 => Err(Damaged),
        n if n > MAX_INPUT_PIXELS => Err(TooLarge),
        _ => Ok(()),
    }
}

pub(crate) fn file(path: &str, budget: &AddBudget, icc: Option<&[u8]>) -> Intake {
    let mut f = std::fs::File::open(path).map_err(|_| Unreadable)?;
    let meta = f.metadata().map_err(|_| Unreadable)?;
    if !meta.is_file() {
        return Err(Unreadable);
    }
    let mut bytes = Vec::new();
    (&mut f)
        .take(65536)
        .read_to_end(&mut bytes)
        .map_err(|_| Unreadable)?;
    probe(&bytes, meta.len())?;
    f.take((MAX_INPUT_BYTES + 1 - bytes.len()) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| Unreadable)?;
    let name = std::path::Path::new(path)
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    parse(&bytes, icc, name, Some(budget))
}

fn probe(bytes: &[u8], size: u64) -> Result<ImageMime, SkipReason> {
    let png = bytes.starts_with(SIGNATURE);
    if !png && !bytes.starts_with(&[255, 216, 255]) {
        return Err(NotImage);
    }
    if size > MAX_INPUT_BYTES as u64 {
        return Err(TooLarge);
    }
    if png {
        if bytes.len() < 33 || &bytes[8..16] != b"\0\0\0\rIHDR" {
            return Err(Damaged);
        }
        dimensions(be(&bytes[16..]), be(&bytes[20..]))?;
        return Ok(ImageMime::Png);
    }
    let mut rest = &bytes[2..];
    while let [255, marker, a, b, tail @ ..] = rest {
        let Some(n) = usize::from(u16::from_be_bytes([*a, *b])).checked_sub(2) else {
            return Err(Damaged);
        };
        if sof(*marker) && tail.len() >= 5 {
            frame_size(tail)?;
            break;
        }
        if *marker == 218 || tail.len() < n {
            break;
        }
        rest = &tail[n..];
    }
    Ok(ImageMime::Jpeg)
}

pub(crate) fn parse(
    bytes: &[u8],
    icc: Option<&[u8]>,
    name: String,
    budget: Option<&AddBudget>,
) -> Intake {
    let image = match probe(bytes, bytes.len() as u64)? {
        ImageMime::Jpeg => jpeg(bytes, name)?,
        ImageMime::Png => match png(bytes, icc, name)? {
            Ok(image) => image,
            Err(compressed) => {
                return Ok(IntakeResult {
                    needs_icc: Some(compressed),
                    ..Default::default()
                })
            }
        },
    };
    ready(image, budget)
}

fn ready(image: DecodeImage, budget: Option<&AddBudget>) -> Intake {
    let DecodeImage {
        width,
        height,
        orientation,
        ..
    } = image;
    if orientation != 1
        || width.max(height) > MAX_IMAGE_DIM_PX
        || (!image.jpeg && (be(&image.bytes[16..]) != width || be(&image.bytes[20..]) != height))
    {
        return Ok(IntakeResult {
            needs_decode: Some(image),
            ..Default::default()
        });
    }
    let sha256: [u8; 32] = Sha256::digest(&image.bytes).into();
    let mut cost = image.bytes.len() as u32;
    if let Some(b) = budget {
        if b.embeds_left == 0 {
            return Err(EmbedLimit);
        }
        if b.hashes.iter().any(|h| h.as_slice() == sha256) {
            cost = 0
        }
        if cost > b.bytes_left {
            return Err(ByteLimit);
        }
    }
    let item = IntakeItem {
        bytes: image.bytes.into(),
        width_px: width,
        height_px: height,
        name: image.name,
        sha256,
        mime: if image.jpeg {
            ImageMime::Jpeg
        } else {
            ImageMime::Png
        },
    };
    Ok(IntakeResult {
        item: Some(item),
        cost,
        sha256: sha256.to_vec(),
        ..Default::default()
    })
}

pub(crate) fn finish(
    rgba: Vec<u8>,
    width: u32,
    height: u32,
    jpeg: bool,
    name: String,
    budget: &AddBudget,
) -> Intake {
    dimensions(width, height)?;
    if width.max(height) > MAX_IMAGE_DIM_PX {
        return Err(TooLarge);
    }
    if !jpeg {
        if !rgba.starts_with(SIGNATURE)
            || rgba.get(8..16) != Some(b"\0\0\0\rIHDR")
            || rgba.len() < 33
            || be(&rgba[16..]) != width
            || be(&rgba[20..]) != height
        {
            return Err(Damaged);
        }
        let image = png(&rgba, Some(&[]), name)?.map_err(|_| Damaged)?;
        return ready(image, Some(budget));
    }
    if rgba.len() != width as usize * height as usize * 4 {
        return Err(Damaged);
    }
    let mut bytes = Vec::new();
    jpeg_encoder::Encoder::new(&mut bytes, 90)
        .encode(
            &rgba,
            width as u16,
            height as u16,
            jpeg_encoder::ColorType::Rgba,
        )
        .map_err(|_| Damaged)?;
    ready(
        DecodeImage {
            bytes,
            width,
            height,
            offset_x: 0,
            offset_y: 0,
            orientation: 1,
            jpeg,
            name,
        },
        Some(budget),
    )
}

fn orientation(tiff: &[u8]) -> Option<u8> {
    let le = match tiff.get(..4)? {
        b"II*\0" => true,
        b"MM\0*" => false,
        _ => return None,
    };
    let word = |s: &[u8]| {
        if le {
            u16::from_le_bytes([s[0], s[1]])
        } else {
            u16::from_be_bytes([s[0], s[1]])
        }
    };
    let offset = tiff.get(4..8)?.try_into().ok()?;
    let pos = if le {
        u32::from_le_bytes(offset)
    } else {
        u32::from_be_bytes(offset)
    };
    let dir = tiff.get(pos as usize..)?;
    for tag in dir.get(2..)?.as_chunks::<12>().0.iter().take(word(dir) as usize) {
        if word(tag) == 274 && word(&tag[2..]) == 3 {
            let v = word(&tag[8..]);
            return (1..=8).contains(&v).then_some(v as u8);
        }
    }
    None
}

fn sof(m: u8) -> bool {
    matches!(m,0xc0..=0xc3|0xc5..=0xc7|0xc9..=0xcb|0xcd..=0xcf)
}
fn frame_size(data: &[u8]) -> Result<(u32, u32), SkipReason> {
    let [_, a, b, c, d, ..] = *data else {
        return Err(Damaged);
    };
    let w = u16::from_be_bytes([c, d]) as u32;
    let h = u16::from_be_bytes([a, b]) as u32;
    dimensions(w, h)?;
    Ok((w, h))
}

fn segment(out: &mut Vec<u8>, m: u8, data: &[u8]) {
    out.extend([255, m]);
    out.extend(((data.len() + 2) as u16).to_be_bytes());
    out.extend(data);
}

fn jpeg(bytes: &[u8], name: String) -> Result<DecodeImage, SkipReason> {
    let mut out = vec![255, 216];
    let mut rest = &bytes[2..];
    let mut size = None;
    let mut scanned = false;
    let mut turn = 1;
    let mut parts = [None; 256];
    let mut count = 0;
    let mut total = 0;
    let mut valid = true;
    loop {
        rest = rest.strip_prefix(&[255]).ok_or(Damaged)?;
        while rest.first() == Some(&255) {
            rest = &rest[1..]
        }
        let (&marker, after) = rest.split_first().ok_or(Damaged)?;
        if marker == 217 && scanned {
            out.extend([255, 217]);
            break;
        }
        if matches!(marker,0..=0xbf|0xd0..=0xd9) || after.len() < 2 {
            return Err(Damaged);
        }
        let len = usize::from(u16::from_be_bytes([after[0], after[1]]));
        let data = after.get(2..len).ok_or(Damaged)?;
        rest = &after[len..];
        match marker {
            0xe1 => {
                if let Some(v) = data.strip_prefix(b"Exif\0\0").and_then(orientation) {
                    turn = v
                }
            }
            0xe2 if data.starts_with(b"ICC_PROFILE\0") && data.len() >= 14 => {
                let i = data[12] as usize;
                valid &= i > 0
                    && i <= data[13] as usize
                    && (count == 0 || count == data[13])
                    && parts[i].is_none();
                count = data[13];
                total += data.len() - 14;
                parts[i] = Some(&data[14..]);
            }
            0xee if data.starts_with(b"Adobe") && data.len() == 12 => {
                segment(&mut out, marker, data)
            }
            0xe0 if data.starts_with(b"JFIF\0") && data.len() >= 14 => {
                let mut jfif = [0; 14];
                jfif[..12].copy_from_slice(&data[..12]);
                segment(&mut out, marker, &jfif);
            }
            0xe0..=0xfe => (),
            m if sof(m) => {
                if size.is_some() || data.len() < 6 || data.len() != 6 + 3 * data[5] as usize {
                    return Err(Damaged);
                }
                size = Some(frame_size(data)?);
                segment(&mut out, m, data);
            }
            0xda => {
                if size.is_none() || data.len() < 6 || data.len() != 4 + 2 * data[0] as usize {
                    return Err(Damaged);
                }
                segment(&mut out, marker, data);
                let mut n = 0;
                while n < rest.len() {
                    if rest[n] != 255 {
                        n += 1
                    } else if matches!(rest.get(n + 1), Some(0 | 0xd0..=0xd7)) {
                        n += 2
                    } else {
                        break;
                    }
                }
                if n == 0 {
                    return Err(Damaged);
                }
                out.extend(&rest[..n]);
                rest = &rest[n..];
                scanned = true;
            }
            _ => segment(&mut out, marker, data),
        }
    }
    if valid && total <= MAX_ICC_BYTES && count > 0 {
        let slices = &parts[1..=count as usize];
        if slices.iter().all(Option::is_some) {
            let raw: Vec<_> = slices
                .iter()
                .flatten()
                .flat_map(|s| s.iter().copied())
                .collect();
            if let Some(profile) = sanitize(&raw) {
                let mut headers = vec![];
                let chunks = profile.chunks(65519);
                let n = chunks.len() as u8;
                for (i, part) in chunks.enumerate() {
                    segment(
                        &mut headers,
                        226,
                        &[&b"ICC_PROFILE\0"[..], &[i as u8 + 1, n], part].concat(),
                    );
                }
                let pos = if out[3] == 224 {
                    4 + usize::from(u16::from_be_bytes([out[4], out[5]]))
                } else {
                    2
                };
                out.splice(pos..pos, headers);
            }
        }
    }
    let (width, height) = size.ok_or(Damaged)?;
    Ok(DecodeImage {
        bytes: out,
        width,
        height,
        orientation: turn,
        offset_x: 0,
        offset_y: 0,
        jpeg: true,
        name,
    })
}

const CRC: [u32; 256] = {
    let mut table = [0; 256];
    let mut i = 0;
    while i < 256 {
        let mut c = i as u32;
        let mut j = 0;
        while j < 8 {
            c = if c & 1 == 1 {
                (c >> 1) ^ 0xedb88320
            } else {
                c >> 1
            };
            j += 1;
        }
        table[i] = c;
        i += 1;
    }
    table
};

fn crc(data: &[u8]) -> u32 {
    !data
        .iter()
        .fold(!0u32, |c, b| (c >> 8) ^ CRC[(c as u8 ^ b) as usize])
}

fn chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
    out.extend((data.len() as u32).to_be_bytes());
    let i = out.len();
    out.extend(kind);
    out.extend(data);
    out.extend(crc(&out[i..]).to_be_bytes());
}

fn adler(bytes: &[u8]) -> u32 {
    let (mut a, mut b) = (1u32, 0u32);
    for byte in bytes {
        a = (a + u32::from(*byte)) % 65521;
        b = (b + a) % 65521
    }
    (b << 16) | a
}

fn stored_zlib(bytes: &[u8]) -> Vec<u8> {
    let mut out = vec![120, 1];
    let chunks = bytes.chunks(65535);
    let n = chunks.len();
    for (i, block) in chunks.enumerate() {
        let len = block.len() as u16;
        out.push((i + 1 == n) as u8);
        out.extend(len.to_le_bytes());
        out.extend((!len).to_le_bytes());
        out.extend(block);
    }
    out.extend(adler(bytes).to_be_bytes());
    out
}

fn png(
    bytes: &[u8],
    icc: Option<&[u8]>,
    name: String,
) -> Result<Result<DecodeImage, Vec<u8>>, SkipReason> {
    let header = &bytes[16..29];
    let width = be(header);
    let height = be(&header[4..]);
    dimensions(width, height)?;
    let depth = header[8];
    if !match header[9] {
        0 => matches!(depth, 1 | 2 | 4 | 8 | 16),
        2 | 4 | 6 => matches!(depth, 8 | 16),
        3 => matches!(depth, 1 | 2 | 4 | 8),
        _ => false,
    } || header[10..12] != [0, 0]
        || header[12] > 1
    {
        return Err(Damaged);
    }
    let mut out = bytes[..33].to_vec();
    let mut rest = &bytes[8..];
    let mut compressed = None;
    let mut turn = 1;
    let mut frames = 0;
    let mut sequence = 0;
    let mut frame = 0;
    let mut poster = false;
    let mut idat = false;
    let mut ended = false;
    let mut has_data = false;
    let mut palette = false;
    let (mut offset_x, mut offset_y) = (0, 0);
    loop {
        if rest.len() < 12 {
            return Err(Damaged);
        }
        let n = be(rest) as usize;
        if n > rest.len() - 12 {
            return Err(Damaged);
        }
        let kind: &[u8; 4] = rest[4..8].try_into().unwrap();
        let data = &rest[8..8 + n];
        if crc(&rest[4..8 + n]) != be(&rest[8 + n..]) {
            return Err(Damaged);
        }
        let full = &rest[..12 + n];
        rest = &rest[12 + n..];
        if idat && kind != b"IDAT" {
            ended = true
        }
        if matches!(kind, b"fcTL" | b"fdAT") {
            if frames == 0 || n < 4 || be(data) != sequence {
                return Err(Damaged);
            }
            sequence += 1;
        }
        match kind {
            b"IHDR" if rest.len() == bytes.len() - 33 => (),
            b"acTL" if frames == 0 && !idat && n == 8 && be(data) > 0 => frames = be(data),
            b"acTL" => return Err(Damaged),
            b"fcTL" => {
                if n != 26 || ((idat || frame > 0) && !has_data) || data[24] > 2 || data[25] > 1 {
                    return Err(Damaged);
                }
                let (w, h, x, y) = (
                    be(&data[4..]),
                    be(&data[8..]),
                    be(&data[12..]),
                    be(&data[16..]),
                );
                if w == 0 || h == 0 || w > width || h > height || x > width - w || y > height - h {
                    return Err(Damaged);
                }
                frame += 1;
                has_data = false;
                if frame == 1 {
                    if !idat && (w, h) != (width, height) {
                        return Err(Damaged);
                    }
                    (offset_x, offset_y) = (x, y);
                    out[16..24].copy_from_slice(&data[4..12]);
                    let sum = crc(&out[12..29]);
                    out[29..33].copy_from_slice(&sum.to_be_bytes());
                }
            }
            b"IDAT" => {
                if ended || (header[9] == 3 && !palette) {
                    return Err(Damaged);
                }
                idat = true;
                poster = frames > 0 && frame == 0;
                has_data |= n > 0;
                if !poster {
                    out.extend(full)
                }
            }
            b"fdAT" => {
                if !idat || frame == 0 || (!poster && frame == 1) {
                    return Err(Damaged);
                }
                has_data |= n > 4;
                if frame == 1 {
                    chunk(&mut out, b"IDAT", &data[4..])
                }
            }
            b"IEND" => {
                if n != 0 || !rest.is_empty() || !idat || !has_data || frame != frames {
                    return Err(Damaged);
                }
                out.extend(full);
                break;
            }
            b"eXIf" => turn = orientation(data).unwrap_or(1),
            b"iCCP" => {
                if compressed.is_some() || idat || palette {
                    return Err(Damaged);
                }
                let z = data
                    .iter()
                    .position(|b| *b == 0)
                    .filter(|i| (1..=79).contains(i))
                    .and_then(|i| data[i + 1..].strip_prefix(&[0]))
                    .unwrap_or_default();
                compressed = Some(z);
                if z.len() <= MAX_ICC_BYTES {
                    if let Some(profile) = icc.and_then(sanitize) {
                        let mut payload = b"ICC Profile\0\0".to_vec();
                        payload.extend(stored_zlib(&profile));
                        chunk(&mut out, kind, &payload);
                    }
                }
            }
            b"PLTE" => {
                if palette || idat || n == 0 || n > 768 || !n.is_multiple_of(3) {
                    return Err(Damaged);
                }
                palette = true;
                out.extend(full);
            }
            b"tRNS" | b"sRGB" | b"gAMA" | b"cHRM" | b"sBIT" => out.extend(full),
            _ if kind[0].is_ascii_lowercase() => (),
            _ => return Err(Damaged),
        }
    }
    if icc.is_none() {
        if let Some(z) = compressed.filter(|z| !z.is_empty() && z.len() <= MAX_ICC_BYTES) {
            return Ok(Err(z.to_vec()));
        }
    }
    Ok(Ok(DecodeImage {
        bytes: out,
        width,
        height,
        offset_x,
        offset_y,
        orientation: turn,
        jpeg: false,
        name,
    }))
}

fn label(v4: bool, description: bool) -> Vec<u8> {
    let text = b"Canvelis color profile";
    let mut out = vec![];
    if v4 {
        out.extend(b"mluc\0\0\0\0");
        out.extend(1u32.to_be_bytes());
        out.extend(12u32.to_be_bytes());
        out.extend(b"enUS");
        out.extend((2 * text.len() as u32).to_be_bytes());
        out.extend(28u32.to_be_bytes());
        for c in text {
            out.extend([0, *c])
        }
    } else if description {
        out.extend(b"desc\0\0\0\0");
        out.extend((text.len() as u32 + 1).to_be_bytes());
        out.extend(text);
        out.extend([0; 79]);
    } else {
        out.extend(b"text\0\0\0\0");
        out.extend(text);
        out.push(0)
    }
    out
}

fn sanitize(raw: &[u8]) -> Option<Vec<u8>> {
    if !(132..=MAX_ICC_BYTES).contains(&raw.len())
        || be(raw) as usize != raw.len()
        || &raw[36..40] != b"acsp"
        || !matches!(raw[8], 2 | 4)
    {
        return None;
    }
    let n = be(&raw[128..]) as usize;
    if n > (raw.len() - 132) / 12 {
        return None;
    }
    let start = 132 + 12 * n;
    let mut tags = vec![];
    for entry in raw[132..start].as_chunks::<12>().0 {
        let key = &entry[..4];
        let pos = be(&entry[4..]) as usize;
        let len = be(&entry[8..]) as usize;
        if pos < start || !pos.is_multiple_of(4) || len < 8 {
            return None;
        }
        let value = raw.get(pos..pos.checked_add(len)?)?;
        let valid = match key {
            b"rXYZ" | b"gXYZ" | b"bXYZ" | b"wtpt" | b"bkpt" => &value[..4] == b"XYZ " && len >= 20,
            b"rTRC" | b"gTRC" | b"bTRC" | b"kTRC" => {
                matches!(&value[..4], b"curv" | b"para") && len >= 12
            }
            b"chad" => &value[..4] == b"sf32" && len >= 44,
            b"A2B0" | b"A2B1" | b"A2B2" | b"B2A0" | b"B2A1" | b"B2A2" => {
                matches!(&value[..4], b"mft1" | b"mft2" | b"mAB " | b"mBA ") && len >= 32
            }
            _ => continue,
        };
        if !valid || tags.iter().any(|(k, _)| *k == key) {
            return None;
        }
        tags.push((key, value));
    }
    if tags.is_empty() {
        return None;
    }
    let desc = label(raw[8] == 4, true);
    let cprt = label(raw[8] == 4, false);
    tags.push((b"desc", &desc));
    tags.push((b"cprt", &cprt));
    let mut out = vec![0; 132 + tags.len() * 12];
    for range in [8..24, 36..40, 64..80] {
        out[range.clone()].copy_from_slice(&raw[range])
    }
    out[128..132].copy_from_slice(&(tags.len() as u32).to_be_bytes());
    for (i, (key, value)) in tags.into_iter().enumerate() {
        let pos = out.len();
        let end = (pos + value.len()).next_multiple_of(4);
        if end > MAX_ICC_BYTES {
            return None;
        }
        let entry = &mut out[132 + 12 * i..];
        entry[..4].copy_from_slice(key);
        entry[4..8].copy_from_slice(&(pos as u32).to_be_bytes());
        entry[8..12].copy_from_slice(&(value.len() as u32).to_be_bytes());
        out.extend(value);
        out.resize(end, 0);
    }
    let size = out.len() as u32;
    out[..4].copy_from_slice(&size.to_be_bytes());
    Some(out)
}
#[cfg(test)]
mod tests {
    use super::*;
    const PNG: &[u8] = include_bytes!("../../test/fixtures/embeds/intake/corners.png");
    const JPEG: &[u8] = include_bytes!("../../test/fixtures/embeds/intake/corners.jpg");
    const DEVICE: &[u8] = include_bytes!("../../test/fixtures/embeds/intake/device.png");
    const P3: &[u8] = include_bytes!("../../test/fixtures/embeds/intake/p3.icc");

    fn read(data: &[u8]) -> Result<IntakeResult, SkipReason> {
        parse(data, None, String::new(), None)
    }

    fn resized(w: u32, h: u32) -> Vec<u8> {
        let mut out = PNG[..8].to_vec();
        let mut header = PNG[16..29].to_vec();
        header[..4].copy_from_slice(&w.to_be_bytes());
        header[4..8].copy_from_slice(&h.to_be_bytes());
        chunk(&mut out, b"IHDR", &header);
        out.extend(&PNG[33..]);
        out
    }

    #[test]
    fn content_and_inclusive_limits() {
        for data in [
            b"text.png".as_slice(),
            b"GIF89a",
            b"RIFF0000WEBP",
            b"0000ftypheic",
            b"<svg/>",
        ] {
            assert_eq!(read(data).err(), Some(NotImage));
        }
        assert!(read(&resized(10000, 10000)).unwrap().needs_decode.is_some());
        for (w, h) in [(100000001, 1), (100000, 100000)] {
            assert_eq!(read(&resized(w, h)).err(), Some(TooLarge));
        }
        let mut large = PNG[..33].to_vec();
        chunk(
            &mut large,
            b"tEXt",
            &vec![0; MAX_INPUT_BYTES - PNG.len() - 12],
        );
        large.extend(&PNG[33..]);
        assert!(read(&large).unwrap().item.is_some());
        large.push(0);
        assert_eq!(read(&large).err(), Some(TooLarge));
    }

    #[test]
    fn damaged_containers() {
        for data in [PNG, JPEG] {
            assert_eq!(read(&data[..data.len() - 1]).err(), Some(Damaged));
        }
        for data in [resized(0, 2), resized(2, 0)] {
            assert_eq!(read(&data).err(), Some(Damaged));
        }
        for i in [33, 42, PNG.len() - 1] {
            let mut bytes = PNG.to_vec();
            bytes[i] ^= 128;
            assert_eq!(read(&bytes).err(), Some(Damaged));
        }
        let mut jpeg = JPEG.to_vec();
        jpeg[JPEG.len() - 4] = 255;
        assert_eq!(read(&jpeg).err(), Some(Damaged));
    }

    fn private_data_absent(bytes: &[u8]) {
        for marker in [b"CNVL".as_slice(), b"\0C\0N\0V\0L"] {
            assert!(!bytes.windows(marker.len()).any(|w| w == marker));
        }
    }

    #[test]
    fn profile_roundtrip_and_caps() {
        let compressed = read(DEVICE).unwrap().needs_icc.unwrap();
        assert_eq!(compressed[..1], [120]);
        let clean = parse(DEVICE, Some(P3), String::new(), None)
            .unwrap()
            .item
            .unwrap()
            .bytes;
        private_data_absent(&clean);
        assert_eq!(&clean[41..54], b"ICC Profile\0\0");
        let stored = &clean[54..41 + be(&clean[33..]) as usize];
        let mut raw = vec![];
        let mut rest = &stored[2..];
        loop {
            let n = u16::from_le_bytes([rest[1], rest[2]]);
            assert_eq!(!n, u16::from_le_bytes([rest[3], rest[4]]));
            raw.extend_from_slice(&rest[5..5 + n as usize]);
            let last = rest[0];
            rest = &rest[5 + n as usize..];
            if last == 1 {
                break;
            }
        }
        assert_eq!(be(rest), adler(&raw));
        assert_eq!(raw, sanitize(P3).unwrap());
        private_data_absent(&raw);
        for range in [4..8, 24..36, 40..44, 48..64, 80..100] {
            assert!(raw[range].iter().all(|v| *v == 0));
        }
        for entry in P3[132..].as_chunks::<12>().0.iter().take(be(&P3[128..]) as usize) {
            if matches!(
                &entry[..4],
                b"rXYZ" | b"gXYZ" | b"bXYZ" | b"rTRC" | b"gTRC" | b"bTRC" | b"wtpt"
            ) {
                let start = be(&entry[4..]) as usize;
                let len = be(&entry[8..]) as usize;
                assert!(raw.windows(len).any(|w| w == &P3[start..start + len]));
            }
        }
        for size in [MAX_ICC_BYTES, MAX_ICC_BYTES + 1] {
            let mut p = P3.to_vec();
            p.resize(size, 0);
            p[..4].copy_from_slice(&(size as u32).to_be_bytes());
            let result = parse(DEVICE, Some(&p), String::new(), None)
                .unwrap()
                .item
                .unwrap();
            assert_eq!(
                result.bytes.windows(4).any(|w| w == b"iCCP"),
                size == MAX_ICC_BYTES
            );
        }
    }

    #[test]
    fn jpeg_metadata_and_rotation() {
        let source = include_bytes!("../../test/fixtures/embeds/intake/p3-profile.jpg");
        let mut data = source[..2].to_vec();
        segment(&mut data, 0xe1, b"Exif\0\0CNVL-TEST-GPS");
        segment(
            &mut data,
            0xe1,
            b"http://ns.adobe.com/xap/1.0/\0CNVL-TEST-MAKE",
        );
        for marker in [0xed, 0xfe, 0xe2, 0xe5, 0xef, 0xf1] {
            segment(&mut data, marker, b"CNVL-TEST-GPS");
        }
        data.extend(&source[2..]);
        let result = read(&data).unwrap().item.unwrap();
        private_data_absent(&result.bytes);
        assert!(result.bytes.windows(4).any(|w| w == b"rXYZ"));
        let mut rotated = JPEG[..2].to_vec();
        segment(
            &mut rotated,
            0xe1,
            b"Exif\0\0II*\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0",
        );
        rotated.extend(&JPEG[2..]);
        let decode = read(&rotated).unwrap().needs_decode.unwrap();
        assert_eq!(decode.orientation, 6);
        assert_eq!(decode.bytes, JPEG);
    }

    #[test]
    fn budget_counts_only_new_bytes_and_finish_checks_pixels() {
        let mut budget = AddBudget {
            embeds_left: 1,
            bytes_left: 0,
            hashes: vec![],
        };
        let result = read(PNG).unwrap();
        assert_eq!(
            parse(PNG, None, String::new(), Some(&budget)).err(),
            Some(ByteLimit)
        );
        budget.hashes.push(result.sha256);
        assert_eq!(
            parse(PNG, None, String::new(), Some(&budget)).unwrap().cost,
            0
        );
        budget.embeds_left = 0;
        assert_eq!(
            parse(PNG, None, String::new(), Some(&budget)).err(),
            Some(EmbedLimit)
        );
        budget.embeds_left = 1;
        budget.bytes_left = 1024 * 1024;
        assert_eq!(
            finish(vec![0; 3], 1, 1, true, String::new(), &budget).err(),
            Some(Damaged)
        );
        let encoded = finish(vec![255; 4], 1, 1, true, "photo".into(), &budget)
            .unwrap()
            .item
            .unwrap();
        assert_eq!(encoded.name, "photo");
        assert_eq!(
            read(&encoded.bytes).unwrap().item.unwrap().mime,
            ImageMime::Jpeg
        );
        let png = finish(DEVICE.to_vec(), 64, 48, false, String::new(), &budget)
            .unwrap()
            .item
            .unwrap();
        assert_eq!(png.bytes.as_ref(), PNG);
    }

    #[test]
    fn path_preserves_basename_and_checks_content() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../test/fixtures/embeds/intake/corners.png"
        );
        let budget = AddBudget {
            embeds_left: 1,
            bytes_left: 1024 * 1024,
            hashes: vec![],
        };
        let item = file(path, &budget, None).unwrap().item.unwrap();
        assert_eq!(item.name, "corners.png");
        assert_eq!(item.bytes.as_ref(), PNG);
        assert_eq!(
            file(&format!("{path}.missing"), &budget, None).err(),
            Some(Unreadable)
        );
    }

    #[test]
    fn png_text_and_exif_are_removed_before_decode() {
        let mut data = PNG[..33].to_vec();
        for kind in [b"tEXt", b"iTXt", b"zTXt"] {
            chunk(&mut data, kind, b"Make\0CNVL-TEST-MAKE");
        }
        chunk(
            &mut data,
            b"eXIf",
            b"MM\0*\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x08\0\0CNVL-TEST-GPS",
        );
        data.extend(&PNG[33..]);
        let decode = read(&data).unwrap().needs_decode.unwrap();
        assert_eq!(decode.orientation, 8);
        assert_eq!(decode.bytes, PNG);
    }

    #[test]
    fn malformed_icc_drops_and_lut_survives() {
        let broken = include_bytes!("../../test/fixtures/embeds/intake/broken-profile.jpg");
        assert_eq!(read(broken).unwrap().item.unwrap().bytes.as_ref(), JPEG);
        let cmyk = include_bytes!("../../test/fixtures/embeds/intake/cmyk-profile.jpg");
        let result = read(cmyk).unwrap().item.unwrap();
        private_data_absent(&result.bytes);
        let lut = cmyk.windows(4).position(|w| w == b"mft1").unwrap();
        let size = 48 + 256 * 7 + 16 * 3;
        assert!(result
            .bytes
            .windows(size)
            .any(|w| w == &cmyk[lut..lut + size]));
        let plain = include_bytes!("../../test/fixtures/embeds/intake/cmyk.jpg");
        assert!(result.bytes.ends_with(&plain[2..]));
        let mut raw = P3.to_vec();
        raw[136..140].fill(255);
        assert!(sanitize(&raw).is_none());
        raw = P3.to_vec();
        raw[8] = 4;
        assert_eq!(
            sanitize(&raw)
                .unwrap()
                .windows(4)
                .filter(|w| *w == b"mluc")
                .count(),
            2
        );
    }

    #[test]
    fn animation_uses_first_frame() {
        for (poster, x) in [(false, 0u32), (true, 0), (true, 2)] {
            let mut bytes = PNG[..33].to_vec();
            chunk(&mut bytes, b"acTL", &[0, 0, 0, 1, 0, 0, 0, 0]);
            let mut frame = [0; 26];
            frame[4..8].copy_from_slice(&(64 - x).to_be_bytes());
            frame[8..12].copy_from_slice(&48u32.to_be_bytes());
            frame[12..16].copy_from_slice(&x.to_be_bytes());
            let rgb = |color: [u8; 3], w: usize| {
                stored_zlib(&[&[0][..], &color.repeat(w)].concat().repeat(48))
            };
            let blue = rgb([0, 0, 255], (64 - x) as usize);
            if poster {
                chunk(&mut bytes, b"IDAT", &rgb([255, 0, 0], 64));
            }
            chunk(&mut bytes, b"fcTL", &frame);
            if poster {
                chunk(
                    &mut bytes,
                    b"fdAT",
                    &[&1u32.to_be_bytes()[..], &blue].concat(),
                );
            } else {
                chunk(&mut bytes, b"IDAT", &blue);
            }
            chunk(&mut bytes, b"IEND", &[]);
            let result = read(&bytes).unwrap();
            let image = if x > 0 {
                let decode = result.needs_decode.unwrap();
                assert_eq!((decode.offset_x, decode.width), (2, 64));
                decode.bytes
            } else {
                result.item.unwrap().bytes.to_vec()
            };
            assert_eq!(&image[41..41 + blue.len()], blue);
            if poster {
                let pos = bytes.windows(4).position(|w| w == b"fdAT").unwrap();
                bytes[pos + 7] ^= 1;
                let end = pos + 4 + be(&bytes[pos - 4..]) as usize;
                let sum = crc(&bytes[pos..end]);
                bytes[end..end + 4].copy_from_slice(&sum.to_be_bytes());
                assert_eq!(read(&bytes).err(), Some(Damaged));
            }
        }
    }
}
