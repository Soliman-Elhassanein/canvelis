import 'dart:convert';

import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_panel.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/highlighter_icon.dart';
import '../../support/pdf_windows.dart';
import '../../support/pills.dart';

const _green = 0xFF34C759;

final _popup = find.byKey(const ValueKey('pdf-popup'));
final _row = find.byKey(const ValueKey('pdf-row-menu'));
final _tool = find.byKey(const ValueKey('pdf-tool'));

Finder _in(Finder where, String tooltip) => find.descendant(of: where, matching: find.byTooltip(tooltip));

Finder _windowBar(int id) => pillOf(id);

Finder _pinnedBar(int id) => pillOf(id);

Rect _pages(WidgetTester tester, [Finder? where]) =>
    tester.getRect(where == null ? find.byType(PdfPagesView) : find.descendant(of: where, matching: find.byType(PdfPagesView)));

Future<void> _choose(WidgetTester tester, String tool, {Finder? bar}) async {
  await revealControl(tester, _tool);
  await tester.tap(bar == null ? _tool : find.descendant(of: bar, matching: _tool));
  await wait(tester, 2);
  if (tool == 'Highlighter') expectHighlighterIcon(_in(_row, tool));
  await tester.tap(_in(_row, tool));
  await wait(tester, 2);
}

Future<void> _drag(WidgetTester tester, Offset from, {PointerDeviceKind kind = PointerDeviceKind.mouse}) async {
  await tester.dragFrom(from, const Offset(120, 60), kind: kind);
  await wait(tester, 5);
}

Iterable<(core.PdfMarkKind, int)> _marks(int id) => core.pdfMarks(id: id).map((mark) => (mark.kind, mark.color));

int _addKept({List<double> rect = const [300, 150, 540, 500]}) {
  final id = core.addPdf(name: 'Reading', original: false, link: 'reading.pdf', pages: [(2, 7)], rect: rect)!;
  core.keepPdfMarksInCanvas(id: id, stay: true);
  return id;
}

MouseCursor _cursorAt(WidgetTester tester, Offset at) {
  final result = HitTestResult();
  WidgetsBinding.instance.hitTestInView(result, at, tester.view.viewId);
  return result.path.map((entry) => entry.target).whereType<MouseTrackerAnnotation>()
      .map((target) => target.cursor).firstWhere((cursor) => cursor != MouseCursor.defer);
}

void main() {
  setUpPdfWindows();

  DeviceSettings device({PdfTool tool = PdfTool.select}) => DeviceSettings(canvasFolder: folder.path, defaultPdfTool: tool,
      seenHints: const {'pen-menu', 'highlighter-menu'}, penPopupShown: true);

  for (final tool in [PdfTool.pen, PdfTool.eraser]) {
    testWidgets('PDF $tool ignores pen side buttons and preserves middle mouse scrolling', (tester) async {
      final id = _addKept();
      await open(tester, settings: device(tool: tool));
      final at = _pages(tester).center;
      final view = tester.widget<PdfPagesView>(find.byType(PdfPagesView));
      final reading = view.reading;
      if (tool == PdfTool.eraser) {
        final local = tester.renderObject<RenderBox>(find.byType(PdfPagesView)).globalToLocal(at);
        expect(reading.marking.startStroke(local, view.pen()), isTrue);
        reading.marking.moveStroke(local + const Offset(30, 0));
        reading.marking.endStroke();
        await wait(tester, 3);
      }
      final before = core.debugSessionStats().undoLen;
      final place = reading.place;
      for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
        for (final side in [kPrimaryStylusButton, kSecondaryStylusButton, kPrimaryStylusButton | kSecondaryStylusButton]) {
          for (final buttons in [side, side | kStylusContact]) {
            final pen = await tester.startGesture(at, kind: kind, buttons: buttons);
            await pen.moveBy(const Offset(0, -60));
            await pen.up();
            await tester.pump();
            expect(reading.place, place, reason: '$kind $buttons');
            expect(_marks(id), hasLength(tool == PdfTool.eraser ? 1 : 0));
            expect(core.debugSessionStats().undoLen, before);
            expect(view.press(PointerDownEvent(kind: kind, buttons: buttons)), PdfPress.ignore);
          }
        }
      }
      final mouse = await tester.startGesture(at, kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      await mouse.moveBy(const Offset(0, -60));
      await mouse.up();
      expect(reading.place.down, greaterThan(place.down));
      await close(tester);
    });
  }

  testWidgets('full length PDF eraser cancels without history and retries on pen up', (tester) async {
    final id = _addKept();
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfLength(id: id, height: 5100), isTrue);
    await open(tester, settings: device());
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await _choose(tester, 'Pen');
    const at = Offset(450, 500);
    await _drag(tester, at, kind: PointerDeviceKind.stylus);
    expect(core.pdfMarks(id: id).single.kind, core.PdfMarkKind.pen);
    await _choose(tester, 'Eraser');
    final before = core.debugSessionStats().undoLen;
    final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(120, 60));
    await pen.cancel();
    await wait(tester, 3);
    expect(core.pdfMarks(id: id), hasLength(1));
    expect(core.debugSessionStats().undoLen, before);
    await _drag(tester, at, kind: PointerDeviceKind.stylus);
    expect(core.pdfMarks(id: id), isEmpty);
    expect(core.debugSessionStats().undoLen, before + BigInt.one);
    await close(tester);
  });

  testWidgets('full length tools select text, add notes and share undo with the canvas', (tester) async {
    final id = _addKept();
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfLength(id: id, height: 5100), isTrue);
    await open(tester, settings: device());
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await _choose(tester, 'Select text');
    await _drag(tester, const Offset(360, 240));
    expect(_in(_popup, 'Highlight'), findsOneWidget);
    expect(_in(_popup, 'Underline'), findsOneWidget);
    expect(find.descendant(of: _popup, matching: find.byIcon(Icons.content_copy)), findsOneWidget);
    await tester.tap(_in(_popup, 'Add note'));
    await wait(tester, 4);
    await tester.enterText(find.byKey(const ValueKey('pdf-note')), 'Review');
    await revealControl(tester, find.text('Done'));
    await tester.tap(find.text('Done'));
    await wait(tester, 5);
    expect(core.pdfMarks(id: id).single.text, 'Review');
    await _choose(tester, 'Pen');
    await _drag(tester, const Offset(450, 500), kind: PointerDeviceKind.stylus);
    expect(core.pdfMarks(id: id).last.kind, core.PdfMarkKind.pen);
    await _drag(tester, const Offset(100, 400));
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    await _choose(tester, 'Eraser');
    await _drag(tester, const Offset(450, 500));
    expect(core.pdfMarks(id: id).single.text, 'Review');
    await undo(tester);
    expect(core.pdfMarks(id: id), hasLength(2));
    await undo(tester);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    await undo(tester);
    expect(core.pdfMarks(id: id).single.text, 'Review');
    await close(tester);
  });

  for (final scale in [1.0, .75]) {
    testWidgets('with the pen on the canvas a PDF still selects its text, until its own tool is changed, at a UI scale of $scale',
        (tester) async {
      final id = _addKept();
      await open(tester, uiScale: scale);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await wait(tester, 2);
      final page = _pages(tester);
      expect(_cursorAt(tester, page.center), SystemMouseCursors.text);
      final reading = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
      final first = (await tester.runAsync(() => reading.pdf.text(2)))!.box(0);
      final spot = reading.scroll!.visible.first;
      final glyph = Offset(spot.left + (first.left + first.right) * spot.width / 2,
          spot.top + (first.top + first.bottom) * spot.height / 2);
      for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.stylus]) {
        await _drag(tester, page.topLeft + glyph * scale, kind: kind);
        expect(_popup, findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await wait(tester, 2);
        expect(_popup, findsNothing);
      }
      expect(core.pdfMarks(id: id), isEmpty);

      await _choose(tester, 'Highlighter');
      expect(_row, findsNothing);
      expectHighlighterIcon(_tool);
      expect(_cursorAt(tester, page.center), SystemMouseCursors.precise);
      await _drag(tester, page.center);
      await _choose(tester, 'Pen');
      await _drag(tester, page.center + const Offset(0, 40), kind: PointerDeviceKind.stylus);
      expect(_marks(id), [
        (core.PdfMarkKind.highlighter, DrawingPresets.yellow),
        (core.PdfMarkKind.pen, DrawingPresets.darkInk),
      ]);

      final strokes = core.debugSessionStats().undoLen;
      await _drag(tester, const Offset(100, 400));
      expect(core.debugSessionStats().undoLen, strokes + BigInt.one, reason: 'the canvas kept its pen');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await _choose(tester, 'Eraser');
      await tester.dragFrom(page.center + const Offset(60, -20), const Offset(0, 120), kind: PointerDeviceKind.mouse);
      await wait(tester, 5);
      expect(_marks(id), isEmpty);

      await _choose(tester, 'Same tool as the canvas');
      await _drag(tester, page.topLeft + const Offset(60, 40));
      expect(_popup, findsOneWidget);
      await close(tester);
    });
  }

  testWidgets('two PDFs hold their own tools through pin, float and reopening, and only the others follow the setting', (tester) async {
    var settings = device();
    Future<void> show() => open(tester, settings: settings, onSettings: (next) => settings = next);
    final pen = _addKept(rect: [60, 150, 440, 500]);
    final free = _addKept(rect: [640, 150, 440, 500]);
    await show();
    await openPill(tester, pen);
    await _choose(tester, 'Pen', bar: _windowBar(pen));
    String toolOf(Finder bar) {
      final tool = find.descendant(of: bar, matching: _tool);
      return tester.widget<IconButton>(find.descendant(of: tool, matching: find.byType(IconButton))).tooltip!;
    }
    await openPill(tester, pen);
    expect(toolOf(_windowBar(pen)), endsWith('Pen'));
    await openPill(tester, free);
    expect(toolOf(_windowBar(free)), endsWith('Select text'));

    settings = settings.copyWith(defaultPdfTool: PdfTool.eraser);
    await show();
    await openPill(tester, pen);
    expect(toolOf(_windowBar(pen)), endsWith('Pen'));
    await openPill(tester, free);
    expect(toolOf(_windowBar(free)), endsWith('Eraser'));
    expect(_cursorAt(tester, _pages(tester, window(free)).center), SystemMouseCursors.precise);

    expect(core.pinEmbed(id: pen, shown: [60, 150, 440, 500]), isTrue);
    await wait(tester, 3);
    await openPill(tester, pen);
    expect(_in(_pinnedBar(pen), 'Tool for this PDF: Pen'), findsOneWidget);
    await close(tester);

    settings = DeviceSettings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
    await show();
    await openPill(tester, pen);
    expect(_in(_pinnedBar(pen), 'Tool for this PDF: Pen'), findsOneWidget);
    await _drag(tester, tester.getRect(_pinnedBar(pen)).bottomCenter + const Offset(-60, 150));
    expect(_marks(pen).map((mark) => mark.$1), [core.PdfMarkKind.pen]);
    expect(core.floatEmbed(id: pen), isTrue);
    await wait(tester, 5);
    await openPill(tester, pen);
    expect(toolOf(_windowBar(pen)), endsWith('Pen'));
    await close(tester);
  });

  testWidgets('PDF Hand survives full length canvas tools and a settings reload', (tester) async {
    final id = _addKept();
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    var settings = device();
    await open(tester, settings: settings, onSettings: (next) => settings = next);
    await _choose(tester, 'Hand');
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    expect(find.byTooltip('Tool for this PDF: Same tool as the canvas'), findsOneWidget);
    await _choose(tester, 'Highlighter');
    expect(find.byTooltip('Tool for this PDF: Highlighter'), findsOneWidget);
    await revealControl(tester, find.byTooltip('Back to window'));
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester);
    expect(find.byTooltip('Tool for this PDF: Hand'), findsOneWidget);
    await close(tester);

    final restored = DeviceSettings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
    expect(restored.pdfTools['c1']?[id], PdfTool.hand);
    await open(tester, settings: restored);
    await openPill(tester, id);
    expect(_in(_pinnedBar(id), 'Tool for this PDF: Hand'), findsOneWidget);
    await tester.tap(_tool);
    await wait(tester, 2);
    final selected = find.byWidgetPredicate((widget) => widget is IconButton && widget.isSelected == true);
    expect(tester.widget<IconButton>(find.descendant(of: _row, matching: selected)).tooltip, 'Hand');
    await close(tester);
  });

  testWidgets('a new PDF never takes over the tool of one that was deleted', (tester) async {
    var settings = device();
    var left = 0;
    Future<void> show() => open(tester, settings: settings, onSettings: (next) => settings = next, onBack: () => left++);
    final id = _addKept();
    await show();
    await _choose(tester, 'Pen');
    expect(settings.pdfTools, {'c1': {id: PdfTool.pen}});
    expect(core.deleteEmbed(id: id), isTrue);
    await wait(tester, 3);
    await tester.tap(find.byTooltip('Back'));
    await pumpWork(tester, () => left == 1);
    expect(settings.pdfTools, isEmpty);
    await close(tester);
  });

  for (final pinned in [false, true]) {
    testWidgets('PDF Hand pans only the document with the canvas pen active, pinned $pinned', (tester) async {
      final id = _addKept();
      if (pinned) expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
      await open(tester, settings: device());
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await openPill(tester, id);
      await _choose(tester, 'Pen');
      final page = _pages(tester);
      await _drag(tester, page.center);
      await openPill(tester, id);
      await _choose(tester, 'Hand');
      expect(_cursorAt(tester, page.center), SystemMouseCursors.grab);
      final reading = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
      final scroll = reading.scroll!;
      for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
        final before = scroll.place.down;
        final drag = await tester.startGesture(page.center, kind: kind);
        await tester.pump(const Duration(milliseconds: 600));
        if (kind == PointerDeviceKind.mouse) expect(_cursorAt(tester, page.center), SystemMouseCursors.grabbing);
        await drag.moveBy(const Offset(0, -60));
        await drag.up();
        await wait(tester, 3);
        expect(scroll.place.down, greaterThan(before));
        expect(_pages(tester), page);
        expect(reading.picker.isEmpty, isTrue);
        expect(_popup, findsNothing);
      }
      expect(reading.focus.hasFocus, isTrue);
      reading.zoomAt(page.size.center(Offset.zero), 2);
      await wait(tester, 2);
      final across = scroll.place.across;
      await tester.dragFrom(page.center, const Offset(-60, 0), kind: PointerDeviceKind.mouse);
      expect(scroll.place.across, greaterThan(across));
      final down = scroll.place.down;
      await wheel(tester, page.center, 40);
      expect(scroll.place.down, greaterThan(down));
      expect(_marks(id).single.$1, core.PdfMarkKind.pen);
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
      await openPill(tester, id);
      await revealControl(tester, _tool);
      await tester.tap(_tool);
      await wait(tester, 2);
      final selected = find.byWidgetPredicate((widget) => widget is IconButton && widget.isSelected == true);
      expect(tester.widget<IconButton>(find.descendant(of: _row, matching: selected)).tooltip, 'Hand');
      await tester.tap(_in(_row, 'Select text'));
      await wait(tester, 2);
      expect(_cursorAt(tester, page.center), SystemMouseCursors.text);
      await close(tester);
    });
  }

  testWidgets('a hand on the canvas scrolls only the PDFs that take its tool', (tester) async {
    final id = _addKept();
    await open(tester);
    await tester.tap(find.byTooltip('Hand'));
    await wait(tester, 2);
    final page = _pages(tester);
    await _drag(tester, page.topLeft + const Offset(60, 40));
    expect(_popup, findsOneWidget);
    await _choose(tester, 'Same tool as the canvas');
    expect(_cursorAt(tester, page.center), SystemMouseCursors.grab);
    await tester.dragFrom(page.center, const Offset(0, -150), kind: PointerDeviceKind.mouse);
    await wait(tester, 40);
    expect(core.pdfEmbed(id: id)!.down, greaterThan(0));
    await close(tester);
  });

  testWidgets('the Shapes tool scrolls a PDF that takes the tool of the canvas and never erases in it', (tester) async {
    final id = _addKept();
    await open(tester);
    final page = _pages(tester);
    await _choose(tester, 'Pen');
    await _drag(tester, page.center - const Offset(0, 60));
    await _choose(tester, 'Same tool as the canvas');
    await tester.tap(find.byTooltip('Shapes'));
    await wait(tester, 2);
    await tester.dragFrom(page.center, const Offset(0, -150), kind: PointerDeviceKind.mouse);
    await wait(tester, 40);
    expect(core.pdfEmbed(id: id)!.down, greaterThan(0));
    expect(_marks(id), hasLength(1));
    await close(tester);
  });

  testWidgets('Escape and a press elsewhere close the row of tools and nothing else', (tester) async {
    final id = _addKept();
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    await open(tester);
    await openPill(tester, id);
    await _drag(tester, _pages(tester).topLeft + const Offset(60, 40));
    expect(_popup, findsOneWidget);
    await revealControl(tester, _tool);
    await tester.tap(_tool);
    await wait(tester, 2);
    expect(_row, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 2);
    expect(_row, findsNothing);
    expect(_popup, findsOneWidget);
    expect(_tool, findsOneWidget);

    await revealControl(tester, _tool);
    await tester.tap(_tool);
    await wait(tester, 2);
    await tester.tapAt(const Offset(120, 420), kind: PointerDeviceKind.mouse);
    await wait(tester, 2);
    expect(_row, findsNothing);
    await openPill(tester, id);
    expect(_in(_pinnedBar(id), 'Tool for this PDF: Select text'), findsOneWidget);
    await close(tester);
  });

  for (final scale in [1.0, .75]) {
    testWidgets('a color picked beside Highlight marks the text and stays with PDFs, at a UI scale of $scale', (tester) async {
      var settings = device();
      final id = _addKept();
      Future<void> show() => open(tester, uiScale: scale, settings: settings, onSettings: (next) => settings = next);
      await show();
      final page = _pages(tester);
      await _drag(tester, page.topLeft + const Offset(60, 160));
      await tester.tap(find.byTooltip('Highlight'));
      await wait(tester, 5);
      expect(_marks(id), [(core.PdfMarkKind.highlight, settings.highlighterColor)]);
      expect(settings.pdfHighlightColor, isNull);

      await _drag(tester, page.topLeft + const Offset(60, 160));
      await tester.tap(find.byTooltip('Highlight color'));
      await wait(tester, 2);
      expect(tester.getRect(_row).bottom, lessThanOrEqualTo(tester.getRect(_popup).top), reason: 'away from the text');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait(tester, 2);
      expect(_row, findsNothing);
      expect(_popup, findsOneWidget);
      await tester.tap(find.byTooltip('Highlight color'));
      await wait(tester, 2);
      await tester.tap(_in(_row, 'Green'));
      await wait(tester, 5);
      expect(_popup, findsNothing);
      expect(_marks(id).last, (core.PdfMarkKind.highlight, _green));
      expect(settings.pdfHighlightColor, _green);
      expect(settings.highlighterColor, DrawingPresets.yellow);
      await close(tester);

      settings = DeviceSettings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
      await show();
      await _drag(tester, page.topLeft + const Offset(60, 160));
      await tester.tap(find.byTooltip('Highlight'));
      await wait(tester, 5);
      expect(_marks(id).last, (core.PdfMarkKind.highlight, _green));
      await close(tester);
    });
  }

  testWidgets("the colors are the user's own, and with no room above they open under the text", (tester) async {
    final id = _addKept();
    expect(core.pinEmbed(id: id, shown: [300, -15, 540, 500]), isTrue);
    await open(tester, settings: device().copyWith(highlighterPalette: [0xFF123456, _green]));
    final pages = _pages(tester);
    final header = tester.getRect(find.byType(CanvasTopBar));
    final bar = tester.getRect(_pinnedBar(id));
    final start = Offset(pages.left + 60, (header.bottom + bar.top) / 2);
    expect(pages.contains(start), isTrue);
    final hit = tester.hitTestOnBinding(start).path.map((entry) => entry.target);
    expect(hit, isNot(contains(tester.renderObject(find.byType(CanvasTopBar)))));
    expect(hit, isNot(contains(tester.renderObject(_pinnedBar(id)))));
    await _drag(tester, start);
    final popup = tester.getRect(_popup);
    await tester.tap(find.byTooltip('Highlight color'));
    await wait(tester, 2);
    expect(find.descendant(of: _row, matching: find.byType(IconButton)), findsNWidgets(2));
    expect(_in(_row, 'Custom #123456'), findsOneWidget);
    expect(popup.top - 4 - tester.getSize(_row).height, lessThan(8), reason: 'no room above');
    expect(tester.getRect(_row).top, greaterThan(popup.bottom));
    await close(tester);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.linux}));

  testWidgets('Contents stays right of the name in every bar and dragging it leaves the PDF in place', (tester) async {
    final id = _addKept();
    await open(tester);
    void contentsFirst(Finder bar) {
      final contents = tester.getRect(_in(bar, 'Contents and marks'));
      expect(contents.left, greaterThanOrEqualTo(tester.getRect(bar).left));
      expect(tester.getRect(find.descendant(of: bar, matching: find.text('Reading'))).right, lessThanOrEqualTo(contents.left + 1));
    }

    await openPill(tester, id);
    contentsFirst(_windowBar(id));
    final at = tester.getTopLeft(window(id));
    await tester.dragFrom(tester.getCenter(_in(_windowBar(id), 'Contents and marks')), const Offset(80, 60), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(tester.getTopLeft(window(id)), at);

    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    await wait(tester, 5);
    await openPill(tester, id);
    contentsFirst(_pinnedBar(id));
    Rect name() => tester.getRect(find.descendant(of: _pinnedBar(id), matching: find.text('Reading')));
    final resting = name();
    final undo = core.debugSessionStats().undoLen;
    await tester.dragFrom(tester.getCenter(_in(_pinnedBar(id), 'Contents and marks')), const Offset(80, 60), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(core.debugSessionStats().undoLen, undo, reason: 'nothing moved');
    expect(find.text('Use'), findsNothing);
    await wait(tester, 5);
    expect(name().topLeft, resting.topLeft);
    await tester.tap(_in(_pinnedBar(id), 'Contents and marks'));
    await wait(tester, 5);
    expect(find.byType(PdfPanel), findsOneWidget);
    await close(tester);
  });

  testWidgets('everything fits on a phone, with the speak buttons too', (tester) async {
    final id = _addKept(rect: [12, 150, 351, 500]);
    for (final width in [375.0, 360.0]) {
      await open(tester, size: Size(width, 760), settings: device());
      final screen = Offset.zero & Size(width, 760);
      bool inside(Finder finder) => screen.contains(tester.getRect(finder).topLeft) && screen.contains(tester.getRect(finder).bottomRight);
      await openPill(tester, id);
      expect(tester.getRect(find.descendant(of: _windowBar(id), matching: find.text('Reading'))).width, greaterThan(20));
      await revealControl(tester, _tool);
      await tester.tap(_tool);
      await wait(tester, 2);
      expect(inside(_row), isTrue);
      expect(inside(_in(_row, 'Hand')), isTrue);
      expect(tester.getCenter(_in(_row, 'Hand')).dx, greaterThan(tester.getCenter(_in(_row, 'Select text')).dx));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait(tester, 2);
      if (find.byType(MenuItemButton).evaluate().isNotEmpty) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settlePill(tester);
      }
      await _drag(tester, _pages(tester).topLeft + const Offset(40, 160));
      expect(_in(_popup, 'Read from here'), findsOneWidget);
      expect(inside(_popup), isTrue);
      expect(inside(_in(_popup, 'Read from here')), isTrue);
      await tester.tap(find.byTooltip('Highlight color'));
      await wait(tester, 2);
      expect(inside(_row), isTrue);
      await close(tester);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  test('settings from before PDF tools start with Select, and wrong values are left out', () {
    final old = DeviceSettings.fromJson(const {});
    expect((old.defaultPdfTool, old.pdfHighlightColor), (PdfTool.select, null));
    expect(old.pdfTools, isEmpty);
    final broken = DeviceSettings.fromJson(const {
      'defaultPdfTool': 'brush',
      'pdfTools': {'c1': {'4': 'pen', 'x': 'pen', '5': 'brush'}, 'c2': 3},
      'pdfHighlightColor': 12,
    });
    expect((broken.defaultPdfTool, broken.pdfHighlightColor), (PdfTool.select, null));
    expect(broken.pdfTools, {'c1': {4: PdfTool.pen}});
  });
}
