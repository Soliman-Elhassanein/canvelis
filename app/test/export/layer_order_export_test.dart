import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/image_import.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/stroke.dart' show Mesh;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pdfium.dart';

const _red = 0xFFFF0000;
const _cardBlue = 0xFF1D4ED8;
const _highlighterGreen = 0x8022C55E;
const _viewW = 1000.0;
const _viewH = 1292.0;

Future<Uint8List> _solidPng(int argb, {int width = 120, int height = 100}) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(Color(argb), ui.BlendMode.src);
  final image = await recorder.endRecording().toImage(width, height);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
  }
}

void _stroke(int id, double x0, double y0, double x1, double y1, {required int color, required double width, bool highlight = false}) {
  if (highlight) {
    core.setTool(tool: core.Tool.highlight);
    core.setHighlighterStyle(color: color, widthPx: width);
  } else {
    core.setTool(tool: core.Tool.draw);
    core.setPenStyle(color: color, widthPx: width);
  }
  final pid = BigInt.from(id);
  final t = id * 10000;
  core.pointerDown(id: pid, x: x0, y: y0, pressure: 1.0, tUs: BigInt.from(t));
  core.pointerMove(id: pid, x: (x0 + x1) / 2, y: (y0 + y1) / 2, pressure: 1.0, tUs: BigInt.from(t + 4000));
  core.pointerMove(id: pid, x: x1, y: y1, pressure: 1.0, tUs: BigInt.from(t + 8000));
  core.pointerUp(id: pid, tUs: BigInt.from(t + 12000));
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.zero);
}

Future<int> _addSolidCard(double x, double y, double w, double h, {int color = _cardBlue}) async {
  final bytes = await _solidPng(color);
  final ticket = core.beginAddImages(at: (x + w / 2, y + h / 2));
  final intake = await core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket));
  final id = core.addImages(ticket: ticket, items: [intake.item!]).added.single;
  expect(core.resizePinnedEmbed(id: id, rect: [x, y, w, h], commit: true), isTrue);
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.zero);
  return id;
}

int _rgbAtRgba(ByteData data, int width, int x, int y) {
  final i = (y * width + x) * 4;
  return (data.getUint8(i) << 16) | (data.getUint8(i + 1) << 8) | data.getUint8(i + 2);
}

int _rgbAtBgra(Uint8List data, int width, int x, int y) {
  final i = (y * width + x) * 4;
  return (data[i + 2] << 16) | (data[i + 1] << 8) | data[i];
}

int _colorDist(int a, int b) =>
    (((a >> 16) & 0xFF) - ((b >> 16) & 0xFF)).abs() +
    (((a >> 8) & 0xFF) - ((b >> 8) & 0xFF)).abs() +
    ((a & 0xFF) - (b & 0xFF)).abs();

void _expectNearColor(int actual, int expected, String reason, {int maxDist = 28}) {
  expect(
    _colorDist(actual, expected),
    lessThanOrEqualTo(maxDist),
    reason: '$reason: got #${actual.toRadixString(16).padLeft(6, '0')} '
        'expected #${expected.toRadixString(16).padLeft(6, '0')}',
  );
}

int _blendWhite(int argb, double alpha) => _blend(argb, 0xFFFFFF, alpha);

int _blend(int top, int below, double alpha) {
  int ch(int shift) => (((top >> shift) & 0xFF) * alpha + ((below >> shift) & 0xFF) * (1 - alpha)).round();
  return (ch(16) << 16) | (ch(8) << 8) | ch(0);
}

Future<Uint8List> _renderPdfBgra(Uint8List pdfBytes, int width, int height) async {
  final dir = Directory.systemTemp.createTempSync('canvelis-layer-order-pdf-');
  try {
    final path = '${dir.path}/out.pdf';
    File(path).writeAsBytesSync(pdfBytes, flush: true);
    await openPdf(path);
    try {
      return await renderPdf(
        path,
        (page: 0, pageWidth: width, pageHeight: height, left: 0, top: 0, width: width, height: height),
      );
    } finally {
      await closePdf(path);
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    pdfiumPath = testPdfium;
    await RustLib.init();
  });

  test('area ink skips distant outlines while retaining crossing outlines and highlight boundaries', () async {
    const crop = Rect.fromLTWH(10, 10, 40, 40);
    const probe = bool.fromEnvironment('CANVELIS_EXPORT_PROBE');
    const count = probe ? 8192 : 128;
    final page = geo.ExportPage(
      width: 500,
      height: 500,
      left: 0,
      top: 0,
      sheets: const [],
      embeds: const [],
      mesh: Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlineCounts: Uint32List.fromList(List.filled(count, 4)),
        outlinePoints: Float32List.fromList([
          for (var i = 0; i < count; i++)
            if (i == 0 || i == 2) ...[45, 20, 60, 20, 60, 40, 45, 40] else ...[55, 20, 60, 20, 60, 40, 55, 40],
        ]),
      ),
      strokes: [
        for (var i = 0; i < count; i++)
          geo.ExportStroke(
            color: i.isEven ? 0x80FF0000 : _highlighterGreen,
            highlighter: i == 1,
            overflow: false,
            indexStart: 0,
            indexCount: 0,
            outlineStart: i,
            outlineCount: 1,
            outlinePointStart: i * 8,
            bounds: Float32List.fromList([55, 20, 60, 40]),
          ),
      ],
    );
    Future<(int, int, Uint8List)> render(Rect? area) async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final ink = ScreenInk(const Size(500, 500), 1, region: crop);
      final timer = Stopwatch()..start();
      await paintExportPage(canvas, page, 1, HighlighterOverlap.blend, {}, ink, null, true, 1,
          () async => canvas, area);
      timer.stop();
      if (probe) {
        debugPrint('area filter=${area != null} runs=$count visited=${ink.debugVisitedContours} paint_us=${timer.elapsedMicroseconds}');
      }
      final picture = recorder.endRecording();
      final image = await picture.toImage(64, 64);
      picture.dispose();
      final bytes = await image.toByteData();
      image.dispose();
      return (ink.debugVisitedContours, ink.debugFlushes, Uint8List.sublistView(bytes!));
    }
    for (var trial = 0; trial < (probe ? 6 : 1); trial++) {
      final first = await render(trial.isEven ? null : crop);
      final second = await render(trial.isEven ? crop : null);
      final (reference, actual) = trial.isEven ? (first, second) : (second, first);
      expect(actual.$3, reference.$3);
      expect(actual.$2, reference.$2);
      expect(actual.$2, 2);
      expect(reference.$1, count);
      expect(actual.$1, 3);
    }
  });

  test('area PNG preserves mixed layers at fractional zoom against a screen crop', () async {
    core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: core.SpaceKind.infinite).toNewCanvasConfig());
    core.frame(width: _viewW, height: _viewH, frameIntervalUs: BigInt.zero);
    _stroke(1, 200, 520, 800, 520, color: _red, width: 44);
    await _addSolidCard(340, 420, 320, 360);
    _stroke(2, 200, 680, 800, 680, color: _red, width: 44);
    _stroke(3, 100, 360, 850, 360, color: 0x80FF0000, width: 30);
    await _addSolidCard(620, 480, 180, 150, color: 0x8022CCFF);
    _stroke(4, 100, 475, 850, 475, color: _highlighterGreen, width: 30, highlight: true);
    core.zoomAt(x: 500, y: 600, factor: 1.25);
    final snapshot = core.exportSnapshot(viewportW: _viewW, viewportH: _viewH);
    final full = await CanvasExport(snapshot: snapshot, pages: false, overlap: HighlighterOverlap.blend,
        screenPng: null).bytes(const ExportChoice(ExportFormat.png, ExportRange.screen));
    const area = Rect.fromLTWH(260, 451, 470, 300);
    final crop = await areaPng(snapshot, area, HighlighterOverlap.blend, (_, _, _, _, _) => const Stream.empty(), {});
    Future<ByteData> pixels(Uint8List data) async {
      final image = (await decodeUiImage(data))!;
      final rgba = await image.toByteData();
      image.dispose();
      return rgba!;
    }
    final reference = await pixels(full);
    final actual = await pixels(crop);
    for (var y = 0; y < 600; y += 9) {
      for (var x = 0; x < 940; x += 9) {
        expect(_rgbAtRgba(actual, 940, x, y), _rgbAtRgba(reference, 2000, x + 520, y + 902));
      }
    }
    expect(_rgbAtRgba(actual, 940, 480, 98), _cardBlue & 0xFFFFFF);
    expect(_rgbAtRgba(actual, 940, 480, 498), _red & 0xFFFFFF);
  });

  test('endless canvas draws old ink, raised card, and new ink in key order across SVG, PDF, PNG, and preview', () async {
    core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: core.SpaceKind.infinite).toNewCanvasConfig());
    core.frame(width: _viewW, height: _viewH, frameIntervalUs: BigInt.zero);

    _stroke(1, 200, 520, 800, 520, color: _red, width: 44);
    final cardId = await _addSolidCard(340, 420, 320, 360);
    expect(core.reorderEmbed(id: cardId, step: core.LayerStep.top), isFalse);
    _stroke(2, 200, 680, 800, 680, color: _red, width: 44);
    _stroke(3, 500, 350, 500, 850, color: _highlighterGreen, width: 40, highlight: true);

    final export = CanvasExport(
      snapshot: core.exportSnapshot(viewportW: _viewW, viewportH: _viewH),
      pages: false,
      overlap: HighlighterOverlap.blend,
      screenPng: null,
    );

    final svg = utf8.decode(await export.bytes(const ExportChoice(ExportFormat.svg, ExportRange.screen)));
    final firstRed = svg.indexOf('<path fill="#ff0000"');
    final cardPos = svg.indexOf('<use href="#embed-');
    final secondRed = svg.indexOf('<path fill="#ff0000"', firstRed + 1);
    final highlightPos = svg.indexOf('mix-blend-mode:darken');
    expect(firstRed, greaterThan(0));
    expect(cardPos, greaterThan(firstRed));
    expect(secondRed, greaterThan(cardPos));
    expect(highlightPos, greaterThan(secondRed));

    final pdfBytes = await export.bytes(const ExportChoice(ExportFormat.pdf, ExportRange.screen));
    final pdfBgra = await _renderPdfBgra(pdfBytes, _viewW.toInt(), _viewH.toInt());
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, 400, 520), _cardBlue, 'PDF old red behind card');
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, 400, 680), _red, 'PDF new red over card');
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, 260, 520), _red, 'PDF old red outside card');

    final pngBytes = await export.bytes(const ExportChoice(ExportFormat.png, ExportRange.screen));
    final pngImage = (await decodeUiImage(pngBytes))!;
    try {
      final pngData = (await pngImage.toByteData())!;
      int sx(double x) => (x * pngImage.width / _viewW).round();
      int sy(double y) => (y * pngImage.height / _viewH).round();
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(400), sy(520)), _cardBlue, 'PNG old red behind card');
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(400), sy(680)), _red, 'PNG new red over card');
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(260), sy(520)), _red, 'PNG old red outside card');
    } finally {
      pngImage.dispose();
    }

    final temp = Directory.systemTemp.createTempSync('canvelis-layer-order-preview-');
    try {
      final path = '${temp.path}/infinite.cnvl';
      File(path).writeAsBytesSync(await core.saveDocument(canvasId: List.filled(16, 0x11)), flush: true);
      final preview = await PreviewCache(cacheDirectory: '${temp.path}/cache').getPreview(path);
      expect(preview.status, PreviewStatus.ready);
      final image = (await decodeUiImage(preview.pngBytes!))!;
      try {
        final data = (await image.toByteData())!;
        int px(double x) => (x * image.width / _viewW).round();
        int py(double y) => (y * image.height / _viewH).round();
        _expectNearColor(_rgbAtRgba(data, image.width, px(400), py(520)), _cardBlue, 'Preview old red behind card');
        _expectNearColor(_rgbAtRgba(data, image.width, px(400), py(680)), _red, 'Preview new red over card');
        _expectNearColor(_rgbAtRgba(data, image.width, px(260), py(520)), _red, 'Preview old red outside card');
      } finally {
        image.dispose();
      }
    } finally {
      temp.deleteSync(recursive: true);
    }
  });

  test('pages canvas orders ink, raised card, and new ink inside page and in the faint pass past the edge', () async {
    core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    core.frame(width: _viewW, height: _viewH, frameIntervalUs: BigInt.zero);
    core.jumpToPage(index: 0, fitMode: 1);
    core.zoomAt(x: _viewW / 2, y: _viewH / 2, factor: 0.72);
    final frame = core.frame(width: _viewW, height: _viewH, frameIntervalUs: BigInt.zero);
    final r = frame.pages.single.rectScreen;
    final pageRect = Rect.fromLTRB(r[0], r[1], r[2], r[3]);
    final edgeX = pageRect.right;
    final midY = pageRect.center.dy;
    final cardLeft = edgeX - 150;
    final cardTop = midY - 160;
    const cardW = 300.0;
    const cardH = 320.0;
    final upperY = midY - 70;
    final lowerY = midY + 70;

    _stroke(1, edgeX - 240, upperY, edgeX + 240, upperY, color: _red, width: 44);
    final cardId = await _addSolidCard(cardLeft, cardTop, cardW, cardH);
    expect(core.reorderEmbed(id: cardId, step: core.LayerStep.top), isFalse);
    _stroke(2, edgeX - 240, lowerY, edgeX + 240, lowerY, color: _red, width: 44);

    final export = CanvasExport(
      snapshot: core.exportSnapshot(viewportW: _viewW, viewportH: _viewH),
      pages: true,
      overlap: HighlighterOverlap.blend,
      screenPng: null,
    );

    final svg = utf8.decode(await export.bytes(const ExportChoice(ExportFormat.svg, ExportRange.screen)));
    final (overflow, overEnd) = _groupBody(svg, '<g opacity="0.32">');
    final overFirst = overflow.indexOf('<path fill="#ff0000"');
    final overCard = overflow.indexOf('<use href="#embed-');
    final overSecond = overflow.indexOf('<path fill="#ff0000"', overFirst + 1);
    expect(overFirst, greaterThanOrEqualTo(0));
    expect(overCard, greaterThan(overFirst));
    expect(overSecond, greaterThan(overCard));

    final sheet = svg.substring(overEnd);
    final sheetFirst = sheet.indexOf('<path fill="#ff0000"');
    final sheetCard = sheet.indexOf('<use href="#embed-');
    final sheetSecond = sheet.indexOf('<path fill="#ff0000"', sheetFirst + 1);
    expect(sheetFirst, greaterThanOrEqualTo(0));
    expect(sheetCard, greaterThan(sheetFirst));
    expect(sheetSecond, greaterThan(sheetCard));

    final faintBlue = _blendWhite(_cardBlue, 0.32);
    final faintRed = _blendWhite(_red, 0.32);

    final pdfBytes = await export.bytes(const ExportChoice(ExportFormat.pdf, ExportRange.screen));
    final pdfBgra = await _renderPdfBgra(pdfBytes, _viewW.toInt(), _viewH.toInt());
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, (edgeX - 75).round(), upperY.round()), _cardBlue, 'PDF page old red behind card');
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, (edgeX - 75).round(), lowerY.round()), _red, 'PDF page new red over card');
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, (edgeX - 210).round(), upperY.round()), _red, 'PDF page old red outside card');
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, (edgeX + 75).round(), upperY.round()), faintBlue, 'PDF overflow old red behind card');
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, (edgeX + 75).round(), lowerY.round()), faintRed, 'PDF overflow new red over card');
    _expectNearColor(_rgbAtBgra(pdfBgra, 1000, (edgeX + 200).round(), upperY.round()), faintRed, 'PDF overflow old red outside card');

    final pngBytes = await export.bytes(const ExportChoice(ExportFormat.png, ExportRange.screen));
    final pngImage = (await decodeUiImage(pngBytes))!;
    try {
      final pngData = (await pngImage.toByteData())!;
      int sx(double x) => (x * pngImage.width / _viewW).round();
      int sy(double y) => (y * pngImage.height / _viewH).round();
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(edgeX - 75), sy(upperY)), _cardBlue, 'PNG page old red behind card');
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(edgeX - 75), sy(lowerY)), _red, 'PNG page new red over card');
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(edgeX - 210), sy(upperY)), _red, 'PNG page old red outside card');
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(edgeX + 75), sy(upperY)), faintBlue, 'PNG overflow old red behind card');
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(edgeX + 75), sy(lowerY)), faintRed, 'PNG overflow new red over card');
      _expectNearColor(_rgbAtRgba(pngData, pngImage.width, sx(edgeX + 200), sy(upperY)), faintRed, 'PNG overflow old red outside card');
    } finally {
      pngImage.dispose();
    }

    final temp = Directory.systemTemp.createTempSync('canvelis-layer-order-pages-preview-');
    try {
      final path = '${temp.path}/pages.cnvl';
      File(path).writeAsBytesSync(await core.saveDocument(canvasId: List.filled(16, 0x22)), flush: true);
      final preview = await PreviewCache(cacheDirectory: '${temp.path}/cache').getPreview(path);
      expect(preview.status, PreviewStatus.ready);
      final image = (await decodeUiImage(preview.pngBytes!))!;
      try {
        final data = (await image.toByteData())!;
        int px(double x) => ((x - pageRect.left) / pageRect.width * image.width).round();
        int py(double y) => ((y - pageRect.top) / pageRect.height * image.height).round();
        _expectNearColor(_rgbAtRgba(data, image.width, px(edgeX - 75), py(upperY)), _cardBlue, 'Preview page old red behind card');
        _expectNearColor(_rgbAtRgba(data, image.width, px(edgeX - 75), py(lowerY)), _red, 'Preview page new red over card');
        _expectNearColor(_rgbAtRgba(data, image.width, px(edgeX - 210), py(upperY)), _red, 'Preview page old red outside card');
      } finally {
        image.dispose();
      }
    } finally {
      temp.deleteSync(recursive: true);
    }
  });

  test('faint ink of one page shows through a faint card of the next page where they meet', () async {
    final (first, second) = _twoPages(zoom: 1);
    final gapY = (first.bottom + second.top) / 2;
    _stroke(1, 500, first.bottom - 150, 500, first.bottom + 30, color: _red, width: 44);
    await _addSolidCard(350, first.bottom + 5, 300, 200);

    final export = _pagesExport();
    final svg = utf8.decode(await export.bytes(const ExportChoice(ExportFormat.svg, ExportRange.screen)));
    final faint = _faintGroups(svg);
    expect([for (final group in faint) (group.contains('<path fill="#ff0000"'), group.contains('<use href="#embed-'))],
        [(true, false), (false, true)]);

    final both = _blend(_cardBlue, _blendWhite(_red, 0.32), 0.32);
    for (final (format, colorAt) in await _pdfAndPng(export)) {
      _expectNearColor(colorAt(500, gapY), both, '$format faint ink under a faint card');
      _expectNearColor(colorAt(400, gapY), _blendWhite(_cardBlue, 0.32), '$format faint card alone');
      _expectNearColor(colorAt(500, first.bottom - 100), _red, '$format ink on its own page');
      _expectNearColor(colorAt(500, second.top + 60), _cardBlue, '$format card on its own page');
    }
  });

  test('a raised card on each of two pages keeps its own ink order inside and past the edge', () async {
    final (first, second) = _twoPages(zoom: 0.72);
    final edgeX = first.right;
    final middles = [first.bottom - 250, second.top + 250];
    for (final (i, midY) in middles.indexed) {
      _stroke(2 * i + 1, edgeX - 180, midY - 50, edgeX + 180, midY - 50, color: _red, width: 30);
      final card = await _addSolidCard(edgeX - 130, midY - 100, 240, 200);
      expect(core.reorderEmbed(id: card, step: core.LayerStep.top), isFalse);
      _stroke(2 * i + 2, edgeX - 180, midY + 50, edgeX + 180, midY + 50, color: _red, width: 30);
    }

    final export = _pagesExport();
    final svg = utf8.decode(await export.bytes(const ExportChoice(ExportFormat.svg, ExportRange.screen)));
    final marks = RegExp('<path fill="#ff0000"|<use href="#embed-');
    expect([for (final group in _faintGroups(svg)) [for (final mark in marks.allMatches(group)) mark[0]!.startsWith('<use')]],
        [[false, true, false], [false, true, false]]);

    for (final (format, colorAt) in await _pdfAndPng(export)) {
      for (final (i, midY) in middles.indexed) {
        final page = '$format page ${i + 1}';
        _expectNearColor(colorAt(edgeX - 60, midY - 50), _cardBlue, '$page old ink behind card');
        _expectNearColor(colorAt(edgeX - 60, midY + 50), _red, '$page new ink over card');
        _expectNearColor(colorAt(edgeX - 160, midY - 50), _red, '$page old ink beside card');
        _expectNearColor(colorAt(edgeX + 60, midY - 50), _blendWhite(_cardBlue, 0.32), '$page faint old ink behind card');
        _expectNearColor(colorAt(edgeX + 60, midY + 50), _blendWhite(_red, 0.32), '$page faint new ink over card');
        _expectNearColor(colorAt(edgeX + 150, midY - 50), _blendWhite(_red, 0.32), '$page faint old ink beside card');
      }
    }
  });
}

(Rect, Rect) _twoPages({required double zoom}) {
  core.FrameOut frame() => core.frame(width: _viewW, height: _viewH, frameIntervalUs: BigInt.zero);
  core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
  frame();
  core.addPage(afterActive: true);
  core.jumpToPage(index: 0, fitMode: 1);
  core.zoomAt(x: _viewW / 2, y: _viewH / 2, factor: zoom);
  core.pan(dx: 0, dy: _viewH / 2 - frame().pages.first.rectScreen[3]);
  final [first, second] = [for (final page in frame().pages) page.rectScreen];
  return (Rect.fromLTRB(first[0], first[1], first[2], first[3]), Rect.fromLTRB(second[0], second[1], second[2], second[3]));
}

CanvasExport _pagesExport() => CanvasExport(
  snapshot: core.exportSnapshot(viewportW: _viewW, viewportH: _viewH),
  pages: true,
  overlap: HighlighterOverlap.blend,
  screenPng: null,
);

Future<List<(String, int Function(double, double))>> _pdfAndPng(CanvasExport export) async {
  final pdf = await _renderPdfBgra(await export.bytes(const ExportChoice(ExportFormat.pdf, ExportRange.screen)),
      _viewW.toInt(), _viewH.toInt());
  final image = (await decodeUiImage(await export.bytes(const ExportChoice(ExportFormat.png, ExportRange.screen))))!;
  final (width, height) = (image.width, image.height);
  final png = (await image.toByteData())!;
  image.dispose();
  return [
    ('PDF', (x, y) => _rgbAtBgra(pdf, _viewW.toInt(), x.round(), y.round())),
    ('PNG', (x, y) => _rgbAtRgba(png, width, (x * width / _viewW).round(), (y * height / _viewH).round())),
  ];
}

List<String> _faintGroups(String svg) {
  final groups = <String>[];
  for (var rest = svg; rest.contains('<g opacity="0.32">');) {
    final (group, end) = _groupBody(rest, '<g opacity="0.32">');
    groups.add(group);
    rest = rest.substring(end);
  }
  return groups;
}

(String, int) _groupBody(String svg, String opening) {
  final start = svg.indexOf(opening);
  final bodyStart = start + opening.length;
  var depth = 1;
  var i = bodyStart;
  while (depth > 0) {
    final open = svg.indexOf('<g', i);
    final close = svg.indexOf('</g>', i);
    if (open != -1 && open < close) {
      depth++;
      i = open + 2;
    } else {
      depth--;
      if (depth == 0) return (svg.substring(bodyStart, close), close + 4);
      i = close + 4;
    }
  }
  throw StateError('Unclosed $opening');
}
