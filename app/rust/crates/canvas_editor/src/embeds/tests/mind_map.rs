use std::sync::Arc;

use canvas_model::mind_map::{BranchSide, MapContent, MapEdit, MindMap};

use super::{image_item, pages_session, session, Session, H, W};

fn saved() -> MindMap {
    let mut map = MindMap { fitted: false, ..MindMap::default() };
    let root = Arc::make_mut(&mut map.topics[0]);
    root.centered = false;
    root.size = [200., 120.];
    map
}

fn root(s: &Session, id: u32) -> [f64; 2] {
    let (page, index) = s.find_embed(id).unwrap();
    let pid = page.unwrap();
    let embed = &s.scene_by_id(pid).unwrap().embeds[index];
    let [x, y, width, _] = embed.pinned_rect(&s.page_camera_for_id(pid).unwrap(), s.view.viewport).unwrap();
    let [l, t, w, _] = s.mind_map(id).unwrap().geometry().unwrap().bounds;
    [x - l * width / w, y - t * width / w]
}

fn insert() -> MapEdit {
    MapEdit::Insert { parent: 1, index: 0, side: BranchSide::Left }
}

fn photo(asset_id: u32) -> MapEdit {
    MapEdit::Add { topic: 1, content: MapContent::Photo { asset_id, rect: [12., 52., 64., 48.] } }
}

#[test]
fn edits_preserve_root_page_and_order_and_undo_as_one() {
    for mut s in [session(), pages_session()] {
        let id = s.add_mind_map("", saved()).unwrap();
        assert!(!s.float_embed(id));
        let (page, index) = s.find_embed(id).unwrap();
        let original = s.embed_list_mut(page)[index].clone();
        let before = s.mind_map(id).unwrap().clone();
        let [x, y] = root(&s, id);
        assert!((x + 100. - W / 2.).abs() < 0.01 && (y + 60. - H / 2.).abs() < 0.01);
        s.zoom_at(x, y, 2.5);
        let start = root(&s, id);
        let edits = vec![insert(), MapEdit::Heading { id: 2, text: "Valves".into() },
            MapEdit::Place { id: 2, manual: Some([-470., -290.]) }];
        assert_eq!(s.edit_mind_map(id, &before, edits, &[]), Some(2));
        let after = s.embed_list_mut(page)[index].clone();
        assert_eq!(after.order, original.order);
        for (now, was) in root(&s, id).into_iter().zip(start) {
            assert!((now - was).abs() < 0.001, "now={now} was={was} before={:?} after={:?}", original.place, after.place);
        }
        assert_eq!(s.mind_map(id).unwrap().topic(2).unwrap().manual, Some([-470., -290.]));
        assert_eq!(s.edit_mind_map(id, &before, vec![insert()], &[]), None);
        s.undo();
        assert_eq!(s.embed_list_mut(page)[index], original);
        s.redo();
        assert_eq!(s.embed_list_mut(page)[index], after);
    }
}

#[test]
fn rejection_does_not_import_other_assets_consume_ids_or_discard_redo() {
    let mut s = session();
    let id = s.add_mind_map("", saved()).unwrap();
    let map = s.mind_map(id).unwrap().clone();
    let item = image_item();
    let other = s.register_asset_internal(&item, false).unwrap();
    assert_eq!(s.edit_mind_map(id, &map, vec![photo(other)], &[]), None);
    assert_eq!(s.edit_mind_map(id, &map, vec![insert()], &[]), Some(2));
    s.undo();
    let next = s.next_asset_id;
    let mut fresh = item.clone();
    Arc::make_mut(&mut fresh.bytes)[30] ^= 1;
    fresh.sha256 = canvas_model::asset::sha256(&fresh.bytes);
    let bad = MapEdit::Delete(1);
    assert_eq!(s.edit_mind_map(id, &map, vec![photo(0), bad], &[fresh.clone()]), None);
    assert_eq!(s.edit_mind_map(id, &map, vec![photo(0), photo(0)], &[fresh.clone()]), None);
    assert_eq!(s.edit_mind_map(id, &map, vec![insert()], &[fresh.clone()]), None);
    fresh.sha256 = item.sha256;
    assert_eq!(s.edit_mind_map(id, &map, vec![photo(0)], &[fresh]), None);
    assert_eq!(s.edit_mind_map(id, &map, vec![MapEdit::Heading { id: 1, text: String::new() }], &[]), None);
    assert_eq!(s.next_asset_id, next);
    assert_eq!(s.document.assets.len(), 1);
    assert!(Arc::ptr_eq(s.mind_map(id).unwrap(), &map));
    s.redo();
    assert!(s.mind_map(id).unwrap().topic(2).is_some());
}

#[test]
fn clipboard_remaps_only_photos_and_keeps_history_and_page_assets() {
    let mut s = pages_session();
    let id = s.add_mind_map("", saved()).unwrap();
    let map = s.mind_map(id).unwrap().clone();
    let edits = vec![MapEdit::Heading { id: 1, text: "asset:1".into() }, photo(0), photo(0)];
    assert_eq!(s.edit_mind_map(id, &map, edits, &[image_item(), image_item()]), Some(1));
    assert_eq!(s.snapshot().assets.len(), 1);
    s.undo();
    assert!(s.snapshot().assets.is_empty());
    s.redo();
    s.select_embeds(&[id]);
    assert!(s.copy_selection());
    assert!(s.duplicate_page(0));
    let duplicate = s.list_embeds().into_iter().find(|e| e.id != id).unwrap().id;
    assert_eq!(s.mind_map(duplicate).unwrap().asset_ids(), vec![1]);
    let mut dest = session();
    dest.clipboard = s.clipboard;
    dest.next_asset_id = 2;
    dest.paste(300., 250.);
    let pasted = dest.list_embeds()[0].id;
    let pasted_map = dest.mind_map(pasted).unwrap();
    assert_eq!(pasted_map.asset_ids(), vec![2]);
    assert_eq!(pasted_map.topic(1).unwrap().heading, "asset:1");
    assert_eq!(dest.snapshot().assets.len(), 1);
    dest.undo();
    assert!(dest.snapshot().assets.is_empty());
    dest.redo();
    assert_eq!(dest.snapshot().assets.len(), 1);
}

#[test]
fn incomplete_or_distorted_map_clip_rejects_the_entire_paste() {
    use crate::{Clip, ClipContent};
    let mut s = session();
    let id = s.add_mind_map("", saved()).unwrap();
    let map = s.mind_map(id).unwrap().clone();
    assert_eq!(s.edit_mind_map(id, &map, vec![photo(0)], &[image_item()]), Some(1));
    s.select_embeds(&[id]);
    assert!(s.copy_selection());
    let mut dest = session();
    dest.clipboard = s.clipboard;
    let Clip::Embed { rect, .. } = &mut dest.clipboard[0] else { panic!() };
    rect[2] *= 2.;
    dest.paste(200., 200.);
    assert!(dest.document.assets.is_empty());
    let Clip::Embed { rect, content: ClipContent::MindMap { images, .. }, .. } = &mut dest.clipboard[0] else { panic!() };
    rect[2] /= 2.;
    images.clear();
    dest.paste(200., 200.);
    assert!(dest.document.assets.is_empty());
    assert!(dest.list_embeds().is_empty());
    assert!(dest.history.undo.is_empty());
}

#[test]
fn hits_respect_topic_gaps_front_ink_and_covering_cards_on_both_spaces() {
    for mut s in [session(), pages_session()] {
        let id = s.add_mind_map("", saved()).unwrap();
        let before = s.mind_map(id).unwrap().clone();
        s.edit_mind_map(id, &before, vec![insert()], &[]).unwrap();
        let [x, y] = root(&s, id);
        assert_eq!(s.mind_map_hit(x + 50., y + 70.), Some((id, 1)));
        assert_eq!(s.mind_map_hit(x - 5., y + 70.), None);
        super::draw_line(&mut s, 11, x + 8., y + 70., x + 100., y + 70.);
        assert_eq!(s.mind_map_hit(x + 50., y + 70.), None);
        s.undo();
        assert_eq!(s.mind_map_hit(x + 50., y + 70.), Some((id, 1)));
        super::add_text_at(&mut s, x + 5., y + 5., "cover");
        assert_eq!(s.mind_map_hit(x + 40., y + 22.), None);
        assert_eq!(s.mind_map_hit(f64::NAN, y), None);
    }
}

#[test]
fn ink_uses_local_pressure_scale_and_partial_erase_keeps_both_pieces_under_the_photo() {
    use canvas_model::stroke::PenKind;
    use crate::Tool;
    let mut s = session();
    let id = s.add_mind_map("", saved()).unwrap();
    s.set_tool(Tool::Draw);
    s.tools.pen_kind = PenKind::Pressure;
    s.set_pen_style(0xff123456, 8.);
    s.set_smoothing(0.);
    let samples = [([5., 60.], Some(0.5), 0), ([195., 60.], Some(1.), 500)];
    assert!(s.mind_map_ink(1, 0., &samples).is_none());
    let draw = s.mind_map_ink(1, 2., &samples).unwrap();
    let empty = s.mind_map(id).unwrap().clone();
    s.edit_mind_map(id, &empty, vec![draw, photo(0)], &[image_item()]).unwrap();
    let before = s.mind_map(id).unwrap().clone();
    let items = &before.topic(1).unwrap().items;
    let MapContent::Ink { style, points } = &items[0].content else { panic!() };
    assert_eq!((style.color, points[0].width, points[1].width), (0xff123456, 2., 4.));
    s.set_tool(Tool::ErasePart);
    assert!(s.mind_map_erase(&before, 1, 2., &[[12., 6.]]).unwrap().is_empty());
    let cuts = s.mind_map_erase(&before, 1, 2., &[[100., 30.], [100., 90.]]).unwrap();
    assert_eq!(s.edit_mind_map(id, &before, cuts, &[]), Some(1));
    let after = s.mind_map(id).unwrap().clone();
    let split = &after.topic(1).unwrap().items;
    assert_eq!(split.len(), 3);
    assert_eq!(split[0].id, items[0].id);
    assert_eq!(split[2], items[1]);
    for item in &split[..2] {
        assert!(matches!(item.content, MapContent::Ink { style: kept, .. } if kept == *style));
    }
    s.undo();
    assert_eq!(s.mind_map(id).unwrap(), &before);
    s.redo();
    assert_eq!(s.mind_map(id).unwrap(), &after);
    s.set_tool(Tool::EraseStroke);
    let erase = s.mind_map_erase(&after, 1, 2., &[[150., 60.]]).unwrap();
    s.edit_mind_map(id, &after, erase, &[]).unwrap();
    assert_eq!(s.mind_map(id).unwrap().topic(1).unwrap().items, [split[0].clone(), items[1].clone()]);
}

#[test]
fn a_dash_gap_survives_and_the_suffix_restarts_at_the_original_phase() {
    use canvas_model::stroke::PenKind;
    use crate::Tool;
    let mut s = session();
    s.set_tool(Tool::Draw);
    s.tools.pen_kind = PenKind::Dashed;
    s.set_pen_style(0xff123456, 8.);
    s.set_smoothing(0.);
    let draw = s.mind_map_ink(1, 1., &[([0., 60.], None, 0), ([195., 60.], None, 500)]).unwrap();
    let mut map = saved();
    map.apply(draw).unwrap();
    s.set_tool(Tool::ErasePart);
    assert!(s.mind_map_erase(&map, 1, 4., &[[36., 60.]]).unwrap().is_empty());
    for edit in s.mind_map_erase(&map, 1, 4., &[[56., 60.]]).unwrap() {
        map.apply(edit).unwrap();
    }
    let items = &map.topic(1).unwrap().items;
    assert_eq!(items.len(), 2);
    let MapContent::Ink { points, style } = &items[1].content else { panic!() };
    let phase = style.dash.unwrap().phase;
    assert!(phase > 0. && (phase - f64::from(points[0].x / 8.).rem_euclid(6.)).abs() < 0.001);
}

#[test]
fn selecting_empty_space_between_distant_topics_leaves_the_map_alone() {
    use crate::{SelectMode, Tool};
    let mut s = session();
    let id = s.add_mind_map("", saved()).unwrap();
    let map = s.mind_map(id).unwrap().clone();
    s.edit_mind_map(id, &map, vec![insert(), MapEdit::Place { id: 2, manual: Some([-760., 0.]) }], &[]).unwrap();
    s.zoom_at(W / 2., H / 2., 0.5);
    let [x, y] = root(&s, id);
    s.set_tool(Tool::Select);
    s.set_select_mode(SelectMode::Rectangle);
    s.pointer_down(1, x - 275., y - 1., None, 0);
    s.pointer_move(1, x - 1., y + 61., None, 1);
    s.pointer_up(1, 2);
    assert_eq!(s.selection_count(), 0);
}

#[test]
fn select_and_map_edit_share_the_front_page_in_the_gap() {
    use canvas_model::coords::CanvasPos;
    use canvas_model::document::Space;
    use canvas_model::embed::EmbedContent;

    let mut s = pages_session();
    let Space::Pages { pages, .. } = &s.document.space else { unreachable!() };
    let rects = crate::session::page_rects_for(pages);
    let ids = [pages[0].id, pages[1].id];
    s.view.camera.pos = CanvasPos::default().shifted([0., (rects[0][3] + rects[1][1]) / 2.]);
    s.view.camera.zoom = 1.;
    s.view.camera.view_level = 0;
    let at = [W / 2., H / 2.];
    assert!(s.hit_page_at(at[0], at[1]).is_none());
    let maps = ids.map(|page| {
        let map = saved();
        let [l, t, w, h] = map.geometry().unwrap().bounds;
        s.insert_pinned(page, "Mind map", "", EmbedContent::MindMap(Arc::new(map)),
            [at[0] + l - 50., at[1] + t - 70., w, h]).unwrap()
    });
    for id in maps.into_iter().rev() {
        assert_eq!(s.mind_map_hit(at[0], at[1]), Some((id, 1)));
        s.start_select(1, at);
        s.finish_select();
        assert_eq!(s.selected_embed_rects()[0].0, id);
        s.delete_selection();
    }
}

#[test]
fn populated_map_undo_and_redo_include_all_topics() {
    let mut map = saved();
    let child = map.apply(insert()).unwrap();
    map.apply(MapEdit::Heading { id: child, text: "Leaves".into() }).unwrap();
    for mut s in [session(), pages_session()] {
        let id = s.add_mind_map("Plants", map.clone()).unwrap();
        assert_eq!(s.mind_map(id).unwrap().as_ref(), &map);
        s.undo();
        assert!(s.mind_map(id).is_none());
        s.redo();
        assert_eq!(s.mind_map(id).unwrap().as_ref(), &map);
    }
}

#[test]
fn a_clicked_map_centres_its_root_there_and_stays_on_the_visible_page() {
    for (mut s, paged) in [(session(), false), (pages_session(), true)] {
        let at = [W / 2. + 40., H / 2. - 30.];
        let id = s.add_mind_map_at("", MindMap::default(), Some(at)).unwrap();
        let [x, y] = root(&s, id);
        assert!((x + 99. - at[0]).abs() < 0.01 && (y + 37. - at[1]).abs() < 0.01);
        s.undo();
        assert!(s.mind_map(id).is_none());
        assert!(s.add_mind_map_at("", MindMap::default(), Some([f64::NAN, 0.])).is_none());
        let id = s.add_mind_map_at("", MindMap::default(), Some([-500., H / 2.])).unwrap();
        assert_eq!(root(&s, id)[0] + 99. > -1., paged);
    }
}
