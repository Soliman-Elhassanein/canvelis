//! Reading images from disk and handing decoded pixels, with `canvas_export`'s JPEG encoder, to
//! `canvas_editor::images::intake`, which checks the bytes.

use std::io::Read;

use canvas_editor::images::intake::{parse, probe, AddBudget, Outcome, SkipReason::*};
use canvas_model::embed::MAX_INPUT_BYTES;

pub(crate) fn file(path: &str, budget: &AddBudget, icc: Option<&[u8]>) -> Outcome {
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

pub(crate) fn finish(rgba: Vec<u8>, width: u32, height: u32, jpeg: bool, name: String, budget: &AddBudget) -> Outcome {
    canvas_editor::images::intake::finish(rgba, width, height, jpeg, name, budget, canvas_export::encode_jpeg)
}

#[cfg(test)]
mod tests {
    use super::*;
    use canvas_model::asset::ImageMime;
    const PNG: &[u8] = include_bytes!("../../test/fixtures/embeds/intake/corners.png");
    const DEVICE: &[u8] = include_bytes!("../../test/fixtures/embeds/intake/device.png");

    fn read(data: &[u8]) -> Outcome {
        parse(data, None, String::new(), None)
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
}
