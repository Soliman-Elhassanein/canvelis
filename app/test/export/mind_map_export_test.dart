import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:canvelis/export/pdf_writer.dart';
import 'package:canvelis/export/svg_writer.dart';
import 'package:canvelis/export/text_export.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/export.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/mind_map.dart';
import '../support/export_pages.dart';

void main() {
  test('map marker paths use native tint and overlap in both vector formats', () {
    final geometry = ExportGeometry(
      pages: [
        exportPage(
          width: 60,
          height: 60,
          embeds: [
            ExportEmbed(
              assetId: 0,
              pageWidth: 60,
              left: 0,
              top: 0,
              right: 60,
              bottom: 60,
              overflow: false,
              damaged: false,
              inkFrom: 0,
              mindMap: markerMap(),
            ),
          ],
        ),
      ],
      droppedDeepInk: 0,
      unitPerPx: 1,
      stackWidth: 60,
      stackHeight: 60,
      images: const [],
    );
    for (final (overlap, mode) in [(HighlighterOverlap.blend, 'Darken'), (HighlighterOverlap.darken, 'Multiply')]) {
      final svg = utf8.decode(writeSvg(geometry, overlap: overlap)).toLowerCase();
      expect(svg, contains('#ffff94'));
      expect(svg, contains('mix-blend-mode:${mode.toLowerCase()}'));
      final pdf = writePdf(geometry, overlap: overlap, images: const {});
      expect(latin1.decode(pdf), contains('/BM /$mode'));
    }
  });

  test('map crops keep crossing lines and the original placement of partially visible pictures', () {
    const target = Rect.fromLTWH(-70, 0, 160, 60);
    const gap = Rect.fromLTWH(0, 0, 20, 60);
    final edges = <List<Offset>>[];
    const ExportTexts().drawMap(sampleMap(), target, gap, (box, at, scale, clip, _) {
      expect(clip, gap);
      for (final shape in box.shapes) {
        edges.add([for (final point in shape.line) at + point * scale]);
      }
    });
    expect(edges.single, [const Offset(30, 30), const Offset(-10, 30)]);
    const strip = Rect.fromLTWH(22, 0, 12, 60);
    final images = <Rect>[];
    final ink = <List<Offset>>[];
    const ExportTexts().drawMap(sampleMap(), const Rect.fromLTWH(0, 0, 160, 60), strip, (box, at, scale, clip, _) {
      for (final image in box.images) {
        expect(clip, const Rect.fromLTWH(22, 10, 12, 40));
        images.add(image.place);
      }
      for (final shape in box.shapes) {
        if (shape.color.toARGB32() == 0xffff0000) ink.add(shape.line);
      }
    });
    expect(images.single, const Rect.fromLTWH(10, 10, 40, 40));
    expect(ink.single, [const Offset(10, 30), const Offset(50, 30)]);
  });

  test('a map snapshot exports its captured image before the overlaid stroke', () {
    final geometry = ExportGeometry(
      pages: [
        exportPage(
          width: 160,
          height: 60,
          embeds: [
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
              mindMap: sampleMap(),
            ),
          ],
        ),
      ],
      droppedDeepInk: 0,
      unitPerPx: 1,
      stackWidth: 160,
      stackHeight: 60,
      images: [
        ExportImage(assetId: 8, jpeg: false, widthPx: 1, heightPx: 1, bytes: Uint8List.fromList([1, 2, 3])),
      ],
    );
    final svg = utf8.decode(writeSvg(geometry, overlap: HighlighterOverlap.blend)).toLowerCase();
    expect(svg, contains('base64,aqid'));
    expect(svg.indexOf('#ff0000'), greaterThan(svg.indexOf('base64,aqid')));
    expect(svg, isNot(contains('#bdbdbd')));
    final pdf = writePdf(
      geometry,
      overlap: HighlighterOverlap.blend,
      images: {
        8: PdfImage.rgba(Uint8List.fromList([1, 2, 3, 255]), 1, 1),
      },
    );
    expect(latin1.decode(pdf), contains('/Im8 '));
  });
}
