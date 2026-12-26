use std::sync::Arc;

use canvas_model::embed::{embed_name, valid_size, Embed, EmbedContent, EmbedKind, EmbedPlace, FloatingState};
use canvas_model::order::OrderKey;
use canvas_model::pdf::{PageRange, PdfEmbed, PdfLink, PdfMark, PdfView, MAX_PDF_MARKS};

use crate::embeds::{embed_lists, pinned_part};
use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;

pub struct MarkChange {
    id: u32,
    removed: Vec<(usize, PdfMark)>,
    added: Vec<PdfMark>,
}

impl Session {
    fn pdf_mut(&mut self, id: u32) -> Option<&mut Arc<PdfEmbed>> {
        let (scene, index) = self.find_embed(id)?;
        match &mut self.embed_list_mut(scene)[index].content {
            EmbedContent::Pdf(pdf) => Some(pdf),
            _ => None,
        }
    }

    pub fn change_pdf_marks(&mut self, id: u32, remove: &[u32], add: Vec<PdfMark>) -> bool {
        if !self.embeds_idle() { return false; }
        let Some(pdf) = self.pdf_mut(id) else { return false; };
        let mut removed: Vec<_> = remove.iter()
            .filter_map(|&index| Some((index as usize, pdf.marks.get(index as usize)?.clone())))
            .collect();
        removed.sort_by_key(|(index, _)| *index);
        removed.dedup_by_key(|(index, _)| *index);
        let fits = pdf.marks.len() - removed.len() + add.len() <= MAX_PDF_MARKS;
        if removed.is_empty() && add.is_empty() || !fits || !add.iter().all(|mark| pdf.shows(mark.page) && mark.is_valid()) {
            return false;
        }
        let change = MarkChange { id, removed, added: add };
        self.apply_mark_change(&change, true);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![EmbedChange::Marked(change)] });
        true
    }

    pub(crate) fn apply_mark_change(&mut self, change: &MarkChange, forward: bool) {
        let Some(pdf) = self.pdf_mut(change.id) else { return; };
        let marks = Arc::make_mut(&mut Arc::make_mut(pdf).marks);
        if forward {
            for (index, _) in change.removed.iter().rev() { marks.remove(*index); }
            marks.extend(change.added.iter().cloned());
        } else {
            marks.truncate(marks.len() - change.added.len());
            for (index, mark) in &change.removed { marks.insert(*index, mark.clone()); }
        }
    }

    pub fn relink_pdf(&mut self, id: u32, link: PdfLink) -> bool {
        let Some(pdf) = self.pdf_mut(id) else { return false; };
        let moved = PdfEmbed { link, ..(**pdf).clone() };
        if !moved.is_valid() { return false; }
        *pdf = Arc::new(moved);
        self.publish();
        true
    }

    pub fn keep_pdf_marks_in_canvas(&mut self, id: u32, stay: bool) -> bool {
        let Some(pdf) = self.pdf_mut(id) else { return false; };
        if pdf.marks_stay == stay { return false; }
        Arc::make_mut(pdf).marks_stay = stay;
        self.publish();
        true
    }

    pub fn pdf_embed(&self, id: u32) -> Option<(&PdfEmbed, [f64; 2])> {
        let (_, list) = embed_lists(&self.document.space, &self.document.floating_embeds)
            .find(|(_, list)| list.iter().any(|e| e.id == id))?;
        let embed = list.iter().find(|e| e.id == id)?;
        let EmbedContent::Pdf(pdf) = &embed.content else { return None; };
        let size = match embed.place {
            EmbedPlace::Pinned { size, .. } => size,
            EmbedPlace::Floating { rect, window, .. } => {
                let [_, _, w, h] = pinned_part(rect, Some(window));
                [w, h]
            }
        };
        Some((pdf, size))
    }

    pub fn set_pdf_view(&mut self, id: u32, view: PdfView) -> bool {
        let Some(pdf) = self.pdf_mut(id) else { return false; };
        let moved = PdfEmbed { view, ..(**pdf).clone() };
        if view == pdf.view || !moved.is_valid() { return false; }
        *pdf = Arc::new(moved);
        self.publish();
        true
    }

    pub fn add_pdf(&mut self, name: &str, link: PdfLink, pages: Vec<PageRange>, rect: [f64; 4]) -> Option<u32> {
        let page = pages.first()?.first;
        let pdf = PdfEmbed { link, pages, view: PdfView { page, down: 0.0, across: 0.0, zoom: 1.0 }, marks: Arc::default(), marks_stay: false };
        if !self.embeds_idle() || !self.can_add_embeds([EmbedKind::Pdf]) || !pdf.is_valid()
            || !rect.iter().all(|v| v.is_finite()) || !valid_size([rect[2], rect[3]])
        {
            return None;
        }
        let id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let embed = Embed {
            id, name: embed_name("PDF", name, id), content: EmbedContent::Pdf(Arc::new(pdf)),
            place: EmbedPlace::Floating { rect, window: rect[2], state: FloatingState::Open },
            order: OrderKey::default(), damaged: false,
        };
        let floating = &mut self.document.floating_embeds;
        let added = EmbedChange::Added(None, floating.len(), embed.clone());
        floating.push(embed);
        self.record_action(UndoAction::Edit { strokes: vec![], embeds: vec![added] });
        Some(id)
    }
}

#[cfg(test)]
mod tests {
    use canvas_model::embed::MAX_EMBEDS;
    use canvas_model::pdf::PdfShape;

    use super::*;
    use crate::embeds::WINDOW_HEADER_PX;

    const RECT: [f64; 4] = [10.0, 20.0, 540.0, 500.0];

    fn add(session: &mut Session, pages: &[(u32, u32)]) -> Option<u32> {
        let pages = pages.iter().map(|&(first, count)| PageRange { first, count }).collect();
        session.add_pdf("Physics", PdfLink::Copy { file_name: "Physics 0badcafe.pdf".into() }, pages, RECT)
    }

    #[test]
    fn a_new_pdf_floats_open_at_its_first_chosen_page_in_one_undo_step() {
        let mut session = Session::default();
        let id = add(&mut session, &[(61, 38), (120, 2)]).unwrap();
        let embed = session.document.floating_embeds[0].clone();
        assert_eq!((embed.id, embed.name.as_str()), (id, "Physics"));
        assert_eq!(embed.place, EmbedPlace::Floating { rect: RECT, window: RECT[2], state: FloatingState::Open });
        let EmbedContent::Pdf(pdf) = &embed.content else { panic!("a PDF embed") };
        assert_eq!(pdf.view, PdfView { page: 61, down: 0.0, across: 0.0, zoom: 1.0 });
        session.undo();
        assert!(session.document.floating_embeds.is_empty());
        session.redo();
        assert_eq!(session.document.floating_embeds, [embed]);
    }

    #[test]
    fn reading_on_moves_the_view_without_an_undo_step_and_only_to_a_chosen_page() {
        let mut session = Session::default();
        let id = add(&mut session, &[(4, 3)]).unwrap();
        let steps = session.history.undo.len();
        let view = PdfView { page: 6, down: 0.5, across: 0.25, zoom: 2.0 };
        assert!(session.set_pdf_view(id, view));
        assert!(!session.set_pdf_view(id, view));
        assert!(!session.set_pdf_view(id, PdfView { page: 7, ..view }));
        assert_eq!(session.pdf_embed(id).unwrap().0.view, view);
        assert_eq!(session.history.undo.len(), steps);
    }

    #[test]
    fn marks_change_in_one_undo_step_and_come_back_where_they_were() {
        let mut session = Session::default();
        let id = add(&mut session, &[(4, 3)]).unwrap();
        let note = |page, text: &str| PdfMark {
            page, color: 0xFFC9_8A00, shape: PdfShape::Note { at: [0.5, 0.5], text: text.into() },
        };
        let texts = |session: &Session| session.pdf_embed(id).unwrap().0.marks.iter()
            .map(|mark| match &mark.shape { PdfShape::Note { text, .. } => text.to_string(), _ => String::new() })
            .collect::<Vec<_>>();
        assert!(session.change_pdf_marks(id, &[], vec![note(4, "a"), note(5, "b"), note(6, "c")]));
        assert!(session.change_pdf_marks(id, &[2, 0, 0, 9], vec![note(6, "d")]));
        assert_eq!(texts(&session), ["b", "d"]);
        session.undo();
        assert_eq!(texts(&session), ["a", "b", "c"]);
        session.undo();
        assert!(texts(&session).is_empty());
        session.redo();
        session.redo();
        assert_eq!(texts(&session), ["b", "d"]);
        assert!(!session.change_pdf_marks(id, &[], vec![note(7, "not a chosen page")]));
        assert!(!session.change_pdf_marks(id, &[], vec![note(4, "")]));
        assert!(!session.change_pdf_marks(id, &[9], vec![]));
        assert_eq!(texts(&session), ["b", "d"]);
    }

    #[test]
    fn a_change_outside_the_canvas_takes_its_turn_in_the_undo_order() {
        let mut session = Session::default();
        let first = session.record_outside_change();
        add(&mut session, &[(0, 1)]).unwrap();
        let second = session.record_outside_change();
        session.undo();
        assert_eq!(session.take_outside_steps(), [(second, false)]);
        session.undo();
        assert_eq!(session.take_outside_steps(), []);
        session.undo();
        session.redo();
        assert_eq!(session.take_outside_steps(), [(first, false), (first, true)]);
    }

    #[test]
    fn pinning_keeps_the_pages_in_place_and_floating_puts_the_bar_back_above_them() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let id = add(&mut session, &[(0, 1)]).unwrap();
        assert!(session.pin_embed(id, RECT, None));
        assert_eq!(session.pdf_embed(id).unwrap().1, [540.0, 500.0 - WINDOW_HEADER_PX]);
        assert!(session.float_embed(id));
        let EmbedPlace::Floating { rect, .. } = session.document.floating_embeds[0].place else { panic!("floating") };
        assert!(rect.iter().zip(RECT).all(|(a, b)| (a - b).abs() < 1e-6), "{rect:?}");
    }

    #[test]
    fn a_scaled_floating_pdf_is_pasted_at_its_scale() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let id = add(&mut session, &[(0, 1)]).unwrap();
        assert!(session.move_floating_embed(id, [10.0, 20.0, 270.0, 250.0], Some(540.0), true));
        assert_eq!(session.pdf_embed(id).unwrap().1, [270.0, 250.0 - WINDOW_HEADER_PX / 2.0]);
        assert!(session.copy_floating_embed(id, true));
        session.paste(500.0, 400.0);
        assert!(matches!(session.infinite_scene().embeds[0].place, EmbedPlace::Pinned { size: [270.0, _], window: 540.0, .. }));
    }

    #[test]
    fn pages_that_make_no_sense_and_a_full_canvas_are_refused() {
        let mut session = Session::default();
        for pages in [&[][..], &[(0, 0)], &[(5, 2), (0, 2)]] {
            assert_eq!(add(&mut session, pages), None);
        }
        for _ in 0..MAX_EMBEDS { assert!(add(&mut session, &[(0, 1)]).is_some()); }
        assert_eq!(add(&mut session, &[(0, 1)]), None);
        assert_eq!(session.add_budget().embeds_left, 0);
    }
}
