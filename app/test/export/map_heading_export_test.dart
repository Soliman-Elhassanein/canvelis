import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:canvelis/export/pdf_writer.dart';
import 'package:canvelis/export/svg_writer.dart';
import 'package:canvelis/export/text_export.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/export.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/export_pages.dart';
import '../support/mind_map.dart';
import '../support/text_boxes.dart' show loadTextFonts;

ExportGeometry _geometry() => ExportGeometry(
  pages: [
    exportPage(width: 160, height: 60, embeds: [
      ExportEmbed(
        assetId: 0,
        pageWidth: 160,
        left: 0,
        top: 0,
        right: 160,
        bottom: 60,
        overflow: false,
        damaged: false,
        inkFrom: 0,
        mindMap: sampleMap(heading: 'Root'),
      ),
    ]),
  ],
  droppedDeepInk: 0,
  unitPerPx: 1,
  stackWidth: 160,
  stackHeight: 60,
  images: const [],
);

Future<Uint8List> _svg(ExportGeometry geometry, ExportTexts texts) =>
    Isolate.run(() => writeSvg(geometry, overlap: HighlighterOverlap.blend, texts: texts));

Future<Uint8List> _pdf(ExportGeometry geometry, ExportTexts texts) =>
    Isolate.run(() => writePdf(geometry, overlap: HighlighterOverlap.blend, texts: texts));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  test('SVG writer draws map heading glyphs on a background isolate', () async {
    final geometry = _geometry();
    final texts = await exportTexts(geometry, outlines: true);
    final svg = utf8.decode(await _svg(geometry, texts));
    expect(svg, contains('aria-label="Root"'));
    expect('<use href="#g'.allMatches(svg), hasLength(4));
  });

  test('PDF writer draws map heading glyphs on a background isolate', () async {
    final geometry = _geometry();
    final texts = await exportTexts(geometry, outlines: false);
    final bytes = await _pdf(geometry, texts);
    final pdf = latin1.decode(bytes);
    expect(pdf, startsWith('%PDF-'));
    final id = RegExp(r'/Contents (\d+) 0 R').firstMatch(pdf)!.group(1)!;
    final start = pdf.indexOf('\nstream\n', pdf.indexOf('\n$id 0 obj\n')) + 8;
    final end = pdf.indexOf('\nendstream', start);
    final content = latin1.decode(zlib.decode(bytes.sublist(start, end)));
    expect(content, contains(RegExp(r'Tm \[<[^\]]+\] TJ')));
  });
}
