use std::collections::HashSet;
use std::sync::Arc;

use canvas_editor::Session;
use canvas_model::mind_map::{BranchSide, MapEdit, MindMap};

const MAX_BYTES: usize = 12 * 1024;

pub(crate) fn target(session: &mut Session, id: u32, revision: u64) -> Option<Arc<MindMap>> {
    if id == 0 && revision == 0 {
        return Some(Arc::new(MindMap::default()));
    }
    if session.source_revision(id)? != revision { return None; }
    session.mind_map(id).cloned()
}

type BranchHeading<'a> = (u32, Option<u32>, &'a str, bool);

fn scope(map: &MindMap, root: u32) -> Option<Vec<BranchHeading<'_>>> {
    let mut ancestor = root;
    while ancestor != map.root {
        ancestor = map.parent(ancestor)?;
        if map.topic(ancestor)?.collapsed { return None; }
    }
    let mut stack = vec![(root, None)];
    let mut topics = Vec::new();
    while let Some((id, parent)) = stack.pop() {
        if topics.len() >= 64 { return None; }
        let topic = map.topic(id)?;
        topics.push((id, parent, topic.heading.as_str(), topic.collapsed));
        if !topic.collapsed {
            stack.extend(topic.children.iter().rev().map(|child| (*child, Some(id))));
        }
    }
    Some(topics)
}

pub(crate) fn headings(map: &MindMap, root: u32) -> Option<String> {
    let text = serde_json::to_string(&scope(map, root)?).ok()?;
    (text.len() <= MAX_BYTES).then_some(text)
}

pub(crate) struct Proposal {
    pub map: MindMap,
    pub edits: Vec<MapEdit>,
    pub preview: String,
}

pub(crate) fn prepare(original: &MindMap, root: u32, input: &str) -> Option<Proposal> {
    if input.len() > MAX_BYTES { return None; }
    let changes: Vec<(String, i64, String)> = serde_json::from_str(input).ok()?;
    if !(1..=32).contains(&changes.len()) { return None; }
    let ids: HashSet<_> = if root == 0 {
        HashSet::new()
    } else {
        scope(original, root)?.into_iter().map(|row| row.0).collect()
    };
    let single = changes.len() == 1;
    let mut map = original.clone();
    let mut created = Vec::<Option<u32>>::new();
    let mut renamed = HashSet::new();
    let mut edits = Vec::new();
    let mut lines = Vec::new();
    for (index, (action, target, text)) in changes.into_iter().enumerate() {
        if text.trim().is_empty() || text.len() > 256 || text.chars().any(|c| c.is_control() ||
            matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')) { return None; }
        let id = if root == 0 && index == 0 {
            if action != "root" || target != 0 { return None; }
            lines.push(format!("New map · {text}"));
            map.root
        } else {
            let key = if target < 0 {
                created.get(usize::try_from(target.checked_neg()?).ok()? - 1).copied()??
            } else {
                let key = u32::try_from(target).ok()?;
                if !ids.contains(&key) { return None; }
                key
            };
            let topic = map.topic(key)?;
            match action.as_str() {
                "delete" if single && target > 0 && key != root && key != original.root => {
                    if topic.collapsed || !topic.children.is_empty() || !topic.items.is_empty() ||
                        topic.heading != text || text.trim() != text {
                        return None;
                    }
                    let name = text.to_lowercase();
                    if ids.iter().any(|&other| other != key &&
                        original.topic(other).is_some_and(|t| t.heading.trim().to_lowercase() == name)) {
                        return None;
                    }
                    let parent = original.parent(key)?;
                    let parent_heading = &original.topic(parent)?.heading;
                    lines.push(format!(
                        "Remove topic #{key} {text:?} and its connection to #{parent} {parent_heading:?}. No children, notes, pictures or ink will be removed."
                    ));
                    let edit = MapEdit::Delete(key);
                    map.apply(edit.clone()).ok()?;
                    edits.push(edit);
                    continue;
                }
                "rename" if target > 0 && renamed.insert(key) && topic.heading != text => {
                    lines.push(format!("Rename #{key} · {:?} → {text}", topic.heading));
                    key
                }
                "add" if !topic.collapsed => {
                    let name = text.trim().to_lowercase();
                    if topic.children.iter().any(|&child|
                        map.topic(child).is_some_and(|sibling| sibling.heading.trim().to_lowercase() == name)) {
                        return None;
                    }
                    let index = topic.children.len();
                    let side = if key == map.root {
                        let count = |side| topic.children.iter()
                            .filter(|&&child| map.topic(child).is_some_and(|topic| topic.side == side)).count();
                        if count(BranchSide::Left) < count(BranchSide::Right) { BranchSide::Left } else { BranchSide::Right }
                    } else {
                        topic.side
                    };
                    lines.push(format!("Add under #{key} {:?} · {text}", topic.heading));
                    let insert = MapEdit::Insert { parent: key, index, side };
                    let child = map.apply(insert.clone()).ok()?;
                    edits.push(insert);
                    child
                }
                _ => return None,
            }
        };
        created.push((action != "rename").then_some(id));
        let edit = MapEdit::Heading { id, text };
        map.apply(edit.clone()).ok()?;
        edits.push(edit);
    }
    let preview = lines.join("\n\n");
    (preview.len() <= 2 * MAX_BYTES).then_some(Proposal { map, edits, preview })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_valid_tree_can_be_created() {
        let blank = MindMap::default();
        let plan = prepare(&blank, 0, r#"[["root",0,"Heart"],["add",-1,"Valves"],["add",-2,"Mitral"]]"#).unwrap();
        assert_eq!(plan.map.parent(3), Some(2));
        assert_eq!(blank.topics.len(), 1);
        for invalid in [r#"[]"#, r#"[["add",1,"Heart"]]"#, r#"[["root",0,"Heart"],["add",-2,"Cycle"]]"#,
            r#"[["root",0,"Heart"],["rename",1,"Other"]]"#, r#"[["root",0,"x"],["add",-1," "]]"#] {
            assert!(prepare(&blank, 0, invalid).is_none());
        }
        let many = format!(r#"[["root",0,"Heart"]{}]"#, r#",["add",-1,"Child"]"#.repeat(32));
        assert!(prepare(&blank, 0, &many).is_none());
    }

    #[test]
    fn scoped_edits_leave_siblings_and_manual_positions_alone() {
        let mut map = prepare(&MindMap::default(), 0,
            r#"[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"],["add",-2,"Mitral"]]"#).unwrap().map;
        map.apply(MapEdit::Place { id: 2, manual: Some([460., -100.]) }).unwrap();
        assert!(!headings(&map, 2).unwrap().contains("Muscle"));
        let plan = prepare(&map, 2, r#"[["rename",2,"Flow"],["add",4,"Leaflets"]]"#).unwrap();
        assert_eq!(plan.map.topic(2).unwrap().manual, Some([460., -100.]));
        assert_eq!(map.topic(3), plan.map.topic(3));
        assert_eq!(map.topic(2).unwrap().heading, "Valves");
        assert!(plan.preview.contains("Flow"));
        for invalid in [r#"[["add",2,"OK"],["rename",3,"Outside"]]"#, r#"[["delete",2,"Drop"]]"#,
            r#"[["rename",2,"A"],["rename",2,"B"]]"#, r#"[["add",1,"Ancestor"]]"#] {
            assert!(prepare(&map, 2, invalid).is_none());
        }
        map.apply(MapEdit::Collapse { id: 2, collapsed: true }).unwrap();
        assert!(!headings(&map, 2).unwrap().contains("Mitral"));
        assert!(prepare(&map, 2, r#"[["add",2,"Hidden"]]"#).is_none());
    }

    #[test]
    fn removal_only_detaches_one_visible_unambiguous_empty_leaf() {
        let mut map = prepare(&MindMap::default(), 0,
            r#"[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"],["add",-2,"Mitral"]]"#).unwrap().map;
        let input = r#"[["delete",4,"Mitral"]]"#;
        let plan = prepare(&map, 2, input).unwrap();
        assert!(plan.preview.contains("Remove") && plan.preview.contains("Mitral") && plan.preview.contains("Valves"));
        assert!(plan.map.topic(4).is_none());
        assert_eq!(plan.map.topic(3), map.topic(3));
        assert!(map.topic(4).is_some());
        assert!(matches!(plan.edits.as_slice(), [MapEdit::Delete(4)]));
        for invalid in [r#"[["delete",3,"Muscle"]]"#, r#"[["delete",4,"Other"]]"#,
            r#"[["delete",4,"Mitral"],["rename",2,"Flow"]]"#, r#"[["delete",2,"Valves"]]"#] {
            assert!(prepare(&map, 2, invalid).is_none());
        }
        assert!(prepare(&map, 4, input).is_none());
        assert!(prepare(&map, 1, r#"[["delete",2,"Valves"]]"#).is_none());
        assert!(prepare(&map, 1, r#"[["delete",1,"Heart"]]"#).is_none());
        map.apply(MapEdit::Collapse { id: 1, collapsed: true }).unwrap();
        assert!(prepare(&map, 2, input).is_none());
        map.apply(MapEdit::Collapse { id: 1, collapsed: false }).unwrap();
        map.apply(MapEdit::Heading { id: 3, text: "Mitral".into() }).unwrap();
        assert!(prepare(&map, 1, input).is_none());
        map.apply(MapEdit::Add { topic: 4, content: canvas_model::mind_map::MapContent::Text {
            text: "Private".into(), rect: [0., 0., 90., 40.],
        }}).unwrap();
        assert!(prepare(&map, 2, input).is_none());
    }

    #[test]
    fn a_japan_trip_proposal_grows_one_connected_balanced_tree() {
        let input = r#"[["root",0,"Japan trip"],["add",-1,"Places"],["add",-2,"Tokyo"],["add",-2,"Kyoto"],["add",-1,"Food"],["add",-5,"Ramen tour"],["add",-5,"Sushi class"],["add",-1,"Travel"],["add",-8,"Flights"],["add",-8,"Rail pass"],["add",-1,"Activities"],["add",-11,"Mt. Fuji hike"],["add",-11,"Hot springs"]]"#;
        let plan = prepare(&MindMap::default(), 0, input).unwrap();
        let map = &plan.map;
        assert_eq!(map.topic(map.root).unwrap().heading, "Japan trip");
        assert_eq!(map.topic(map.root).unwrap().children, vec![2, 5, 8, 11]);
        let sides = [BranchSide::Right, BranchSide::Left, BranchSide::Right, BranchSide::Left];
        for (index, (id, children)) in [(2u32, vec![3u32, 4]), (5, vec![6, 7]), (8, vec![9, 10]), (11, vec![12, 13])].iter().enumerate() {
            assert_eq!(map.parent(*id), Some(map.root));
            assert_eq!(map.topic(*id).unwrap().side, sides[index]);
            assert_eq!(map.topic(*id).unwrap().children, *children);
            for &child in children {
                assert_eq!(map.parent(child), Some(*id));
                assert_eq!(map.topic(child).unwrap().side, sides[index]);
            }
        }
        for id in 1..=13u32 {
            let mut hop = id;
            for _ in 0..13 {
                if hop == map.root { break; }
                hop = map.parent(hop).expect("connected");
            }
            assert_eq!(hop, map.root);
        }
        assert!(plan.preview.contains("Places") && plan.preview.contains("Hot springs"));
    }

    #[test]
    fn a_new_primary_joins_the_side_with_fewer_primaries() {
        let mut map = MindMap::default();
        map.apply(MapEdit::Heading { id: map.root, text: "Heart".into() }).unwrap();
        for (index, heading) in ["Valves", "Muscle"].iter().enumerate() {
            let id = map.apply(MapEdit::Insert { parent: map.root, index, side: BranchSide::Right }).unwrap();
            map.apply(MapEdit::Heading { id, text: (*heading).into() }).unwrap();
        }
        let plan = prepare(&map, map.root, r#"[["add",1,"Flow"]]"#).unwrap();
        let flow = *plan.map.topic(map.root).unwrap().children.last().unwrap();
        assert_eq!(plan.map.topic(flow).unwrap().side, BranchSide::Left);
    }

    #[test]
    fn duplicate_sibling_headings_are_refused() {
        let blank = MindMap::default();
        for invalid in [r#"[["root",0,"Trip"],["add",-1,"Tokyo"],["add",-1,"Tokyo"]]"#,
            r#"[["root",0,"Trip"],["add",-1,"Tokyo"],["add",-1,"  tokyo "]]"#] {
            assert!(prepare(&blank, 0, invalid).is_none());
        }
        let map = prepare(&MindMap::default(), 0, r#"[["root",0,"Trip"],["add",-1,"Tokyo"],["add",-1,"Kyoto"]]"#)
            .unwrap().map;
        assert!(prepare(&map, map.root, r#"[["add",1,"tokyo"]]"#).is_none());
        assert!(prepare(&map, 2, r#"[["add",2,"Tokyo"]]"#).is_some());
        let plan = prepare(&map, map.root, r#"[["add",1,"Temples"],["add",2,"Temples"]]"#).unwrap();
        let heading = |id: u32| plan.map.topic(id).unwrap().heading.as_str();
        let count = |parent: u32, text: &str| plan.map.topic(parent).unwrap().children.iter()
            .filter(|id| heading(**id) == text).count();
        assert_eq!((count(map.root, "Temples"), count(2, "Temples")), (1, 1));
    }
}
