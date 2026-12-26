use std::sync::Arc;

use sha2::{Digest, Sha256};

use crate::embed::MAX_EMBED_BYTES;

pub const MAX_IMAGE_ASSETS: usize = 64;
pub const MAX_IMAGE_ASSET_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_TOTAL_ASSET_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_IMAGE_DIM_PX: u32 = 4096;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageMime {
    Png,
    Jpeg,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ImageAsset {
    pub id: u32,
    pub mime: ImageMime,
    pub width_px: u32,
    pub height_px: u32,
    pub bytes: Arc<[u8]>,
    pub sha256: [u8; 32],
    pub see_through: bool,
}

pub fn sha256(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

pub fn match_asset<'a>(
    assets: &'a [ImageAsset],
    bytes: &[u8],
) -> ([u8; 32], Option<&'a ImageAsset>) {
    let sha256 = Sha256::digest(bytes).into();
    (sha256, assets.iter().find(|asset| asset.sha256 == sha256))
}

pub fn validate_image_params(
    bytes: &[u8],
    width_px: u32,
    height_px: u32,
    mime: ImageMime,
) -> Result<(), String> {
    if bytes.is_empty() || bytes.len() > MAX_EMBED_BYTES {
        return Err(format!("Images must be at most {} MiB", MAX_EMBED_BYTES / (1024 * 1024)));
    }
    if width_px == 0 || height_px == 0 || width_px > MAX_IMAGE_DIM_PX || height_px > MAX_IMAGE_DIM_PX {
        return Err("Image dimensions are out of range".to_string());
    }
    let valid_magic = match mime {
        ImageMime::Png => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
        ImageMime::Jpeg => bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF,
    };
    if !valid_magic {
        return Err("Choose a valid PNG or JPEG image".to_string());
    }
    Ok(())
}

pub fn may_be_see_through(mime: ImageMime, bytes: &[u8]) -> bool {
    mime == ImageMime::Png && png_may_have_alpha(bytes)
}

pub fn png_may_have_alpha(bytes: &[u8]) -> bool {
    if bytes.len() < 33 || !bytes.starts_with(b"\x89PNG\r\n\x1a\n") || &bytes[8..16] != b"\0\0\0\x0dIHDR" {
        return false;
    }
    match bytes[25] {
        4 | 6 => true,
        0 | 2 | 3 => {
            let mut offset = 33_usize;
            while offset + 12 <= bytes.len() {
                let len = u32::from_be_bytes([
                    bytes[offset],
                    bytes[offset + 1],
                    bytes[offset + 2],
                    bytes[offset + 3],
                ]) as usize;
                let kind = &bytes[offset + 4..offset + 8];
                let Some(next) = offset.checked_add(12).and_then(|n| n.checked_add(len)) else {
                    return false;
                };
                if next > bytes.len() {
                    return false;
                }
                if kind == b"tRNS" {
                    return true;
                }
                if kind == b"IDAT" || kind == b"IEND" {
                    return false;
                }
                offset = next;
            }
            false
        }
        _ => false,
    }
}

#[test]
fn picture_header_tells_whether_it_may_be_see_through() {
    let rgb = include_bytes!("../../../../test/fixtures/embeds/clean/opaque.png");
    let rgba = include_bytes!("../../../../test/fixtures/embeds/clean/transparent.png");
    let jpeg = include_bytes!("../../../../test/fixtures/embeds/clean/baseline.jpg");
    assert!(!png_may_have_alpha(jpeg));
    assert!(!png_may_have_alpha(rgb));
    assert!(png_may_have_alpha(rgba));
    let mut gray_alpha = *rgba;
    gray_alpha[25] = 4;
    assert!(png_may_have_alpha(&gray_alpha));
    let mut keyed = rgb.to_vec();
    keyed.splice(33..33, *b"\0\0\0\x06tRNS\0\0\0\0\0\0\0\0\0\0");
    assert!(png_may_have_alpha(&keyed));
    assert!(!png_may_have_alpha(&keyed[..38]));
    keyed[8..12].fill(255);
    assert!(!png_may_have_alpha(&keyed));
}
