use canvelis_core::api::*;

const MIB: usize = 1 << 20;
const PNG: &[u8] = include_bytes!("../../test/fixtures/embeds/clean/opaque.png");

fn picture(leading: usize, extra: usize) -> Vec<u8> {
    let empty_idat = b"\0\0\0\0IDAT\x35\xaf\x06\x1e";
    let chunks = (MIB - PNG.len()) / empty_idat.len() + extra;
    let mut bytes = PNG[..33].to_vec();
    bytes.extend(empty_idat.repeat(leading));
    bytes.extend(&PNG[33..PNG.len() - 12]);
    bytes.extend(empty_idat.repeat(chunks - leading));
    bytes.extend(&PNG[PNG.len() - 12..]);
    bytes
}

fn stage(bytes: Vec<u8>) -> IntakeItem {
    intake_bytes(bytes, page_image_budget(), None).unwrap().item.unwrap()
}

fn revision() -> u64 {
    frame(1200., 800., 0, None, None).assistant_revision.unwrap()
}

fn photo(id: u32, item: Option<u32>, bytes: Vec<u8>) -> Option<u32> {
    let image = stage(bytes);
    let turn = begin_mind_map_edit(id, revision()).unwrap();
    let edit = MapEditIn {
        kind: if item.is_some() { MapEditKind::Replace } else { MapEditKind::Add },
        topic: Some(1), item, text: None, parent: None, index: None, side: None, at: None,
        size: None, collapsed: None, layout: None,
        content: Some(MapContentData {
            photo: Some(MapPhotoData { asset_id: 0, rect: (12., 12., 64., 48.) }), text: None, ink: None,
        }),
    };
    edit_mind_map(&turn, vec![edit], vec![image])
}

#[test]
fn replacements_stage_before_final_byte_and_reference_checks() {
    new_canvas();
    let map = add_mind_map(revision(), "Map".into(), None, None).unwrap();
    assert_eq!(photo(map, None, picture(0, 0)), Some(1));
    let rect = || vec![100., 80., 400., 300.];
    let visual = add_visual("Plot".into(), "graph".into(), rect()).unwrap();
    assert!(set_visual_picture(visual, picture(1, 0)));
    let url = || "https://a.example".to_string();
    let web = add_web("Site".into(), url(), rect()).unwrap();
    assert!(pin_web(web, rect(), None, picture(2, 0)));
    let mut ids = register_page_images(vec![stage(picture(3, 0))]);
    for tag in 0..24 {
        let mut bytes = PNG.to_vec();
        bytes.resize(if tag == 0 { 4 * MIB - MIB / 4 } else { 4 * MIB }, tag);
        ids.push(register_image_asset(bytes, 64, 48, false).unwrap());
    }
    let page = add_typed_page("Notes".into(), "A".into(), ids.clone(), None, None, rect()).unwrap();
    let free = || add_budget(&begin_add_images(None)).bytes_left as usize;
    assert_eq!(free(), MIB / 4);
    assert_eq!(intake_bytes(picture(4, 0), add_budget(&begin_add_images(None)), None).err(), Some(SkipReason::ByteLimit));
    assert!(set_visual_picture(visual, picture(4, 0)));
    assert!(renew_web(web, url(), picture(5, 0)));
    assert_eq!(free(), MIB / 4);

    for _ in 0..embeds_left() {
        add_typed_page("Empty".into(), String::new(), vec![], None, None, rect()).unwrap();
    }
    assert_eq!(embeds_left(), 0);
    ids[0] = register_page_images(vec![stage(picture(6, 0))])[0];
    assert_eq!(change_typed_page(page, "B".into(), ids.clone(), 400., 300.), Some(true));
    let item = mind_map(map, revision()).unwrap().topics[0].items[0].id;
    assert_eq!(photo(map, Some(item), picture(7, 0)), Some(1));
    assert_eq!(free(), MIB / 4);

    let mut shared = ids.clone();
    shared.extend(register_page_images(vec![stage(picture(4, 0))]));
    assert_eq!(change_typed_page(page, "Shared".into(), shared, 400., 300.), Some(true));
    assert!(!set_visual_picture(visual, picture(9, 0)));
    undo();
    assert_eq!(typed_page_images(page), Some(ids.clone()));

    let mut invalid = PNG.to_vec();
    invalid[16..20].copy_from_slice(&u32::MAX.to_be_bytes());
    assert_eq!(intake_bytes(invalid, page_image_budget(), None).err(), Some(SkipReason::TooLarge));
    let large = || picture(8, 30_000);
    let before = revision();
    assert!(!set_visual_picture(visual, large()));
    assert!(!renew_web(web, url(), large()));
    assert_eq!(photo(map, Some(item), large()), None);
    let mut oversized = ids.clone();
    oversized[0] = register_page_images(vec![stage(large())])[0];
    assert_eq!(change_typed_page(page, "C".into(), oversized, 400., 300.), None);
    assert_eq!(typed_page_images(page), Some(ids));
    assert_eq!(revision(), before);
    assert_eq!(free(), MIB / 4);
}
