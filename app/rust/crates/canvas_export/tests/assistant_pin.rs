use canvas_export::{geometry, survey, ExportFormat, ExportRange, ExportSnapshot, ExportUnit};
use canvas_format::{snapshot_of, DocumentMeta};
use canvas_model::document::AssistantPin;

#[test]
fn assistant_pin_alone_exports_no_ink_or_embeds() {
    let mut meta = DocumentMeta::infinite_default();
    meta.assistant_pin = Some(AssistantPin {
        page_id: 0, origin: Default::default(), size: [300., 400.], logical_width: 300.,
    });
    let snapshot = ExportSnapshot {
        document: snapshot_of(vec![], vec![], meta).into(),
        camera: Default::default(),
        viewport: [1200., 900.],
    };
    for range in [ExportRange::Screen, ExportRange::WholeCanvas] {
        for format in [ExportFormat::Pdf, ExportFormat::Svg, ExportFormat::Png] {
            assert!(!survey(&snapshot, range, None, None, format, u32::MAX).has_ink);
        }
        let out = geometry(&snapshot, range, None, None, ExportUnit::Px);
        assert!(out.pages.iter().all(|p| p.embeds.is_empty() && p.strokes.is_empty()));
    }
}
