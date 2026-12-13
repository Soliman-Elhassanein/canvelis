import 'package:canvelis/export/export_choice.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('page canvases open on PDF and All pages, infinite canvases on PNG and the screen', () {
    expect(ExportChoice.opening(pages: false), const ExportChoice(ExportFormat.png, ExportRange.screen));
    expect(ExportChoice.opening(pages: true), const ExportChoice(ExportFormat.pdf, ExportRange.allPages));
  });

  test('a remembered choice is kept when it can be used and dropped when it cannot', () {
    expect(ExportChoice.opening(pages: false, remembered: ExportFormat.canvelis).format, ExportFormat.canvelis);
    expect(ExportChoice.opening(pages: false, remembered: ExportFormat.pdf).format, ExportFormat.pdf);
    expect(ExportChoice.opening(pages: true, remembered: ExportFormat.svg).format, ExportFormat.pdf,
        reason: 'SVG is not offered yet');
    expect(ExportChoice.opening(pages: false, remembered: ExportFormat.svg).format, ExportFormat.png);
    expect(ExportChoice.opening(pages: false, rememberedRange: ExportRange.allPages).range, ExportRange.screen);
    expect(ExportChoice.opening(pages: false, rememberedRange: ExportRange.wholeCanvas).range, ExportRange.wholeCanvas);
    expect(ExportChoice.opening(pages: true, rememberedRange: ExportRange.screen).range, ExportRange.screen);
    expect(ExportRange.allPages.fits(pages: false), isFalse);
    expect(ExportRange.allPages.fits(pages: true), isTrue);
  });

  test('the sheet offers PNG, PDF and the Canvelis file, and every range', () {
    expect(ExportFormat.ready, [ExportFormat.png, ExportFormat.pdf, ExportFormat.canvelis]);
    expect(ExportRange.ready, [ExportRange.screen, ExportRange.allPages, ExportRange.wholeCanvas]);
  });

  test('the suggested name is the canvas name with the extension, or Canvas', () {
    const png = ExportChoice(ExportFormat.png, ExportRange.screen);
    expect(png.suggestedName('Diagram'), 'Diagram.png');
    expect(png.withFormat(ExportFormat.canvelis).suggestedName('Diagram'), 'Diagram.cnvl');
    expect(png.suggestedName('  '), 'Canvas.png');
    expect(png.withFormat(ExportFormat.pdf).suggestedName(''), 'Canvas.pdf');
  });

  test('every format has its extension and type', () {
    expect([for (final f in ExportFormat.values) (f.extension, f.mimeType)], [
      ('png', 'image/png'),
      ('pdf', 'application/pdf'),
      ('svg', 'image/svg+xml'),
      ('cnvl', 'application/octet-stream'),
    ]);
  });
}
