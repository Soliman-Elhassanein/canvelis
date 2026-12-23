use std::sync::Arc;

use canvas_model::embed::{embed_name, valid_size, Embed, EmbedContent, EmbedPlace, FloatingState};
use canvas_model::pdf::{PageRange, PdfEmbed, PdfLink, PdfView};

use crate::history::{EmbedChange, UndoAction};
use crate::session::Session;

impl Session {
    pub fn add_pdf(&mut self, name: &str, link: PdfLink, pages: Vec<PageRange>, rect: [f64; 4]) -> Option<u32> {
        let page = pages.first()?.first;
        let pdf = PdfEmbed { link, pages, view: PdfView { page, down: 0.0, zoom: 1.0 }, ink: Arc::default() };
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
        assert_eq!(pdf.view, PdfView { page: 61, down: 0.0, zoom: 1.0 });
        session.undo();
        assert!(session.document.floating_embeds.is_empty());
        session.redo();
        assert_eq!(session.document.floating_embeds, [embed]);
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
