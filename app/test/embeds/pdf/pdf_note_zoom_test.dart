import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_reading.dart';
import 'package:canvelis/embeds/pdf_tool_button.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pills.dart';
import '../../support/pump.dart';

final _noteField = find.byKey(const ValueKey('pdf-note'));
final _commentField = find.byKey(const ValueKey('pdf-comment'));
final _popup = find.byKey(const ValueKey('pdf-popup'));
final _row = find.byKey(const ValueKey('pdf-row-menu'));
final _tool = find.byKey(const ValueKey('pdf-tool'));
final _pin = find.byTooltip('Read note');

int _addKept({List<double> rect = const [300, 150, 540, 500]}) {
  final id = core.addPdf(name: 'Reading', original: false, link: 'reading.pdf', pages: [(2, 7)], rect: rect)!;
  core.keepPdfMarksInCanvas(id: id, stay: true);
  return id;
}

void _seedHighlight(int id, {String comment = 'First'}) {
  expect(
    RustEngine().changePdfMarks(id, remove: [], add: [
      AddPdfMark(2, PdfTextMark(
        id: PdfMark.newId(),
        color: 0xFFFFD63C,
        kind: PdfTextMarkKind.highlight,
        lines: const [(left: .2, top: .25, right: .6, bottom: .29)],
        words: 'Sample',
        comment: comment,
      )),
    ]),
    isTrue,
  );
}

String _highlightComment(int id) =>
    (RustEngine().pdfMarks(id).where((m) => m.mark is PdfTextMark).single.mark as PdfTextMark).comment;

void _seedSticky(int id, {String text = 'Saved'}) {
  expect(
    RustEngine().changePdfMarks(id, remove: [], add: [
      AddPdfMark(2, PdfNoteMark(
        id: PdfMark.newId(),
        color: 0xFFC98A00,
        at: (x: .3, y: .4),
        text: text,
      )),
    ]),
    isTrue,
  );
}

Future<void> _openThemed(WidgetTester tester, {bool dark = false, Size size = desktop, PdfTool pdfTool = PdfTool.select}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
    home: CanvasScreen(
      inkLayer: false,
      canvasIdHex: 'c1',
      settings: DeviceSettings(canvasFolder: folder.path, defaultPdfTool: pdfTool),
    ),
  ));
  await wait(tester, 10);
}

PdfReading _reading(WidgetTester tester, int id) =>
    tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.readingOf(id)!;

Future<void> _openMode(WidgetTester tester, String mode, int id) async {
  if (mode == 'pinned') {
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
  } else if (mode == 'column') {
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfLength(id: id, height: 4200), isTrue);
  }
  await open(tester);
  if (mode == 'pinned') {
    await revealControl(tester, find.text('Use'));
    await tester.tap(find.text('Use'));
    await wait(tester, 6);
  }
}

Future<void> _resetPdfView(WidgetTester tester, PdfReading reading) async {
  reading.scroll?.goTo((page: 2, down: 0, across: 0, zoom: 1));
  reading.redraw();
  await wait(tester, 3);
}

Future<void> _pdfCtrlWheel(WidgetTester tester, Offset at, double dy) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  final mouse = TestPointer(3, PointerDeviceKind.mouse)..hover(at);
  await tester.sendEventToBinding(mouse.scroll(Offset(0, dy)));
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await wait(tester, 4);
}

Future<void> _trackpadPinch(WidgetTester tester, Offset at, double scale) async {
  final pad = TestPointer(4, PointerDeviceKind.trackpad);
  await tester.sendEventToBinding(pad.panZoomStart(at));
  await tester.sendEventToBinding(pad.panZoomUpdate(at, scale: scale));
  await tester.sendEventToBinding(pad.panZoomEnd());
  await wait(tester, 4);
}

Future<void> _fingerPinch(WidgetTester tester, Offset at) async {
  final first = await tester.startGesture(at - const Offset(30, 0), pointer: 10);
  final second = await tester.startGesture(at + const Offset(30, 0), pointer: 11);
  await first.moveBy(const Offset(-25, 0));
  await second.moveBy(const Offset(25, 0));
  await second.up();
  await first.up();
  await wait(tester, 4);
}

Future<void> _canvasWheel(WidgetTester tester, Offset at, double dy) async {
  final mouse = TestPointer(5, PointerDeviceKind.mouse)..hover(at);
  await tester.sendEventToBinding(mouse.scroll(Offset(0, dy)));
  await wait(tester, 4);
}

Future<void> _openHighlightMenu(WidgetTester tester, int id) async {
  final reading = _reading(tester, id);
  final viewRect = reading.columnView ?? tester.getRect(find.byType(PdfPagesView));
  final spot = reading.scroll!.visible.first;
  final start = viewRect.topLeft + Offset(spot.left + spot.width * .15, spot.top + spot.height * .08);
  await tester.dragFrom(start, Offset(spot.width * .35, spot.height * .05), kind: PointerDeviceKind.mouse);
  await wait(tester, 6);
  expect(_popup, findsOneWidget);
}

Future<void> _selectHighlight(WidgetTester tester, int id) async {
  final reading = _reading(tester, id);
  final viewRect = reading.columnView ?? tester.getRect(find.byType(PdfPagesView));
  final spot = reading.scroll!.visible.first;
  final at = viewRect.topLeft + Offset(spot.left + spot.width * .4, spot.top + spot.height * .27);
  await click(tester, at);
  expect(find.byTooltip('Remove'), findsOneWidget);
}

Future<Color> _sampleCustomPaintColor(WidgetTester tester, CustomPaint widget) async {
  return (await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    widget.painter!.paint(Canvas(recorder), const Size.square(24));
    final picture = recorder.endRecording();
    final image = await picture.toImage(24, 24);
    final data = (await image.toByteData())!;
    final offset = (14 * 24 + 12) * 4;
    picture.dispose();
    image.dispose();
    return Color.fromARGB(data.getUint8(offset + 3), data.getUint8(offset), data.getUint8(offset + 1), data.getUint8(offset + 2));
  }))!;
}

void main() {
  setUpPdfWindows();

  for (final mode in ['floating', 'pinned']) {
    for (final gesture in ['ctrl-wheel', 'trackpad', 'pinch']) {
      testWidgets('PDF $gesture zoom closes sticky and highlight notes keeping words in one undo on $mode', (tester) async {
        final id = _addKept();
        _seedHighlight(id, comment: 'Initial');
        await _openMode(tester, mode, id);
        Future<void> zoom() {
          final onPage = tester.getRect(find.byType(PdfPagesView)).topLeft + const Offset(60, 60);
          return switch (gesture) {
            'ctrl-wheel' => _pdfCtrlWheel(tester, onPage, -120),
            'trackpad' => _trackpadPinch(tester, onPage, 1.4),
            _ => _fingerPinch(tester, onPage),
          };
        }

        final beforeNew = core.debugSessionStats().undoLen;
        _reading(tester, id).marking.addNoteAt((index: 0, x: .4, y: .4));
        await wait(tester, 3);
        expect(_noteField, findsOneWidget);
        await tester.enterText(_noteField, 'Kept sticky');
        await zoom();
        expect(_noteField, findsNothing);
        expect(core.debugSessionStats().undoLen, beforeNew + BigInt.one);
        expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note).single.text, 'Kept sticky');
        await undo(tester);
        expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note), isEmpty);

        if (mode == 'pinned') {
          core.fitAll();
          coreChanged(tester);
          await wait(tester, 4);
          await openPill(tester, id);
          if (find.text('Use').evaluate().isNotEmpty) {
            await tester.tap(find.text('Use'));
            await wait(tester, 5);
          }
        }
        final reading2 = _reading(tester, id);
        await _resetPdfView(tester, reading2);
        final beforeEmpty = core.debugSessionStats().undoLen;
        reading2.marking.addNoteAt((index: 0, x: .4, y: .4));
        await wait(tester, 3);
        await tester.enterText(_noteField, '   ');
        await zoom();
        expect(_noteField, findsNothing);
        expect(core.debugSessionStats().undoLen, beforeEmpty);
        expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note), isEmpty);

        if (mode == 'pinned') {
          core.fitAll();
          coreChanged(tester);
          await wait(tester, 4);
          await openPill(tester, id);
          if (find.text('Use').evaluate().isNotEmpty) {
            await tester.tap(find.text('Use'));
            await wait(tester, 5);
          }
        }
        await _resetPdfView(tester, _reading(tester, id));
        final beforeComment = core.debugSessionStats().undoLen;
        await tester.tapAt(tester.getCenter(_pin));
        await wait(tester, 3);
        expect(_commentField, findsOneWidget);
        await tester.enterText(_commentField, 'Updated note');
        await zoom();
        expect(_commentField, findsNothing);
        expect(core.debugSessionStats().undoLen, beforeComment + BigInt.one);
        expect(_highlightComment(id), 'Updated note');
        await undo(tester);
        expect(_highlightComment(id), 'Initial');

        await close(tester);
      });
    }

    testWidgets('PDF zoom closes selected text bar, mark edit bar and highlight colour menu on $mode', (tester) async {
      final id = _addKept();
      _seedHighlight(id, comment: '');
      await _openMode(tester, mode, id);
      final center = tester.getCenter(find.byType(PdfPagesView));

      await _openHighlightMenu(tester, id);
      await tester.tap(find.byTooltip('Highlight color'));
      await wait(tester, 2);
      expect(_row, findsOneWidget);
      await _pdfCtrlWheel(tester, center, -120);
      expect(_row, findsNothing);
      expect(_popup, findsNothing);

      await _resetPdfView(tester, _reading(tester, id));
      await _selectHighlight(tester, id);
      await _pdfCtrlWheel(tester, center, 120);
      expect(_popup, findsNothing);

      await close(tester);
    });
  }

  for (final mode in ['pinned', 'column', 'floating']) {
    testWidgets('canvas zoom closes sticky note, highlight note, selection bar, edit bar and colour menu on $mode', (tester) async {
      final id = _addKept();
      _seedHighlight(id, comment: 'Initial');
      await _openMode(tester, mode, id);
      const outside = Offset(100, 400);

      if (mode == 'column') {
        await revealControl(tester, find.byTooltip('Select'));
        await tester.tap(find.byTooltip('Select'));
        await wait(tester, 2);
      }
      await _openHighlightMenu(tester, id);
      await tester.tap(find.byTooltip('Highlight color'));
      await wait(tester, 2);
      expect(_row, findsOneWidget);
      core.zoomAt(x: 600, y: 400, factor: 1.25);
      coreChanged(tester);
      await wait(tester, 4);
      expect(_row, findsNothing);
      expect(_popup, findsNothing);
      if (mode == 'pinned') expect(gripOf(id), findsNothing);
      core.zoomAt(x: 600, y: 400, factor: 1 / 1.25);
      coreChanged(tester);
      await wait(tester, 4);
      if (mode == 'pinned') {
        await revealControl(tester, find.text('Use'));
        await tester.tap(find.text('Use'));
        await wait(tester, 5);
      }

      await _selectHighlight(tester, id);
      core.zoomAt(x: 600, y: 400, factor: .8);
      coreChanged(tester);
      await wait(tester, 4);
      expect(_popup, findsNothing);
      if (mode == 'pinned') expect(gripOf(id), findsNothing);
      core.zoomAt(x: 600, y: 400, factor: 1 / .8);
      coreChanged(tester);
      await wait(tester, 4);
      if (mode == 'pinned') {
        await revealControl(tester, find.text('Use'));
        await tester.tap(find.text('Use'));
        await wait(tester, 5);
      }

      final beforeSticky = core.debugSessionStats().undoLen;
      _reading(tester, id).marking.addNoteAt((index: 0, x: .4, y: .4));
      await wait(tester, 3);
      expect(_noteField, findsOneWidget);
      await tester.enterText(_noteField, 'Canvas sticky');
      await _canvasWheel(tester, outside, -120);
      expect(_noteField, findsNothing);
      if (mode == 'pinned') expect(gripOf(id), findsNothing);
      expect(core.debugSessionStats().undoLen, beforeSticky + BigInt.one);
      expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note).single.text, 'Canvas sticky');
      await undo(tester);
      expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note), isEmpty);
      if (mode == 'pinned') {
        core.fitAll();
        coreChanged(tester);
        await wait(tester, 4);
        await revealControl(tester, find.text('Use'));
        await tester.tap(find.text('Use'));
        await wait(tester, 5);
      }

      final beforeEmpty = core.debugSessionStats().undoLen;
      _reading(tester, id).marking.addNoteAt((index: 0, x: .45, y: .45));
      await wait(tester, 3);
      await tester.enterText(_noteField, '  ');
      core.zoomAt(x: 600, y: 400, factor: .8);
      coreChanged(tester);
      await wait(tester, 4);
      expect(_noteField, findsNothing);
      if (mode == 'pinned') expect(gripOf(id), findsNothing);
      expect(core.debugSessionStats().undoLen, beforeEmpty);
      if (mode == 'pinned') {
        await revealControl(tester, find.text('Use'));
        await tester.tap(find.text('Use'));
        await wait(tester, 5);
      }

      final beforeComment = core.debugSessionStats().undoLen;
      await tester.tapAt(tester.getCenter(_pin));
      await wait(tester, 3);
      expect(_commentField, findsOneWidget);
      await tester.enterText(_commentField, 'Canvas comment');
      await _trackpadPinch(tester, outside, 1.3);
      expect(_commentField, findsNothing);
      expect(core.debugSessionStats().undoLen, beforeComment + BigInt.one);
      expect(_highlightComment(id), 'Canvas comment');

      await close(tester);
    });
  }

  for (final trigger in ['pinch', 'ctrl0', 'gauge-track', 'gauge-zoom-in', 'gauge-zoom-out', 'gauge-fit-all']) {
    testWidgets('canvas zoom trigger $trigger closes open note keeping words in one undo', (tester) async {
      final id = _addKept();
      expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
      if (trigger == 'gauge-fit-all') core.zoomAt(x: 500, y: 400, factor: 1.2);
      await open(tester);
      await revealControl(tester, find.text('Use'));
      await tester.tap(find.text('Use'));
      await wait(tester, 6);
      final reading = _reading(tester, id);
      final before = core.debugSessionStats().undoLen;
      reading.marking.addNoteAt((index: 0, x: .4, y: .4));
      await wait(tester, 3);
      await tester.enterText(_noteField, 'Via $trigger');
      switch (trigger) {
        case 'pinch':
          await _fingerPinch(tester, const Offset(110, 400));
        case 'ctrl0':
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await wait(tester, 4);
        case 'gauge-track':
          final track = tester.getRect(find.byKey(const ValueKey('zoom-gauge-track')));
          await tester.tapAt(Offset(track.center.dx, track.top + track.height * .2));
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
          expect(_noteField, findsOneWidget);
          await tester.tap(find.text('Fit everything'));
          await wait(tester, 4);
      }
      expect(_noteField, findsNothing);
      expect(core.debugSessionStats().undoLen, before + BigInt.one);
      expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note).single.text, 'Via $trigger');
      await close(tester);
    });
  }

  testWidgets('scrolling inside a windowed PDF follows the note then closes and saves when offscreen', (tester) async {
    final id = _addKept();
    _seedSticky(id, text: 'Scroll note');
    _seedHighlight(id, comment: 'Scroll comment');
    await open(tester);
    final reading = _reading(tester, id);
    final page = tester.getRect(find.byType(PdfPagesView));
    final spot = reading.scroll!.visible.first;
    final noteAt = page.topLeft + Offset(spot.left + (.3 + .02) * spot.width, spot.top + .4 * spot.height + 10);

    await tester.tapAt(noteAt, kind: PointerDeviceKind.touch);
    await wait(tester, 3);
    expect(_noteField, findsOneWidget);
    await tester.enterText(_noteField, 'Moved note');
    final startTop = tester.getRect(_popup).top;
    final beforeNote = core.debugSessionStats().undoLen;
    reading.scrollBy(0, 60);
    await wait(tester, 3);
    expect(_noteField, findsOneWidget);
    final movedTop = tester.getRect(_popup).top;
    expect(movedTop, closeTo(startTop - 60, 1));
    expect(tester.getRect(_popup).top, greaterThanOrEqualTo(page.top));
    reading.scrollBy(0, 600);
    await wait(tester, 4);
    expect(_noteField, findsNothing);
    expect(core.debugSessionStats().undoLen, beforeNote + BigInt.one);
    expect(core.pdfMarks(id: id).where((m) => m.kind == core.PdfMarkKind.note).single.text, 'Moved note');

    reading.goTo(2);
    await wait(tester, 4);
    await tester.tapAt(tester.getCenter(_pin));
    await wait(tester, 3);
    expect(_commentField, findsOneWidget);
    await tester.enterText(_commentField, 'Moved comment');
    final commentStart = tester.getRect(_popup).top;
    final beforeComment = core.debugSessionStats().undoLen;
    reading.scrollBy(0, 60);
    await wait(tester, 3);
    expect(_commentField, findsOneWidget);
    expect(tester.getRect(_popup).top, closeTo(commentStart - 60, 1));
    reading.scrollBy(0, 600);
    await wait(tester, 4);
    expect(_commentField, findsNothing);
    expect(core.debugSessionStats().undoLen, beforeComment + BigInt.one);
    expect(_highlightComment(id), 'Moved comment');

    await close(tester);
  });

  for (final mode in ['pinned', 'column']) {
    testWidgets('panning without zoom follows the note then closes and saves offscreen on $mode', (tester) async {
      final id = _addKept();
      _seedHighlight(id, comment: 'Pan start');
      await _openMode(tester, mode, id);
      final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      final before = core.debugSessionStats().undoLen;
      await tester.tapAt(tester.getCenter(_pin));
      await wait(tester, 3);
      expect(_commentField, findsOneWidget);
      await tester.enterText(_commentField, 'Pan kept');
      final startTop = tester.getRect(_popup).top;
      core.pan(dx: 0, dy: 50);
      pdfs.frames.changed(FrameReason.view);
      await wait(tester, 4);
      expect(_commentField, findsOneWidget);
      expect(tester.getRect(_popup).top, closeTo(startTop + 50, 1));
      core.pan(dx: 0, dy: -1600);
      pdfs.frames.changed(FrameReason.view);
      await wait(tester, 4);
      expect(_commentField, findsNothing);
      expect(core.debugSessionStats().undoLen, before + BigInt.one);
      expect(_highlightComment(id), 'Pan kept');
      await close(tester);
    });
  }

  for (final dark in [false, true]) {
    testWidgets('PDF tool menu and bar button show the shared eraser picture in ${dark ? 'dark' : 'light'} mode', (tester) async {
      _addKept();
      await _openThemed(tester, dark: dark, pdfTool: PdfTool.select);
      final tokens = dark ? BrandTokens.dark : BrandTokens.light;
      await revealControl(tester, _tool);
      await tester.tap(_tool);
      await wait(tester, 2);
      expect(find.byIcon(Icons.auto_fix_normal), findsNothing);
      final menuEraser = find.descendant(of: _row, matching: find.byTooltip('Eraser'));
      final unselectedPaint = tester.widget<CustomPaint>(
        find.descendant(of: menuEraser, matching: find.byWidgetPredicate((w) => w is CustomPaint && w.size == const Size.square(24))),
      );
      expect(await _sampleCustomPaintColor(tester, unselectedPaint), tokens.ink);
      await tester.tap(menuEraser);
      await wait(tester, 2);

      expect(find.byIcon(Icons.auto_fix_normal), findsNothing);
      final barEraser = tester.widget<CustomPaint>(
        find.descendant(of: _tool, matching: find.byWidgetPredicate((w) => w is CustomPaint && w.size == const Size.square(24))),
      );
      expect(await _sampleCustomPaintColor(tester, barEraser), tokens.ink);

      await revealControl(tester, _tool);
      await tester.tap(_tool);
      await wait(tester, 2);
      expect(find.byIcon(Icons.auto_fix_normal), findsNothing);
      final selectedPaint = tester.widget<CustomPaint>(
        find.descendant(of: menuEraser, matching: find.byWidgetPredicate((w) => w is CustomPaint && w.size == const Size.square(24))),
      );
      expect(await _sampleCustomPaintColor(tester, selectedPaint), tokens.actionFill);
      expect(find.byType(PdfToolButton), findsOneWidget);
      await close(tester);
    });
  }
}
