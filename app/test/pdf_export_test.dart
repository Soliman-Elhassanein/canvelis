import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_windows.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/screens/image_import.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/frames.dart';
import 'support/pdfium.dart';

void main() {
  setUpAll(() async {
    pdfiumPath = testPdfium;
    await RustLib.init();
  });

  testWidgets('PNG, SVG and PDF exports show a pinned PDF with its Canvelis marks and leave floating ones out', (tester) async {
    const size = Size(800, 600);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
    int add(double left) => core.addPdf(name: 'Book', original: false, link: 'reading.pdf', pages: [(2, 1)],
        rect: [left, 100, 300, 400])!;
    final id = add(100);
    core.changePdfMarks(id: id, remove: const [], add: [core.PdfMarkData(page: 2, color: 0xFFFF0000,
        kind: core.PdfMarkKind.pen, places: Float32List.fromList([0.1, 0.2, 0.9, 0.2]), width: 0.1, text: '')]);
    expect(core.pinEmbed(id: id, shown: [100, 100, 300, 400]), isTrue);
    add(450);

    await tester.runAsync(() async {
      final engine = RustEngine();
      final images = EmbedImages((id) => core.imageAssetBytes(assetId: id));
      final windows = PdfWindows(
        engine: engine,
        controller: CanvasController(engine),
        images: images,
        folder: () => 'test/fixtures/pdf',
        frames: Frames(),
        press: (_, _) => PdfPress.ignore,
        cursor: (_) => MouseCursor.defer,
        pen: (_) => throw UnimplementedError(),
        tool: (_) => PdfTool.select,
        chooseTool: (_, _) {},
        saveFailed: (_, error) => fail('$error'),
        find: (_, _) {},
        cannotSpeak: () {},
      );
      final export = CanvasExport(snapshot: core.exportSnapshot(viewportW: size.width, viewportH: size.height),
          pages: false, overlap: HighlighterOverlap.values.first, screenPng: null, drawPdf: images.drawPdf);
      Future<Uint8List> make(ExportFormat format) => export.bytes(ExportChoice(format, ExportRange.screen));

      Future<int> reds(ui.Image image) async {
        final pixels = (await image.toByteData())!;
        return [for (var i = 0; i < pixels.lengthInBytes; i += 4) i]
            .where((i) => pixels.getUint8(i) > 200 && pixels.getUint8(i + 1) < 60 && pixels.getUint8(i + 2) < 60).length;
      }

      final png = (await decodeUiImage(await make(ExportFormat.png)))!;
      expect(await reds(png), greaterThan(png.width * png.height ~/ 100));

      final svg = utf8.decode(await make(ExportFormat.svg));
      final picture = RegExp('data:image/png;base64,([^"]+)"').allMatches(svg).single.group(1)!;
      final shown = (await decodeUiImage(base64Decode(picture)))!;
      expect((shown.width, shown.height), (900, 1053));
      expect(await reds(shown), greaterThan(0));

      final folder = Directory.systemTemp.createTempSync('canvelis-pdf-export');
      final file = File('${folder.path}/out.pdf')..writeAsBytesSync(await make(ExportFormat.pdf));
      expect((await openPdf(file.path)).book.pageCount, 1);
      const area = (page: 0, pageWidth: 400, pageHeight: 300, left: 0, top: 0, width: 400, height: 300);
      final drawn = await renderPdf(file.path, area);
      expect([for (var i = 0; i < drawn.length; i += 4) if (drawn[i + 2] > 200 && drawn[i + 1] < 60) i].length,
          greaterThan(400 * 300 ~/ 100));
      await closePdf(file.path);
      folder.deleteSync(recursive: true);
      windows.dispose();
      images.dispose();
    });
  });
}
