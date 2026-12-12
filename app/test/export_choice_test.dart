import 'package:canvelis/export/export_choice.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the sheet opens on what this build can export', () {
    expect(ExportChoice.opening(pages: false), const ExportChoice(ExportFormat.png, ExportRange.screen));
    expect(ExportChoice.opening(pages: true), const ExportChoice(ExportFormat.png, ExportRange.screen),
        reason: 'page canvases start on PDF and All pages once those exist; until then the first ready choice');
  });

  test('a remembered choice is kept when it can be used and dropped when it cannot', () {
    expect(ExportChoice.opening(pages: false, remembered: ExportFormat.canvelis).format, ExportFormat.canvelis);
    expect(ExportChoice.opening(pages: true, remembered: ExportFormat.svg).format, ExportFormat.png);
    expect(ExportChoice.opening(pages: false, rememberedRange: ExportRange.allPages).range, ExportRange.screen);
    expect(ExportRange.allPages.fits(pages: false), isFalse);
    expect(ExportRange.allPages.fits(pages: true), isTrue);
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
