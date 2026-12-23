use std::sync::Arc;

use canvas_model::embed::{embed_name, valid_size, Embed, EmbedContent, EmbedPlace, FloatingState};
use canvas_model::pdf::{PageRange, PdfEmbed, PdfLink, PdfView};

use crate::embeds::{embed_lists, pinned_part};
use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;

impl Session {
    pub fn pdf_embed(&self, id: u32) -> Option<(&PdfEmbed, [f64; 2])> {
        let (_, list) = embed_lists(&self.document.space, &self.document.floating_embeds)
            .find(|(_, list)| list.iter().any(|e| e.id == id))?;
        let embed = list.iter().find(|e| e.id == id)?;
        let EmbedContent::Pdf(pdf) = &embed.content else { return None; };
        let size = match embed.place {
            EmbedPlace::Pinned { size, .. } => size,
            EmbedPlace::Floating { rect, .. } => {
                let [_, _, w, h] = pinned_part(embed, rect);
                [w, h]
            }
        };
        Some((pdf, size))
    }

    pub fn set_pdf_view(&mut self, id: u32, view: PdfView) -> bool {
        let Some((scene, index)) = self.find_embed(id) else { return false; };
        let EmbedContent::Pdf(pdf) = &mut self.embed_list_mut(scene)[index].content else { return false; };
        let moved = PdfEmbed { view, ..(**pdf).clone() };
        if view == pdf.view || !moved.is_valid() { return false; }
        *pdf = Arc::new(moved);
        self.publish();
        true
    }

    pub fn add_pdf(&mut self, name: &str, link: PdfLink, pages: Vec<PageRange>, rect: [f64; 4]) -> Option<u32> {
        let page = pages.first()?.first;
        let pdf = PdfEmbed { link, pages, view: PdfView { page, down: 0.0, across: 0.0, zoom: 1.0 }, ink: Arc::default() };
        if !self.embeds_idle() || !self.can_add_embed_copies(1) || !pdf.is_valid()
            || !rect.iter().all(|v| v.is_finite()) || !valid_size([rect[2], rect[3]])
        {
            return None;
        }
        let id = self.next_embed_id as u32;
        self.next_embed_id += 1;
        let embed = Embed {
            id, name: embed_name("PDF", name, id), content: EmbedContent::Pdf(Arc::new(pdf)),
            place: EmbedPlace::Floating { rect, state: FloatingState::Open }, damaged: false,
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

    use super::*;
    use crate::embeds::PDF_HEADER_PX;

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
        assert_eq!(embed.place, EmbedPlace::Floating { rect: RECT, state: FloatingState::Open });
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
    fn pinning_keeps_the_pages_in_place_and_floating_puts_the_bar_back_above_them() {
        let mut session = Session::default();
        session.view.viewport = [1000.0, 800.0];
        let id = add(&mut session, &[(0, 1)]).unwrap();
        assert!(session.pin_embed(id, RECT));
        assert_eq!(session.pdf_embed(id).unwrap().1, [540.0, 500.0 - PDF_HEADER_PX]);
        assert!(session.float_embed(id));
        let EmbedPlace::Floating { rect, .. } = session.document.floating_embeds[0].place else { panic!("floating") };
        assert!(rect.iter().zip(RECT).all(|(a, b)| (a - b).abs() < 1e-6), "{rect:?}");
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
