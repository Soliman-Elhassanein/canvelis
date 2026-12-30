import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/ai/answer.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/canvas/adapters/web_blocking.dart';
import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_panel.dart';
import 'package:canvelis/embeds/pdf_reading.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/embeds/visual_box.dart';
import 'package:canvelis/embeds/visual_prompt.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/screens/canvas_controls.dart' show SelectionActionBar;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pdf_windows.dart';
import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart' show loadTextFonts;

const _visualCode = '<!doctype html><html><body><p>Hello</p></body></html>';

class _FakeWebPage extends WebPage {
  _FakeWebPage(super.address);

  void load() {
    started();
    follow(address: address, loading: false, canGoBack: false);
  }

  @override
  void go(String address) => load();
  @override
  void back() {}
  @override
  void forward() {}
  @override
  void reload() => load();
  @override
  void stop() {}
  @override
  void show(bool visible) {}
  @override
  void rest() {}
  @override
  void wake() {}
}

class _FakeSealedPage extends SealedPage {
  _FakeSealedPage(super.code);

  @override
  void resize(int width, int height, double scale) {}
}

class _FakeAiClient extends AiClient {
  StreamController<VisualEvent>? stream;
  int calls = 0;

  @override
  Stream<VisualEvent> generate(
    VisualRequest request, {
    String key = '',
    String? address,
    Future<String?> Function(String)? checkPage,
  }) {
    calls++;
    final controller = stream = StreamController<VisualEvent>();
    return controller.stream;
  }
}

final _noteField = find.byKey(const ValueKey('pdf-note'));
final _rowMenu = find.byKey(const ValueKey('pdf-row-menu'));
final _toolBtn = find.byKey(const ValueKey('pdf-tool'));
final _searchField = find.byKey(const ValueKey('pdf-search-field'));
final _ring = find.byKey(const ValueKey('pinned-ring'));
final _shotKey = GlobalKey();

core.FrameOut _frame() => core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
core.EmbedFrame _card(int id) => _frame().pinned.firstWhere((e) => e.id == id);

Future<Uint8List> _solidPng(WidgetTester tester, {int width = 400, int height = 300}) async =>
    (await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(const Color(0xFF2B6CB0), BlendMode.src);
      final image = await recorder.endRecording().toImage(width, height);
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      image.dispose();
      return bytes;
    }))!;

Future<void> _openScreen(
  WidgetTester tester, {
  PdfTool pdfTool = PdfTool.select,
  bool minimapVisible = false,
  WebPage Function(String)? startPage,
  SealedPage Function(String)? startVisual,
}) async {
  tester.view
    ..physicalSize = desktop
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: CanvelisTheme.light(),
    builder: (_, child) => RepaintBoundary(key: _shotKey, child: child!),
    home: CanvasScreen(
      inkLayer: false,
      canvasIdHex: 'c1',
      startPage: startPage ?? (address) => _FakeWebPage(address)..load(),
      startVisual: startVisual ?? _FakeSealedPage.new,
      settings: DeviceSettings(
        canvasFolder: folder.path,
        defaultPdfTool: pdfTool,
        penPopupShown: true,
        minimapVisible: minimapVisible,
        seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
      ),
    ),
  ));
  await wait(tester, 8);
}

PinnedEmbeds _pinnedWidget(WidgetTester tester) => tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds));

PdfReading _reading(WidgetTester tester, int id) => _pinnedWidget(tester).inUse.pdfs.readingOf(id)!;

Future<void> _zoomToWidth(WidgetTester tester, int id, double targetWidth) async {
  final rect = _card(id).pictureRect;
  final anchor = Offset(rect.center.dx, rect.top.clamp(0.0, desktop.height / 2));
  core.zoomAt(x: anchor.dx, y: anchor.dy, factor: targetWidth / rect.width);
  coreChanged(tester);
  await wait(tester, 4);
}

void _checkHandlesOnBox(WidgetTester tester, int id, Rect box, {required String label}) {
  final resize = find.byKey(ValueKey('pinned-resize-$id'));
  final scale = find.byKey(ValueKey('pinned-scale-$id'));
  expect(resize, findsOneWidget, reason: '$label resize present');
  expect((tester.getCenter(resize) - box.bottomRight).distance, lessThanOrEqualTo(1.5), reason: '$label resize corner');
  expect(scale, findsOneWidget, reason: '$label scale present');
  expect((tester.getCenter(scale) - box.bottomLeft).distance, lessThanOrEqualTo(1.5), reason: '$label scale corner');
}

void _checkNoBarOrHandles(int id, {required String label}) {
  expect(pillOf(id), findsNothing, reason: '$label pill hidden');
  expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing, reason: '$label resize hidden');
  expect(find.byKey(ValueKey('pinned-scale-$id')), findsNothing, reason: '$label scale hidden');
}

Future<int> _addImage(WidgetTester tester, Rect at) async {
  final png = await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes());
  final ticket = core.beginAddImages();
  final intake = (await tester.runAsync(() => core.intakeBytes(bytes: png!, budgetLeft: core.addBudget(ticket: ticket))))!;
  final id = core.addImages(ticket: ticket, items: [intake.item!]).added.single;
  expect(core.resizePinnedEmbed(id: id, rect: [at.left, at.top, at.width, at.height], commit: true), isTrue);
  return id;
}

Future<int> _addPdf({required bool fullLength, Rect at = const Rect.fromLTWH(300, 150, 540, 500)}) async {
  final id = core.addPdf(
    name: 'Reading',
    original: false,
    link: 'reading.pdf',
    pages: const [(0, 12)],
    rect: [at.left, at.top, at.width, at.height],
  )!;
  core.keepPdfMarksInCanvas(id: id, stay: true);
  expect(core.pinEmbed(id: id, shown: [at.left, at.top, at.width, at.height]), isTrue);
  if (fullLength) expect(core.setPdfLength(id: id, height: 5733), isTrue);
  return id;
}

Future<int> _addWeb(WidgetTester tester, Rect at) async {
  final png = await _solidPng(tester);
  final id = core.addWeb(name: 'site.example', address: 'https://site.example/', rect: [at.left, at.top, at.width, at.height])!;
  expect(core.pinWeb(id: id, shown: [at.left, at.top, at.width, at.height], png: png), isTrue);
  return id;
}

int _addText(Offset at, {String text = 'Sample text box', double width = 200}) {
  final layout = TextBoxLayout(text, color: darkTextColor, size: 20, width: width);
  expect(core.startText(x: at.dx, y: at.dy), isTrue);
  final id = core.addStyledText(
    text: text,
    color: darkTextColor.toARGB32(),
    size: 20,
    wrap: 0,
    width: layout.box.width,
    height: layout.box.height,
  )!;
  layout.dispose();
  return id;
}

int _addPage(Rect at) => core.addTypedPage(
  name: 'Lab notes',
  text: '# Heading\n\nSome notes here.',
  images: const [],
  rect: [at.left, at.top, at.width, at.height],
)!;

int _addVisual(Rect at) {
  final id = core.addVisual(name: 'Counter', code: _visualCode, rect: [at.left, at.top, at.width, at.height]);
  expect(core.pinEmbed(id: id, shown: [at.left, at.top, at.width, at.height]), isTrue);
  return id;
}

Future<void> _canvasWheel(WidgetTester tester, Offset at, double dy) async {
  final mouse = TestPointer(5, PointerDeviceKind.mouse)..hover(at);
  await tester.sendEventToBinding(mouse.scroll(Offset(0, dy)));
  await wait(tester, 4);
}

Future<void> _fingerPinch(WidgetTester tester, Offset at) async {
  final first = await tester.startGesture(at - const Offset(30, 0), pointer: 12);
  final second = await tester.startGesture(at + const Offset(30, 0), pointer: 13);
  await first.moveBy(const Offset(-25, 0));
  await second.moveBy(const Offset(25, 0));
  await second.up();
  await first.up();
  await wait(tester, 4);
}

Future<void> _trackpadPinch(WidgetTester tester, Offset at, double scale) async {
  final pad = TestPointer(6, PointerDeviceKind.trackpad);
  await tester.sendEventToBinding(pad.panZoomStart(at));
  await tester.sendEventToBinding(pad.panZoomUpdate(at, scale: scale));
  await tester.sendEventToBinding(pad.panZoomEnd());
  await wait(tester, 4);
}

Future<void> _capture(WidgetTester tester, String name) async {
  final dir = Platform.environment['NOTE_ZOOM_PICTURES'];
  if (dir == null) return;
  final boundary = _shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = (await tester.runAsync(() => boundary.toImage(pixelRatio: 1)))!;
  final bytes = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.png)))!;
  image.dispose();
  File('$dir/$name.png').writeAsBytesSync(bytes.buffer.asUint8List());
}

void main() {
  setUpAll(loadTextFonts);
  setUpPdfWindows();

  testWidgets('corner handles stay on each embed corner at normal and narrow zooms and hide with the bar', (tester) async {
    final kinds = <String, ({
      Future<int> Function() add,
      bool column,
      double normal,
      double narrow,
      double tiny,
    })>{
      'picture': (
        add: () => _addImage(tester, const Rect.fromLTWH(350, 200, 360, 260)),
        column: false,
        normal: 360,
        narrow: 100,
        tiny: 30,
      ),
      'pdf-window': (
        add: () => _addPdf(fullLength: false),
        column: false,
        normal: 540,
        narrow: 100,
        tiny: 30,
      ),
      'pdf-column': (
        add: () => _addPdf(fullLength: true),
        column: true,
        normal: 400,
        narrow: 100,
        tiny: 30,
      ),
      'website': (
        add: () => _addWeb(tester, const Rect.fromLTWH(350, 180, 400, 300)),
        column: false,
        normal: 400,
        narrow: 100,
        tiny: 30,
      ),
      'text': (
        add: () async => _addText(const Offset(350, 220)),
        column: false,
        normal: 200,
        narrow: 120,
        tiny: 8,
      ),
      'page': (
        add: () async => _addPage(const Rect.fromLTWH(350, 180, 420, 300)),
        column: false,
        normal: 420,
        narrow: 128,
        tiny: 30,
      ),
      if (Platform.isLinux)
        'visual': (
          add: () async => _addVisual(const Rect.fromLTWH(350, 180, 400, 280)),
          column: false,
          normal: 400,
          narrow: 100,
          tiny: 30,
        ),
      if (Platform.isLinux)
        'visual-draft': (
          add: () async => core.addVisualDraft(rect: [350, 180, 360, 216]),
          column: false,
          normal: 360,
          narrow: 100,
          tiny: 30,
        ),
    };

    for (final entry in kinds.entries) {
      final kind = entry.key;
      final spec = entry.value;
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
      final id = await spec.add();
      await _openScreen(tester);
      if (spec.column) await pumpWork(tester, () => _reading(tester, id).scroll != null);

      for (final (stage, targetWidth) in [('normal', spec.normal), ('narrow', spec.narrow)]) {
        await _zoomToWidth(tester, id, targetWidth);
        if (!spec.column) {
          core.selectEmbeds(ids: [id]);
          coreChanged(tester);
          await wait(tester, 3);
        }
        final embed = _card(id);
        final rect = embed.pictureRect;
        final box = spec.column
            ? Rect.fromLTWH(
                rect.left,
                rect.top,
                rect.width,
                _reading(tester, id).scroll!.layout.slotHeight(0) * rect.width,
              )
            : rect;
        expect(pillOf(id), findsOneWidget, reason: '$kind $stage $rect');
        await openPill(tester, id);
        expect(gripOf(id), findsOneWidget, reason: '$kind $stage bar exists');
        _checkHandlesOnBox(tester, id, box, label: '$kind $stage');
      }

      await _zoomToWidth(tester, id, spec.tiny);
      if (!spec.column) {
        core.selectEmbeds(ids: [id]);
        coreChanged(tester);
        await wait(tester, 3);
      }
      _checkNoBarOrHandles(id, label: '$kind tiny');

      await close(tester);
    }
  });

  testWidgets('dragging narrow corner handles still resizes a full-length PDF and a pinned image', (tester) async {
    final pdfId = await _addPdf(fullLength: true, at: const Rect.fromLTWH(350, 140, 360, 440));
    await _openScreen(tester);
    await pumpWork(tester, () => _reading(tester, pdfId).scroll != null);
    await _zoomToWidth(tester, pdfId, 100);
    await openPill(tester, pdfId);
    final beforePdf = _card(pdfId).pictureRect;
    final pdfCorner = find.byKey(ValueKey('pinned-resize-$pdfId'));
    await tester.drag(pdfCorner, const Offset(40, 50), kind: PointerDeviceKind.mouse);
    await wait(tester, 4);
    final afterPdf = _card(pdfId).pictureRect;
    expect(afterPdf.width, greaterThan(beforePdf.width + 10));
    expect(afterPdf.height / afterPdf.width, closeTo(beforePdf.height / beforePdf.width, 1e-6));
    await close(tester);

    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final imgId = await _addImage(tester, const Rect.fromLTWH(350, 200, 360, 260));
    await _openScreen(tester);
    await _zoomToWidth(tester, imgId, 90);
    core.selectEmbeds(ids: [imgId]);
    coreChanged(tester);
    await wait(tester, 3);
    final beforeImg = _card(imgId).pictureRect;
    await tester.drag(find.byKey(ValueKey('pinned-resize-$imgId')), const Offset(40, 20), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    final stretched = _card(imgId).pictureRect;
    expect(stretched.width, greaterThan(beforeImg.width + 20));
    core.selectEmbeds(ids: [imgId]);
    coreChanged(tester);
    await wait(tester, 3);
    await tester.drag(find.byKey(ValueKey('pinned-scale-$imgId')), const Offset(-30, 15), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(_card(imgId).pictureRect.width, greaterThan(stretched.width + 10));
    await close(tester);
  });

  testWidgets('capture full-length PDF corner handles at three zooms', (tester) async {
    final id = await _addPdf(fullLength: true, at: const Rect.fromLTWH(360, 120, 380, 500));
    await _openScreen(tester);
    await _zoomToWidth(tester, id, 380);
    await openPill(tester, id);
    await _capture(tester, 'full-length-zoom-normal');
    await _zoomToWidth(tester, id, 100);
    await openPill(tester, id);
    await _capture(tester, 'full-length-zoom-narrow');
    await _zoomToWidth(tester, id, 30);
    await _capture(tester, 'full-length-zoom-tiny');
    await close(tester);
  }, skip: Platform.environment['NOTE_ZOOM_PICTURES'] == null);

  for (final trigger in [
    'wheel',
    'pinch',
    'trackpad',
    'ctrl0',
    'gauge-track',
    'gauge-zoom-in',
    'gauge-zoom-out',
    'gauge-fit-all',
    'view-back',
    'minimap-wheel',
    'minimap-fit-all',
    'bookmark-jump',
  ]) {
    testWidgets('canvas zoom trigger $trigger releases an in-use pinned PDF cleanly', (tester) async {
      final id = await _addPdf(fullLength: false);
      if (trigger == 'bookmark-jump') {
        expect(core.saveBookmark(name: 'Far'), isNull);
        core.zoomAt(x: 500, y: 400, factor: 1.5);
      } else if (trigger == 'gauge-fit-all' || trigger == 'minimap-fit-all') {
        core.zoomAt(x: 500, y: 400, factor: 1.2);
      } else if (trigger == 'view-back') {
        core.zoomAt(x: 500, y: 400, factor: 1.4);
        core.fitAll();
      }
      await _openScreen(tester, minimapVisible: trigger.startsWith('minimap'));
      await openPill(tester, id);
      await tester.tapAt(tester.getCenter(find.byType(PdfPagesView)), kind: PointerDeviceKind.mouse);
      await wait(tester, 5);
      expect(find.byType(PdfPagesView), findsOneWidget);
      expect(_ring, findsOneWidget);
      await revealControl(tester, find.byTooltip('Contents and marks'));
      await tester.tap(find.byTooltip('Contents and marks'));
      await wait(tester, 3);
      await revealControl(tester, find.byTooltip('Search'));
      await tester.tap(find.byTooltip('Search'));
      await wait(tester, 3);
      await revealControl(tester, _toolBtn);
      expect(_toolBtn.hitTestable(), findsOneWidget);
      await tester.tap(_toolBtn);
      await wait(tester, 3);
      expect(_rowMenu, findsOneWidget);
      expect(find.byType(PdfPanel), findsOneWidget);
      expect(_searchField, findsOneWidget);

      final reading = _reading(tester, id);
      final beforeUndo = core.debugSessionStats().undoLen;
      reading.marking.addNoteAt((index: 0, x: .4, y: .4));
      await wait(tester, 3);
      await tester.enterText(_noteField, 'Via $trigger');

      switch (trigger) {
        case 'wheel':
          await _canvasWheel(tester, const Offset(100, 400), -120);
        case 'pinch':
          await _fingerPinch(tester, const Offset(100, 400));
        case 'trackpad':
          await _trackpadPinch(tester, const Offset(100, 400), 1.3);
        case 'ctrl0':
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await wait(tester, 4);
        case 'gauge-track':
          final track = tester.getRect(find.byKey(const ValueKey('zoom-gauge-track')));
          final gauge = core.zoomGauge();
          final lo = gauge.minLog10 ?? -1.0;
          final hi = gauge.maxLog10 ?? (math.log(16) / math.ln10 + 1);
          final frac = ((hi + 0.2) / (hi - lo)).clamp(0.05, 0.95);
          await tester.tapAt(Offset(track.center.dx, track.top + track.height * frac));
          await wait(tester, 4);
        case 'gauge-zoom-in':
          await tester.tap(find.byTooltip('Zoom in'));
          await wait(tester, 4);
        case 'gauge-zoom-out':
          await tester.tap(find.byTooltip('Zoom out'));
          await wait(tester, 4);
        case 'gauge-fit-all':
          await tester.tap(find.byKey(const ValueKey('gauge-menu')));
          await wait(tester, 2);
          await tester.tap(find.text('Fit everything'));
          await wait(tester, 4);
        case 'view-back':
          expect(core.viewBack(), isTrue);
          coreChanged(tester);
          await wait(tester, 4);
        case 'minimap-wheel':
          await _canvasWheel(tester, tester.getCenter(find.byKey(const ValueKey('minimap-card'))), -120);
        case 'minimap-fit-all':
          await tester.tap(find.byKey(const ValueKey('minimap-expand')));
          await wait(tester, 3);
          await tester.tap(find.text('Fit all'));
          await wait(tester, 4);
        case 'bookmark-jump':
          expect(core.jumpToBookmark(index: 0), isTrue);
          coreChanged(tester);
          await wait(tester, 4);
      }

      expect(gripOf(id), findsNothing, reason: '$trigger closed the pill');
      expect(_pinnedWidget(tester).inUse.pdfs.focused, isNull);
      expect(_ring, findsNothing, reason: '$trigger removed focus ring');
      expect(_rowMenu, findsNothing, reason: '$trigger closed tool menu');
      expect(find.byType(PdfPanel), findsNothing, reason: '$trigger closed panel');
      expect(_searchField, findsNothing, reason: '$trigger closed search');
      expect(_noteField, findsNothing, reason: '$trigger closed note');
      expect(core.debugSessionStats().undoLen, beforeUndo + BigInt.one, reason: '$trigger saved in one undo');
      expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note).single.text, 'Via $trigger');
      await close(tester);
    });
  }

  testWidgets('canvas zoom releases full-length PDF, website, text, typed page, picture and pending visual approval without losing words', (tester) async {
    final colId = await _addPdf(fullLength: true);
    await _openScreen(tester);
    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester, 3);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    await revealControl(tester, _toolBtn);
    await tester.tap(_toolBtn);
    await wait(tester, 3);
    final beforeCol = core.debugSessionStats().undoLen;
    _reading(tester, colId).marking.addNoteAt((index: 0, x: .4, y: .4));
    await wait(tester, 3);
    await tester.enterText(_noteField, 'Column kept');
    core.zoomAt(x: 600, y: 400, factor: 1.25);
    coreChanged(tester);
    await wait(tester, 4);
    expect(_rowMenu, findsNothing);
    expect(find.byType(PdfPanel), findsNothing);
    expect(_searchField, findsNothing);
    expect(_noteField, findsNothing);
    expect(core.debugSessionStats().undoLen, beforeCol + BigInt.one);
    expect(core.pdfMarks(id: colId).where((m) => m.kind == core.PdfMarkKind.note).single.text, 'Column kept');
    await close(tester);

    final hadBlocking = webBlocking.enabled;
    if (!hadBlocking) webBlocking.toggle(1);
    addTearDown(() {
      if (webBlocking.enabled != hadBlocking) webBlocking.toggle(1);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final webId = await _addWeb(tester, const Rect.fromLTWH(350, 180, 460, 320));
    await _openScreen(tester);
    await tester.tapAt(_card(webId).pictureRect.center);
    await wait(tester, 4);
    expect(_pinnedWidget(tester).inUse.websites.used, webId);
    await revealControl(tester, find.byTooltip('Website blocking'));
    await tester.tap(find.byTooltip('Website blocking'));
    await wait(tester, 3);
    expect(find.textContaining('Turn off blocking'), findsOneWidget);
    core.zoomAt(x: 200, y: 200, factor: 1.3);
    coreChanged(tester);
    await wait(tester, 4);
    expect(_pinnedWidget(tester).inUse.websites.used, isNull);
    expect(_ring, findsNothing);
    expect(find.textContaining('Turn off blocking'), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$webId')), findsNothing);
    await close(tester);

    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    await _openScreen(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await wait(tester, 2);
    await tester.tapAt(const Offset(360, 240));
    await wait(tester, 3);
    await tester.enterText(find.byType(TextField), 'Typed words');
    await wait(tester, 2);
    core.zoomAt(x: 200, y: 200, factor: 1.25);
    coreChanged(tester);
    await wait(tester, 4);
    expect(find.byType(TextField), findsNothing);
    final textId = core.listEmbeds().single.id;
    expect(core.textEmbed(id: textId)!.text, 'Typed words');
    core.selectEmbeds(ids: [textId]);
    coreChanged(tester);
    await wait(tester, 3);
    await revealControl(tester, find.byTooltip('Show Markdown'));
    await tester.tap(find.byTooltip('Show Markdown'));
    await wait(tester, 2);
    expect(find.byTooltip('Text background'), findsNothing);
    expect(core.textEmbed(id: textId)!.text, 'Typed words');
    core.zoomAt(x: 200, y: 200, factor: .8);
    coreChanged(tester);
    await wait(tester, 4);
    expect(_rowMenu, findsNothing);
    expect(core.selectionCount(), 0);
    expect(find.byType(SelectionActionBar), findsNothing);

    await tester.tapAt(const Offset(600, 400));
    await wait(tester, 3);
    core.zoomAt(x: 200, y: 200, factor: 1.25);
    coreChanged(tester);
    await wait(tester, 4);
    expect(find.byType(TextField), findsNothing);
    expect(core.listEmbeds(), hasLength(1));
    await close(tester);

    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final pageId = _addPage(const Rect.fromLTWH(320, 160, 420, 300));
    await _openScreen(tester);
    core.selectEmbeds(ids: [pageId]);
    coreChanged(tester);
    await wait(tester, 3);
    await openSettings(tester, pageId);
    await wait(tester, 2);
    expect(find.text('Clone'), findsOneWidget);
    core.zoomAt(x: 150, y: 150, factor: 1.2);
    coreChanged(tester);
    await wait(tester, 4);
    expect(find.text('Clone'), findsNothing);
    expect(core.selectionCount(), 0);
    expect(find.byType(SelectionActionBar), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await wait(tester, 2);
    await tester.tapAt(const Offset(400, 260));
    await wait(tester, 3);
    await tester.enterText(find.byType(TextField), 'Updated page words');
    await wait(tester, 2);
    core.zoomAt(x: 150, y: 150, factor: .85);
    coreChanged(tester);
    await wait(tester, 4);
    expect(find.byType(TextField), findsNothing);
    expect(core.typedPage(id: pageId)!.text, 'Updated page words');
    await close(tester);

    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final imgId = await _addImage(tester, const Rect.fromLTWH(350, 200, 360, 260));
    await _openScreen(tester);
    core.selectEmbeds(ids: [imgId]);
    coreChanged(tester);
    await wait(tester, 3);
    expect(gripOf(imgId), findsOneWidget);
    core.zoomAt(x: 100, y: 100, factor: 1.3);
    coreChanged(tester);
    await wait(tester, 4);
    expect(core.selectionCount(), 0);
    expect(find.byType(SelectionActionBar), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$imgId')), findsNothing);
    await close(tester);

    if (Platform.isLinux) {
      const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async {
        return call.method == 'read' ? 'fake-secret' : null;
      });
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
      final visualId = _addVisual(const Rect.fromLTWH(350, 180, 400, 280));
      await _openScreen(tester);
      final visuals = _pinnedWidget(tester).inUse.visuals!;
      visuals.use(visualId);
      await wait(tester, 4);
      expect(visuals.id, visualId);
      expect(visuals.asking, isTrue);
      core.zoomAt(x: 100, y: 100, factor: 1.25);
      coreChanged(tester);
      await wait(tester, 4);
      expect(visuals.id, isNull);
      expect(_ring, findsNothing);

      visuals.ask(visualId);
      await wait(tester, 4);
      final draft = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft;
      final client = _FakeAiClient();
      draft.client = client;
      await tester.enterText(find.byKey(const ValueKey('visual-words')), 'Make it blue');
      await wait(tester, 2);
      draft.ready = true;
      visuals.send();
      await wait(tester, 3);
      expect(draft.busy, isTrue);
      expect(client.calls, 1);

      core.zoomAt(x: 100, y: 100, factor: .8);
      coreChanged(tester);
      await wait(tester, 4);
      expect(draft.words.text, 'Make it blue');
      expect(draft.busy, isTrue);
      expect(draft.wordsFocus.hasFocus, isFalse);

      client.stream!.add(VisualAnswer('<html><body>Blue</body></html>', 1, 1, null));
      await wait(tester, 6);
      expect(core.visual(id: visualId)!.$1, contains('Blue'));
      await close(tester);
    }
  });

  testWidgets('canvas zoom releases floating windows without closing or moving them', (tester) async {
    final pdfId = core.addPdf(name: 'FloatPdf', original: false, link: 'reading.pdf', pages: const [(0, 6)], rect: const [260, 140, 480, 420])!;
    core.keepPdfMarksInCanvas(id: pdfId, stay: true);
    await _openScreen(tester);
    final before = tester.getRect(find.byKey(ValueKey('floating-picture-$pdfId')));
    final actions = _pinnedWidget(tester).inUse;
    final reading = actions.pdfs.readingOf(pdfId)!;
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    await revealControl(tester, _toolBtn);
    await tester.tap(_toolBtn);
    await wait(tester, 3);
    core.zoomAt(x: 100, y: 400, factor: 1.25);
    coreChanged(tester);
    await wait(tester, 4);
    expect(find.byKey(ValueKey('floating-picture-$pdfId')), findsOneWidget);
    expect(tester.getRect(find.byKey(ValueKey('floating-picture-$pdfId'))), before);

    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    await revealControl(tester, _toolBtn);
    await tester.tap(_toolBtn);
    await wait(tester, 3);
    expect(_rowMenu, findsOneWidget);
    reading.marking.addNoteAt((index: 0, x: .4, y: .4));
    await wait(tester, 3);
    await tester.enterText(_noteField, 'Float note');
    final beforeUndo = core.debugSessionStats().undoLen;

    await _canvasWheel(tester, const Offset(100, 400), 120);
    expect(find.byKey(ValueKey('floating-picture-$pdfId')), findsOneWidget);
    expect(tester.getRect(find.byKey(ValueKey('floating-picture-$pdfId'))), before);
    expect(_rowMenu, findsNothing);
    expect(_searchField, findsNothing);
    expect(_noteField, findsNothing);
    expect(core.debugSessionStats().undoLen, beforeUndo + BigInt.one);
    expect(core.pdfMarks(id: pdfId).where((m) => m.kind == core.PdfMarkKind.note).single.text, 'Float note');
    await close(tester);
  });

  testWidgets('pure pan and inner PDF or website Ctrl+wheel do not let embeds go', (tester) async {
    final pdfId = await _addPdf(fullLength: false);
    await _openScreen(tester);
    await openPill(tester, pdfId);
    await tester.tapAt(tester.getCenter(find.byType(PdfPagesView)), kind: PointerDeviceKind.mouse);
    await wait(tester, 5);
    expect(_ring, findsOneWidget);
    final reading = _reading(tester, pdfId);
    final beforeZoom = core.zoomGauge().currentLog10;
    final pageCenter = tester.getCenter(find.byType(PdfPagesView));
    final pdfZoomBefore = reading.scroll!.zoom;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    final mouse = TestPointer(7, PointerDeviceKind.mouse)..hover(pageCenter);
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -120)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 4);
    expect(reading.scroll!.zoom, greaterThan(pdfZoomBefore));
    expect(core.zoomGauge().currentLog10, closeTo(beforeZoom, 1e-9));
    expect(find.byType(PdfPagesView), findsOneWidget);
    expect(_ring, findsOneWidget);

    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester, 3);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    final pan = await tester.startGesture(const Offset(100, 400), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await pan.moveBy(const Offset(60, 30));
    await pan.up();
    await wait(tester, 4);
    expect(find.byType(PdfPagesView), findsOneWidget);
    expect(find.byType(PdfPanel), findsOneWidget);
    expect(_searchField, findsOneWidget);
    await close(tester);

    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final webId = await _addWeb(tester, const Rect.fromLTWH(350, 180, 460, 320));
    await _openScreen(tester);
    await tester.tapAt(_card(webId).pictureRect.center);
    await wait(tester, 4);
    expect(_pinnedWidget(tester).inUse.websites.used, webId);
    await openPill(tester, webId);
    final webZoomBefore = core.zoomGauge().currentLog10;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    final webMouse = TestPointer(8, PointerDeviceKind.mouse)..hover(_card(webId).pictureRect.center);
    await tester.sendEventToBinding(webMouse.scroll(const Offset(0, -120)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 4);
    expect(core.zoomGauge().currentLog10, closeTo(webZoomBefore, 1e-9));
    expect(_pinnedWidget(tester).inUse.websites.used, webId);
    expect(_ring, findsOneWidget);
    await close(tester);
  });

  testWidgets('canvas zoom lets go of a new visual draft box with handles on its corners', (tester) async {
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async {
      return call.method == 'read' ? 'fake-secret' : null;
    });
    await _openScreen(tester);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await wait(tester, 3);
    await tester.tap(find.text('Add visual'));
    await wait(tester, 4);
    final id = core.listEmbeds().single.id;
    final visuals = _pinnedWidget(tester).inUse.visuals!;
    final draft = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft;
    expect(draft.wordsFocus.hasFocus, isTrue);
    await openPill(tester, id);
    expect(_ring, findsOneWidget);
    _checkHandlesOnBox(tester, id, _card(id).pictureRect, label: 'visual-draft open');

    await tester.tapAt(tester.getCenter(find.text('Paste code')));
    await wait(tester, 2);
    await tester.enterText(find.byKey(const ValueKey('visual-code')), '<div>draft</div>');
    await tester.tapAt(tester.getCenter(find.text('Describe')));
    await wait(tester, 2);
    await tester.enterText(find.byKey(const ValueKey('visual-words')), 'Draw waves');
    await wait(tester, 2);
    core.zoomAt(x: 100, y: 100, factor: 1.25);
    coreChanged(tester);
    await wait(tester, 4);
    expect(visuals.prompt, isNull);
    expect(visuals.pinned, isNull);
    expect(_ring, findsNothing);
    expect(find.byKey(ValueKey('pinned-scale-$id')), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing);
    expect(draft.wordsFocus.hasFocus, isFalse);
    expect(draft.boxFocus.hasFocus, isFalse);
    expect(draft.code.text, '<div>draft</div>');
    expect(draft.words.text, 'Draw waves');

    await tester.tap(find.byKey(const ValueKey('visual-words')));
    await wait(tester, 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 2);
    expect(draft.boxFocus.hasFocus, isTrue);
    await openPill(tester, id);
    expect(_ring, findsOneWidget);
    core.zoomAt(x: 100, y: 100, factor: .85);
    coreChanged(tester);
    await wait(tester, 4);
    expect(draft.boxFocus.hasFocus, isFalse);
    expect(visuals.prompt, isNull);
    expect(visuals.pinned, isNull);
    expect(_ring, findsNothing);
    expect(find.byKey(ValueKey('pinned-scale-$id')), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing);

    visuals.ask(id);
    await wait(tester, 3);
    final client = _FakeAiClient();
    draft.client = client;
    draft.ready = true;
    visuals.send();
    await wait(tester, 3);
    expect(draft.busy, isTrue);
    core.zoomAt(x: 100, y: 100, factor: 1.2);
    coreChanged(tester);
    await wait(tester, 4);
    expect(visuals.prompt, isNull);
    expect(visuals.pinned, isNull);
    expect(_ring, findsNothing);
    expect(find.byKey(ValueKey('pinned-scale-$id')), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing);
    expect(draft.busy, isTrue);
    expect(find.text('Stop'), findsOneWidget);

    client.stream!.add(VisualAnswer('<html><body>Generated</body></html>', 1, 1, null));
    await wait(tester, 6);
    expect(core.visual(id: id)!.$1, contains('Generated'));
    expect(visuals.id, id);
    await openPill(tester, id);
    expect(_ring, findsOneWidget);
    _checkHandlesOnBox(tester, id, _card(id).pictureRect, label: 'visual-generated');
    final generatedPage = visuals.page;
    core.zoomAt(x: 100, y: 100, factor: .85);
    coreChanged(tester);
    await wait(tester, 4);
    expect(visuals.inUse(id), isTrue);
    expect(visuals.page, same(generatedPage));
    expect(_ring, findsNothing);
    expect(find.byKey(ValueKey('pinned-scale-$id')), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await wait(tester, 3);
    await tester.tap(find.text('Add visual'));
    await wait(tester, 4);
    final pastedId = core.listEmbeds().map((e) => e.id).firstWhere((e) => e != id);
    expect(find.byType(VisualBox), findsWidgets);
    await tester.tapAt(tester.getCenter(find.text('Paste code')));
    await wait(tester, 2);
    await tester.enterText(find.byKey(const ValueKey('visual-code')), '<html><body>Pasted</body></html>');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await wait(tester, 4);
    expect(core.visual(id: pastedId)!.$1, contains('Pasted'));
    expect(visuals.id, pastedId);
    await openPill(tester, pastedId);
    expect(_ring, findsOneWidget);
    _checkHandlesOnBox(tester, pastedId, _card(pastedId).pictureRect, label: 'visual-pasted');
    final pastedPage = visuals.page;
    core.zoomAt(x: 100, y: 100, factor: 1.2);
    coreChanged(tester);
    await wait(tester, 4);
    expect(visuals.inUse(pastedId), isTrue);
    expect(visuals.page, same(pastedPage));
    expect(_ring, findsNothing);
    expect(find.byKey(ValueKey('pinned-scale-$pastedId')), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$pastedId')), findsNothing);
    await close(tester);
  }, skip: !Platform.isLinux);
}
