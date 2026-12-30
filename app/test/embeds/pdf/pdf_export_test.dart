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
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';
import '../../support/pdfium.dart';

void main() {
  setUpAll(() async {
    pdfiumPath = testPdfium;
    await RustLib.init();
  });

  (EmbedImages, PdfWindows) openWindows() {
    final engine = RustEngine();
    final images = EmbedImages((id) => core.imageAssetBytes(assetId: id));
    return (images, PdfWindows(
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
    ));
  }

  test('distant ink and notes extend the canvas while bookmarks return to the PDF', () async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.FrameOut frame() => core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    frame();
    const rect = [35.0, 10.0, 540.0, 500.0];
    final id = core.addPdf(name: 'Book', original: false, link: 'reading.pdf', pages: [(0, 500)], rect: rect)!;
    expect(core.pinEmbed(id: id, shown: rect), isTrue);
    expect(core.setPdfLength(id: id, height: 371000), isTrue);
    core.fitAll();
    final top = frame().pinnedEmbeds.single.rect;
    expect(top[2], greaterThan(500));
    expect(top[1], greaterThanOrEqualTo(0));
    expect(core.saveBookmark(name: 'Book'), isNull);
    core.pan(dx: 0, dy: -100000);
    frame();
    core.setTool(tool: core.Tool.draw);
    core.pointerDown(id: BigInt.one, x: 1150, y: 200, pressure: 1, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 1200, y: 300, pressure: 1, tUs: BigInt.from(4000));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000));
    expect(core.startText(x: 1150, y: 400), isTrue);
    expect(core.addStyledText(text: 'Note', color: 0xFF000000, size: 20, wrap: 0, width: 80, height: 40), isNotNull);
    final snapshot = core.exportSnapshot(viewportW: 1280, viewportH: 800);
    final page = (await core.exportGeometry(snapshot: snapshot, range: geo.ExportRange.wholeCanvas,
        unit: geo.ExportUnit.pt)).pages.single;
    expect(page.height, closeTo(14400, 0.01));
    expect(page.strokes, isNotEmpty);
    expect(page.embeds.singleWhere((e) => e.text != null).top, greaterThan(14000));
    expect(page.embeds.singleWhere((e) => e.pdf != null).bottom, lessThan(500));
    expect(core.jumpToBookmark(index: 0), isTrue);
    expect(frame().pinnedEmbeds.single.rect, orderedEquals(top));
  });

  testWidgets('a missing PDF stops area copy only inside its bounds', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero);
    const rect = [35.0, 10.0, 300.0, 400.0];
    final id = core.addPdf(name: 'Book', original: false, link: 'missing.pdf', pages: [(0, 12)], rect: rect)!;
    expect(core.pinEmbed(id: id, shown: rect), isTrue);
    final snapshot = core.exportSnapshot(viewportW: 800, viewportH: 600);
    final (images, windows) = openWindows();
    addTearDown(images.dispose);
    addTearDown(windows.dispose);
    await tester.runAsync(() async {
      Future<Uint8List> copy(ui.Rect area) => areaPng(snapshot, area, HighlighterOverlap.blend, windows.exportPictures, {});
      await expectLater(copy(const ui.Rect.fromLTWH(50, 100, 150, 100)), throwsStateError);
      expect(await copy(const ui.Rect.fromLTWH(500, 100, 150, 100)), isNotEmpty);
    });
  });

  testWidgets('a long PDF exports visible sheets separately and its reading window on the whole canvas', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 375, height: 700, frameIntervalUs: BigInt.zero);
    const rect = [35.0, 10.0, 300.0, 400.0];
    final id = core.addPdf(name: 'Book', original: false, link: 'reading.pdf', pages: [(0, 12)], rect: rect)!;
    expect(core.pinEmbed(id: id, shown: rect), isTrue);
    expect(core.setPdfView(id: id, page: 1, down: 0, across: 0, zoom: 1), isTrue);
    core.changePdfMarks(id: id, remove: const [], add: [core.PdfMarkData(page: 1, color: 0xFFFF0000,
        kind: core.PdfMarkKind.pen, places: Float32List.fromList([0.1, 0.2, 0.9, 0.2]), width: 0.05, text: '')]);
    await tester.runAsync(() async {
      final (images, windows) = openWindows();
      Future<Uint8List> make(ExportFormat format, ExportRange range) => CanvasExport(
        snapshot: core.exportSnapshot(viewportW: 375, viewportH: 700),
        pages: false, overlap: HighlighterOverlap.values.first, screenPng: null, drawPdf: windows.exportPictures,
      ).bytes(ExportChoice(format, range));
      Future<double> previewHeight() async {
        final bytes = await core.saveDocument(canvasId: List.filled(16, 0x11));
        final preview = await core.previewStrokes(bytes: bytes, maxPoints: 100);
        final book = preview.embeds.single;
        return book.bottom - book.top;
      }

      Float32List outline() => core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.single.points;
      final preview = await previewHeight();
      final map = outline();
      final before = await make(ExportFormat.png, ExportRange.wholeCanvas);
      images.theme = BrandTokens.dark;
      expect(core.setPdfLength(id: id, height: 4800), isTrue);
      expect(await previewHeight(), preview);
      final column = outline();
      expect(column[5] - column[1], greaterThan(map[5] - map[1]));
      expect((column[5] - column[1]) / (column[2] - column[0]), closeTo(16, .001));
      expect(column, everyElement(inInclusiveRange(0, 1)));
      final pdf = latin1.decode(await make(ExportFormat.pdf, ExportRange.screen));
      expect('/Subtype /Image'.allMatches(pdf).length, 2);
      final svg = utf8.decode(await make(ExportFormat.svg, ExportRange.screen));
      expect('data:image/png;base64,'.allMatches(svg).length, 2);
      final area = await make(ExportFormat.png, ExportRange.screen);
      final whole = await make(ExportFormat.png, ExportRange.wholeCanvas);
      expect(whole, orderedEquals(before));
      final image = (await decodeUiImage(area))!;
      final pixels = (await image.toByteData())!;
      final red = [for (var i = 0; i < pixels.lengthInBytes; i += 4)
        if (pixels.getUint8(i) > 200 && pixels.getUint8(i + 1) < 60) i ~/ (4 * image.width)];
      expect(red.first, greaterThan(800));
      image.dispose();
      windows.dispose();
      images.dispose();
    });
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
      final (images, windows) = openWindows();
      final export = CanvasExport(snapshot: core.exportSnapshot(viewportW: size.width, viewportH: size.height),
          pages: false, overlap: HighlighterOverlap.values.first, screenPng: null, drawPdf: windows.exportPictures);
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
